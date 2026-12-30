"""Hermes glue for finding sign-in pages (``login_page.py``). Imports Hermes: only works inside it.

The browser is a new, headless one for each website, started here (``chrome.py``) and never one of Hermes'
browser sessions: those can be the user's own Chrome, a cloud browser, or an agent's signed-in tab, depending on
settings. It is Hermes' own Chromium with a throwaway folder as its home and profile, so it has no cookies, saved
logins or settings, and it is closed and deleted afterwards. Its only way out is Lekora's filtering proxy
(``egress.py``). It says what it is: nothing is done to get past a website's bot checks.

Hermes internals (``tools.browser_tool*``, ``tools.url_safety``, ``tools.website_policy``,
``hermes_cli.browser_runtime``): re-check on upgrades.
"""

from __future__ import annotations

import contextlib
import logging
import os
import shutil
import tempfile
from pathlib import Path
from typing import Any, Callable, Iterator, Optional

from .chrome import Chrome
from .egress import Guard
from .login_page import Checker, Finder, NoBrowser

log = logging.getLogger(__name__)

# What the browser gets from Hermes' environment: nothing with a key in it.
_KEPT = ("PATH", "LANG", "LC_ALL", "LC_CTYPE", "TZ", "SYSTEMROOT", "COMSPEC", "PATHEXT")


def _program() -> str:
    """Chromium as installed: nothing is downloaded from here, and never the user's own Chrome."""
    try:
        from hermes_cli.browser_runtime import chromium_executable
        # Hermes' own Chromium first; else the one the user told Hermes to use.
        program = chromium_executable(allow_override=False) or chromium_executable()
    except ImportError as exc:
        raise NoBrowser(type(exc).__name__) from None
    if not program:
        raise NoBrowser("no Chromium")
    return program


def _environment(folder: Path) -> dict[str, str]:
    env = {name: os.environ[name] for name in _KEPT if os.environ.get(name)}
    env.update({name: str(folder) for name in ("HOME", "USERPROFILE", "TMPDIR", "TEMP", "TMP")})
    return env


def _sandbox_arguments() -> tuple:
    with contextlib.suppress(ImportError):
        from browser.launcher import CHROMIUM_SANDBOX_BYPASS_ARGS, needs_chromium_sandbox_bypass
        return tuple(CHROMIUM_SANDBOX_BYPASS_ARGS) if needs_chromium_sandbox_bypass() else ()
    with contextlib.suppress(ImportError):  # before Hermes 1.0
        from tools.browser_tool_session import CHROMIUM_SANDBOX_BYPASS_ARGS, _needs_chromium_sandbox_bypass
        if _needs_chromium_sandbox_bypass():
            return tuple(CHROMIUM_SANDBOX_BYPASS_ARGS)
    return ()


@contextlib.contextmanager
def open_browser(typed_host: str, blocked: Callable[[str], bool] = lambda url: False) -> Iterator[Chrome]:
    """``typed_host``: the only host that may be on this computer's own network."""
    program = _program()
    try:
        from hermes_constants import socket_safe_tmpdir  # Chromium's sockets need a short path
        root: Optional[str] = socket_safe_tmpdir()
    except ImportError:
        root = None
    folder = Path(tempfile.mkdtemp(prefix="lk-find-", dir=root))
    guard = Guard(typed_host, blocked)
    browser: Optional[Chrome] = None
    try:
        browser = Chrome(program, folder, _environment(folder), guard.start(), _sandbox_arguments())
        yield browser
    finally:
        if browser is not None:
            browser.close()
        guard.close()
        shutil.rmtree(folder, ignore_errors=True)


def _blocked(url: str) -> bool:
    """Never, whoever asked: a cloud machine's own secrets address, or a website blocked in Hermes' settings."""
    from tools.url_safety import is_always_blocked_url
    if is_always_blocked_url(url):
        return True
    try:
        from tools.website_policy import check_website_access
    except ImportError:
        return False
    return check_website_access(url) is not None


def chooser(llm: Callable[[], Any]) -> Callable[[str, str], Any]:
    """``llm()``: Hermes' model for plugins (``ctx.llm``), or None. No keys are seen here."""
    def choose(instructions: str, text: str) -> Any:
        model = llm()
        if model is None:
            return None
        return model.complete_structured(
            instructions=instructions, input=[{"type": "text", "text": text}], json_mode=True,
            max_tokens=200, timeout=20, purpose="lekora: find a website's sign-in link").parsed
    return choose


def checker(llm: Callable[[], Any] = lambda: None) -> Checker:
    return Checker(Finder(lambda host: open_browser(host, _blocked), choose=chooser(llm), blocked=_blocked))
