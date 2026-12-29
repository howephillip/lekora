"""The private PIN (lekora/private_pin.py): wrong-try waits, the forgotten-PIN reset, and that the private
history's key is the only thing that knows it."""

from __future__ import annotations

import json
import logging
import threading
from datetime import timedelta

import pytest

pytest.importorskip("cryptography")

from lekora import private_history  # noqa: E402
from lekora.private_history import PrivateHistory, PrivateHistoryError  # noqa: E402
from lekora.private_pin import PinError, PrivatePin  # noqa: E402

PIN, OTHER, WRONG = "482913", "705164", "000000"
KEY = bytes(range(32))       # the phone key


@pytest.fixture(autouse=True)
def quick_scrypt(monkeypatch):
    monkeypatch.setattr(private_history, "_SCRYPT", {"n": 2 ** 10, "r": 8, "p": 1})

class MemoryStorage:
    """Keeps text, as a database would, so nothing is shared by reference."""

    def __init__(self):
        self.rows = {}
        self.fail = False

    def load(self, instance_id):
        return json.loads(self.rows.get(instance_id, "{}"))

    def save(self, instance_id, state):
        if self.fail:
            raise OSError("disk full")
        self.rows[instance_id] = json.dumps(state)


class Time:
    """The time of day, which can be set, and the running clock, which can't."""

    def __init__(self, clock):
        self.clock = clock
        self.mono = 1000.0

    def pass_(self, **kw):
        self.clock.advance(**kw)
        self.mono += timedelta(**kw).total_seconds()

    def set_clock(self, **kw):
        self.clock.advance(**kw)


@pytest.fixture
def when(clock):
    return Time(clock)


@pytest.fixture
def storage():
    return MemoryStorage()


@pytest.fixture
def start(storage, when, tmp_path):
    """A run of Hermes: calling it again is a restart."""
    def run(instance_id="inst_a"):
        history = PrivateHistory(tmp_path / instance_id, instance_id)
        return PrivatePin(storage, history, clock=when.clock, monotonic=lambda: when.mono)
    return run


@pytest.fixture
def pins(start):
    p = start()
    p.set(PIN, KEY).close()
    return p


def refused(call, *args):
    with pytest.raises(PinError) as caught:
        call(*args)
    return caught.value


def wrong(pins, times=1):
    for _ in range(times):
        error = refused(pins.unlock, "dev_1", WRONG, KEY)
        assert error.code == "PIN_WRONG"
    return error


# ---- setting and unlocking -------------------------------------------------

def test_set_then_unlock_gives_a_session_that_reads(start):
    pins = start()
    assert not pins.is_set()
    assert refused(pins.unlock, "dev_1", PIN, KEY).code == "PIN_NOT_SET"
    session = pins.set(PIN, KEY)
    assert pins.is_set() and pins.unlock("dev_1", PIN, KEY).public == session.public
    with pytest.raises(PrivateHistoryError) as caught:
        pins.set(OTHER, KEY)
    assert caught.value.code == "PIN_ALREADY_SET"


def test_a_restart_keeps_the_pin(pins, start):
    again = start()
    assert again.is_set()
    again.unlock("dev_1", PIN, KEY)


@pytest.mark.parametrize("bad", ["12345", "1234567", "12345a", "", " 123456", "123456\n",
                                 "\u0661\u0662\u0663\u0664\u0665\u0666", 123456, None])
def test_only_six_digits(start, pins, bad):
    assert refused(start("inst_b").set, bad, KEY).code == "PIN_FORMAT"
    assert refused(pins.unlock, "dev_1", bad, KEY).code == "PIN_FORMAT"
    assert refused(pins.change, PIN, bad, KEY).code == "PIN_FORMAT"
    assert wrong(pins).tries_left == 4      # none of those counted


def test_one_pin_per_instance(pins, start):
    other = start("inst_b")
    assert not other.is_set()
    other.set(OTHER, KEY)
    pins.unlock("dev_1", PIN, KEY)


def test_a_lost_history_is_not_no_pin(pins, tmp_path):
    (tmp_path / "inst_a" / "history.db").unlink()
    assert pins.is_set()
    with pytest.raises(PrivateHistoryError):
        pins.unlock("dev_1", PIN, KEY)
    assert not json.loads(pins._storage.rows.get("inst_a", "{}")).get("fails")   # not a try


# ---- waits -----------------------------------------------------------------

def test_waits_grow_and_nothing_is_looked_at_during_one(pins, when):
    assert [wrong(pins).tries_left for _ in range(4)] == [4, 3, 2, 1]
    assert pins.wait_seconds() == 0
    for wait in (60, 300, 900, 3600, 3600):
        assert wrong(pins).wait_seconds == wait
        error = refused(pins.unlock, "dev_1", PIN, KEY)      # even the right PIN waits
        assert (error.code, error.wait_seconds) == ("PIN_WAIT", wait)
        when.pass_(seconds=wait - 1)
        assert pins.wait_seconds() == 1
        when.pass_(seconds=1)
        assert pins.wait_seconds() == 0
    pins.unlock("dev_1", PIN, KEY)
    assert wrong(pins).tries_left == 4       # the right PIN starts the count again


def test_tries_during_a_wait_do_not_lengthen_it(pins, when):
    wrong(pins, 5)
    for _ in range(20):
        when.pass_(seconds=1)
        refused(pins.unlock, "dev_1", WRONG, KEY)
    assert pins.wait_seconds() == 40


def test_another_phone_does_not_skip_the_wait_or_the_count(pins):
    wrong(pins, 4)
    assert wrong(pins).wait_seconds == 60
    assert refused(pins.unlock, "dev_2", PIN, KEY).code == "PIN_WAIT"


def test_a_restart_does_not_skip_the_count_or_the_wait(pins, start, when):
    wrong(pins, 4)
    assert wrong(start()).wait_seconds == 60
    when.pass_(seconds=20)
    again = start()
    assert again.wait_seconds() == 40        # time Hermes was down counts
    when.pass_(seconds=40)
    assert wrong(start()).wait_seconds == 300


@pytest.mark.parametrize("restart", [False, True])
def test_clock_back_and_forth_earns_nothing(pins, start, when, restart):
    wrong(pins, 5)
    when.set_clock(hours=-3)
    if restart:
        pins = start()
    assert pins.wait_seconds() == 60
    when.set_clock(hours=3)
    assert pins.wait_seconds() == 60
    when.pass_(seconds=60)
    assert pins.wait_seconds() == 0


def test_clock_set_back_does_not_leave_the_wait_stuck(pins, start, when):
    wrong(pins, 5)
    when.set_clock(days=-30)
    again = start()
    assert again.wait_seconds() == 60
    when.pass_(seconds=60)
    again.unlock("dev_1", PIN, KEY)


def test_clock_set_forward_while_running_earns_nothing(pins, when):
    wrong(pins, 5)
    when.set_clock(hours=5)
    assert pins.wait_seconds() == 60


def test_a_try_that_cannot_be_recorded_is_not_looked_at(pins, storage, monkeypatch):
    looked = []
    monkeypatch.setattr(pins._history, "unlock", lambda pin, phone_key: looked.append(pin))
    storage.fail = True
    with pytest.raises(OSError):
        pins.unlock("dev_1", PIN, KEY)
    assert looked == []


def test_tries_at_once_cannot_slip_past_the_wait(pins):
    codes = []

    def guess():
        try:
            pins.unlock("dev_1", WRONG, KEY)
        except PinError as error:
            codes.append(error.code)

    threads = [threading.Thread(target=guess) for _ in range(12)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert sorted(codes) == ["PIN_WAIT"] * 7 + ["PIN_WRONG"] * 5


# ---- change ----------------------------------------------------------------

def test_change_needs_the_old_pin(pins):
    assert refused(pins.change, WRONG, OTHER, KEY).code == "PIN_WRONG"
    pins.change(PIN, OTHER, KEY)
    assert refused(pins.unlock, "dev_2", PIN, KEY).code == "PIN_WRONG"
    pins.unlock("dev_2", OTHER, KEY)


def test_change_cannot_be_used_to_guess(pins):
    for _ in range(5):
        refused(pins.change, WRONG, OTHER, KEY)
    assert refused(pins.change, PIN, OTHER, KEY).code == "PIN_WAIT"
    assert refused(pins.unlock, "dev_1", PIN, KEY).code == "PIN_WAIT"


# ---- forgot it -------------------------------------------------------------

def test_a_freshly_paired_phone_erases_and_resets_once(pins, start):
    chat = "ted.p-" + "0" * 32
    session = pins.unlock("dev_1", PIN, KEY)
    pins._history.append(chat, "ted", "user", {"text": "a secret"})
    assert not pins.can_reset("dev_1")
    assert refused(pins.reset, "dev_1", OTHER, KEY).code == "PIN_NO_RESET"
    wrong(pins, 5)
    pins.paired("dev_new")
    again = start()                          # the reset survives a restart
    assert again.can_reset("dev_new") and not again.can_reset("dev_1")
    assert refused(again.reset, "dev_new", "12", KEY).code == "PIN_FORMAT"
    new = again.reset("dev_new", OTHER, KEY)      # a mistyped one didn't use it up
    assert again.wait_seconds() == 0 and again._history.load(new, chat) == []
    with pytest.raises(PrivateHistoryError):
        again._history.load(session, chat)   # the old key opens nothing
    assert not again.can_reset("dev_new") and not start().can_reset("dev_new")
    assert refused(again.reset, "dev_new", PIN, KEY).code == "PIN_NO_RESET"
    again.unlock("dev_1", OTHER, KEY)


@pytest.mark.parametrize("restart", [False, True])
def test_reset_lasts_thirty_minutes(pins, start, when, restart):
    pins.paired("dev_new")
    when.pass_(minutes=29, seconds=59)
    if restart:
        pins = start()
    assert pins.can_reset("dev_new")
    when.pass_(seconds=1)
    assert not pins.can_reset("dev_new")
    assert refused(pins.reset, "dev_new", OTHER, KEY).code == "PIN_NO_RESET"
    when.set_clock(minutes=-20)              # turning the clock back doesn't bring it back
    assert not pins.can_reset("dev_new") and not start().can_reset("dev_new")


def test_clock_back_does_not_stretch_a_reset(pins, when):
    pins.paired("dev_new")
    when.pass_(minutes=31)
    when.set_clock(minutes=-30)
    assert not pins.can_reset("dev_new")


def test_clock_back_before_the_pairing_ends_the_reset(pins, start, when):
    pins.paired("dev_new")
    when.set_clock(hours=-2)
    assert not start().can_reset("dev_new")


def test_a_reset_from_before_the_pin_was_chosen_does_not_count(start):
    pins = start()
    pins.paired("dev_new")
    assert refused(pins.reset, "dev_new", OTHER, KEY).code == "PIN_NOT_SET"
    pins.set(PIN, KEY)
    assert not pins.can_reset("dev_new")


def test_a_phone_that_used_the_pin_has_nothing_to_reset(pins):
    pins.paired("dev_new")
    pins.unlock("dev_new", PIN, KEY)
    assert not pins.can_reset("dev_new")


# ---- never kept or said ----------------------------------------------------

def test_the_pin_is_never_stored_logged_or_echoed(start, storage, caplog, tmp_path):
    caplog.set_level(logging.DEBUG)
    pins = start()
    pins.set(PIN, KEY)
    errors = [refused(pins.unlock, "dev_1", OTHER, KEY), refused(pins.change, OTHER, "918273", KEY),
              refused(pins.unlock, "dev_1", PIN + "7", KEY)]
    pins.change(PIN, "918273", KEY)
    said = caplog.text + "".join(f"{e!r} {e.reason}" for e in errors)
    state = json.loads(storage.rows["inst_a"])
    assert not {"pin", "hash", "salt"} & set(state)
    for pin in (PIN, OTHER, "918273"):
        assert pin not in said
        assert pin not in storage.rows["inst_a"]
        assert not [p for p in tmp_path.rglob("*") if p.is_file() and pin.encode() in p.read_bytes()]


# ---- the phone key ----------------------------------------------------------

OTHER_KEY = bytes(range(32, 64))


def test_another_phones_key_is_no_try_at_the_pin(pins, storage):
    for pin in (WRONG, PIN) * 6:
        with pytest.raises(PrivateHistoryError) as caught:
            pins.unlock("dev_2", pin, OTHER_KEY)
        assert caught.value.code == "PHONE_KEY"
    with pytest.raises(PrivateHistoryError):
        pins.change(WRONG, OTHER, OTHER_KEY)
    assert pins.wait_seconds() == 0 and not storage.load("inst_a").get("fails")
    assert wrong(pins).tries_left == 4
    wrong(pins, 4)                                   # now waiting
    with pytest.raises(PrivateHistoryError):         # still told what's wrong, and still not counted
        pins.unlock("dev_2", PIN, OTHER_KEY)
    assert storage.load("inst_a")["fails"] == 5


def test_a_reset_may_bring_a_new_phone_key_and_a_bad_one_erases_nothing(pins):
    pins.paired("dev_new")
    with pytest.raises(PrivateHistoryError):
        pins.reset("dev_new", OTHER, b"short")
    pins.unlock("dev_1", PIN, KEY)
    pins.reset("dev_new", OTHER, OTHER_KEY)
    pins.unlock("dev_new", OTHER, OTHER_KEY)


def test_the_phone_key_is_not_kept_beside_the_count(pins, storage):
    wrong(pins)
    pins.unlock("dev_1", PIN, KEY)
    assert KEY.hex() not in str(storage.load("inst_a"))
