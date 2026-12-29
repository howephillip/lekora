"""The private PIN's wrong-try waits and forgotten-PIN reset (docs/private.md).

**The only thing that knows the PIN is the private history's key** (private_history.py): no hash of it is kept
anywhere else, where it would be far cheaper to guess. What is kept beside it (in lekora.db) is the count.

Every try also takes the phone key (32 bytes the user's iPhones keep). It is checked first, without looking at
the PIN: a phone without the right one is told so (PHONE_KEY, from the history) and counts as no try. It is
never kept here.

From the 5th wrong try in a row there's a wait (1, 5, 15, then 60 minutes), which a restart, a new connection
or a changed clock doesn't shorten. Forgot it: only a phone just paired with a code from this computer may
erase everything private and set a new one (30 minutes, once).

Nothing here logs, and no PIN is stored or put in an error.

The methods block (scrypt, SQLite), and are safe to call from a thread.
"""

from __future__ import annotations

import math
import re
import threading
import time
from datetime import datetime, timedelta, timezone
from typing import Any, Callable, Optional, Protocol

from .private_history import PrivateHistory, PrivateHistoryError, PrivateSession, check_phone_key_format

FREE_TRIES = 5                        # the 5th wrong try in a row starts the first wait
WAITS = (60, 300, 900, 3600)          # seconds; every wrong try after the last one waits as long as it
RESET_TTL = timedelta(minutes=30)
_CLOCK_SLACK = 60                     # a small clock correction doesn't take a fresh reset away


class PinStorage(Protocol):
    """One JSON-safe dict per instance. ``save`` replaces it and has it on disk before returning."""

    def load(self, instance_id: str) -> dict:
        """{} when nothing was saved."""

    def save(self, instance_id: str, state: dict) -> None: ...


class PinError(Exception):
    """``code``: PIN_FORMAT, PIN_WRONG, PIN_WAIT, PIN_NOT_SET or PIN_NO_RESET."""

    def __init__(self, code: str, reason: str, wait_seconds: int = 0, tries_left: Optional[int] = None) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason
        self.wait_seconds = wait_seconds   # how long before another try is looked at
        self.tries_left = tries_left       # wrong tries left before the first wait


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _check_format(*pins: Any) -> None:
    for pin in pins:
        if not (isinstance(pin, str) and re.fullmatch(r"[0-9]{6}", pin)):
            raise PinError("PIN_FORMAT", "The PIN is 6 digits.")


class PrivatePin:
    """``device_id`` is the paired phone asking. Which connections are unlocked is the caller's to keep: each
    right PIN gives a ``PrivateSession``."""

    def __init__(
        self,
        storage: PinStorage,
        history: PrivateHistory,
        clock: Callable[[], datetime] = _utc_now,
        monotonic: Callable[[], float] = time.monotonic,
    ) -> None:
        self._storage = storage
        self._history = history
        self._instance_id = history.instance_id
        self._clock = clock
        self._monotonic = monotonic
        self._lock = threading.RLock()
        self._wait_seen: Optional[float] = None       # monotonic time the wait was last counted down
        self._grant_seen: dict[str, float] = {}       # device -> monotonic time of its pairing, this run

    # ---- what a phone is told ----------------------------------------------

    def is_set(self) -> bool:
        try:
            return self._history.is_set()
        except PrivateHistoryError:
            return True                  # lost or damaged is not "no PIN": only a reset may replace it

    def wait_seconds(self) -> int:
        with self._lock:
            return self._wait_left(self._load())

    def can_reset(self, device_id: str) -> bool:
        with self._lock:
            return self.is_set() and self._has_grant(self._load(), device_id)

    # ---- pairing -----------------------------------------------------------

    def paired(self, device_id: str) -> None:
        """Call only when a phone has just paired with a code from the computer, never on ``hello``."""
        with self._lock:
            state = self._load()
            now = self._clock().timestamp()
            grants = {d: g for d, g in state.get("grants", {}).items() if g["until"] > now}
            grants[device_id] = {"from": now, "until": now + RESET_TTL.total_seconds()}
            state["grants"] = grants
            self._save(state)
            self._grant_seen[device_id] = self._monotonic()

    # ---- set, unlock, change, reset ----------------------------------------

    def set(self, pin: str, phone_key: bytes) -> PrivateSession:
        """The first PIN. The history refuses it when there already is one (PrivateHistoryError)."""
        with self._lock:
            _check_format(pin)
            session = self._history.create(pin, phone_key)
            self._fresh(self._load())
            return session

    def unlock(self, device_id: str, pin: str, phone_key: bytes) -> PrivateSession:
        with self._lock:
            self._check_phone(phone_key, pin)
            state = self._load()
            session = self._try(state, pin, lambda: self._history.unlock(pin, phone_key))
            state.get("grants", {}).pop(device_id, None)   # this phone knows the PIN: nothing to reset
            self._save(state)
            return session

    def change(self, old: str, new: str, phone_key: bytes) -> None:
        """A wrong old PIN counts like any wrong try."""
        with self._lock:
            self._check_phone(phone_key, old, new)
            state = self._load()
            self._try(state, old, lambda: self._history.change_pin(old, new, phone_key))
            self._fresh(state)

    def may_reset(self, device_id: str, new: str) -> None:
        """Raises unless this phone may erase everything and choose a new PIN."""
        with self._lock:
            if not self.is_set():
                raise PinError("PIN_NOT_SET", "No PIN is set yet.")
            if not self._has_grant(self._load(), device_id):
                raise PinError("PIN_NO_RESET", "To choose a new PIN, pair this phone again with a code "
                                               "from your computer.")
            _check_format(new)

    def reset(self, device_id: str, new: str, phone_key: bytes) -> PrivateSession:
        """A forgotten PIN (or a lost phone key), from a freshly paired phone. **Everything private is gone:**
        there is no other key. ``phone_key`` may be a new one."""
        with self._lock:
            self.may_reset(device_id, new)
            check_phone_key_format(phone_key)       # before anything is erased
            self._history.start_over()
            session = self._history.create(new, phone_key)
            self._fresh(self._load())
            return session

    # ---- inside ------------------------------------------------------------

    def _check_phone(self, phone_key: bytes, *pins: Any) -> None:
        """Before any try is counted. The PINs are only looked at for their shape."""
        if not self.is_set():
            raise PinError("PIN_NOT_SET", "No PIN is set yet.")
        _check_format(*pins)
        self._history.check_phone_key(phone_key)

    def _load(self) -> dict:
        state = dict(self._storage.load(self._instance_id) or {})
        state.pop("pin", None)        # a hash an unreleased build kept here
        return state

    def _save(self, state: dict) -> None:
        self._storage.save(self._instance_id, state)

    def _fresh(self, state: dict) -> None:
        """A new PIN: the count, any wait and every reset given before it are gone (that uses a reset up)."""
        for key in ("fails", "wait", "grants"):
            state.pop(key, None)
        self._save(state)
        self._wait_seen = None
        self._grant_seen.clear()

    def _try(self, state: dict, pin: str, check: Callable[[], Any]) -> Any:
        """One try at the PIN, checked by ``check``; on success the count in ``state`` is cleared, for the
        caller to save."""
        if not self.is_set():
            raise PinError("PIN_NOT_SET", "No PIN is set yet.")
        _check_format(pin)
        left = self._wait_left(state)
        if left:
            raise PinError("PIN_WAIT", "Too many wrong tries. Try again later.", wait_seconds=left, tries_left=0)
        before = {k: state.get(k) for k in ("fails", "wait")}
        # Counted and saved before it's checked: a try that can't be recorded isn't looked at.
        fails = state.get("fails", 0) + 1
        state["fails"] = fails
        wait = WAITS[min(fails - FREE_TRIES, len(WAITS) - 1)] if fails >= FREE_TRIES else 0
        if wait:
            state["wait"] = {"left": wait, "at": self._clock().timestamp()}
        self._save(state)
        if wait:
            self._wait_seen = self._monotonic()
        try:
            result = check()
        except PrivateHistoryError as exc:
            if exc.code == "PIN_WRONG":
                raise PinError("PIN_WRONG", "Wrong PIN.", wait_seconds=wait,
                               tries_left=max(FREE_TRIES - fails, 0)) from None
            for key, value in before.items():      # nothing was learned about the PIN: not a try
                if value is None:
                    state.pop(key, None)
                else:
                    state[key] = value
            self._save(state)
            self._wait_seen = None
            raise
        state.pop("fails", None)
        state.pop("wait", None)
        self._wait_seen = None
        return result

    def _wait_left(self, state: dict) -> int:
        """Counts the wait down. While Hermes runs, by a clock that can't be set; across a restart, by the
        time of day, against the latest time ever seen, so turning the clock back earns nothing."""
        wait = state.get("wait")
        if not wait:
            return 0
        now, mono = self._clock().timestamp(), self._monotonic()
        passed = now - wait["at"] if self._wait_seen is None else mono - self._wait_seen
        left = wait["left"] - max(passed, 0)
        self._wait_seen = mono
        if left > 0:
            state["wait"] = {"left": left, "at": max(wait["at"], now)}
        else:
            del state["wait"]
            self._wait_seen = None
        self._save(state)
        return max(math.ceil(left), 0)

    def _has_grant(self, state: dict, device_id: str) -> bool:
        grant = state.get("grants", {}).get(device_id)
        if not grant:
            return False
        now = self._clock().timestamp()
        paired_at = self._grant_seen.get(device_id)
        alive = grant["from"] - _CLOCK_SLACK <= now < grant["until"] and (
            paired_at is None or self._monotonic() - paired_at < RESET_TTL.total_seconds())
        if not alive:   # gone for good: setting the clock back must not bring it back
            del state["grants"][device_id]
            self._save(state)
        return alive
