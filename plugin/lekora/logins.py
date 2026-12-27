"""The login card: an agent needs a website login it doesn't have (docs/vault.md, protocol.md §31).

Hermes' tool waits on its own thread for the answer (``ask``); the card and the phone's answer live on Lekora's
event loop. Hermes saves the answer in the agent's vault itself, so before handing it over Lekora backs that vault
up through the Vault service, and afterwards looks whether the login is really there before the card says so.

What the user types is held only until Hermes takes it: never in the card, the chat, Lekora's store, a log line or
an error. Nothing here imports Hermes (see ``hermes_logins.py``).
"""

from __future__ import annotations

import asyncio
import functools
import logging
import threading
import time
from pathlib import Path
from typing import Any, Callable, Iterable, Optional

from .prompts import PromptError, Prompts
from .vault import PASSWORD_LIMIT, TEXT_LIMIT, Vault
from .websites import ascii_origin

log = logging.getLogger(__name__)

LOGIN_TIMEOUT = 300.0   # seconds the agent waits for the phone
SAVE_TIMEOUT = 10.0     # seconds for Hermes to have the login in the vault
NOT_NOW = "not_now"


class _Waiter:
    """One card's answer, handed from the event loop to the tool's thread, once."""

    def __init__(self, loop: asyncio.AbstractEventLoop, chat_id: str) -> None:
        self.chat_id = chat_id
        self.event = threading.Event()
        self.outcome: "asyncio.Future[str]" = loop.create_future()  # the card's final status
        self._lock = threading.Lock()
        self._over = False
        self._answer: Optional[dict] = None
        self.why = ""  # why there's no answer, when someone else ended the wait

    def give(self, answer: Optional[dict], why: str = "") -> bool:
        """The first one wins: the phone's answer, or (None) giving up. False if it was already over."""
        with self._lock:
            if self._over:
                return False
            self._over, self._answer, self.why = True, answer, why
        self.event.set()
        return True

    def take(self) -> Optional[dict]:
        with self._lock:
            answer, self._answer = self._answer, None
        return answer


def _typed(value: Any, limit: int, missing: str, too_long: str, strip: bool) -> str:
    """What was typed, or a refusal in our own words (never quoting it)."""
    if not isinstance(value, str) or not (value.strip() if strip else value):
        raise PromptError("INVALID_ANSWER", missing)
    value = value.strip() if strip else value
    if len(value) > limit:
        raise PromptError("INVALID_ANSWER", too_long)
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        raise PromptError("INVALID_ANSWER", missing) from None
    return value


class Logins:
    """Made on Lekora's event loop."""

    def __init__(self, prompts: Prompts, vault: Vault, profiles: Callable[[], Iterable[str]],
                 home_of: Callable[[str], Path], pause: Optional[Callable[[str], None]] = None,
                 resume: Optional[Callable[[str], None]] = None) -> None:
        self._prompts = prompts
        self._vault = vault
        self._profiles = profiles
        self._home_of = home_of
        self._pause, self._resume = pause, resume  # Hermes' working indicator while the card waits
        self._loop = asyncio.get_running_loop()
        self._waiters: set[_Waiter] = set()
        self._stopped = False
        self.timeout = LOGIN_TIMEOUT
        self.save_timeout = SAVE_TIMEOUT
        self.slice = 0.5  # how often a waiting thread looks up

    # ---- the agent's side (a tool's thread) ------------------------------------------

    def ask(self, website: str, *, chat_id: str, session_key: str, home: Path,
            interrupted: Callable[[], bool] = lambda: False,
            tick: Callable[[], None] = lambda: None,
            told: Callable[[str], None] = lambda why: None) -> Optional[dict]:
        """Shows the card and waits. ``{"identifier", "password"}`` for Hermes to save in the vault of the agent
        whose folder is ``home``, or None, and then ``told`` why: "not_now", "timed_out", "closed" (the turn
        stopped), "stopping" (Lekora), "failed" (typed but not saved) or "unavailable" (never asked)."""
        try:
            if asyncio.get_running_loop() is self._loop:
                told("unavailable")
                return None  # waiting here would stop Lekora itself
        except RuntimeError:
            pass
        if self._stopped:
            told("stopping")
            return None
        agent = self._agent_at(home)
        if agent is None:
            log.warning("Lekora: a login was wanted for an agent that isn't offered here; not asked")
            told("unavailable")
            return None
        website = ascii_origin(website)  # as a browser has it, so a lookalike name shows as one
        try:
            card_id, waiter = self._on_loop(self._open(chat_id, session_key, website, agent))
        except Exception as exc:
            log.warning("Lekora: couldn't show the login card: %s", type(exc).__name__)
            told("unavailable")
            return None

        answer = None
        try:
            ended = self._wait(waiter, interrupted, tick)
            if ended and waiter.give(None):
                self._end(card_id, waiter, ended)
                told(ended)
                return None
            answer = waiter.take()
            if answer is None:
                told(waiter.why or "stopping")  # "Not now" (its card is closed there), or Lekora is stopping
                return None
            if interrupted():
                self._end(card_id, waiter, "closed")
                told("closed")
                return None
            before = self._back_up(agent)
            asyncio.run_coroutine_threadsafe(
                self._confirm(card_id, waiter, agent, website, answer["identifier"], before), self._loop)
            return answer
        except Exception as exc:  # its words could quote what was typed: only its kind
            log.error("Lekora: a login for %s wasn't saved: %s", agent, type(exc).__name__)
            waiter.give(None)
            self._end(card_id, waiter, "failed")
            told("failed" if answer is not None else "unavailable")
            return None

    def _wait(self, waiter: _Waiter, interrupted: Callable[[], bool], tick: Callable[[], None]) -> Optional[str]:
        """Until the phone answers (None), or the card's status once nobody will."""
        deadline = time.monotonic() + self.timeout
        while not waiter.event.wait(max(0.0, min(self.slice, deadline - time.monotonic()))):
            tick()
            if interrupted():
                return "closed"
            if time.monotonic() >= deadline:
                return "timed_out"
        return None

    def _agent_at(self, home: Path) -> Optional[str]:
        """Whose Hermes folder this is: the vault Hermes is about to write."""
        try:
            wanted = Path(home).resolve()
            return next((p for p in self._profiles() if Path(self._home_of(p)).resolve() == wanted), None)
        except Exception as exc:
            log.warning("Lekora: couldn't tell which agent wants a login: %s", type(exc).__name__)
            return None

    def _logins(self, agent: str) -> Optional[set]:
        """(website, username, handle) of the agent's saved logins; None if its vault can't be read."""
        listed = self._vault.list()
        if agent in listed["unreadable"]:
            return None
        return {(item.get("website"), item.get("username"), ref["handle"])
                for item in listed["items"] if item["kind"] == "login"
                for ref in item["refs"] if ref["profile_id"] == agent}

    def _back_up(self, agent: str) -> set:
        """Before Hermes writes (AGENTS.md rule 8): the Vault service's own backup. Returns what's there now."""
        there = self._logins(agent)
        if there is None:
            raise OSError("the vault can't be read")
        self._vault.back_up(agent)
        return there

    def _on_loop(self, coro: Any, timeout: float = 15.0) -> Any:
        future = asyncio.run_coroutine_threadsafe(coro, self._loop)
        try:
            return future.result(timeout)
        except BaseException:
            future.cancel()
            raise

    def _end(self, card_id: str, waiter: _Waiter, status: str) -> None:
        try:
            self._on_loop(self._finish(card_id, waiter, status))
        except Exception as exc:
            log.warning("Lekora: couldn't close a login card: %s", type(exc).__name__)

    # ---- the card and the phone (Lekora's loop) ----------------------------------------

    async def _open(self, chat_id: str, session_key: str, website: str, agent: str) -> tuple[str, _Waiter]:
        waiter = _Waiter(asyncio.get_running_loop(), chat_id)
        card_id = await self._prompts.ask_login(chat_id, session_key, website, agent, self.timeout,
                                                functools.partial(self._answer, waiter))
        self._waiters.add(waiter)
        if self._stopped:  # close_all() ran while the card was being opened: nothing else would release this one
            waiter.give(None, "stopping")
        elif self._pause is not None:
            self._pause(chat_id)
        return card_id, waiter

    async def _answer(self, waiter: _Waiter, card_id: str, data: dict) -> str:
        """``prompt.respond`` for this card; returns its status afterwards."""
        if data.get("choice") == NOT_NOW:
            if waiter.give(None, NOT_NOW):
                await self._finish(card_id, waiter, NOT_NOW)
        elif data.get("choice") is not None:
            raise PromptError("INVALID_ANSWER", "That choice isn't offered for this request")
        else:
            username = _typed(data.get("username"), TEXT_LIMIT, "Enter a username or email",
                              "That username is too long", strip=True)
            password = _typed(data.get("password"), PASSWORD_LIMIT, "Enter a password",
                              "That password is too long", strip=False)
            waiter.give({"identifier": username, "password": password})  # too late: the outcome says so
        try:
            return await asyncio.wait_for(asyncio.shield(waiter.outcome), self.save_timeout + 20)
        except asyncio.TimeoutError:
            return "pending"

    async def _confirm(self, card_id: str, waiter: _Waiter, agent: str, website: str, username: str,
                       before: set) -> None:
        """Hermes has the answer: the card says "saved" only once the login is in the vault."""
        loop = asyncio.get_running_loop()
        end = loop.time() + self.save_timeout
        status = "failed"
        while True:
            try:
                now = await asyncio.to_thread(self._logins, agent)
            except Exception as exc:
                log.warning("Lekora: couldn't check %s's vault: %s", agent, type(exc).__name__)
                now = None
            if any(site == website and name == username for site, name, _ in (now or set()) - before):
                status = "saved"
                break
            if loop.time() >= end:
                break
            await asyncio.sleep(0.1)
        if status == "saved":
            log.info("Lekora: a login typed in the chat is in %s's vault (backed up first)", agent)
        else:
            log.warning("Lekora: the login typed in the chat didn't show up in %s's vault", agent)
        await self._finish(card_id, waiter, status)

    async def _finish(self, card_id: str, waiter: _Waiter, status: str) -> None:
        self._waiters.discard(waiter)
        try:
            await self._prompts.close_login(card_id, status)
            if self._resume is not None:
                self._resume(waiter.chat_id)
        finally:
            if not waiter.outcome.done():
                waiter.outcome.set_result(status)

    def close_all(self) -> None:
        """Lekora is stopping: every waiting tool goes on without a login. The cards, still pending,
        are marked expired at the next start."""
        self._stopped = True
        for waiter in list(self._waiters):
            waiter.give(None, "stopping")
