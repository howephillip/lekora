"""One throwaway headless Chromium, driven over its DevTools connection (docs/vault.md).

Why not a script in the page: a page can replace anything its own scripts use. What is read here runs in a world
of its own, which the page can't touch, and the address comes from the browser, not from the page.

The connection is a pipe only Lekora holds, never a port: whoever can drive a browser can have it read the
user's files. That needs Mac or Linux; elsewhere there is no browser. Standard library only.
"""

from __future__ import annotations

import contextlib
import itertools
import json
import os
import selectors
import signal
import subprocess
import time
from pathlib import Path
from typing import Any, Optional

from .login_page import BrowserProblem, NoBrowser

START_LIMIT = 15.0
MESSAGE_LIMIT = 32 * 1024 * 1024  # more than any page's links come to
# The shell hands Chromium its two pipes (given to the shell as 2 and 1, to Chromium as 3 and 4), then ends it,
# and itself, when its input closes: on ``close``, or if Hermes is killed.
_WATCH = 'exec 3<&2 4>&1 >/dev/null 2>&1; "$0" "$@" </dev/null & exec 3<&- 4>&-; read -r _; kill -9 0'


def arguments(profile: Path, proxy_port: int, extra: tuple = ()) -> list[str]:
    return [
        "--headless=new", "--enable-automation",  # it says what it is
        "--remote-debugging-pipe", f"--user-data-dir={profile}",
        # Everything, this computer's own addresses too, goes through the filtering proxy; nothing goes round it.
        f"--proxy-server=http://127.0.0.1:{proxy_port}", "--proxy-bypass-list=<-loopback>",
        # The ways that don't use a proxy: calls between browsers (WebRTC), QUIC and WebTransport.
        "--webrtc-ip-handling-policy=disable_non_proxied_udp", "--disable-quic",
        "--disable-blink-features=WebTransport",
        "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
        "--disable-component-update", "--disable-default-apps", "--disable-sync", "--mute-audio",
        "--use-mock-keychain", "--password-store=basic",  # never the computer's keychain
        *extra, "about:blank",
    ]


class Chrome:
    def __init__(self, program: str, folder: Path, env: dict[str, str], proxy_port: int, extra: tuple = ()) -> None:
        if os.name != "posix":
            raise NoBrowser("no private connection here")
        if not os.path.isfile(program) or not os.access(program, os.X_OK):
            raise NoBrowser("not a program")
        command = ["/bin/sh", "-c", _WATCH, program, *arguments(folder / "profile", proxy_port, extra)]
        reads, writes = os.pipe()  # what we tell the browser
        try:
            self.process = subprocess.Popen(command, env=env, cwd=folder, stdin=subprocess.PIPE,
                                            stdout=subprocess.PIPE, stderr=reads, bufsize=0, start_new_session=True)
        except OSError as exc:
            os.close(writes)
            raise NoBrowser(type(exc).__name__) from None
        finally:
            os.close(reads)
        self._writes: Optional[int] = writes
        self._heard = bytearray()
        self._waiting = selectors.DefaultSelector()
        self._waiting.register(self.process.stdout, selectors.EVENT_READ)
        self._ids = itertools.count(1)
        self._loaded = False
        try:
            targets = self._call("Target.getTargets", timeout=START_LIMIT)["targetInfos"]
            pages = [t for t in targets if t["type"] == "page"]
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

    # ---- the connection: JSON messages, each ended by a zero byte -------------------------

    def _send(self, method: str, params: Optional[dict], session: bool) -> int:
        message: dict[str, Any] = {"id": next(self._ids), "method": method, "params": params or {}}
        if session:
            message["sessionId"] = self._session
        data = memoryview(json.dumps(message).encode("utf-8") + b"\0")
        if self._writes is None:
            raise OSError("closed")
        while data:
            data = data[os.write(self._writes, data):]
        return message["id"]

    def _receive(self, until: float) -> dict:
        looked = 0
        while (end := self._heard.find(b"\0", looked)) < 0:
            looked = len(self._heard)
            left = until - time.monotonic()
            if looked > MESSAGE_LIMIT or not self._waiting.select(max(0.05, left)) or left < -1:
                raise TimeoutError
            more = os.read(self.process.stdout.fileno(), 65536)
            if not more:
                raise EOFError
            self._heard += more
        message = json.loads(bytes(self._heard[:end]))
        del self._heard[:end + 1]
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
        except TimeoutError:
            pass  # still loading: what is there is looked at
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
        if self._writes is not None:
            with contextlib.suppress(BrowserProblem):
                self._call("Browser.close", timeout=3)
            os.close(self._writes)
            self._writes = None
        with contextlib.suppress(OSError):
            self.process.stdin.close()  # the shell ends whatever is left
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(OSError):
                os.killpg(self.process.pid, signal.SIGKILL)
            with contextlib.suppress(subprocess.TimeoutExpired):
                self.process.wait(timeout=3)
        self._waiting.close()
        self.process.stdout.close()
