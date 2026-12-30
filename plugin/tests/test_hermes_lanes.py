"""Several chats per agent against Hermes' real gateway (docs/multiple-chats.md): ``hermes_lanes.HermesLanes``
under ``threads.ChatRegistry``. A desktop app is played by Hermes' own client connection, another messaging
app by a stand-in Telegram adapter. Runs only where Hermes is installed, alone, in a throwaway Hermes home
with a fake model on this machine; no real model is ever called."""

import asyncio
import itertools
import json
import os
import threading
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from types import SimpleNamespace

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("runs a whole Hermes gateway: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.run")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from gateway.config import GatewayConfig, Platform, PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402
from gateway.platforms.base import BasePlatformAdapter, SendResult  # noqa: E402
from gateway.platforms.event import MessageEvent, MessageType  # noqa: E402
from gateway.run import GatewayRunner, _multiplex_profile_homes  # noqa: E402
from gateway.runtime_ownership import process_ownership  # noqa: E402
from gateway.session_authorities import authority_for_home  # noqa: E402
from gateway.session_controls import AuthorityConnection  # noqa: E402
from hermes_records import SessionDB, admissions, modern, records_of  # noqa: E402  (this folder's)

from lekora.hermes_adapter import PLATFORM_NAME, LekoraAdapter  # noqa: E402
from lekora.hermes_lanes import HermesLanes  # noqa: E402
from lekora.threads import ChatRegistry, LiveChatError, new_chat_key  # noqa: E402
from test_heard_hermes import until  # noqa: E402  (Hermes has a `tests` of its own)

AGENTS = ["default", "researcher"]
PAUSED = "This conversation is paused"


def plain(content):
    if isinstance(content, list):
        return " ".join(str(part.get("text") or "") for part in content if isinstance(part, dict))
    return str(content or "")


def words(content):
    """The message itself, out of what the model was given: Hermes adds its own notes around it."""
    text = plain(content).strip()
    if text.startswith("[System") and "]\n\n" in text:
        text = text.split("]\n\n", 1)[1]
    return text.split("\n\n[System")[0].strip().split("\n")[-1]


class Model:
    """Answers "re: <message>". A message with HOLD in it isn't finished until ``release``."""

    def __init__(self):
        self.requests, self.release = [], threading.Event()
        model = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self._json({"object": "list", "data": [{"id": "fake", "object": "model", "context_length": 128000}]})

            def _json(self, body):
                raw = json.dumps(body).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                text = "A title"
                if body.get("tools"):  # the agent itself, not a chat title
                    model.requests.append(body)
                    said = [words(m["content"]) for m in body["messages"] if m["role"] == "user"][-1]
                    if "HOLD" in said:
                        model.release.wait(60)
                    text = f"re: {said}"
                if not body.get("stream"):
                    return self._json({"id": "x", "object": "chat.completion", "model": "fake", "choices": [
                        {"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120}})
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                try:
                    for delta, finish in (({"content": text}, None), ({}, "stop")):
                        self.wfile.write(b"data: " + json.dumps({
                            "id": "x", "object": "chat.completion.chunk", "model": "fake",
                            "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}).encode() + b"\n\n")
                    self.wfile.write(b"data: [DONE]\n\n")
                except OSError:
                    pass
                self.close_connection = True

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}/v1"

    def close(self):
        self.release.set()
        self.server.shutdown()
        self.server.server_close()


def member_chat(agent):
    """A group member's own Hermes chat (docs/group-chats.md)."""
    return f"g.0123456789abcdef.{agent}"


class World:
    """A gateway with Lekora's adapter (what it sends is recorded) and a stand-in Telegram. ``restart``
    builds everything Hermes keeps in memory anew over the same files."""

    def __init__(self, root, store, model):
        self.home, self.store, self.model = root, store, model
        self.sent, self.telegrams, self.count = [], [], itertools.count()
        self.runner = None

    def profile_home(self, agent):
        return self.home if agent == "default" else self.home / "profiles" / agent

    async def start(self):
        sent = self.sent

        class Recording(LekoraAdapter):
            async def send(self, chat_id, content, reply_to=None, metadata=None):
                sent.append((str(chat_id), content))
                return SendResult(success=True, message_id=f"s{len(sent)}")

            async def edit_message(self, chat_id, message_id, content, *, finalize=False, metadata=None):
                sent.append((str(chat_id), content))
                return SendResult(success=True, message_id=message_id)

            async def send_typing(self, chat_id, metadata=None):
                pass

            async def stop_typing(self, chat_id, metadata=None):
                pass

        telegrams = self.telegrams

        class Telegram(BasePlatformAdapter):
            def __init__(self):
                super().__init__(config=PlatformConfig(enabled=True), platform=Platform.TELEGRAM)

            async def connect(self, *, is_reconnect=False):
                return True

            async def disconnect(self):
                pass

            async def send(self, chat_id, content, reply_to=None, metadata=None):
                telegrams.append(content)
                return SendResult(success=True, message_id=str(len(telegrams)))

            async def get_chat_info(self, chat_id):
                return {"name": "Sam", "type": "dm"}

        platform_registry.register(PlatformEntry(
            name=PLATFORM_NAME, label="Lekora", adapter_factory=Recording, check_fn=lambda: True,
            trusted_inbound=True))
        platform = Platform(PLATFORM_NAME)
        settings = PlatformConfig(enabled=True)
        other = PlatformConfig(enabled=True)
        config = GatewayConfig(platforms={platform: settings, Platform.TELEGRAM: other},
                               sessions_dir=self.home / "sessions", multiplex_profiles=True)
        homes = _multiplex_profile_homes(config)
        process_ownership.reserve([path for _, path in homes])
        config._runtime_profile_homes = tuple(homes)
        runner = GatewayRunner(config)
        from gateway.run_runtime import initialize_gateway_runtime
        await initialize_gateway_runtime(runner)
        runner._running = True
        adapter, telegram = Recording(settings), Telegram()
        runner.adapters = {platform: adapter, Platform.TELEGRAM: telegram}
        for one in (adapter, telegram):
            one.gateway_runner = runner
            runner._wire_adapter_handlers(one)
        adapter._router.extra_chats = lambda: [(member_chat(agent), agent) for agent in AGENTS]
        assert adapter._router.sync(AGENTS)
        self.runner, self.adapter, self.telegram = runner, adapter, telegram
        self.lanes = HermesLanes(lambda: runner, adapter.build_source, self.profile_home, lambda: "Sam")
        self.chats = ChatRegistry(self.store, self.lanes, lambda agent, limit: {"sessions": []})

    def stop(self):
        if self.runner is None:
            return
        self.runner.session_store._save()
        self.runner._running = False
        for path in list(process_ownership.homes):
            process_ownership.release(path)
        platform_registry.unregister(PLATFORM_NAME)

    async def restart(self):
        self.stop()
        await self.start()

    # ---- the phone --------------------------------------------------------------------

    def busy(self, adapter, key):
        return self.runner._is_session_running(key) or key in adapter._active_sessions

    async def settle(self, adapter, key):
        await asyncio.sleep(0.3)
        await until(lambda: not self.busy(adapter, key))
        await asyncio.sleep(0.3)

    async def send(self, chat, text, claim=True):
        """As the plugin delivers a chat's message. Returns what the model was given of the conversation
        (the user's lines), or None when the model was never asked."""
        if claim:
            assert await self.lanes.claim(chat) is True
        turns = len(self.model.requests)
        await self.adapter.handle_message(MessageEvent(
            text=text, message_type=MessageType.TEXT, source=self.lanes.source(chat),
            message_id=f"u{next(self.count)}", timestamp=datetime.now()))
        await self.settle(self.adapter, self.lanes.session_key(chat))
        return self.history() if len(self.model.requests) > turns else None

    def history(self):
        return [words(m["content"]) for m in self.model.requests[-1]["messages"] if m["role"] == "user"]

    def got(self, chat):
        return [text for chat_id, text in self.sent if chat_id == chat]

    # ---- another messaging app ----------------------------------------------------------

    def telegram_source(self):
        return self.telegram.build_source(chat_id="777", chat_name="Sam", chat_type="dm", user_id="777",
                                          user_name="Sam")

    async def from_telegram(self, text):
        """Returns the conversation Telegram is on afterwards."""
        source = self.telegram_source()
        await self.telegram.handle_message(MessageEvent(
            text=text, message_type=MessageType.TEXT, source=source, message_id=f"t{next(self.count)}",
            timestamp=datetime.now()))
        key = self.runner._session_key_for_source(source)
        await self.settle(self.telegram, key)
        entry = self.runner.session_store.lookup_by_session_key(key)
        return entry.session_id if entry else None

    # ---- the desktop app and Hermes' records ----------------------------------------------

    def authority(self, agent="default"):
        return authority_for_home(self.runner, self.profile_home(agent))

    def desktop(self, agent="default"):
        return Desktop(self, agent)

    def row(self, session_id, agent="default"):
        return records_of(self.authority(agent)).get_session(session_id)

    def waiting(self, session_id, agent="default"):
        return [r["status"] for r in admissions(records_of(self.authority(agent)), session_id)]


class Desktop:
    """Hermes' Desktop app: its own client connection to the gateway."""

    def __init__(self, world, agent):
        self.world, self.authority, self.frames = world, world.authority(agent), []
        transport = SimpleNamespace(write=lambda frame: self.frames.append(frame) or True)
        self.connection = AuthorityConnection(
            self.authority, transport, {"user_id": "owner", "instance_id": self.authority.instance_id})

    async def call(self, method, **params):
        reply = await self.connection.dispatch({"id": next(self.world.count), "method": method, "params": params})
        return reply.get("result") or {"refused": reply["error"]["data"].get("reason")}

    async def new(self, name, text):
        """A conversation born on the desktop, with one turn."""
        made = await self.call("session.create", source="gui", request_id=name, cwd=str(self.world.home))
        await self.say(made["session_id"], text)
        return made["session_id"]

    async def say(self, session_id, text, wait=True):
        turns = len(self.world.model.requests)
        reply = await self.call("prompt.submit", session_id=session_id, text=text,
                                submission_id=f"d{next(self.world.count)}")
        if "refused" in reply:
            return reply
        await until(lambda: len(self.world.model.requests) > turns)
        if wait:
            live = self.authority.sessions[self.authority.logical_owner(session_id)]
            await until(lambda: live.task is None or live.task.done())
            await asyncio.sleep(0.1)
        return reply


@pytest.fixture
async def world(tmp_path, monkeypatch, store, fake_hermes_root):
    model, home = Model(), tmp_path / "hermes-home"
    for folder in (home, home / "profiles" / "researcher"):
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "config.yaml").write_text(
            f"model:\n  provider: custom\n  base_url: {model.url}\n  default: fake\n  context_length: 128000\n"
            "agent:\n  api_max_retries: 1\n"
            f"terminal:\n  cwd: {home}\n"
            "approvals:\n  destructive_slash_confirm: false\n")
        # The second line lets the stand-in Telegram user in.
        (folder / ".env").write_text("OPENAI_API_KEY=sk-fake\nGATEWAY_ALLOW_ALL_USERS=true\n")
    monkeypatch.setenv("HERMES_HOME", str(home))
    monkeypatch.setenv("HERMES_GATEWAY_LOCK_DIR", str(tmp_path / "locks"))
    monkeypatch.setenv("GATEWAY_ALLOW_ALL_USERS", "true")
    monkeypatch.setattr("lekora.profiles.hermes_root", lambda: home)
    w = World(home, store, model)
    await w.start()
    yield w
    w.stop()
    model.close()


# ---- chats and their sources ---------------------------------------------------------------

async def test_each_chat_has_its_own_source_and_history(world):
    one, two = new_chat_key("researcher"), new_chat_key("researcher")
    for agent_chat, profile, key in (("default", None, "agent:main:lekora:dm:default"),
                                     (one, "researcher", f"agent:researcher:lekora:dm:{one}")):
        source = world.lanes.source(agent_chat)
        assert (source.chat_id, source.profile, source.thread_id) == (agent_chat, profile, None)
        assert world.lanes.session_key(agent_chat) == key
    assert world.lanes.session_key("group:g1") is None and world.lanes.current("group:g1") is None
    assert world.lanes.session_key(new_chat_key("nobody")) is None, "an agent Hermes isn't serving"
    assert world.lanes.current(one) is None

    made = [await world.chats.ready(key) for key in ("researcher", one, two)]
    assert made[0] is None, "a main chat starts with its first message"
    assert made[1] and made[2] and made[1] != made[2]
    for key, text in (("researcher", "main words"), (one, "first words"), (two, "second words")):
        assert await world.send(key, text) == [text]
    assert await world.send(one, "first again") == ["first words", "first again"]
    assert "re: first again" in world.got(one) and "re: first again" not in world.got(two)
    assert world.lanes.current(one) == made[1]
    assert world.lanes.holder("researcher", made[2]) == two and world.lanes.holder("default", made[2]) is None


# ---- a conversation born on the desktop or in a terminal ------------------------------------------

@pytest.mark.parametrize("agent", AGENTS)
@pytest.mark.parametrize("restarted", [False, True], ids=["used since start", "not used since restart"])
async def test_a_desktop_chat_continues_in_a_chat_of_its_own(world, agent, restarted):
    desk = world.desktop(agent)
    sid = await desk.new("trip", "from the desk")
    await desk.connection.close()
    if restarted:
        await world.restart()

    opened = await world.chats.open(agent, sid)
    assert opened.created and world.lanes.current(opened.key) == sid
    history = await world.send(opened.key, "from the phone")
    assert [history[0], history[-1]] == ["from the desk", "from the phone"]
    assert "re: from the phone" in world.got(opened.key)
    assert world.waiting(sid, agent) == [] and world.row(sid, agent)["source"] == "lekora"

    await world.restart()
    history = await world.send(opened.key, "after a restart")
    assert history[0] == "from the desk" and history[-1] == "after a restart"
    assert world.lanes.current(opened.key) == sid
    again = await world.chats.open(agent, sid)
    assert (again.key, again.created) == (opened.key, False), "never a second chat on it"


async def test_a_desktop_window_left_open_sees_the_phone_and_can_answer(world):
    desk = world.desktop()
    sid = await desk.new("open", "desk one")
    opened = await world.chats.open("default", sid)
    seen = len(desk.frames)
    assert await world.send(opened.key, "phone one") is not None
    assert "phone one" in json.dumps(desk.frames[seen:], default=str)

    assert "refused" not in await desk.say(sid, "desk two")
    await asyncio.sleep(0.5)
    assert "re: desk two" in world.got(opened.key), "the phone gets the desktop's answer too"
    history = await world.send(opened.key, "phone two")
    assert history[0] == "desk one" and history[-1] == "phone two" and "desk two" in " ".join(history)
    await desk.connection.close()
    assert await world.send(opened.key, "window closed") is not None and world.lanes.current(opened.key) == sid


async def test_after_a_restart_the_desktop_app_opens_a_moved_chat_once_claimed(world):
    """The conversation's record now names the phone, so the desktop app can't open it from that record
    (the same after Hermes' own /resume). ``claim`` (a message, or at start) mounts it, and it can."""
    desk = world.desktop()
    sid = await desk.new("moved", "desk words")
    await desk.connection.close()
    opened = await world.chats.open("default", sid)
    await world.restart()
    # From 1.0 Hermes opens it by itself.
    assert ("refused" in await world.desktop().call("session.resume", session_id=sid)) is not modern()

    assert await world.lanes.claim(opened.key) is True
    desk = world.desktop()
    assert "desk words" in json.dumps(await desk.call("session.resume", session_id=sid), default=str)
    assert "refused" not in await desk.say(sid, "typed on the desk")
    await asyncio.sleep(0.5)
    assert "re: typed on the desk" in world.got(opened.key) and world.waiting(sid) == []
    assert (await world.send(opened.key, "and the phone"))[-1] == "and the phone"


async def test_a_terminal_conversation_with_no_gateway_record(world):
    db = SessionDB(db_path=world.home / "state.db")
    db.create_session("from_cli", source="cli")
    db.append_message("from_cli", "user", "asked in a terminal")
    db.append_message("from_cli", "assistant", "answered there")
    db.close()
    opened = await world.chats.open("default", "from_cli")
    assert await world.send(opened.key, "and on the phone") == ["asked in a terminal", "and on the phone"]


async def test_a_new_chat_leaves_no_empty_conversation_behind_when_one_is_opened(world):
    desk = world.desktop()
    sid = await desk.new("tidy", "words")
    await world.chats.open("default", sid)
    empty = records_of(world.authority())._read_all("SELECT id FROM sessions WHERE message_count = 0", ())
    assert list(empty) == []


# ---- one of Lekora's own past conversations ----------------------------------------------------

@pytest.mark.parametrize("restarted", [False, True], ids=["used since start", "not used since restart"])
async def test_the_main_chats_old_conversation_opens_beside_it(world, restarted):
    await world.send("default", "old topic")
    old = world.lanes.current("default")
    await world.send("default", "/new")
    await world.send("default", "new topic")
    if restarted:
        await world.restart()
    opened = await world.chats.open("default", old)
    assert opened.created and world.lanes.current("default") != old
    assert (await world.send(opened.key, "back to it"))[0] == "old topic"
    assert (await world.send("default", "still here")) == ["new topic", "still here"]
    assert world.waiting(old) == []


async def test_one_conversation_is_never_on_two_chats(world):
    one = new_chat_key("default")
    sid = await world.chats.ready(one)
    await world.send(one, "mine")
    two = new_chat_key("default")
    assert await world.lanes.bind(two, sid) is False and world.lanes.current(two) is None
    assert await world.lanes.bind("default", sid) is False
    assert world.lanes.holder("default", sid) == one
    opened = await world.chats.open("default", sid)
    assert (opened.key, opened.created) == (one, False)


async def test_a_conversation_that_is_working_is_not_moved(world):
    desk = world.desktop()
    sid = await desk.new("busy", "words")
    chat = new_chat_key("default")

    world.model.release.clear()
    await desk.say(sid, "HOLD on the desk", wait=False)
    with pytest.raises(LiveChatError) as error:
        await world.lanes.bind(chat, sid)
    assert error.value.code == "CHAT_ACTIVE" and world.lanes.current(chat) is None
    world.model.release.set()
    live = world.authority().sessions[sid]
    await until(lambda: live.task is None or live.task.done())

    db = records_of(world.authority())  # a terminal running a turn in it holds Hermes' turn lease
    assert db.try_acquire_session_turn_lease(sid, f"pid={os.getppid()}:turn=terminal", ttl_seconds=60)
    with pytest.raises(LiveChatError):
        await world.lanes.bind(chat, sid)
    db.release_session_turn_lease(sid, f"pid={os.getppid()}:turn=terminal")
    assert await world.lanes.bind(chat, sid) is True

    assert await world.lanes.bind(new_chat_key("default"), "no such conversation") is False


async def test_a_desktop_turn_in_a_moved_chat_makes_claim_wait_only_on_another_route(world):
    desk = world.desktop()
    sid = await desk.new("share", "words")
    opened = await world.chats.open("default", sid)
    world.model.release.clear()
    await desk.say(sid, "HOLD from the desk", wait=False)  # runs on the chat's route now
    assert await world.lanes.claim(opened.key) is True
    world.model.release.set()
    live = world.authority().sessions[sid]
    await until(lambda: live.task is None or live.task.done())


# ---- Hermes forgets routes, restarts, compresses --------------------------------------------------

def prune(world, *keys):
    store = world.runner.session_store
    for key in keys:
        store.lookup_by_session_key(world.lanes.session_key(key)).updated_at -= timedelta(days=200)
    assert store.prune_old_entries(90) == len(keys)


@pytest.mark.parametrize("restarted", [False, True], ids=["same run", "after a restart"])
async def test_a_chat_is_put_back_on_its_conversation_after_hermes_drops_its_route(world, restarted):
    desk = world.desktop()
    moved = await desk.new("quiet", "desk words")  # moved to a chat and never written to from the phone
    opened = await world.chats.open("default", moved)
    used = new_chat_key("default")
    used_sid = await world.chats.ready(used)
    await world.send(used, "used words")
    world.chats.remember(used, used_sid)

    prune(world, opened.key, used)
    if restarted:
        await world.restart()
    assert world.lanes.current(opened.key) is None and world.lanes.current(used) is None
    assert await world.chats.ready(opened.key) == moved
    assert await world.chats.ready(used) == used_sid
    assert (await world.send(opened.key, "still the same"))[0] == "desk words"
    assert await world.send(used, "me too") == ["used words", "me too"]


async def test_a_compressed_conversation_is_followed_to_where_it_is_now(world):
    db = SessionDB(db_path=world.home / "state.db")
    db.create_session("long", source="cli")
    db.append_message("long", "user", "the early part")
    db.publish_compression_child(parent_session_id="long", child_session_id="long_2", source="cli",
                                 messages=[{"role": "user", "content": "summary so far"}],
                                 require_compression_lease=False)
    db.close()
    chat = new_chat_key("default")
    assert await world.lanes.bind(chat, "long") is True
    assert world.lanes.current(chat) == "long_2"
    assert world.lanes.holder("default", "long") == chat
    assert await world.send(chat, "carry on") == ["carry on"]
    assert "summary so far" in plain([m["content"] for m in world.model.requests[-1]["messages"]
                                      if m["role"] == "user"][0])


# ---- /resume, and what another app leaves behind ----------------------------------------------------

async def stick(world, name):
    """Today's Continue Here: the owner's ``/resume <desktop chat> --all`` in the main chat."""
    for config in (world.runner.config.platforms[Platform(PLATFORM_NAME)], world.adapter.config):
        config.extra["allow_admin_from"] = ["lekora-owner"]
    desk = world.desktop()
    sid = await desk.new(name, "desk words")
    await desk.connection.close()
    await world.send("default", f"/resume {sid} --all", claim=False)
    assert world.lanes.current("default") == sid
    if modern():  # fixed in Hermes 1.x
        for text in ("first try", "second try"):
            assert (await world.send("default", text, claim=False))[-1] == text
        return sid
    assert await world.send("default", "first try", claim=False) is None, "Hermes' bug"
    assert any(PAUSED in text for text in world.got("default"))
    assert await world.send("default", "second try", claim=False) is None
    assert world.waiting(sid) == ["queued", "queued"]
    return sid


@pytest.mark.parametrize("restarted", [False, True], ids=["same run", "after a restart"])
async def test_resume_pauses_a_desktop_chat_and_claim_frees_it(world, restarted):
    sid = await stick(world, "stuck")
    if restarted:
        await world.restart()
    history = await world.send("default", "third try")
    assert history[0] == "desk words" and history[-1] == "third try"
    assert world.waiting(sid) == []
    assert "re: third try" in world.got("default")


async def test_another_app_on_the_conversation_is_taken_off_it(world):
    sid = await world.from_telegram("started on telegram")
    opened = await world.chats.open("default", sid)
    assert await world.send(opened.key, "now on the phone") == ["started on telegram", "now on the phone"]
    there = await world.from_telegram("telegram writes again")
    assert there != sid, "Telegram starts a new conversation"
    assert world.history() == ["telegram writes again"]
    assert await world.send(opened.key, "phone carries on") == [
        "started on telegram", "now on the phone", "phone carries on"]
    await world.restart()
    assert await world.from_telegram("after a restart") == there
    assert await world.send(opened.key, "phone too") is not None and world.lanes.current(opened.key) == sid


async def test_a_message_queued_by_another_app_does_not_block_the_chat(world):
    """The other app takes the conversation back (its own /resume) and writes: Hermes queues that message
    for good. Left there, it would hold up every message of the chat behind it."""
    chat = new_chat_key("default")
    sid = await world.chats.ready(chat)
    await world.send(chat, "mine")
    await world.from_telegram("hello")
    theirs = world.runner._session_key_for_source(world.telegram_source())
    world.runner.session_store.switch_session(theirs, sid)
    world.runner._evict_cached_agent(theirs)
    await world.from_telegram("taking it back")
    if modern():  # Hermes lets the conversation move: nothing is queued for good
        assert world.waiting(sid) == [] and world.history()[-1] == "taking it back"
        assert (await world.send(chat, "still mine"))[-1] == "still mine"
    else:
        assert world.waiting(sid) == ["queued"] and any(PAUSED in text for text in world.telegrams)
        assert await world.send(chat, "still mine") == ["mine", "still mine"]
    assert world.waiting(sid) == []
    assert world.runner.session_store.lookup_by_session_key(theirs) is None


@pytest.mark.parametrize("agent", AGENTS)
async def test_a_members_chat_of_a_group_is_claimed_like_any_other(world, agent):
    chat, name = member_chat(agent), "main" if agent == "default" else agent
    assert world.lanes.session_key(chat) == f"agent:{name}:lekora:dm:{chat}"
    assert await world.send(chat, "for the group") == ["for the group"]
    sid = world.lanes.current(chat)
    assert sid and world.lanes.holder(agent, sid) is None, "a group's chat is not one to open"

    # The agent's main chat is put on the same conversation (what a typed /resume does) and uses it.
    await world.send(agent, "hello")
    world.runner.session_store.switch_session(world.lanes.session_key(agent), sid)
    world.runner._evict_cached_agent(world.lanes.session_key(agent))
    assert await world.send(agent, "from the main chat") is not None
    live = world.authority(agent).sessions[sid]
    assert live.route == world.lanes.session_key(agent)

    history = await world.send(chat, "back in the group")
    assert history is not None and history[-1] == "back in the group", "not paused"
    assert live.route == world.lanes.session_key(chat) and world.waiting(sid, agent) == []
