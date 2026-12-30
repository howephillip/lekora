"""Hermes glue for the login card (docs/vault.md, "A card in the chat"). Imports Hermes: only works inside it.

When an agent has no login for a website, Hermes' ``browser_vault`` tool (``save_login``) asks the surface's own
masked prompt, saves the answer in that agent's vault and types it in. Only Hermes' terminal and desktop app
register such a prompt. So the two getters that hand the tool a prompt are wrapped, in memory (no Hermes file
changes): in a turn of a Lekora chat, and only there, they give Lekora's card. A prompt Hermes itself registered
always wins.

Hermes words every empty answer as "the user declined". Where Lekora's prompt was the one asked, the tool's reply
is reworded to what really happened, in our own fixed sentences (nothing typed can be in them).

A turn is known by Hermes' own session variables, which follow it into every thread it uses. So it works for every
agent, also those without the Lekora plugin switched on (plugin hooks would not), and nothing stays behind on a
pooled thread for another app's turn. Hermes internals (``agent.vault_backends.unlock``, ``tools.browser_vault_tool``,
the browser's session table, ``tools.interrupt``, ``tools.approval_human_wait``): re-check on upgrades.
"""

from __future__ import annotations

import contextlib
import contextvars
import functools
import json
import logging
import time
from typing import Any, Callable, Optional

log = logging.getLogger(__name__)

PLATFORM = "lekora"
_ORIGINAL = "_lekora_original"
_NO_UNLOCK = "_lekora_cannot_unlock"
GETTERS = ("get_save_login_prompt_callback", "get_unlock_prompt_callback")
TOOLS = ("browser_vault_save_login", "browser_vault_unlock", "browser_vault_fill", "browser_vault_list")
KEEP_OPEN_EVERY = 30.0  # seconds at most between the commands that keep the agent's browser from closing

# What Lekora's prompt did during the tool call this thread is in.
_asked: "contextvars.ContextVar[Optional[dict]]" = contextvars.ContextVar("lekora_vault_prompt", default=None)

_SAVE_REPLIES = {
    "timed_out": ("login_timed_out",
                  "Nobody answered the login card in Lekora in time (5 minutes), so nothing was saved. The user did "
                  "not refuse. Don't ask again in this turn; tell them what you need."),
    "closed": ("login_request_closed",
               "The login card was closed because the turn was stopped or a new message arrived. Nothing was saved. "
               "The user did not refuse."),
    "stopping": ("login_request_closed",
                 "Lekora stopped before the login card was answered. Nothing was saved. The user did not refuse."),
    "failed": ("save_failed",
               "The user entered a login, but it was NOT saved: this computer couldn't back up or write this agent's "
               "vault. The user did not refuse. Tell them it wasn't saved and to check the Vault screen in Lekora."),
    "unavailable": ("prompt_unavailable",
                    "Lekora couldn't show the login card, so the user was not asked and nothing was saved. They did "
                    "not refuse. They can add the login on the Vault screen in Lekora."),
}
_NOT_TYPED = ("The login is saved, but nothing was typed into the page. Don't say it was filled. If this step only "
              "asks for the user name, type it and continue; once the password field shows (open the sign-in page "
              "again if it's gone), call browser_vault action=fill with this handle.")


def _cant_unlock(name: str) -> str:
    return (f"{name} is locked and can't be unlocked from Lekora. The user was not asked and did not refuse. Don't "
            "try to unlock it; use another saved login, or tell the user.")


def _lekora_chat() -> Optional[str]:
    """The Lekora chat whose turn this thread is working on, or None. Never a scheduled job's."""
    from gateway.session_context import get_session_env
    if get_session_env("HERMES_SESSION_PLATFORM") != PLATFORM:
        return None
    if str(get_session_env("HERMES_CRON_SESSION") or "").strip().lower() in ("1", "true", "yes", "on"):
        return None
    return get_session_env("HERMES_SESSION_CHAT_ID") or None


def _note(key: str, value: str) -> None:
    said = _asked.get()
    if said is not None:
        said[key] = value


def _stopped() -> Callable[[], bool]:
    """Whether the user stopped this turn (or a new message took its place)."""
    try:
        from tools.interrupt import is_interrupted
    except ImportError:
        return lambda: False
    return is_interrupted


def _waiting_for_the_user() -> tuple[Any, Callable[[], None]]:
    """(while waiting, now and then): Hermes' own way of not counting the wait against the tool's time limit, and
    of telling its inactivity watchdog the agent isn't stuck."""
    try:
        try:
            from approval.human_wait import activity_heartbeat, human_wait_window
        except ImportError:  # before Hermes 1.0
            from tools.approval_human_wait import activity_heartbeat, human_wait_window
        return human_wait_window(), activity_heartbeat("waiting for a login in Lekora")
    except ImportError:
        return contextlib.nullcontext(), lambda: None


def _keep_open_every() -> float:
    try:
        try:
            from browser.session import _get_session_inactivity_timeout as idle_limit
        except ImportError:  # before Hermes 1.0
            from tools import browser_tool
            return min(KEEP_OPEN_EVERY, browser_tool.BROWSER_SESSION_INACTIVITY_TIMEOUT / 3)
        return min(KEEP_OPEN_EVERY, idle_limit() / 3)
    except Exception:
        return KEEP_OPEN_EVERY


def _touch_browsers() -> bool:
    """Hermes 1.x drives the browser itself, so there is one idle clock, its own: this agent's open browsers are
    marked as just used. False on an older Hermes."""
    try:
        from browser import session
        from browser.session_lifecycle import session_has_expired, update_session_activity
        from hermes_constants import hermes_home_key
    except ImportError:
        return False
    mine = hermes_home_key()
    with session._cleanup_lock:
        open_now = dict(session._active_sessions)
    for key, info in open_now.items():
        if info.get("home_key") == mine and not session_has_expired(info):
            update_session_activity(key)
    return True


def _keep_browser_open() -> None:
    """Hermes closes a browser left idle (2 minutes by default) and the card waits longer. The browser's own
    background process keeps its own idle clock, which only a real command restarts, so each browser this agent
    has open is asked for its address (changes nothing on the page). Called on the tool's thread, so it runs under
    this agent's Hermes home. Never starts a browser: only ones already open and in good shape are asked."""
    try:
        if _touch_browsers():
            return
        from hermes_constants import hermes_home_key
        from tools import browser_tool
        from tools.browser_tool_lifecycle import _session_has_expired
        from tools.browser_tool_session import _run_browser_command
        mine = hermes_home_key()
        with browser_tool._cleanup_lock:
            open_now = dict(browser_tool._active_sessions)
    except Exception as exc:
        log.debug("Lekora: couldn't look for an open browser: %s", type(exc).__name__)
        return
    for key, info in open_now.items():
        try:
            if info.get("home_key") != mine or key in browser_tool._suspect_browser_sessions:
                continue
            if _session_has_expired(info) or browser_tool._active_sessions.get(key) is not info:
                continue  # asking would open a new one in its place
            if not _run_browser_command(key, "get", ["cdp-url"]).get("success"):
                log.warning("Lekora: couldn't keep a sign-in page open while waiting for a login")
        except Exception as exc:
            log.warning("Lekora: couldn't keep a sign-in page open: %s", type(exc).__name__)


def install(cards: Callable[[], Any]) -> bool:
    """``cards()``: the running Lekora's ``Logins``, or None (then Hermes behaves as without Lekora).
    False on a Hermes without these prompts. Installing again replaces the earlier wrapping."""
    try:
        from agent.vault_backends import unlock
    except ImportError:
        return False
    if not all(callable(getattr(unlock, name, None)) for name in GETTERS):
        return False

    def save_login(origin: str, host: str) -> Optional[dict]:
        # Called by Hermes on the tool's thread. Never raises: Hermes would log an error's words.
        _note("save", "unavailable")
        try:
            logins, chat_id = cards(), _lekora_chat()
            if logins is None or chat_id is None:
                return None
            from gateway.session_context import get_session_env
            from hermes_constants import get_hermes_home
            window, heartbeat = _waiting_for_the_user()
            every, due = _keep_open_every(), [0.0]

            def tick() -> None:
                heartbeat()
                if time.monotonic() >= due[0]:
                    _keep_browser_open()
                    due[0] = time.monotonic() + every

            with window:
                answer = logins.ask(str(origin), chat_id=chat_id,
                                    session_key=get_session_env("HERMES_SESSION_KEY") or "",
                                    home=get_hermes_home(), interrupted=_stopped(), tick=tick,
                                    told=functools.partial(_note, "save"))
            if answer is not None:
                _note("save", "answered")
            return answer
        except Exception as exc:
            log.warning("Lekora: couldn't ask for a login: %s", type(exc).__name__)
            return None

    def master_password(backend: str, display_name: str) -> str:
        # Hermes offers a prompt only where one can unlock a password manager (it asks for that before it will
        # offer to save a login). Lekora never asks for a master password.
        _note("unlock", str(display_name))
        return ""

    setattr(master_password, _NO_UNLOCK, True)

    for name, ours in zip(GETTERS, (save_login, master_password)):
        _wrap_getter(unlock, name, ours, cards)

    try:
        from tools import browser_vault_tool
    except ImportError:
        return True  # no tool, so nothing to reword
    cannot_unlock = lambda: getattr(unlock.get_unlock_prompt_callback(), _NO_UNLOCK, False)  # noqa: E731
    rewords = (_reword_save, _reword_unlock,
               functools.partial(_reword_fill, cannot_unlock), functools.partial(_reword_list, cannot_unlock))
    for name, reword in zip(TOOLS, rewords):
        if callable(getattr(browser_vault_tool, name, None)):
            _wrap_tool(browser_vault_tool, name, reword)
    return True


def _wrap_getter(module: Any, name: str, ours: Callable, cards: Callable[[], Any]) -> None:
    current = getattr(module, name)
    original = getattr(current, _ORIGINAL, current)

    def getter():
        own = original()
        if own is not None:
            return own
        try:
            return ours if cards() is not None and _lekora_chat() is not None else None
        except Exception:
            log.debug("Lekora: couldn't tell whose turn this is", exc_info=True)
            return None

    setattr(getter, _ORIGINAL, original)
    setattr(module, name, getter)


def _wrap_tool(module: Any, name: str, reword: Callable[[dict, dict], bool]) -> None:
    """``reword(reply, said)`` changes the tool's reply in place and returns whether it did; ``said`` is what
    Lekora's prompt noted during the call. Untouched replies are passed on exactly as Hermes wrote them."""
    current = getattr(module, name)
    original = getattr(current, _ORIGINAL, current)

    @functools.wraps(original)
    def tool(*args: Any, **kwargs: Any) -> Any:
        said: dict = {}
        token = _asked.set(said)
        try:
            raw = original(*args, **kwargs)
        finally:
            _asked.reset(token)
        try:
            reply = json.loads(raw)
            return json.dumps(reply, ensure_ascii=False) if reword(reply, said) else raw
        except Exception as exc:  # a reply shaped differently than expected: leave Hermes' own
            log.warning("Lekora: couldn't check a vault reply: %s", type(exc).__name__)
            return raw

    setattr(tool, _ORIGINAL, original)
    setattr(module, name, tool)


def _reword_save(reply: dict, said: dict) -> bool:
    why = said.get("save")
    if why is None:
        return False  # Lekora's card wasn't the prompt
    if why != "answered":
        if reply.get("error_type") != "save_declined" or why not in _SAVE_REPLIES:
            return False  # "not now" really is the user declining
        reply["error_type"], reply["error"] = _SAVE_REPLIES[why]
        return True
    if reply.get("error_type") == "save_failed":  # Hermes quotes the exception, which could hold what was typed
        reply["error"] = _SAVE_REPLIES["failed"][1]
        return True
    if reply.get("success") and not (reply.get("fill") or {}).get("success"):
        reply["filled"], reply["next"] = False, _NOT_TYPED
        return True
    return False


def _reword_unlock(reply: dict, said: dict) -> bool:
    name = said.get("unlock")
    if name is None or reply.get("error_type") != "unlock_cancelled":
        return False
    reply["error_type"], reply["error"] = "unlock_unavailable", _cant_unlock(name)
    return True


def _reword_fill(cannot_unlock: Callable[[], bool], reply: dict, said: dict) -> bool:
    if reply.get("error_type") != "unlock_required" or not cannot_unlock():
        return False
    reply["error_type"], reply["error"] = "unlock_unavailable", _cant_unlock("That password manager")
    return True


def _reword_list(cannot_unlock: Callable[[], bool], reply: dict, said: dict) -> bool:
    locked = reply.get("locked")
    if not locked or not cannot_unlock():
        return False
    for entry in locked:
        entry["unlock"] = "unavailable_in_this_session"
    return True
