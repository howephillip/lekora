"""Several chats per agent: chat keys, the store, the registry (docs/multiple-chats.md)."""

from __future__ import annotations

import json
import sqlite3
from datetime import datetime, timezone

import pytest

from lekora import status_updates, threads
from lekora.store import Store
from lekora.threads import ChatRegistry, LiveChatError

A = "ted.c-" + "a" * 32
B = "ted.c-" + "b" * 32


def say(store, key, text, session=None, **more):
    payload = {"role": "user", "text": text, **more}
    if session:
        payload["session"] = session
    return store.append_event(key, "chat.message", payload)


def texts(events):
    return [e.payload["text"] for e in events]


# ---- chat keys ----------------------------------------------------------------------

def test_keys_split_only_for_extra_chats():
    assert threads.parse(A) == ("ted", "a" * 32)
    assert threads.parse("ted") == ("ted", "")
    assert threads.parse("group:g1") == ("group:g1", "")
    for not_a_chat in ("g.abc123.ted", "g.abc123.c-deadbeef", "ted.c-zz", "ted.c-", "a:b.c-deadbeef"):
        assert threads.parse(not_a_chat) == (not_a_chat, ""), not_a_chat
    assert threads.columns("ted") == ("ted", "") and threads.columns(A) == ("ted", A)
    assert threads.from_columns("ted", "") == "ted" and threads.from_columns("ted", A) == A
    new = threads.new_chat_key("ted")
    assert threads.is_extra(new) and threads.agent_of(new) == "ted" and ":" not in new


def test_wire_ids_are_checked():
    assert threads.from_wire("ted", None) == threads.from_wire("ted", "") == threads.from_wire("ted", "ted") == "ted"
    assert threads.from_wire("ted", A) == A
    for profile, chat in (("ann", A), ("ted", "ted.c-xyz"), ("ted", "ann"), ("group:g1", A), ("ted", 5)):
        with pytest.raises(ValueError):
            threads.from_wire(profile, chat)
    assert threads.wire("ted") == {"profile_id": "ted"}
    assert threads.wire(A) == {"profile_id": "ted", "chat_id": A}


def test_hermes_edges():
    assert threads.source_fields("ted") == {"chat_id": "ted", "chat_name": "ted", "chat_type": "dm"}
    assert threads.source_fields(A) == {"chat_id": A, "chat_name": "ted", "chat_type": "dm", "parent_chat_id": "ted"}
    main = "agent:ted:lekora:dm:ted"
    assert threads.from_session_key(main, main) == "ted"
    assert threads.from_session_key(f"agent:ted:lekora:dm:{A}", main) == A
    for other in ("agent:ted:lekora:dm:teddy", "agent:ted:lekora:dm:g.x.ted", "agent:ann:lekora:dm:ted", None):
        assert threads.from_session_key(other, main) is None


# ---- the store ------------------------------------------------------------------------

def test_messages_are_kept_apart_by_chat(store):
    say(store, "ted", "main")
    say(store, A, "other")
    assert texts(store.messages_before("ted", None, 10)[0]) == ["main"]
    assert texts(store.messages_before(A, None, 10)[0]) == ["other"]
    assert texts(store.messages_after(A, 0, 10)) == ["other"] == texts(store.events_for_chat(A))
    assert texts(store.events_for_profile("ted")) == ["main", "other"] == texts(store.events_for_profile(A))
    event = store.events_for_chat(A)[0]
    assert (event.profile_id, event.chat_id, event.chat) == ("ted", A, A)


def test_one_chat_phones_get_only_main_chats(store):
    say(store, "ted", "main")
    say(store, A, "other")
    say(store, "group:g1", "group")
    for got in (store.fetch_events_since(0), store.messages_changed_since(0, 10), store.recent_messages(10)):
        assert texts(got) == ["main", "group"]
    for got in (store.fetch_events_since(0, all_chats=True), store.messages_changed_since(0, 10, all_chats=True),
                store.recent_messages(10, all_chats=True)):
        assert texts(got) == ["main", "other", "group"]


def test_recent_messages_are_per_chat_and_only_the_newest_chats(store):
    say(store, "ted", "main")
    keys = [f"ted.c-{n:032x}" for n in range(4)]
    for key in keys:
        say(store, key, f"{key} 1")
        say(store, key, f"{key} 2")
    say(store, keys[0], "back again")
    got = store.recent_messages(1, all_chats=True, extra_chats=2)
    assert texts(got) == ["main", f"{keys[3]} 2", "back again"]


def test_read_markers_and_status_updates_are_per_chat(store):
    say(store, "ted", "one")
    second = say(store, A, "two")
    store.mark_read(A, second)
    assert store.read_marker(A) == second and store.read_marker("ted") == 0
    status_updates.set_value(store, "ted", "all")
    assert status_updates.get(store, A) == "all"
    status_updates.set_value(store, A, "minimal")
    assert status_updates.get(store, A) == "minimal" and status_updates.get(store, "ted") == "all"


def test_deleting_an_agent_takes_its_chats(store):
    say(store, A, "x", "s1")
    say(store, "ann", "keep")
    store.mark_read(A, 2)
    store.mark_read("ann", 2)
    store.set_app_setting(A, "k", 1)
    store.set_app_setting("teddy", "k", 1)
    store.delete_profile_events("ted")
    assert store.list_chats("ted") == [] and store.events_for_profile("ted") == []
    assert store.read_marker(A) == 0 and store.get_app_setting(A, "k") is None
    assert store.read_marker("ann") == 2 and store.get_app_setting("teddy", "k") == 1
    assert [c["key"] for c in store.list_chats()] == ["ann"]


def test_saving_remembers_the_conversation_and_never_on_two_chats(store):
    on = {"ted": "s1", A: "s2"}
    store.session_tagger = on.get
    say(store, "ted", "a")
    say(store, A, "b")
    assert store.get_chat("ted")["session_id"] == "s1" and store.get_chat(A)["session_id"] == "s2"
    on[A] = "s1"  # Hermes moved it there: the newest word wins
    say(store, A, "c")
    assert store.get_chat(A)["session_id"] == "s1" and store.get_chat("ted")["session_id"] is None
    say(store, "ted", "copied", "s1")  # a message that names its own conversation moves nothing
    assert store.get_chat(A)["session_id"] == "s1"


def _old_database(path, clock):
    """A database as the plugin before this left it."""
    db = sqlite3.connect(path)
    db.executescript(
        "CREATE TABLE instance_metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);"
        "CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, instance_id TEXT NOT NULL,"
        " profile_id TEXT NOT NULL, event_type TEXT NOT NULL, payload_json TEXT NOT NULL, created_at TEXT,"
        " rev INTEGER);")
    db.execute("INSERT INTO instance_metadata VALUES ('instance_id', 'inst_old')")
    for text, at, extra in (("first", "2026-11-01T10:00:00Z", {}), ("second", "2026-11-03T10:00:00Z", {}),
                            ("named", "2026-11-03T11:00:00Z", {"session": "kept"}),
                            ("before any", "2026-10-01T10:00:00Z", {})):
        db.execute("INSERT INTO events (instance_id, profile_id, event_type, payload_json, created_at, rev)"
                   " VALUES ('inst_old','ted','chat.message',?,?,1)",
                   (json.dumps({"role": "user", "text": text, **extra}), at))
    db.commit()
    db.close()


def test_an_old_database_is_copied_then_gets_chat_ids(db_path, clock):
    _old_database(db_path, clock)
    store = Store(db_path, clock=clock)
    assert [(e.chat_id, e.chat) for e in store.events_for_profile("ted")] == [("", "ted")] * 4
    store.close()
    copy = db_path.with_name(db_path.name + ".before-chats")
    old = sqlite3.connect(copy)
    assert "chat_id" not in {r[1] for r in old.execute("PRAGMA table_info(events)")}
    assert old.execute("SELECT COUNT(*) FROM events").fetchone()[0] == 4
    old.close()
    before = copy.stat().st_mtime_ns
    Store(db_path, clock=clock).close()
    assert copy.stat().st_mtime_ns == before


def test_a_new_database_is_not_copied(store, db_path):
    assert not db_path.with_name(db_path.name + ".before-chats").exists()


def _at(day):
    return datetime(2026, 11, day, tzinfo=timezone.utc).timestamp()


def sessions(profile_id, limit):
    return {"sessions": [{"id": "nov2", "started_at": _at(2)}, {"id": "nov1", "started_at": _at(1)}]}


def test_tagging_once_by_time(db_path, clock):
    _old_database(db_path, clock)
    store = Store(db_path, clock=clock)

    def broken(profile_id, limit):
        raise OSError("busy")
    for cannot_tell in (None, broken, lambda p, n: {}):
        assert not ChatRegistry(store, list_sessions=cannot_tell).tag("ted")
    registry = ChatRegistry(store, list_sessions=sessions)
    revs = [e.rev for e in store.events_for_profile("ted")]
    assert registry.tag("ted")
    assert [e.payload.get("session") for e in store.events_for_profile("ted")] == ["nov1", "nov2", "kept", None]
    assert [e.rev for e in store.events_for_profile("ted")] == revs
    say(store, "ted", "later, untagged")
    assert registry.tag("ted")  # once only
    assert store.events_for_profile("ted")[-1].payload.get("session") is None
    store.close()


# ---- the registry -----------------------------------------------------------------------

class Binder:
    """Hermes' routes, faked."""

    def __init__(self):
        self.routes, self.made, self.bound, self.refuse = {}, 0, [], False
        self.error, self.gone, self.leftover = None, set(), None

    def current(self, key):
        return self.routes.get(key)

    def holder(self, profile_id, session_id):
        return next((k for k, s in self.routes.items() if s == session_id), None)

    async def start(self, key):
        if key not in self.routes:
            self.made += 1
            self.routes[key] = f"new{self.made}"
        return self.routes[key]

    def exists(self, key, session_id):
        return session_id not in self.gone

    async def bind(self, key, session_id):
        if self.leftover:  # a half-done bind: the route is made, on an empty conversation
            self.routes[key] = self.leftover
        if self.error:
            raise self.error
        if self.refuse:
            return False
        self.bound.append((key, session_id))
        self.routes[key] = session_id
        return True


@pytest.fixture
def binder(store):
    binder = Binder()
    store.session_tagger = binder.current
    return binder


@pytest.fixture
def registry(store, binder):
    return ChatRegistry(store, binder, list_sessions=sessions)


async def test_a_new_chat_gets_its_conversation_before_its_first_message(store, binder, registry):
    assert not registry.is_known(A)
    session = await registry.ready(A, project_id="p1")
    assert session == "new1" and registry.is_known(A)
    say(store, A, "hello")
    assert store.events_for_chat(A)[0].payload["session"] == "new1"
    assert registry.take_project(A) == "p1" and registry.take_project(A) is None
    assert await registry.ready(A) == "new1" and binder.made == 1
    assert [c.key for c in registry.list("ted")] == [A]


async def test_main_and_groups_are_left_to_hermes(binder, registry):
    assert await registry.ready("ted") is None
    assert await registry.ready("group:g1") is None
    assert binder.made == 0 and binder.bound == []


async def test_a_dropped_route_is_put_back(store, binder, registry):
    await registry.ready(A)
    binder.routes.clear()  # Hermes prunes idle routes
    assert registry.session(A) == "new1"
    assert await registry.ready(A) == "new1"
    assert binder.bound == [(A, "new1")]


async def test_opening_a_past_chat_makes_one_live_chat_of_it(store, binder, registry):
    binder.routes["ted"] = "now"
    say(store, "ted", "old one", "old-before-compression")
    say(store, "ted", "old two", "old")
    say(store, "ted", "current")
    opened = await registry.open("ted", "old", ["old-before-compression", "old"])
    assert opened.created and threads.is_extra(opened.key) and binder.routes[opened.key] == "old"
    assert texts(opened.moved) == ["old one", "old two"] == texts(store.events_for_chat(opened.key))
    assert texts(store.events_for_chat("ted")) == ["current"]
    assert store.read_marker(opened.key) == store.current_seq()
    assert texts(store.messages_changed_since(3, 10, all_chats=True)) == ["old one", "old two"]
    again = await registry.open("ted", "old")
    assert (again.key, again.created, again.moved) == (opened.key, False, [])
    assert (await registry.open("ted", "now")).key == "ted"
    assert len(binder.bound) == 1


async def test_a_chat_hermes_already_routes_is_found_without_a_row(binder, registry):
    binder.routes[B] = "elsewhere"
    opened = await registry.open("ted", "elsewhere")
    assert opened.key == B and not opened.created and binder.bound == []


async def test_a_refused_open_moves_nothing(store, binder, registry):
    say(store, "ted", "old", "old")
    binder.refuse = True
    with pytest.raises(LiveChatError) as refused:
        await registry.open("ted", "old")
    assert refused.value.code == "RESUME_REFUSED"
    assert texts(store.events_for_chat("ted")) == ["old"]
    with pytest.raises(LiveChatError) as none:
        await ChatRegistry(store, list_sessions=sessions).open("ted", "old")
    assert none.value.code == "UNAVAILABLE"


async def test_nothing_is_moved_before_old_messages_are_tagged(store, binder):
    say(store, "ted", "untagged")
    with pytest.raises(LiveChatError):
        await ChatRegistry(store, binder).open("ted", "nov1")
    assert binder.bound == []


async def test_one_conversation_is_never_given_to_two_chats(store, binder, registry):
    binder.routes["ted"] = "s1"
    assert registry.remember(A, "s1") == "ted" and registry.get(A) is None
    assert registry.holder("ted", ["s1"], excluding="ted") is None
    binder.routes["ted"] = "s2"  # /new there: s1 is free
    assert registry.remember(A, "s1") is None and registry.session(A) == "s1"


async def test_a_deleted_conversation(store, binder, registry):
    await registry.ready(A)
    await registry.ready(B)
    say(store, A, "only this")
    say(store, B, "kept", "earlier")
    store.delete_session_events("ted", "new1")
    binder.routes.clear()
    assert registry.forget_session("ted", ["new1"]) == [A] and not registry.is_known(A)
    assert registry.forget_session("ted", ["new2"]) == []
    assert registry.is_known(B) and registry.session(B) is None


# ---- a saved conversation that can't be put back ----------------------------------------

@pytest.mark.parametrize("key", [A, "ted"])
@pytest.mark.parametrize("error, code", [
    (sqlite3.OperationalError("database is locked"), "UNAVAILABLE"),
    (LiveChatError("CHAT_ACTIVE", "busy"), "CHAT_ACTIVE"),
    (None, "UNAVAILABLE"),  # Hermes just said no
])
async def test_a_failed_put_back_keeps_the_saved_conversation(store, binder, registry, key, error, code):
    store.put_chat(key, session_id="saved")
    binder.error, binder.refuse = error, error is None
    for _ in range(2):
        with pytest.raises(LiveChatError) as failed:
            await registry.ready(key)
        assert failed.value.code == code and "Try again" in failed.value.reason
        assert registry.get(key).session_id == "saved" and binder.made == 0 and binder.routes == {}
    binder.error, binder.refuse = None, False
    assert await registry.ready(key) == "saved" and binder.bound == [(key, "saved")]


async def test_an_empty_route_left_by_a_failed_bind_is_not_taken_up(store, binder, registry):
    store.put_chat(A, session_id="saved")
    binder.refuse, binder.leftover = True, "empty"
    for _ in range(2):
        with pytest.raises(LiveChatError):
            await registry.ready(A)
        assert registry.get(A).session_id == "saved"
    binder.refuse, binder.leftover = False, None
    assert await registry.ready(A) == "saved" and registry.get(A).session_id == "saved"


async def test_a_new_one_is_started_only_when_the_saved_one_is_gone(store, binder, registry):
    store.put_chat(A, session_id="saved")
    binder.refuse, binder.gone = True, {"saved"}
    assert await registry.ready(A) == "new1" and registry.get(A).session_id == "new1"


async def test_when_hermes_cant_tell_the_saved_one_is_kept(store, binder, registry):
    store.put_chat(A, session_id="saved")
    binder.refuse = True
    for answer in (lambda key, session_id: None, None):  # "can't tell", and a lookup that fails
        binder.exists = answer
        with pytest.raises(LiveChatError):
            await registry.ready(A)
    assert registry.get(A).session_id == "saved" and binder.made == 0
