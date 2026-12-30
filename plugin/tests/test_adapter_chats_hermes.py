"""Several chats per agent at the adapter's edge, against real Hermes (docs/multiple-chats.md): the plugin
loaded and started as Hermes does it, two agents, their messages handed over with ``deliver_to_agent``, and
whatever comes back (replies, typing, cards, files, artifacts, helpers, background and scheduled results, the
``lekora`` command) read where the plugin saved it. Runs only where Hermes is installed, alone, in a throwaway
Hermes home with a fake model on this machine; no real model is ever called."""

import asyncio
import json
import os
import re
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from types import SimpleNamespace

import pytest
from websockets.asyncio.client import connect

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("runs a whole Hermes gateway: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.run")
pytest.importorskip("gateway.session_authorities")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from gateway.config import GatewayConfig, Platform, PlatformConfig  # noqa: E402
from gateway.platform_registry import platform_registry  # noqa: E402
from gateway.run import GatewayRunner, _multiplex_profile_homes  # noqa: E402
from gateway.runtime_ownership import process_ownership  # noqa: E402
from hermes_cli.plugins import PluginContext, PluginManifest, discover_plugins, get_plugin_manager  # noqa: E402

from lekora import hermes_adapter, threads  # noqa: E402
from lekora.hermes_store import modern  # noqa: E402
from lekora.hermes_adapter import PLATFORM_NAME, LekoraAdapter, lekora_target  # noqa: E402

AGENTS = ["default", "researcher"]


def text_of(content):
    if isinstance(content, list):
        return " ".join(str(p.get("text") or "") for p in content if isinstance(p, dict))
    return str(content or "")


class Model:
    """Does what the newest message asks (``CMD:<what>:<name>``); ``slow`` waits until ``open(name)``."""

    def __init__(self):
        self.requests, self.gates, self.command = [], {}, "lekora"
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
                text, call, hold = "A title", None, None
                if body.get("tools"):
                    model.requests.append(body)
                    text, call, hold = model.decide(body)
                if hold:
                    model.gate(hold).wait(60)
                calls = [{"index": 0, "id": f"call_{time.time_ns()}", "type": "function",
                          "function": {"name": call[0], "arguments": json.dumps(call[1])}}] if call else None
                finish = "tool_calls" if call else "stop"
                if not body.get("stream"):
                    message = {"role": "assistant", "content": text, **({"tool_calls": calls} if calls else {})}
                    return self._json({"id": "x", "object": "chat.completion", "model": "fake", "choices": [
                        {"index": 0, "message": message, "finish_reason": finish}],
                        "usage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120}})
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                try:
                    if text:
                        self._piece({"content": text})
                    if calls:
                        self._piece({"tool_calls": calls})
                    self._piece({}, finish)
                    self.wfile.write(b"data: [DONE]\n\n")
                except OSError:
                    pass
                self.close_connection = True

            def _piece(self, delta, finish=None):
                self.wfile.write(b"data: " + json.dumps({"id": "x", "object": "chat.completion.chunk",
                    "model": "fake", "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
                    ).encode() + b"\n\n")
                self.wfile.flush()

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}/v1"

    def gate(self, name):
        return self.gates.setdefault(name, threading.Event())

    def decide(self, body):
        messages = body["messages"]
        last = next(m for m in reversed(messages) if m["role"] != "system")
        said = text_of(last.get("content"))
        if last["role"] == "tool":
            return f"tool said: {said[:1500]}", None, None
        for marker, answer in (("SUBDONE-", "noticed helper {}"), ("BGDONE-", "noticed process {}")):
            found = re.findall(marker + r"(\w+)", said)
            if found and "CMD:" not in said:
                return answer.format(found[0]), None, None
        helper = re.findall(r"SUBTASK-(\w+)", said)
        if helper and "CMD:" not in said:
            return f"SUBDONE-{helper[0]}", None, None
        asked = re.findall(r"CMD:(\w+):(\w+)", said)
        if not asked:
            return "Fine.", None, None
        what, name = asked[-1]

        def tool(real, args):
            if real not in {t["function"]["name"] for t in body["tools"]}:  # behind Hermes' tool search
                return "", ("tool_call", {"calls": [{"name": real, "arguments": args}]}), None
            return "", (real, args), None

        def terminal(command, **more):
            return tool("terminal", {"command": command, **more})

        if what == "slow":
            return f"done {name}", None, name
        if what == "env":
            return terminal(f"sleep 1; echo {name} chat=$HERMES_SESSION_CHAT_ID")
        if what == "artifact":
            return terminal(f"{self.command} artifact create --title {name} --kind markdown --content {name}-body")
        if what == "sendfile":
            return tool("lekora_send_file", {"path": str(self.folder / f"{name}.bin")})
        if what == "approve":
            return terminal(f"rm -rf ./probe-{name}")
        if what == "clarify":
            return tool("clarify", {"questions": [{"question": f"Q-{name}?", "choices": ["red", "blue"]}]})
        if what == "bg":
            return terminal(f"sleep 2; echo BGDONE-{name}", background=True, notify_on_complete=True)
        if what == "delegate":
            return tool("delegate_task", {"goal": f"SUBTASK-{name}"})
        if what == "cron":
            return tool("cronjob_manage", {"action": "create", "schedule": "every 2h",
                                    "prompt": f"CRONPROMPT-{name}", "name": f"job-{name}"})
        return f"reply to {name}", None, None

    def close(self):
        for gate in self.gates.values():
            gate.set()
        self.server.shutdown()


async def until(ready, timeout=120, what="it"):
    end = time.monotonic() + timeout
    while not ready():
        assert time.monotonic() < end, f"never happened: {what}"
        await asyncio.sleep(0.05)


class World:
    def __init__(self, adapter, runner, model, home):
        self.adapter, self.runner, self.model, self.home = adapter, runner, model, home
        self.gateway = adapter._service.gateway
        self.store = adapter._service.store
        self.typing = []
        publish = self.gateway.publish_typing

        async def typed(chat_id, active, status=None):
            self.typing.append((chat_id, active))
            await publish(chat_id, active, status)
        self.gateway.publish_typing = typed

    def busy(self, chat):
        key = self.adapter._session_key_for(chat)
        return self.runner._is_session_running(key) or key in self.adapter._active_sessions

    async def idle(self, chat):
        await asyncio.sleep(0.3)
        await until(lambda: not self.busy(chat), what=f"idle {chat}")
        await asyncio.sleep(0.3)

    async def send(self, chat, text):
        """As the gateway does it: the chat made ready, the message saved, then handed over."""
        await self.gateway.threads.ready(chat)
        message_id = uuid.uuid4().hex
        self.store.append_event(chat, "chat.message", {"role": "user", "text": text, "client_id": message_id})
        await self.adapter.deliver_to_agent(chat, text, message_id)

    async def say(self, chat, text):
        await self.send(chat, text)
        await self.idle(chat)

    def events(self, chat):
        return [e.payload for e in self.store.events_for_chat(chat)]

    def replies(self, chat):
        return " | ".join(p.get("text") or "" for p in self.events(chat) if p.get("role") != "user")

    async def replied(self, chat, words):
        await until(lambda: words in self.replies(chat), what=f"{words!r} in {chat}: {self.replies(chat)!r}")

    def only(self, words, chat, others):
        assert words in self.replies(chat), self.replies(chat)
        for other in others:
            assert words not in self.replies(other), f"{words!r} leaked into {other}"

    def card(self, chat):
        return next((p["card"] for p in reversed(self.events(chat)) if p.get("card")), None)


def chats(agent="default", n=2):
    return [agent] + [threads.new_chat_key(agent) for _ in range(n)]


@pytest.fixture
async def world(tmp_path, monkeypatch, fake_hermes_root):
    model, home = Model(), tmp_path / "hermes-home"
    model.folder = tmp_path
    for folder in (home, home / "profiles" / "researcher"):
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "config.yaml").write_text(
            f"model:\n  provider: custom\n  base_url: {model.url}\n  default: fake\n  context_length: 128000\n"
            f"terminal:\n  cwd: {tmp_path}\n"
            "agent:\n  api_max_retries: 1\n"
            "approvals:\n  mode: manual\n  destructive_slash_confirm: false\n"
            "security:\n  tirith_enabled: false\n"  # its scanner would be downloaded
            # The tools these tests use, named (as the app's tools screen saves them).
            "platform_toolsets:\n  lekora:\n  - terminal\n  - delegation\n  - clarify\n  - cronjob\n  - hermes-lekora\n")
        (folder / ".env").write_text("OPENAI_API_KEY=sk-fake\n")
    monkeypatch.setenv("HERMES_HOME", str(home))
    monkeypatch.setenv("HERMES_GATEWAY_SESSION", "1")  # as the running gateway has it (the cron tool needs it)
    monkeypatch.setenv("HERMES_GATEWAY_LOCK_DIR", str(tmp_path / "locks"))
    monkeypatch.setattr("lekora.profiles.hermes_root", lambda: home)
    discover_plugins()
    monkeypatch.setattr(hermes_adapter, "_PLUGIN_CTX", None)
    hermes_adapter.register(PluginContext(
        PluginManifest(name="lekora-platform", key="lekora-platform", source="user"), get_plugin_manager()))
    platform = Platform(PLATFORM_NAME)
    settings = PlatformConfig(enabled=True, extra={
        "db_path": str(tmp_path / "lekora.db"), "listen_host": "127.0.0.1", "hermes_root": str(home),
        "profiles": [{"profile_id": a, "name": a} for a in AGENTS]})
    config = GatewayConfig(platforms={platform: settings}, sessions_dir=home / "sessions", multiplex_profiles=True)
    homes = _multiplex_profile_homes(config)
    process_ownership.reserve([path for _, path in homes])
    config._runtime_profile_homes = tuple(homes)
    runner = GatewayRunner(config)
    from gateway.run_runtime import initialize_gateway_runtime
    await initialize_gateway_runtime(runner)
    runner._running = True
    adapter = LekoraAdapter(settings)
    adapter.gateway_runner = runner
    runner.adapters = {platform: adapter}
    runner._wire_adapter_handlers(adapter)
    assert await adapter.connect() is True
    watcher = asyncio.create_task(runner._async_delegation_watcher())  # GatewayRunner.start() runs this
    made = World(adapter, runner, model, home)
    model.command = adapter._command
    yield made
    watcher.cancel()
    model.close()
    await adapter.disconnect()
    for path in process_ownership.homes:
        process_ownership.release(path)
    platform_registry.unregister(PLATFORM_NAME)


@pytest.mark.parametrize("agent", AGENTS)
async def test_chats_run_at_once_and_each_reply_stays_in_its_own(world, agent):
    main, a, b = chats(agent)
    await asyncio.gather(world.send(a, "CMD:slow:apple"), world.send(b, "CMD:slow:banana"),
                         world.send(main, "CMD:slow:main"))
    await until(lambda: all(world.busy(c) for c in (main, a, b)), what="three turns at once")
    for name in ("apple", "banana", "main"):
        world.model.gate(name).set()
    for chat, name in ((main, "main"), (a, "apple"), (b, "banana")):
        await world.replied(chat, f"done {name}")
        await world.idle(chat)
        world.only(f"done {name}", chat, [c for c in (main, a, b) if c != chat])
        assert (chat, True) in world.typing and (chat, False) in world.typing
    ids = [world.adapter._current_session_for(c) for c in (main, a, b)]
    assert len(set(ids)) == 3, ids
    # Each chat is remembered on its own conversation, and lists it.
    for chat, session in zip((main, a, b), ids):
        assert world.gateway.threads.get(chat).session_id == session
        listed = await asyncio.to_thread(world.adapter._chat_sessions_for, chat, 10)
        assert [row["id"] for row in listed["sessions"]] == [session]
    # The extra chats' conversations are the agent's own, in its own Hermes home.
    from hermes_records import SessionDB
    db = SessionDB(db_path=world.adapter._profile_home(a) / "state.db", read_only=True)
    try:
        assert all(db.get_session(session) for session in ids)
    finally:
        db.close()


async def test_tools_and_the_lekora_command_know_their_chat(world):
    main, a, b = chats()
    (world.model.folder / "apple.bin").write_bytes(b"\x00apple")
    await asyncio.gather(world.send(a, "CMD:env:apple"), world.send(b, "CMD:env:banana"))
    for chat, name in ((a, "apple"), (b, "banana")):
        await world.replied(chat, f"{name} chat={chat}")
        await world.idle(chat)
    await world.say(a, "CMD:artifact:plan")
    made = [p for p in world.events(a) if p.get("artifact")]
    assert made and not [p for p in world.events(b) + world.events(main) if p.get("artifact")], world.replies(a)
    await world.say(a, "CMD:sendfile:apple")
    sent = [p for p in world.events(a) if p.get("files")]
    assert sent, world.replies(a)
    assert not [p for p in world.events(b) + world.events(main) if p.get("files")]
    # Files are the agent's, whichever chat they were sent in.
    file_id = sent[-1]["files"][0]["file_id"]
    assert world.gateway.files.ready(file_id, "default")["name"] == "apple.bin"


async def test_cards_are_asked_and_answered_in_their_chat(world):
    main, a, b = chats()
    (world.model.folder / "probe-red").mkdir()
    await world.send(a, "CMD:approve:red")
    await world.send(b, "CMD:clarify:blue")
    await until(lambda: world.card(a) and world.card(b), what="both cards")
    assert world.card(main) is None
    assert "Q-blue" in json.dumps(world.card(b)), world.card(b)
    for chat in (a, b):
        key = world.adapter._session_key_for(chat)
        assert key.endswith(chat)
    await world.adapter._service.prompts.respond(a, {"card_id": world.card(a)["id"], "choice": "once"})
    await world.adapter._service.prompts.respond(b, {"card_id": world.card(b)["id"], "answers": [world.card(b)["choices"][0]]})
    for chat in (a, b):
        await world.replied(chat, "tool said:")
        await world.idle(chat)
    assert not (world.model.folder / "probe-red").exists()


async def test_helpers_and_background_results_come_back_to_their_chat(world):
    main, a, b = chats()
    await world.say(main, "hello")
    await world.send(a, "CMD:delegate:ant")
    await world.send(b, "CMD:bg:bee")
    await world.replied(a, "noticed helper ant")
    await world.replied(b, "noticed process bee")
    world.only("noticed helper ant", a, [main, b])
    world.only("noticed process bee", b, [main, a])
    await until(lambda: any(p.get("delegation") for p in world.events(a)), what="the Delegated card")
    assert not [p for p in world.events(b) + world.events(main) if p.get("delegation")]


async def test_a_scheduled_result_goes_back_to_the_chat_that_asked(world):
    from cron import jobs
    from cron.scheduler_delivery import _deliver_result
    main, a, b = chats()
    if modern():  # Hermes 1.x asks first, once the turn is over
        await world.send(a, "CMD:cron:daily")
        await until(lambda: (world.card(a) or {}).get("status") == "pending", what="the schedule's card")
        assert await asyncio.to_thread(jobs.list_jobs) == []
        assert "<cronjob" not in world.replies(a) and "Wants to schedule: " in world.replies(a), world.replies(a)
        card = world.card(a)
        assert (await world.adapter._service.prompts.respond(a, {"card_id": card["id"], "choice": "once"}))[1] \
            == "allowed_once"
        await world.idle(a)
    else:
        await world.say(a, "CMD:cron:daily")
    stored = await asyncio.to_thread(jobs.list_jobs)
    assert [j.get("origin", {}).get("chat_id") for j in stored] == [a], (stored, world.replies(a))
    loop = asyncio.get_running_loop()
    adapters = world.runner.adapters
    problem = await asyncio.to_thread(_deliver_result, stored[0], "scheduled-kite", adapters, loop)
    assert problem is None, problem
    await world.replied(a, "scheduled-kite")
    world.only("scheduled-kite", a, [main, b])
    # Sent to a chat by name too: ``lekora:<chat>``.
    assert lekora_target(a) == (a, None) and lekora_target("default") == ("default", None)
    assert lekora_target("group:x") is None and lekora_target(f"{a}:1") is None
    named = dict(stored[0], deliver=f"lekora:{a}", origin=None)
    assert await asyncio.to_thread(_deliver_result, named, "named-owl", adapters, loop) is None
    await world.replied(a, "named-owl")
    world.only("named-owl", a, [main, b])


async def test_another_agents_scheduled_result_arrives_through_its_idle_copy(world):
    """Hermes gives each agent a copy of Lekora of its own; only Default's has the phones."""
    from cron.scheduler_delivery import _deliver_result
    idle = LekoraAdapter(PlatformConfig(enabled=True, extra=dict(world.adapter.config.extra)))
    assert idle._service is None
    job = {"id": "j1", "name": "daily", "deliver": "lekora:researcher", "origin": None}
    adapters = {Platform(PLATFORM_NAME): idle}
    problem = await asyncio.to_thread(_deliver_result, job, "quiet-heron", adapters, asyncio.get_running_loop())
    assert problem is None, problem
    await world.replied("researcher", "quiet-heron")
    world.only("quiet-heron", "researcher", ["default"])


async def test_no_home_channel_notice_in_a_new_chat(world):
    for agent in AGENTS:
        for chat in chats(agent, 1):
            await world.say(chat, "hello")
            assert "home channel" not in world.replies(chat).lower(), world.replies(chat)


async def test_no_home_channel_notice_after_hermes_reads_its_settings_again(world):
    """Hermes 1.x does that when a model is chosen in the setup wizard, just before the first message."""
    world.runner.config.platforms[Platform(PLATFORM_NAME)].home_channel = None
    chat = chats(AGENTS[0], 1)[0]
    await world.say(chat, "hello")
    assert "home channel" not in world.replies(chat).lower(), world.replies(chat)


async def test_a_command_from_the_phone_reaches_its_chat_and_the_name_follows_every_chat(world):
    main, a, b = chats()
    for chat in (main, a, b):
        await world.say(chat, "hello")
    await world.adapter._service.prompts.send_command(a, "/title Shed talk")
    await world.idle(a)
    settings = await asyncio.to_thread(world.adapter._settings_for, a)
    assert settings["title"] == "Shed talk", settings
    assert (await asyncio.to_thread(world.adapter._settings_for, b))["title"] != "Shed talk"
    world.store.set_user_name("Sam")
    world.adapter.sync_chat_origins()
    for chat in (main, a, b):
        entry = world.runner.session_store.lookup_by_session_key(world.adapter._session_key_for(chat))
        assert entry.origin.user_name == "Sam", chat


async def test_a_message_waits_while_another_apps_turn_runs(world, monkeypatch):
    monkeypatch.setattr(hermes_adapter, "CLAIM_EVERY", 0.05)
    a = threads.new_chat_key("default")
    free, claim = asyncio.Event(), world.adapter._lanes.claim

    async def held(chat_id):
        return free.is_set() and await claim(chat_id)
    monkeypatch.setattr(world.adapter._lanes, "claim", held)
    await world.send(a, "CMD:echo:first")
    await world.send(a, "CMD:echo:second")
    await asyncio.sleep(0.5)
    assert not world.model.requests and (a, True) in world.typing
    free.set()
    await world.replied(a, "reply to second")
    await world.idle(a)
    said = [text_of(m["content"]) for m in world.model.requests[-1]["messages"] if m["role"] == "user"]
    assert "first" in said[0] and "second" in said[-1], said


def hold(world, monkeypatch):
    """As if another app's turn ran in every conversation, until the returned event is set."""
    monkeypatch.setattr(hermes_adapter, "CLAIM_EVERY", 0.05)
    free, claim = asyncio.Event(), world.adapter._lanes.claim

    async def held(chat_id):
        return free.is_set() and await claim(chat_id)
    monkeypatch.setattr(world.adapter._lanes, "claim", held)
    return free


def said_to_the_model(world):
    return [text_of(m["content"]) for m in world.model.requests[-1]["messages"] if m["role"] == "user"]


async def test_waiting_messages_survive_a_restart_of_hermes(world, monkeypatch):
    main, a = chats(n=1)
    hold(world, monkeypatch)
    await world.send(a, "CMD:echo:first")
    await world.send(a, "CMD:echo:second")
    await world.adapter.disconnect()
    assert not world.model.requests

    old = world.adapter
    adapter = LekoraAdapter(old.config)
    adapter.gateway_runner = world.runner
    world.runner.adapters = {adapter.platform: adapter}
    world.runner._wire_adapter_handlers(adapter)
    assert await adapter.connect() is True
    try:
        again = World(adapter, world.runner, world.model, world.home)
        await again.replied(a, "reply to second")
        await again.idle(a)
        said = said_to_the_model(again)
        assert "first" in said[0] and "second" in said[-1] and len(said) == 2, said
        assert json.loads(again.store.get_meta(hermes_adapter.WAITING_META)) == []
    finally:
        await adapter.disconnect()


async def test_stop_drops_what_waits_and_says_so(world, monkeypatch):
    a = threads.new_chat_key("default")
    free = hold(world, monkeypatch)
    await world.send(a, "CMD:echo:first")
    await world.send(a, "CMD:echo:second")
    assert len(json.loads(world.store.get_meta(hermes_adapter.WAITING_META))) == 2
    await world.send(a, "/stop")
    assert hermes_adapter.STOPPED_WAITING + hermes_adapter.OTHER_APP_GOES_ON in world.replies(a)
    assert json.loads(world.store.get_meta(hermes_adapter.WAITING_META)) == [] and world.typing[-1] == (a, False)
    free.set()
    await asyncio.sleep(0.5)
    assert not world.model.requests
    await world.say(a, "CMD:echo:third")  # the chat is free again
    await world.replied(a, "reply to third")
    assert len(said_to_the_model(world)) == 1


async def test_a_slow_first_hand_over_is_not_overtaken(world, monkeypatch):
    a = threads.new_chat_key("default")
    claim, calls = world.adapter._lanes.claim, []

    async def slow_once(chat_id):
        calls.append(chat_id)
        if len(calls) == 1:
            await asyncio.sleep(0.5)
        return await claim(chat_id)
    monkeypatch.setattr(world.adapter._lanes, "claim", slow_once)
    await asyncio.gather(world.send(a, "CMD:echo:first"), world.send(a, "CMD:echo:second"))
    await world.replied(a, "reply to second")
    await world.idle(a)
    said = said_to_the_model(world)
    assert "first" in said[0] and "second" in said[-1], said


@pytest.fixture
def no_tls(monkeypatch):
    """The plugin's own certificate is tested elsewhere (test_tls.py); here the phone connects in the clear."""
    monkeypatch.setattr("lekora.tls.TLSIdentity.server_context", lambda self: None)


@pytest.mark.parametrize("agent", AGENTS)
async def test_a_phone_is_given_an_extra_chats_reply_in_that_chat_with_its_conversation(no_tls, world, agent):
    """The whole way: a phone's ``chat.send`` over the socket, Hermes' gateway, the adapter, and back. The app
    shows a message in the open chat only when its ``session`` is the conversation that chat is on, as last told
    by ``chat.updated`` or a newer message."""
    device_id, token = world.store.register_device("iPhone")
    key = threads.new_chat_key(agent)

    def envelope(type_, data, **more):
        return json.dumps({"v": 1, "id": uuid.uuid4().hex, "type": type_, "instance_id": world.store.instance_id,
                           "ts": "2026-11-07T12:00:00Z", "data": data, **more})

    async with connect(f"ws://127.0.0.1:{world.gateway.port}") as ws:
        await ws.send(envelope("hello", {"device_id": device_id, "device_token": token, "last_seq": 0,
                                         "since_rev": 0, "client_version": "1", "proto_version": 1,
                                         "multi_chat": True}))
        frames = []

        async def receive(ready, what):
            end = time.monotonic() + 120
            while not ready():
                assert time.monotonic() < end, f"never got {what}: {frames}"
                try:
                    frames.append(json.loads(await asyncio.wait_for(ws.recv(), 1)))
                except asyncio.TimeoutError:
                    pass

        def said(chat):
            return [f for f in frames if f["type"] == "chat.message" and f.get("chat_id") == chat]

        for turn, name in enumerate(("apple", "banana")):
            await ws.send(envelope("chat.send", {"text": f"CMD:echo:{name}"}, profile_id=agent, chat_id=key))
            await receive(lambda: any(f["data"]["text"] == f"reply to {name}" for f in said(key)), f"reply {turn}")
            await world.idle(key)
        await receive(lambda: any(f["type"] == "chat.updated" and f["data"].get("session_id") for f in frames),
                      "chat.updated")

    conversation = world.adapter._current_session_for(key)
    assert conversation and conversation != world.adapter._current_session_for(agent)
    told = [f["data"]["session_id"] for f in frames
            if f["type"] == "chat.updated" and f.get("chat_id") == key and f["data"].get("session_id")]
    assert told and set(told) == {conversation}, (told, conversation)
    for frame in said(key):
        assert frame["profile_id"] == agent and frame["data"].get("session") == conversation, frame
    replies = {f["data"]["seq"]: f["data"]["text"] for f in said(key) if f["data"]["role"] == "assistant"}
    assert [replies[seq] for seq in sorted(replies)] == ["reply to apple", "reply to banana"]
    assert not [f for f in frames if f["type"] == "chat.message" and f.get("chat_id") != key], frames
    assert all(event.payload.get("session") == conversation for event in world.store.events_for_chat(key)
               if event.event_type == "chat.message")
