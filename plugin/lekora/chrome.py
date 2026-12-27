"""One throwaway headless Chromium, driven over its DevTools connection (docs/vault.md).

Why not a script in the page: a page can replace anything its own scripts use. What is read here runs in a world
of its own, which the page can't touch, and the address comes from the browser, not from the page. Needs
``websockets``, which Hermes ships; without it there is no browser.
"""

from __future__ import annotations

import contextlib
import itertools
import json
import os
import signal
import subprocess
import time
from pathlib import Path
from typing import Any, Optional

from .login_page import BrowserProblem, NoBrowser

START_LIMIT = 15.0
MESSAGE_LIMIT = 32 * 1024 * 1024  # more than any page's links come to
# The shell ends the browser, and itself, when its input closes: on ``close``, or if Hermes is killed.
_WATCH = '"$0" "$@" >/dev/null 2>&1 & read -r _; kill -9 0'


def arguments(profile: Path, proxy_port: int, extra: tuple = ()) -> list[str]:
    return [
        "--headless=new", "--enable-automation",  # it says what it is
        "--remote-debugging-port=0", f"--user-data-dir={profile}",
        # Everything, this computer's own addresses too, goes through the filtering proxy; nothing goes round it.
        f"--proxy-server=http://127.0.0.1:{proxy_port}", "--proxy-bypass-list=<-loopback>",
        "--disable-quic", "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
        "--disable-blink-features=WebTransport",
        "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
        "--disable-component-update", "--disable-default-apps", "--disable-sync", "--mute-audio",
        "--use-mock-keychain", "--password-store=basic",  # never the computer's keychain
        *extra, "about:blank",
    ]


class Chrome:
    def __init__(self, program: str, folder: Path, env: dict[str, str], proxy_port: int, extra: tuple = ()) -> None:
        try:
            from websockets.sync.client import connect
        except ImportError:
            raise NoBrowser("no websockets") from None
        if not os.path.isfile(program) or not os.access(program, os.X_OK):
            raise NoBrowser("not a program")
        profile = folder / "profile"
        command = [program, *arguments(profile, proxy_port, extra)]
        if os.name == "posix":
            command = ["/bin/sh", "-c", _WATCH, *command]
        try:
            self.process = subprocess.Popen(command, env=env, cwd=folder, stdin=subprocess.PIPE,
                                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                            start_new_session=os.name == "posix")
        except OSError as exc:
            raise NoBrowser(type(exc).__name__) from None
        self._ws: Any = None
        self._ids = itertools.count(1)
        self._loaded = False
        try:
            port, path = self._endpoint(profile / "DevToolsActivePort")
            url = f"ws://127.0.0.1:{port}{path}"
            try:
                self._ws = connect(url, max_size=MESSAGE_LIMIT, open_timeout=START_LIMIT, proxy=None)
            except TypeError:  # an older websockets, which has no proxies to turn off
                self._ws = connect(url, max_size=MESSAGE_LIMIT, open_timeout=START_LIMIT)
            pages = [t for t in self._call("Target.getTargets")["targetInfos"] if t["type"] == "page"]
            self._target = pages[0]["targetId"] if pages else self._call(
                "Target.createTarget", {"url": "about:blank"})["targetId"]
            self._session = self._call("Target.attachToTarget",
                                       {"targetId": self._target, "flatten": True})["sessionId"]
            self._call("Page.enable", session=True)
            with contextlib.suppress(BrowserProblem):
                self._call("Browser.setDownloadBehavior", {"behavior": "deny"})
        except Exception as exc:
            self.close()
            raise NoBrowser(type(exc).__name__) from None

    def _endpoint(self, written: Path) -> tuple[int, str]:
        """Where the browser says it is listening."""
        until = time.monotonic() + START_LIMIT
        while time.monotonic() < until and self.process.poll() is None:
            with contextlib.suppress(OSError, ValueError):
                port, path = written.read_text(encoding="utf-8").split()
                return int(port), path
            time.sleep(0.05)
        raise BrowserProblem("didn't start")

    # ---- the connection ---------------------------------------------------------------

    def _send(self, method: str, params: Optional[dict], session: bool) -> int:
        message: dict[str, Any] = {"id": next(self._ids), "method": method, "params": params or {}}
        if session:
            message["sessionId"] = self._session
        self._ws.send(json.dumps(message))
        return message["id"]

    def _receive(self, until: float) -> dict:
        message = json.loads(self._ws.recv(timeout=max(0.05, until - time.monotonic())))
        method = message.get("method")
        if method == "Page.loadEventFired":
            self._loaded = True
        elif method == "Page.javascriptDialogOpening":  # an alert would stop everything
            self._send("Page.handleJavaScriptDialog", {"accept": False}, session=True)
        return message

    def _call(self, method: str, params: Optional[dict] = None, session: bool = False, timeout: float = 10.0) -> dict:
        try:
            until = time.monotonic() + timeout
            asked = self._send(method, params, session)
            while True:
                message = self._receive(until)
                if message.get("id") == asked:
                    break
                if time.monotonic() >= until:
                    raise TimeoutError
        except Exception as exc:  # its words could quote the address
            raise BrowserProblem(type(exc).__name__) from None
        if "error" in message:
            raise BrowserProblem("refused")
        return message.get("result") or {}

    # ---- what the finder uses -------------------------------------------------------------

    def open(self, url: str, timeout: float) -> None:
        until = time.monotonic() + timeout
        self._loaded = False
        if self._call("Page.navigate", {"url": url}, session=True, timeout=timeout).get("errorText"):
            raise BrowserProblem("didn't load")
        try:
            while not self._loaded and time.monotonic() < until:
                self._receive(until)
        except Exception as exc:
            raise BrowserProblem(type(exc).__name__) from None

    def url(self, timeout: float) -> str:
        """The page's address, as the browser has it."""
        history = self._call("Page.getNavigationHistory", session=True, timeout=timeout)
        return str(history["entries"][history["currentIndex"]]["url"])

    def evaluate(self, js: str, timeout: float) -> Any:
        """``js`` in a world of our own: the page's scripts can't change what it sees or says."""
        frame = self._call("Page.getFrameTree", session=True, timeout=timeout)["frameTree"]["frame"]["id"]
        world = self._call("Page.createIsolatedWorld", {"frameId": frame, "worldName": "lekora"},
                           session=True, timeout=timeout)["executionContextId"]
        answer = self._call("Runtime.evaluate",
                            {"expression": js, "contextId": world, "returnByValue": True}, session=True,
                            timeout=timeout)
        if "exceptionDetails" in answer:
            raise BrowserProblem("script failed")
        return answer["result"].get("value")

    def close(self) -> None:
        if self._ws is not None:
            with contextlib.suppress(BrowserProblem):
                self._call("Browser.close", timeout=3)
            with contextlib.suppress(Exception):
                self._ws.close()
            self._ws = None
        children = []
        if os.name != "posix":
            with contextlib.suppress(Exception):
                import psutil
                children = psutil.Process(self.process.pid).children(recursive=True)
        with contextlib.suppress(OSError):
            self.process.stdin.close()  # the shell ends whatever is left
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(OSError):
                if os.name == "posix":
                    os.killpg(self.process.pid, signal.SIGKILL)
                else:
                    self.process.kill()
            with contextlib.suppress(subprocess.TimeoutExpired):
                self.process.wait(timeout=3)
        for child in children:
            with contextlib.suppress(Exception):
                child.kill()
