"""Private chats' history (lekora/private_history.py): sealed on disk, survives restarts, and nothing damaged
is ever replaced."""

from __future__ import annotations

import io
import os
import sqlite3
import stat
import subprocess
import sys
import textwrap
import threading
from pathlib import Path

import pytest

from lekora import private_history
from lekora.private_history import CHUNK_BYTES, PrivateHistory, PrivateHistoryError

CHAT, OTHER_CHAT = "engagement-planner.c-0123456789abcdef", "default.c-fedcba9876543210"
AGENT, OTHER_AGENT = "engagement-planner", "default"
WORDS = "her favourite flowers are peonies"
PIN, NEW_PIN, WRONG = "482913", "705164", "000000"
KEY = bytes(range(32))       # the phone key
PLUGIN = str(Path(__file__).resolve().parents[1])


@pytest.fixture(autouse=True)
def cheap_pin(monkeypatch):
    """The real cost is most of a second a try."""
    monkeypatch.setattr(private_history, "_SCRYPT", {"n": 2 ** 10, "r": 8, "p": 1})


@pytest.fixture
def folder(tmp_path):
    return tmp_path / "private"


@pytest.fixture
def history(folder, clock):
    return PrivateHistory(folder, "inst-1", clock=clock)


@pytest.fixture
def session(history):
    return history.create(PIN, KEY)


def reopen(folder):
    return PrivateHistory(folder, "inst-1")


def disk(folder):
    return {p.name: p.read_bytes() for p in folder.iterdir()}


def fails(code, call, *args, **kw):
    with pytest.raises(PrivateHistoryError) as caught:
        call(*args, **kw)
    assert caught.value.code == code
    assert WORDS not in str(caught.value) and PIN not in str(caught.value)
    return caught.value


def script(body, *args):
    """A separate Python, as a second process or one that dies part-way."""
    head = f"import os, sys\nsys.path.insert(0, {PLUGIN!r})\nfrom lekora.private_history import PrivateHistory\n"
    return subprocess.Popen([sys.executable, "-c", head + textwrap.dedent(body), *map(str, args)])


# ---- the PIN ----------------------------------------------------------------------

def test_nothing_is_made_until_there_is_a_pin(history, folder):
    assert history.is_set() is False
    assert history.delete_chat(CHAT) == 0
    history.delete_all()
    fails("NOT_SET", history.append, CHAT, AGENT, "user", WORDS)
    fails("NOT_SET", history.add_file, CHAT, AGENT, "a", b"a")
    fails("NOT_SET", history.unlock, PIN, KEY)
    assert not folder.exists()
    fails("PIN_FORMAT", history.create, "1234", KEY)
    history.create(PIN, KEY)
    assert history.is_set() is True
    fails("PIN_ALREADY_SET", history.create, NEW_PIN, KEY)


def test_writes_while_locked_and_reads_only_with_the_pin(history, session, folder):
    session.close()
    later = reopen(folder)   # a restarted plugin, nobody unlocked: a job's result and a call's arrive
    later.append(CHAT, AGENT, "assistant", "the florist is booked", kind="result")
    file_id = later.add_file(CHAT, AGENT, "call.txt", b"transcript")["file_id"]
    fails("LOCKED", later.load, session, CHAT)
    fails("PIN_WRONG", later.unlock, WRONG, KEY)
    fails("PIN_FORMAT", later.unlock, "abcdef", KEY)
    with later.unlock(PIN, KEY) as mine:
        assert [(m["kind"], m["content"]) for m in later.load(mine, CHAT)] == [("result", "the florist is booked")]
        assert later.read_file(mine, file_id) == b"transcript"
        later.append(CHAT, AGENT, "user", "thanks")     # written after unlocking, read by the same session
        assert len(later.load(mine, CHAT)) == 2
    fails("LOCKED", later.load, mine, CHAT)
    fails("LOCKED", later.list_chats, mine)
    fails("LOCKED", later.read_file, mine, file_id)


def test_every_kind_is_kept_and_no_other(history, session):
    for kind in private_history.KINDS:
        history.append(CHAT, AGENT, "assistant", {"n": kind}, kind=kind)
    assert [m["kind"] for m in history.load(session, CHAT)] == ["message", "card", "action", "result"]
    fails("INVALID", history.append, CHAT, AGENT, "user", "x", kind="other")


def test_changing_the_pin_keeps_the_history(history, session, folder):
    history.append(CHAT, AGENT, "user", WORDS)
    fails("PIN_WRONG", history.change_pin, WRONG, NEW_PIN, KEY)
    history.change_pin(PIN, NEW_PIN, KEY)
    again = reopen(folder)
    fails("PIN_WRONG", again.unlock, PIN, KEY)
    assert again.load(again.unlock(NEW_PIN, KEY), CHAT)[0]["content"] == WORDS
    assert history.load(session, CHAT)[0]["content"] == WORDS


def test_a_forgotten_pin_starts_over_and_the_words_are_gone(history, session, folder):
    history.append(CHAT, AGENT, "user", WORDS)
    history.add_file(CHAT, AGENT, "a", b"a")
    history.start_over()
    assert history.is_set() is False
    fails("LOCKED", history.load, session, CHAT)
    fresh = history.create(NEW_PIN, KEY)
    assert history.load(fresh, CHAT) == [] and history.list_files(fresh, CHAT) == []
    fails("LOCKED", history.load, session, CHAT)


def test_the_pin_is_not_on_disk(history, session, folder):
    history.change_pin(PIN, NEW_PIN, KEY)
    everything = b"".join(disk(folder).values())
    assert PIN.encode() not in everything and NEW_PIN.encode() not in everything


# ---- keeping and listing ---------------------------------------------------------

def test_messages_survive_a_restart_in_order(history, session, folder, clock):
    first = history.append(CHAT, AGENT, "user", WORDS)
    clock.advance(seconds=5)
    history.append(CHAT, AGENT, "assistant", {"text": "Noted", "attachments": []})
    again = reopen(folder)
    loaded = again.load(again.unlock(PIN, KEY), CHAT)
    assert [m["content"] for m in loaded] == [WORDS, {"text": "Noted", "attachments": []}]
    assert loaded[0] == first
    assert all(m["instance_id"] == "inst-1" and m["profile_id"] == AGENT and m["chat_id"] == CHAT for m in loaded)
    assert loaded[0]["seq"] < loaded[1]["seq"]
    assert history.load(session, "nothing-here") == []


def test_list_chats_latest_first_and_by_agent(history, session, clock):
    history.append(CHAT, AGENT, "user", "one")
    clock.advance(minutes=1)
    history.append(OTHER_CHAT, OTHER_AGENT, "user", "two")
    clock.advance(minutes=1)
    history.add_file(CHAT, AGENT, "ring.txt", b"ring")
    history.add_file("default.c-aaaaaaaaaaaa", OTHER_AGENT, "only-a-file.txt", b"x")
    chats = history.list_chats(session)
    assert [(c["chat_id"], c["records"], c["files"]) for c in chats][-1] == (OTHER_CHAT, 1, 0)
    assert {c["chat_id"]: (c["records"], c["files"]) for c in chats}[CHAT] == (1, 1)
    mine = history.list_chats(session, AGENT)
    assert [c["chat_id"] for c in mine] == [CHAT]
    assert mine[0]["profile_id"] == AGENT and mine[0]["instance_id"] == "inst-1"
    assert mine[0]["created_at"] < mine[0]["updated_at"]
    assert len(history.list_chats(session, OTHER_AGENT)) == 2


def test_delete_one_chat_then_all(history, session):
    history.append(CHAT, AGENT, "user", "one")
    file_id = history.add_file(CHAT, AGENT, "a.txt", b"a")["file_id"]
    history.append(OTHER_CHAT, OTHER_AGENT, "user", "two")
    assert history.delete_chat(CHAT) == 2
    assert history.load(session, CHAT) == [] and history.list_files(session, CHAT) == []
    fails("UNKNOWN_FILE", history.read_file, session, file_id)
    assert [c["chat_id"] for c in history.list_chats(session)] == [OTHER_CHAT]
    assert history.delete_chat(CHAT) == 0
    history.delete_all()
    assert history.list_chats(session) == []
    history.append(CHAT, AGENT, "user", "again")            # the PIN stays
    assert len(history.load(session, CHAT)) == 1


def test_another_instance_has_its_own_pin_and_sees_only_its_own(history, session, folder):
    history.append(CHAT, AGENT, "user", "one")
    other = PrivateHistory(folder, "inst-2")
    assert other.is_set() is False
    fails("LOCKED", other.load, session, CHAT)
    theirs = other.create(NEW_PIN, KEY)
    assert other.list_chats(theirs) == [] and other.load(theirs, CHAT) == []
    other.start_over()
    assert len(history.load(session, CHAT)) == 1


@pytest.mark.parametrize("size", [0, 1, CHUNK_BYTES, CHUNK_BYTES * 2 + 17])
def test_files_come_back_whole_and_in_pieces(history, session, folder, size):
    data = os.urandom(size)
    record = history.add_file(CHAT, AGENT, "plan.pdf", data, "application/pdf", kind="document",
                              info={"title": "The plan", "version": 2})
    again = reopen(folder)
    mine = again.unlock(PIN, KEY)
    assert again.file_info(mine, record["file_id"]) == record
    assert again.list_files(mine, CHAT) == [record]
    assert "key" not in record
    assert record["size"] == size and record["profile_id"] == AGENT and record["instance_id"] == "inst-1"
    assert again.read_file(mine, record["file_id"]) == data
    for offset, length in [(0, 10), (CHUNK_BYTES - 5, 10), (CHUNK_BYTES, CHUNK_BYTES), (size, 5), (size + 9, 5)]:
        assert again.read_file(mine, record["file_id"], offset, length) == data[offset:offset + length]


def test_a_stream_that_gives_little_at_a_time(history, session):
    class Dribble(io.BytesIO):
        def read(self, n=-1):
            return super().read(min(n, 7000))

    data = os.urandom(CHUNK_BYTES + 100_000)
    record = history.add_file(CHAT, AGENT, "v.mov", Dribble(data))
    assert history.read_file(session, record["file_id"]) == data


def test_bad_requests(history, session):
    fails("INVALID", history.append, "", AGENT, "user", "x")
    fails("INVALID", history.add_file, CHAT, None, "a", b"a")
    fails("UNKNOWN_FILE", history.read_file, session, "pf_nope")
    fails("INVALID", history.read_file, session, "pf_nope", -1)


# ---- nothing readable on disk ----------------------------------------------------

def test_no_words_names_or_titles_on_disk(history, session, folder):
    secrets_ = [WORDS, CHAT, AGENT, "assistant-role", "ring-receipt.pdf", "Proposal in Paris", "application/x-ring",
                "the-bytes-of-the-file", "2026-11-07", "result"]
    history.append(CHAT, AGENT, "assistant-role", WORDS, kind="result")
    history.add_file(CHAT, AGENT, "ring-receipt.pdf", b"the-bytes-of-the-file " * 40_000, "application/x-ring",
                     info={"title": "Proposal in Paris"})
    history.append(OTHER_CHAT, AGENT, "user", WORDS)
    history.delete_chat(OTHER_CHAT)
    names = [p.name for p in folder.iterdir()]
    assert sorted(names) == ["history.db", "lock", "made"]
    everything = b"".join(disk(folder).values())
    for word in secrets_:
        for coded in (word.encode(), word.encode("utf-16-le")):
            assert coded not in everything, word


@pytest.mark.skipif(os.name == "nt", reason="POSIX permissions")
def test_only_this_user_can_open_the_files(history, session, folder):
    history.append(CHAT, AGENT, "user", "x")
    assert stat.S_IMODE(folder.stat().st_mode) == 0o700
    assert all(stat.S_IMODE(p.stat().st_mode) == 0o600 for p in folder.iterdir())


def test_without_the_library_nothing_is_written(history, folder, monkeypatch):
    real = __import__

    def missing(name, *args, **kw):
        if name.startswith("cryptography"):
            raise ImportError(name)
        return real(name, *args, **kw)

    monkeypatch.setattr("builtins.__import__", missing)
    fails("NO_CRYPTO", history.create, PIN, KEY)
    assert not folder.exists()


# ---- at once, and crashes --------------------------------------------------------

def test_many_threads_from_the_first_moment(folder):
    errors, made = [], []

    def talk(n):
        try:
            mine = reopen(folder)
            try:
                mine.create(PIN, KEY)
                made.append(n)
            except PrivateHistoryError as exc:
                assert exc.code == "PIN_ALREADY_SET"
            session = mine.unlock(PIN, KEY)
            for i in range(10):
                mine.append(CHAT, AGENT, "user", f"{n}-{i}")
                mine.load(session, CHAT)
        except Exception as exc:   # noqa: BLE001 - reported below
            errors.append(exc)

    threads = [threading.Thread(target=talk, args=(n,)) for n in range(8)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert errors == [] and len(made) == 1
    again = reopen(folder)
    assert sorted(m["content"] for m in again.load(again.unlock(PIN, KEY), CHAT)) == sorted(
        f"{n}-{i}" for n in range(8) for i in range(10))


def test_several_processes_at_once(history, session, folder):
    body = """
        history = PrivateHistory(sys.argv[1], "inst-1")
        for i in range(15):
            history.append("c", "default", "user", sys.argv[2] + str(i))
    """
    running = [script(body, folder, n) for n in range(4)]
    assert [p.wait(timeout=60) for p in running] == [0, 0, 0, 0]
    assert len(history.load(session, "c")) == 60


def test_a_process_killed_part_way_through_a_file_leaves_none_of_it(history, session, folder):
    history.append(CHAT, AGENT, "user", "before")
    body = """
        class Dies:
            left = 3
            def read(self, n):
                if not self.left:
                    os._exit(9)
                self.left -= 1
                return b"z" * n
        PrivateHistory(sys.argv[1], "inst-1").add_file(sys.argv[2], "default", "big", Dies())
    """
    assert script(body, folder, CHAT).wait(timeout=60) == 9
    assert [m["content"] for m in history.load(session, CHAT)] == ["before"]
    assert history.list_files(session, CHAT) == []
    history.append(CHAT, AGENT, "user", "after")


def test_a_crash_while_first_being_made_is_finished_next_time(history, folder, monkeypatch):
    real = os.replace

    def crash(a, b):
        raise RuntimeError("power cut")

    with monkeypatch.context() as patched:
        patched.setattr(private_history.os, "replace", crash)
        with pytest.raises(RuntimeError):
            history.create(PIN, KEY)
    assert private_history.os.replace is real
    again = reopen(folder)
    assert again.is_set() is False
    session = again.create(PIN, KEY)
    again.append(CHAT, AGENT, "user", "y")
    assert [m["content"] for m in again.load(session, CHAT)] == ["y"]


# ---- damage is reported, never overwritten -----------------------------------------

def change(folder, sql, *args):
    db = sqlite3.connect(folder / "history.db")
    with db:
        db.execute(sql, args)
    db.close()


def no_database(folder):
    (folder / "history.db").unlink()


def empty_database(folder):
    (folder / "history.db").write_bytes(b"")


def garbage_database(folder):
    (folder / "history.db").write_bytes(os.urandom(8192))


def cut_database(folder):
    path = folder / "history.db"
    path.write_bytes(path.read_bytes()[: path.stat().st_size // 2])


def newer(folder):
    change(folder, "UPDATE meta SET value = ? WHERE name = 'format'", b"2")


def other_hash_key(folder):
    change(folder, "UPDATE meta SET value = ? WHERE name = 'tags'", os.urandom(32))


def no_key(folder):
    change(folder, "DELETE FROM keys")


def bad_key(folder):
    change(folder, "UPDATE keys SET wrapped = zeroblob(60)")


def bad_public_key(folder):
    change(folder, "UPDATE keys SET public = ?", os.urandom(32))


@pytest.mark.parametrize("harm, code", [
    (no_database, "MISSING"), (empty_database, "DAMAGED"), (garbage_database, "DAMAGED"),
    (cut_database, "DAMAGED"), (newer, "NEWER"), (other_hash_key, "DAMAGED"), (no_key, "KEY_MISSING"),
    (bad_key, "KEY_DAMAGED"), (bad_public_key, "KEY_DAMAGED"),
])
def test_a_damaged_history_is_reported_and_left_alone(history, session, folder, harm, code):
    for i in range(50):
        history.append(CHAT, AGENT, "user", WORDS * 10)
    harm(folder)
    before = disk(folder)
    for use in (history, reopen(folder)):
        fails(code, use.append, CHAT, AGENT, "user", "new")
        fails(code, use.add_file, CHAT, AGENT, "a", b"a")
        fails(code, use.unlock, PIN, KEY)
        fails(code, use.create, NEW_PIN, KEY)
        fails(code, use.change_pin, PIN, NEW_PIN, KEY)
    assert disk(folder) == before


def test_a_history_that_has_gone_can_be_started_over_on_purpose(history, session, folder):
    history.append(CHAT, AGENT, "user", WORDS)
    no_database(folder)
    fails("MISSING", history.is_set)
    history.start_over()
    assert history.is_set() is False
    history.create(NEW_PIN, KEY)


def test_one_damaged_message_is_reported_with_the_rest(history, session, folder):
    for word in ("one", "two", "three"):
        history.append(CHAT, AGENT, "user", word)
    history.append(OTHER_CHAT, OTHER_AGENT, "user", "safe")
    change(folder, "UPDATE messages SET body = zeroblob(80) WHERE seq = 3")
    error = fails("DAMAGED", history.load, session, CHAT)
    assert [m["content"] for m in error.readable] == ["one", "two"] and error.damaged == 1
    error = fails("DAMAGED", history.list_chats, session)
    assert {c["chat_id"]: c["records"] for c in error.readable} == {CHAT: 3, OTHER_CHAT: 1}
    assert [m["content"] for m in history.load(session, OTHER_CHAT)] == ["safe"]
    assert history.delete_chat(CHAT) == 3          # the owner can still throw it away
    assert len(history.list_chats(session)) == 1


def test_a_message_moved_to_another_chat_does_not_open(history, session, folder):
    history.append(CHAT, AGENT, "user", "private to this chat")
    history.append(OTHER_CHAT, OTHER_AGENT, "user", "other")
    change(folder, "UPDATE messages SET body = (SELECT body FROM messages WHERE seq = 1) WHERE seq = 2")
    assert fails("DAMAGED", history.load, session, OTHER_CHAT).readable == []


@pytest.mark.parametrize("sql", [
    "UPDATE chunks SET data = zeroblob(100) WHERE part = 1",
    "DELETE FROM chunks WHERE part = 1",
    "UPDATE chunks SET data = (SELECT data FROM chunks WHERE part = 0) WHERE part = 1",
])
def test_a_damaged_file_is_never_handed_over_short_or_mixed(history, session, folder, sql):
    record = history.add_file(CHAT, AGENT, "a.bin", os.urandom(CHUNK_BYTES * 2 + 5))
    change(folder, sql)
    fails("DAMAGED", history.read_file, session, record["file_id"])
    assert len(history.read_file(session, record["file_id"], 0, 100)) == 100


# ---- the phone key, and what shows without it -------------------------------------

OTHER_KEY = bytes(range(32, 64))


def rows(folder, sql):
    db = sqlite3.connect(folder / "history.db")
    try:
        return db.execute(sql).fetchall()
    finally:
        db.close()


def test_it_takes_both_the_pin_and_the_phone_key(history, session, folder):
    history.append(CHAT, AGENT, "user", WORDS)
    fails("PHONE_KEY", history.unlock, PIN, OTHER_KEY)
    fails("PHONE_KEY", history.unlock, WRONG, OTHER_KEY)        # says nothing about the PIN
    fails("PHONE_KEY", history.check_phone_key, OTHER_KEY)
    fails("PHONE_KEY", history.change_pin, PIN, NEW_PIN, OTHER_KEY)
    fails("PIN_WRONG", history.unlock, WRONG, KEY)
    for bad in (b"", KEY[:31], KEY + b"x", "k" * 32, None):
        fails("INVALID", history.unlock, PIN, bad)
        fails("INVALID", history.change_pin, PIN, NEW_PIN, bad)
    assert history.load(history.unlock(PIN, KEY), CHAT)[0]["content"] == WORDS


def test_the_files_alone_cannot_be_used_to_guess_the_pin(history, session, folder):
    """The right PIN with what is on disk doesn't open the key: the phone key is in neither file."""
    ((public, salt, n, r, p, wrapped),) = rows(folder, "SELECT public, salt, n, r, p, wrapped FROM keys")
    crypto = private_history._Crypto()
    slow = crypto.Scrypt(salt=salt, length=32, n=n, r=r, p=p).derive(PIN.encode())
    assert crypto.decrypt(slow, wrapped, "key", "inst-1", public) is None
    assert crypto.decrypt(crypto.wrap_key(PIN, KEY, salt, n, r, p), wrapped, "key", "inst-1", public)
    for name, path in ((p.name, p) for p in folder.iterdir()):
        data = path.read_bytes()
        assert KEY not in data and KEY.hex().encode() not in data, name


def test_no_row_shows_which_agent_it_is_about(history, session, folder):
    history.append("ted.p-1", "ted", "user", "a")
    history.append("ann.p-2", "ann", "user", "b")
    history.add_file("ann.p-2", "ann", "f.txt", b"x")
    tags = {bytes(t) for table in ("messages", "files", "chunks")
            for (t,) in rows(folder, f"SELECT profile_tag FROM {table}")}
    ((hash_key,),) = rows(folder, "SELECT value FROM meta WHERE name = 'tags'")
    assert tags == {private_history._tag(hash_key, "profile", "*")}
    assert [c["chat_id"] for c in history.list_chats(session, "ted")] == ["ted.p-1"]
    assert [c["chat_id"] for c in history.list_chats(session, "ann")] == ["ann.p-2"]


def test_records_tagged_the_old_way_are_still_read(history, session, monkeypatch):
    with monkeypatch.context() as old:
        old.setattr(private_history, "_EVERY_AGENT", "ted")      # as they were once tagged
        history.append("ted.p-1", "ted", "user", "old")
        history.add_file("ted.p-1", "ted", "f.txt", b"then")
    history.append("ted.p-1", "ted", "user", "new")
    assert [r["content"] for r in history.load(session, "ted.p-1")] == ["old", "new"]
    (held,) = history.list_files(session, "ted.p-1")
    assert history.read_file(session, held["file_id"]) == b"then"
    assert [c["records"] for c in history.list_chats(session, "ted")] == [2]
