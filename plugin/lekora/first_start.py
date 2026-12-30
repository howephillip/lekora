"""``hermes lekora pair`` on a computer where Lekora isn't answering yet: switch it on and start it, so installing
is one line (docs/install.md).

What it changes: ``platforms.lekora.enabled`` in Hermes' config.yaml, through Hermes' own writer, after a backup.
Starting and restarting is left to Hermes' own commands. ``hermes gateway restart`` is only used where Hermes runs as
a service: anywhere else it becomes the gateway itself and never gives the terminal back.
"""

from __future__ import annotations

import contextlib
import io
import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Callable, Optional, TextIO

START_LIMIT = 90.0    # seconds for Hermes to come up with Lekora in it; the first start on a slow machine is slow
NOTICE_LIMIT = 12.0   # a running Hermes 1.x picks up a platform that was just switched on by itself

RESTART_QUESTION = ("Hermes is running, but it has to restart once to load Lekora. Anything your agents are doing "
                    "right now stops for a moment.\nRestart Hermes now? [Y/n] ")
STAYS_OFF = ("\nHermes won't start by itself after this computer restarts. To change that, run: "
             "hermes gateway install")


class NotStarted(RuntimeError):
    """Its words are for the person at the terminal."""


class Hermes:
    """Hermes' own commands and settings, for its main home (Lekora runs from the default profile only)."""

    def __init__(self, home: Path) -> None:
        self.home = Path(home)

    def _command(self, *words: str, quiet: bool) -> int:
        out = subprocess.DEVNULL if quiet else None
        return subprocess.run([sys.executable, "-m", "hermes_cli.main", *words], env={**os.environ, "HERMES_HOME": str(self.home)},
                              stdout=out, stderr=out).returncode

    def is_on(self) -> bool:
        from hermes_cli.config import read_user_config_raw
        platforms = read_user_config_raw(self.home / "config.yaml").get("platforms")
        mine = platforms.get("lekora") if isinstance(platforms, dict) else None
        return isinstance(mine, dict) and mine.get("enabled") is True

    def switch_on(self) -> Optional[Path]:
        """Returns the backup, or None when there was no settings file yet."""
        from .routing_config import RoutingConfig
        backup = RoutingConfig(self.home / "lekora-backups" / "config").backup("default", self.home / "config.yaml")
        if self._command("config", "set", "platforms.lekora.enabled", "true", quiet=True) or not self.is_on():
            raise NotStarted("Couldn't switch Lekora on in Hermes' settings. Try it yourself:\n"
                             "  hermes config set platforms.lekora.enabled true\nthen run hermes lekora pair again.")
        return backup

    def running(self) -> bool:
        from hermes_cli.gateway_runtime import discover_gateway_endpoint
        with contextlib.redirect_stdout(io.StringIO()):
            return discover_gateway_endpoint(self.home, timeout=5.0).state != "absent"

    def is_service(self) -> bool:
        from hermes_cli.gateway_runtime_service import discover_existing_gateway_service
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                return discover_existing_gateway_service(self.home, deadline=time.monotonic() + 10) is not None
        except Exception:
            return False

    def start(self) -> bool:
        return self._command("gateway", "ensure", "--timeout", str(int(START_LIMIT)), quiet=True) == 0

    def restart(self) -> bool:
        """With Hermes' own questions left on the terminal (it names the chats it would interrupt)."""
        if self.is_service():
            return self._command("gateway", "restart", quiet=False) == 0
        return self._command("gateway", "stop", quiet=False) == 0 and self.start()


def _ask(question: str, out: TextIO) -> bool:
    if not sys.stdin.isatty():
        return False
    print(question, file=out, end="", flush=True)
    return sys.stdin.readline().strip().lower() in ("", "y", "yes")


def get_ready(hermes: Hermes, answering: Callable[[], bool], out: TextIO,
              ask: Callable[[str, TextIO], bool] = _ask, sleep: Callable[[float], None] = time.sleep,
              clock: Callable[[], float] = time.monotonic) -> None:
    """Returns once Lekora answers on this computer; raises NotStarted with what to do."""
    def answers_within(seconds: float) -> bool:
        end = clock() + seconds
        while not answering():
            if clock() >= end:
                return False
            sleep(0.5)
        return True

    if answering():
        return
    if not hermes.is_on():
        backup = hermes.switch_on()
        print("Switched Lekora on in Hermes." + (f" Your settings from before are in {backup}" if backup else ""), file=out)
    stays_off = not hermes.is_service()
    if hermes.running():
        print("Waiting for Lekora to start…", file=out, flush=True)
        if answers_within(NOTICE_LIMIT):
            return
        if not ask(RESTART_QUESTION, out):
            raise NotStarted("Lekora starts the next time Hermes does. Restart Hermes, then run hermes lekora pair again.")
        started = hermes.restart()
    else:
        print("Starting Hermes…", file=out, flush=True)
        started = hermes.start()
    if not answers_within(START_LIMIT if started else 5.0):
        raise NotStarted("Hermes didn't start with Lekora in it. hermes logs shows why; hermes gateway status shows "
                         "whether it's running. Then run hermes lekora pair again.")
    if stays_off:
        print(STAYS_OFF.lstrip("\n"), file=out)
