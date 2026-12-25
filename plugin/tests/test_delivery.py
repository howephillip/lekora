"""Message delivery (docs/message-delivery.md): repeats are recognised for good, and the phone is told
when it has caught up."""
import asyncio
import sqlite3

import pytest

from lekora.store import Store
from lekora.voice_replies import CUT_OFF, VoiceReplies

from tests.test_gateway import env, gw, open_ws, recv  # noqa: F401  (gw is a fixture)


async def connect(gw, store, since_rev=0, device=None):
    device_id, tok = device or store.register_device()
    ws = await open_ws(gw)
    await ws.send(env(store, "hello", {"device_id": device_id, "device_token": tok, "last_seq": 0,
                                       "since_rev": since_rev, "proto_version": 1}, msg_id="h1"))
    ack = await recv(ws)
    assert ack["type"] == "hello.ack"
    replay = []
    while True:
        frame = await recv(ws, everything=True)
        if frame["type"] == "replay.done":
            return ws, ack["data"], replay, frame["data"]
        replay.append(frame)


def users(store):
    return [e for e in store.fetch_events_since(0) if e.payload["role"] == "user"]


async def test_a_message_sent_again_on_a_new_connection_reaches_the_agent_once(gw, store):
    device = store.register_device()
    ws, ack, _, _ = await connect(gw, store, device=device)
    assert ack["resend_safe"] is True
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant", msg_id="m1"))
    first = await recv(ws)
    assert (await recv(ws))["data"]["text"] == "Pong from Hermes"
    await ws.close()

    ws, _, _, done = await connect(gw, store, since_rev=store.current_rev(), device=device)
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant", msg_id="m1"))
    again = await recv(ws)
    assert again["type"] == "chat.message" and again["data"]["client_id"] == "m1"
    assert again["data"]["seq"] == first["data"]["seq"], "the saved one, not a second"
    await asyncio.sleep(0.1)
    assert len(users(store)) == 1 and len(store.fetch_events_since(0)) == 2, "the agent didn't get it twice"
    await ws.close()


async def test_ids_are_remembered_after_a_restart_and_after_the_message_is_deleted(gw, store, db_path, clock):
    store.append_event("assistant", "chat.message", {"role": "user", "text": "Book it", "client_id": "m1"})
    reopened = Store(db_path, clock=clock)
    assert reopened.received_seq("m1") == 1 and reopened.received_seq("m2") is None
    reopened.close()

    store.delete_profile_events("assistant")
    ws, _, _, _ = await connect(gw, store)
    await ws.send(env(store, "chat.send", {"text": "Book it"}, profile_id="assistant", msg_id="m1"))
    answer = await recv(ws)
    assert answer["type"] == "chat.received" and answer["data"] == {"client_id": "m1"}
    assert users(store) == []
    await ws.close()


def test_messages_from_before_are_remembered_too(db_path, clock):
    old = Store(db_path, clock=clock)
    old.append_event("assistant", "chat.message", {"role": "user", "text": "Hi", "client_id": "m1"})
    old.append_event("assistant", "chat.message", {"role": "assistant", "text": "Hello"})
    old._db.execute("DROP TABLE received_messages")
    old._db.commit()
    old.close()
    store = Store(db_path, clock=clock)
    assert store.received_seq("m1") == 1
    row = store._db.execute("SELECT * FROM received_messages").fetchall()
    assert [(r["instance_id"], r["profile_id"]) for r in row] == [(store.instance_id, "assistant")]
    store.close()


async def test_a_refused_message_can_be_sent_again_with_its_id(gw, store):
    ws, _, _, _ = await connect(gw, store)
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="nobody", msg_id="m1"))
    assert (await recv(ws))["data"]["code"] == "UNKNOWN_PROFILE"
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant", msg_id="m1"))
    assert (await recv(ws))["data"]["client_id"] == "m1"
    await ws.close()


@pytest.mark.parametrize("since_rev, kind, texts", [(1, "changes", ["Two", "Three"]), (0, "recent", ["One", "Two", "Three"])])
async def test_replay_done_follows_the_missed_messages(gw, store, since_rev, kind, texts):
    for text in ("One", "Two", "Three"):
        store.append_event("assistant", "chat.message", {"role": "assistant", "text": text})
    ws, ack, replay, done = await connect(gw, store, since_rev=since_rev)
    assert ack["replay"] == kind and [m["data"]["text"] for m in replay] == texts
    assert done == {"rev": store.current_rev()}
    await ws.close()


async def test_an_app_from_before_chat_history_gets_no_new_frames(gw, store):
    device_id, tok = store.register_device()
    ws = await open_ws(gw)
    await ws.send(env(store, "hello", {"device_id": device_id, "device_token": tok, "last_seq": 0}))
    ack = await recv(ws)
    assert "resend_safe" not in ack["data"]
    with pytest.raises(asyncio.TimeoutError):
        await recv(ws, timeout=0.2, everything=True)
    await ws.close()


async def test_messages_saved_at_the_same_moment_all_go_out(gw, store):
    """Sent in the other order than they were saved: neither is taken for an old one."""
    ws, _, _, _ = await connect(gw, store)
    one = store.append_event("assistant", "chat.message", {"role": "user", "text": "One", "client_id": "m1"})
    two = store.append_event("coder", "chat.message", {"role": "assistant", "text": "Two"})
    old = store.get_event(two)
    await gw._broadcast(store.get_event(two))
    await gw._broadcast(store.get_event(one))
    assert [(await recv(ws))["data"]["text"] for _ in range(2)] == ["Two", "One"]
    # A newer version of a message is never followed by an older one.
    await gw._broadcast(store.update_event_text(two, "Two, corrected"))
    await gw._broadcast(old)
    await gw._broadcast(store.get_event(store.append_event("coder", "chat.message", {"role": "assistant", "text": "Three"})))
    assert [(await recv(ws))["data"]["text"] for _ in range(2)] == ["Two, corrected", "Three"]
    await ws.close()


async def test_a_voice_reply_cut_off_by_a_restart_says_so(gw, store):
    cut = store.append_event("assistant", "chat.message", {"role": "assistant", "text": "Hello", "voicing": "tts"})
    fine = store.append_event("assistant", "chat.message",
                              {"role": "assistant", "text": "Hi", "voicing": "tts", "spoken": [{"file_id": "f"}]})
    failed = store.append_event("assistant", "chat.message", {"role": "assistant", "text": "Hey", "voicing": "tts",
                                                              "spoken": [], "voice_problem": "No sound"})
    text = store.append_event("assistant", "chat.message", {"role": "assistant", "text": "Plain"})
    before = store.current_rev()
    replies = VoiceReplies(gw, settings=None, synthesize=None)
    assert replies.expire_leftovers() == 1
    assert store.get_event(cut).payload["voice_problem"] == CUT_OFF
    assert [e.seq for e in store.messages_changed_since(before, 10)] == [cut], "only that one goes to the phones again"
    assert store.get_event(failed).payload["voice_problem"] == "No sound"
    assert "voice_problem" not in store.get_event(fine).payload and "voice_problem" not in store.get_event(text).payload
    assert replies.expire_leftovers() == 0


# ---- when something goes wrong on the instance -------------------------------------------


def dispatched(gw):
    """What the agent gets, instead of answering."""
    got = []

    async def dispatch(profile_id, text, message_id, **extra):
        got.append((profile_id, text, message_id))
    gw._dispatch = dispatch
    return got


async def test_a_message_that_cant_be_saved_is_answered_and_the_connection_stays(gw, store, monkeypatch, caplog):
    """Closing it would have the phone send the same message again on every new connection."""
    got = dispatched(gw)
    ws, _, _, _ = await connect(gw, store)
    append = store.append_event

    def full(*args, **kwargs):
        raise sqlite3.OperationalError("database or disk is full")
    monkeypatch.setattr(store, "append_event", full)
    await ws.send(env(store, "chat.send", {"text": "My secret plan"}, profile_id="assistant", msg_id="m1"))
    answer = await recv(ws)
    assert (answer["type"], answer["id"], answer["data"]["code"]) == ("error", "m1", "UNAVAILABLE")
    assert answer["data"]["recoverable"] is True
    assert "database or disk is full" in caplog.text and "secret" not in caplog.text

    monkeypatch.setattr(store, "append_event", append)
    await ws.send(env(store, "chat.send", {"text": "My secret plan"}, profile_id="assistant", msg_id="m1"))
    assert (await recv(ws))["data"]["client_id"] == "m1", "the same connection, and the same id goes through now"
    await asyncio.sleep(0.05)
    assert got == [("assistant", "My secret plan", "m1")] and len(users(store)) == 1
    await ws.close()


async def test_an_errors_own_words_never_reach_the_log(gw, store, monkeypatch, caplog):
    ws, _, _, _ = await connect(gw, store)

    def quotes(profile_id, type_, payload, *args):
        raise ValueError(f"can't store {payload['text']}")
    monkeypatch.setattr(store, "append_event", quotes)
    await ws.send(env(store, "chat.send", {"text": "My secret plan"}, profile_id="assistant", msg_id="m1"))
    assert (await recv(ws))["type"] == "error"
    assert "ValueError" in caplog.text and "secret" not in caplog.text
    await ws.close()


async def test_a_half_saved_message_is_undone(gw, store):
    """Else the next save would complete it, after the phone was told it wasn't delivered."""
    store._db.execute("ALTER TABLE received_messages RENAME TO away")
    with pytest.raises(sqlite3.OperationalError):
        store.append_event("assistant", "chat.message", {"role": "user", "text": "Hi", "client_id": "m1"})
    store._db.execute("ALTER TABLE away RENAME TO received_messages")
    store.append_event("assistant", "chat.message", {"role": "assistant", "text": "Next"})
    assert [e.payload["text"] for e in store.fetch_events_since(0)] == ["Next"]
    assert store.received_seq("m1") is None


@pytest.mark.parametrize("broken", ["broadcast", "cards", "voice"])
async def test_a_saved_message_always_goes_to_the_agent(gw, store, monkeypatch, caplog, broken):
    got = dispatched(gw)
    ws, _, _, _ = await connect(gw, store)

    class Cards:
        async def user_message(self, chat_id, text):
            raise RuntimeError(f"no cards for {text}")

    class Voice:
        quiet = set()

        def user_message(self, *args):
            raise RuntimeError("no voice")

        async def turn_instructions(self, profile_id):
            return None

    async def no_broadcast(*args, **kwargs):
        raise RuntimeError("no phones")
    if broken == "broadcast":
        monkeypatch.setattr(gw, "_broadcast", no_broadcast)
    elif broken == "cards":
        gw.prompts = Cards()
    else:
        gw.voice_replies = Voice()
    await ws.send(env(store, "chat.send", {"text": "My secret plan"}, profile_id="assistant", msg_id="m1"))
    await asyncio.sleep(0.1)
    assert got == [("assistant", "My secret plan", "m1")] and len(users(store)) == 1
    assert "the agent gets the message anyway" in caplog.text and "secret" not in caplog.text
    await ws.send(env(store, "chat.send", {"text": "My secret plan"}, profile_id="assistant", msg_id="m1"))
    assert (await recv(ws))["data"]["client_id"] == "m1", "the connection is still there"
    assert len(got) == 1
    await ws.close()


def test_ids_an_older_plugin_didnt_remember_are_filled_in_at_the_next_start(db_path, clock):
    store = Store(db_path, clock=clock)
    store.append_event("assistant", "chat.message", {"role": "user", "text": "New", "client_id": "m1"})
    # Back to the older plugin for a while: it saves messages and knows nothing of the table.
    store._db.execute(
        "INSERT INTO events (instance_id, profile_id, event_type, payload_json, created_at, rev) VALUES (?,?,?,?,?,?)",
        (store.instance_id, "coder", "chat.message", '{"role": "user", "text": "Old", "client_id": "m2"}',
         "2026-11-07T12:00:00Z", 2))
    store._db.commit()
    store.close()
    for _ in range(2):  # and starting again changes nothing
        store = Store(db_path, clock=clock)
        assert (store.received_seq("m1"), store.received_seq("m2")) == (1, 2)
        assert store._db.execute("SELECT COUNT(*) FROM received_messages").fetchone()[0] == 2
        store.close()


async def test_a_card_answer_that_goes_wrong_in_the_background_is_answered(gw, store, caplog):
    class Cards:
        last_warning = None

        async def respond(self, profile_id, data):
            raise RuntimeError("Hermes went away")
    gw.prompts = Cards()
    ws, _, _, _ = await connect(gw, store)
    await ws.send(env(store, "prompt.respond", {"card_id": "c1", "model": "x/fast-1", "provider": "openrouter"},
                      profile_id="assistant", msg_id="r1"))
    answer = await recv(ws)
    assert (answer["type"], answer["id"], answer["data"]["code"]) == ("error", "r1", "UNAVAILABLE")
    assert "answering a card failed" in caplog.text
    gw.prompts = None
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant", msg_id="m1"))
    assert (await recv(ws))["data"]["client_id"] == "m1", "the connection is still there"
    await ws.close()
