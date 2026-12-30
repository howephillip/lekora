"""Restarting Hermes from the app (docs/restart.md), the way its own /restart command does.

Hermes' runner waits for working agents, then restarts through its service manager or its own helper.
With ``now`` the wait is left out: what Hermes does once its wait is over, done at once, so its stop path
still marks the chats it cuts off to be picked up again.
Lekora only asks, and only when a paired phone sends ``hermes.restart``. It writes nothing.
"""

from __future__ import annotations

import asyncio
import hashlib
import logging
import secrets
import sys
from contextvars import Context
from typing import Any, Callable, Optional

log = logging.getLogger(__name__)

# This run of Hermes. A phone that reconnects and reads another one knows the restart happened.
BOOT = secrets.token_hex(8)

# A restart under way, held so it isn't dropped with Lekora, which the restart itself takes down.
_STOPPING: set = set()


class RestartProblem(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def _on_a_terminal() -> bool:
    try:
        return sys.stdin is not None and sys.stdin.isatty()
    except (AttributeError, OSError, ValueError):
        return False


def _background() -> int:
    """Helpers and commands running in the background, as far as Hermes can say. A restart doesn't wait
    for them: it stops them."""
    total = 0
    try:
        from tools.async_delegation import active_count
        total += max(int(active_count()), 0)
    except Exception:
        pass
    try:
        from tools.process_registry import process_registry
        total += max(int(process_registry.count_running()), 0)
    except Exception:
        pass
    return total


def _hermes_route() -> Callable[[], bool]:
    """Hermes' own choice (its /restart): True to exit for a service manager, False for its helper.

    One correction: desktop and editor terminals can carry the service managers' markers, so a gateway
    typed into one would exit for a manager that doesn't exist and stay down. A service has no terminal.
    """
    from gateway.restart import is_container_restart_context, is_gateway_supervisor_process

    def via_service() -> bool:
        return is_container_restart_context() or (is_gateway_supervisor_process() and not _on_a_terminal())
    return via_service


class Restart:
    def __init__(self, runner: Callable[[], Any], via_service: Callable[[], bool]) -> None:
        self._runner = runner      # the adapter's ``gateway_runner``, which Hermes sets on every adapter
        self._via_service = via_service
        self._forced = False       # "now" has been asked: the stop is on its way
        # Work Hermes doesn't know of (private replies and jobs), counted with its own for a connection that may
        # know of it: given that connection, returns 0 unless it has unlocked Private. Set by LekoraService.
        self.extra_busy: Optional[Callable[[Any], int]] = None

    @classmethod
    def from_hermes(cls, runner: Callable[[], Any]) -> Optional["Restart"]:
        """None when this Hermes can't be restarted from here: the app then shows no button."""
        try:
            made = cls(runner, _hermes_route())
        except ImportError:
            made = None
        if made is None or not made.available():
            log.info("Lekora: this Hermes can't be restarted from Lekora")
            return None
        return made

    def available(self) -> bool:
        runner = self._runner()
        return callable(getattr(runner, "request_restart", None)) and callable(getattr(runner, "stop", None))

    def hello(self) -> dict:
        """What ``hello.ack`` adds."""
        if not self.available():
            return {}
        pending = {"restarting": True} if self._pending() else {}
        return {"restart": True, "boot": BOOT, **pending}

    def answer(self, type_: str, data: dict, device_id: Optional[str], viewer: Any = None) -> dict:
        """``hermes.restart`` and ``hermes.restart.status``. On the gateway's event loop, never a thread:
        Hermes starts the restart as a task there. ``viewer``: the connection asking."""
        if not self.available():
            raise RestartProblem("RESTART_UNAVAILABLE", "Hermes can't be restarted from the app on this instance")
        if type_ == "hermes.restart.status":
            return {"busy": self._busy(viewer), "background": _background(), "restarting": self._pending()}
        return self._restart(data.get("boot"), data.get("now") is True, device_id, viewer)

    def pending(self) -> bool:
        """A restart is waiting or under way."""
        return self.available() and self._pending()

    def _pending(self) -> bool:
        return bool(getattr(self._runner(), "_restart_requested", False))

    def _busy(self, viewer: Any = None) -> int:
        """Agents working now: everything Hermes' restart waits for (chats, schedules, API runs), and Lekora's
        private work (only told to a connection that has Private unlocked), which it doesn't wait for."""
        extra = 0
        if self.extra_busy is not None:
            try:
                extra = max(int(self.extra_busy(viewer)), 0)
            except Exception:
                pass
        return extra + self._hermes_busy()

    def _hermes_busy(self) -> int:
        runner = self._runner()
        for name in ("_active_work_count", "_running_agent_count"):
            count = getattr(runner, name, None)
            if callable(count):
                try:
                    return max(int(count()), 0)
                except Exception:
                    continue
        return 0

    def _restart(self, boot: Any, now: bool, device_id: Optional[str], viewer: Any = None) -> dict:
        runner, busy = self._runner(), self._busy(viewer)
        # Without the run it means, a request sent again after a reconnect would restart Hermes twice.
        if not isinstance(boot, str) or not boot:
            raise RestartProblem("INVALID_REQUEST", "Which run of Hermes to restart is missing")
        # Sent again after the phone reconnected to the new Hermes: that restart is done.
        if boot != BOOT:
            return {"restarting": False, "busy": busy}
        pending = self._pending()
        stopping = getattr(runner, "_stop_task", None) is not None
        # "now" ends a restart that is still waiting; anything else leaves it as it is.
        if pending and (not now or stopping or self._forced):
            return {"restarting": True, "busy": busy}
        # Draining without a restart: someone is stopping Hermes. Asking now would turn it into a restart.
        if not pending and (stopping or getattr(runner, "_draining", False)):
            raise RestartProblem("HERMES_STOPPING", "Hermes is already shutting down")
        who = hashlib.sha256(str(device_id).encode()).hexdigest()[:8]  # not the phone's name
        try:
            # A waiting restart has already chosen how Hermes comes back.
            via_service = bool(runner._restart_via_service if pending else self._via_service())
            log.info("Lekora: phone %s asked Hermes to restart%s (%d working; %s)", who,
                     " without waiting" if now else "", self._hermes_busy(),   # nothing private in logs
                     "through its service manager" if via_service else "with Hermes' own helper")
            if now:
                self._stop_now(runner, via_service)
            else:
                runner.request_restart(detached=not via_service, via_service=via_service)
        except Exception as exc:
            log.error("Lekora: Hermes didn't take the restart: %s", type(exc).__name__)
            raise RestartProblem("RESTART_FAILED", "Hermes couldn't start the restart") from None
        return {"restarting": True, "busy": busy}

    def _stop_now(self, runner: Any, via_service: bool) -> None:
        """What the task behind Hermes' ``request_restart`` does once its wait is over, without the wait."""
        detached = not via_service
        flags = ("_restart_requested", "_restart_task_started", "_draining")
        before = [bool(getattr(runner, name, False)) for name in flags]  # a waiting restart's, or none

        async def stop() -> None:
            try:
                if detached:  # Hermes starts its helper first; its stop path won't start a second one
                    try:
                        if await runner._launch_detached_restart_command() is False:  # Hermes 1.x says so
                            raise RuntimeError
                    except Exception as exc:
                        # Stopping now would leave Hermes down with nothing to bring it back.
                        log.error("Lekora: Hermes' restart helper didn't start, so it stays up: %s", type(exc).__name__)
                        for name, value in zip(flags, before):
                            setattr(runner, name, value)
                        self._forced = False
                        return
                await asyncio.sleep(0.05)  # the phone's answer leaves first
                await runner.stop(restart=True, detached_restart=detached, service_restart=via_service)
            except Exception as exc:
                self._forced = False  # "now" can be asked again
                log.error("Lekora: Hermes' restart failed: %s", type(exc).__name__)

        # An empty context, as Hermes does: the whole host restarts, not one agent's part of it.
        task = Context().run(lambda: asyncio.create_task(stop()))
        _STOPPING.add(task)
        task.add_done_callback(_STOPPING.discard)
        # What request_restart sets. Its own /restart must not start a second one, and no new work begins.
        for name in flags:
            setattr(runner, name, True)
        runner._restart_detached, runner._restart_via_service = detached, via_service
        self._forced = True
