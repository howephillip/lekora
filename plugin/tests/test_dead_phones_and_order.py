"""A phone that lost its network never holds up the others, and a chat's messages reach the agent in the
order they were sent (docs/message-delivery.md)."""
import asyncio
import json
import time

import pytest
from conftest import pinned_client_ssl
from websockets.asyncio.client import connect

from lekora import tls
from lekora import ws as ws_module
from lekora.gateway import Gateway
from lekora.ws import ConnectionClosed

from tests.test_files import file_store, phone, upload  # noqa: F401  (fixture)
from tests.test_gateway import PROFILES, env, recv
from tests.test_voice import send_voice


async def until(check, seconds=3.0):
    end = time.monotonic() + seconds
    while not check() and time.monotonic() < end:
        await asyncio.sleep(0.01)
    return check()


@pytest.fixture(params=["plain", "encrypted"])
async def slow_files(request, store, file_store, tmp_path, monkeypatch):
    """A gateway whose stand-in Hermes takes a moment to read files, as the real one does."""
    async def dispatch(profile_id, text, message_id, files=None, instructions=None, spoken=False):
        if files:
            await asyncio.sleep(0.3)
        g.received.append((profile_id, text or files[0]["name"]))

    context = None
    if request.param == "encrypted":  # as phones really connect
        context = tls.ensure_identity(tmp_path / "tls").server_context()

        async def open_encrypted(gw):
            return await connect(f"wss://127.0.0.1:{gw.port}", ssl=pinned_client_ssl())
        monkeypatch.setattr("tests.test_history.open_ws", open_encrypted)
    g = Gateway(store, dispatch, lambda: PROFILES, host="127.0.0.1", auth_timeout=0.4, ssl_context=context)
    g.files, g.received = file_store, []
    await g.start()
    yield g
    await g.stop()


async def freeze(gw, ws):
    """The phone's network is gone without a word, with more on its way than the system holds on to."""
    ws.transport.pause_reading()
    for _ in range(12):
        sending = asyncio.create_task(gw._broadcast_ephemeral("x" * 1_000_000))
        await asyncio.wait({sending}, timeout=0.1)


# ---- a dead phone ---------------------------------------------------------------------

async def test_a_frozen_phone_holds_up_nobody(slow_files, store):
    dead, alive = await phone(slow_files, store), await phone(slow_files, store)
    alive_reads = asyncio.create_task(_read_until(alive, "Are you there?"))
    await freeze(slow_files, dead)
    await alive.send(env(store, "chat.send", {"text": "Are you there?"}, profile_id="coder", msg_id="m1"))
    assert await until(lambda: slow_files.received), "the agent gets the message"
    assert await asyncio.wait_for(alive_reads, 5), "and the other phone sees it"
    began = time.monotonic()
    await slow_files.stop()
    assert time.monotonic() - began < 8, "restarting Hermes doesn't wait for it either"


async def _read_until(ws, text):
    while True:
        raw = await ws.recv()
        if raw.startswith("x"):
            continue
        frame = json.loads(raw)
        if frame["type"] == "chat.message" and frame["data"]["text"] == text:
            return True


async def test_a_connection_that_takes_nothing_is_given_up(slow_files, store, monkeypatch):
    monkeypatch.setattr(ws_module, "STALLED_AFTER", 0.5)
    dead = await phone(slow_files, store)
    await freeze(slow_files, dead)
    assert await until(lambda: not slow_files._conns), "dropped, with everything queued for it"


async def test_a_slow_phone_gets_only_the_latest_of_a_reply_being_written(store):
    from lekora.gateway import _Conn

    class Slow:
        def __init__(self):
            self.sent, self.free = [], asyncio.Event()

        async def send(self, text):
            await self.free.wait()
            self.sent.append(text)

    slow = Slow()
    conn = _Conn(slow)
    writing = asyncio.create_task(conn.write())
    conn.push("typing")
    await asyncio.sleep(0)
    for text in ("a", "a b", "a b c"):
        conn.push(text, key="draft 1")
    done = conn.push("the whole reply")
    slow.free.set()
    await asyncio.wait_for(done, 1)
    assert slow.sent == ["typing", "a b c", "the whole reply"]
    conn.push("next", key="draft 1")
    writing.cancel()
    await asyncio.wait({writing})
    with pytest.raises(ConnectionClosed):
        await conn.push("too late")


# ---- the order the agent gets things in ------------------------------------------------

async def test_a_text_sent_after_a_photo_reaches_the_agent_after_it(slow_files, store):
    ws = await phone(slow_files, store)
    photo = await upload(ws, store, "cat.jpg", b"jpeg", "image/jpeg")
    await ws.send(env(store, "chat.send", {"text": "", "files": [photo["file_id"]]}, profile_id="coder", msg_id="p"))
    await ws.send(env(store, "chat.send", {"text": "What is this?"}, profile_id="coder", msg_id="t"))
    await ws.send(env(store, "chat.send", {"text": "Hello"}, profile_id="assistant", msg_id="o"))
    assert await until(lambda: len(slow_files.received) == 3)
    assert slow_files.received == [("assistant", "Hello"), ("coder", "cat.jpg"), ("coder", "What is this?")], \
        "in order within a chat; another agent doesn't wait"
    assert await until(lambda: not slow_files._handing, 1)
    await ws.close()


async def test_a_message_that_gets_stuck_holds_the_next_only_for_a_moment(slow_files, store, monkeypatch):
    monkeypatch.setattr("lekora.gateway.HANDOVER_WAIT", 0.05)
    ws = await phone(slow_files, store)
    photo = await upload(ws, store, "cat.jpg", b"jpeg", "image/jpeg")
    await ws.send(env(store, "chat.send", {"text": "", "files": [photo["file_id"]]}, profile_id="coder", msg_id="p"))
    await ws.send(env(store, "chat.send", {"text": "/stop"}, profile_id="coder", msg_id="t"))
    assert await until(lambda: slow_files.received, 0.25) and slow_files.received[0] == ("coder", "/stop")
    await ws.close()


async def test_a_message_just_saved_reaches_the_agent_when_hermes_stops(slow_files, store):
    ws = await phone(slow_files, store)
    photo = await upload(ws, store, "cat.jpg", b"jpeg", "image/jpeg")
    await ws.send(env(store, "chat.send", {"text": "", "files": [photo["file_id"]]}, profile_id="coder", msg_id="p"))
    await ws.send(env(store, "chat.send", {"text": "What is this?"}, profile_id="coder", msg_id="t"))
    await recv(ws), await recv(ws)  # both saved, neither given to the agent yet
    await slow_files.stop()
    assert slow_files.received == [("coder", "cat.jpg"), ("coder", "What is this?")]


# ---- voice notes ------------------------------------------------------------------------

async def _notes(gw, store, *ids):
    ws = await phone(gw, store)
    seqs = []
    for i in ids:
        rec = await upload(ws, store, f"{i}.m4a", b"aac", "audio/mp4")
        seqs.append((await send_voice(ws, store, rec["file_id"], msg_id=i))["data"]["seq"])
    await ws.close()
    return seqs


async def test_two_voice_notes_in_a_row_each_get_their_own_words(slow_files, store):
    first, second = await _notes(slow_files, store, "v1", "v2")
    assert await slow_files.attach_transcript("coder", "One")
    assert await slow_files.attach_transcript("coder", "Two")
    assert store.get_event(first).payload["transcript"] == "One"
    assert store.get_event(second).payload["transcript"] == "Two"
    assert not await slow_files.attach_transcript("coder", "Three"), "none left"


async def test_a_note_hermes_couldnt_make_out_doesnt_take_the_next_ones_words(slow_files, store, monkeypatch):
    monkeypatch.setattr("lekora.gateway.NOTES_TOGETHER", 0.05)
    first = (await _notes(slow_files, store, "v1"))[0]
    await asyncio.sleep(0.1)
    second = (await _notes(slow_files, store, "v2"))[0]
    assert await slow_files.attach_transcript("coder", "Two")
    assert "transcript" not in store.get_event(first).payload
    assert store.get_event(second).payload["transcript"] == "Two"
