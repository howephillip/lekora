"""A project's files and documents against real Hermes (docs/projects.md, "Adding your own files"; protocol
§33): uploaded and added over the phone's connection, sent to another agent, named in what the model is
told, and read back with Hermes' own tool calls (the plugin's tool, and the ``lekora`` command run by
Hermes' terminal for an agent without the plugin). Runs only where Hermes is installed, alone, in a
throwaway Hermes home with a fake model on this machine; no real model is ever called."""

import asyncio
import base64
import io
import json
import os
import shlex
from pathlib import Path
from types import SimpleNamespace

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("runs a whole Hermes gateway: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.run")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from gateway.config import GatewayConfig, Platform, PlatformConfig  # noqa: E402
from gateway.platform_registry import platform_registry  # noqa: E402
from gateway.run import GatewayRunner, _multiplex_profile_homes  # noqa: E402
from gateway.runtime_ownership import process_ownership  # noqa: E402
from gateway.session_context import clear_session_vars, set_session_vars  # noqa: E402
from hermes_cli.plugins import PluginContext, PluginManifest, discover_plugins, get_plugin_manager  # noqa: E402
from model_tools import get_tool_definitions  # noqa: E402
from tools.registry import registry  # noqa: E402

from websockets.asyncio.client import connect  # noqa: E402

from lekora import hermes_adapter, hermes_streaming  # noqa: E402
from lekora.agent_bridge import AgentBridge, install_command  # noqa: E402
from lekora.artifacts import Artifacts  # noqa: E402
from lekora.chat_sessions import ChatSessions  # noqa: E402
from lekora.files import FileStore  # noqa: E402
from lekora.gateway import Gateway  # noqa: E402
from lekora.hermes_adapter import PLATFORM_NAME, LekoraAdapter  # noqa: E402
from lekora.projects import Projects  # noqa: E402
from test_heard_hermes import FakeModel, until  # noqa: E402  (Hermes has a `tests` of its own)

AGENTS = ["default", "researcher"]
TOOL = "lekora_project_files"
NOTE = 'This chat is part of the user\'s project "Garden Shed". Its goal: a cedar shed before spring'
MARK = "part of the user's project"
PLAN = b"# Walls\nCedar, 2x4 studs at 16 inches.\n"


class ToolModel(FakeModel):
    """A FakeModel that first makes the tool calls in ``calls``, one per request, then answers."""

    def __init__(self):
        super().__init__()
        self.calls, self.made = [], 0
        model, plain = self, self.server.RequestHandlerClass

        class Handler(plain):
            def do_POST(self):
                raw = self.rfile.read(int(self.headers["Content-Length"]))
                body = json.loads(raw)
                if not (body.get("tools") and model.calls):
                    self.rfile = io.BytesIO(raw)
                    return super().do_POST()
                model.requests.append(body)
                model.made += 1
                name, args = model.calls.pop(0)
                if name not in offered(body):  # Hermes put it behind its tool search
                    name, args = "tool_call", {"calls": [{"name": name, "arguments": args}]}
                call = {"index": 0, "id": f"call_{model.made}", "type": "function",
                        "function": {"name": name, "arguments": json.dumps(args)}}
                if not body.get("stream"):
                    return self._json({"id": "x", "object": "chat.completion", "model": "fake", "choices": [
                        {"index": 0, "message": {"role": "assistant", "content": None, "tool_calls": [call]},
                         "finish_reason": "tool_calls"}],
                        "usage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120}})
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                self._piece({"tool_calls": [call]})
                self._piece({}, "tool_calls")
                self.wfile.write(b"data: [DONE]\n\n")
                self.close_connection = True

        self.server.RequestHandlerClass = Handler


def text_of(message):
    content = message.get("content")
    return content if isinstance(content, str) else json.dumps(content)


def answer_in(text):
    """The JSON object in a tool's result, whatever Hermes wraps around it."""
    return json.JSONDecoder().raw_decode(text[text.index("{"):])[0]


def envelope(store, type_, data, profile, msg_id):
    return json.dumps({"v": 1, "id": msg_id, "type": type_, "instance_id": store.instance_id,
                       "ts": "2026-11-07T12:00:00Z", "data": data, **({"profile_id": profile} if profile else {})})


async def connect_phone(gateway, store):
    device, token = store.register_device("iPhone")
    ws = await connect(f"ws://127.0.0.1:{gateway.port}")
    await ws.send(envelope(store, "hello", {"device_id": device, "device_token": token, "last_seq": 0,
                                            "since_rev": 0, "client_version": "1.0.0", "proto_version": 1},
                           None, "h1"))
    while json.loads(await asyncio.wait_for(ws.recv(), 10))["type"] != "replay.done":
        pass
    return ws


def offered(request):
    return {t["function"]["name"] for t in request["tools"]}


def can_use(request, name):
    """The model is given the tool itself, or (deferred by Hermes' tool search) its name to call."""
    return name in offered(request) or ("tool_call" in offered(request)
                                        and name in json.dumps(request["tools"]))


class Turn:
    def __init__(self, requests, calls):
        self.requests = requests
        messages = requests[-1]["messages"]
        self.system = "\n".join(text_of(m) for m in messages if m["role"] == "system")
        self.message = [text_of(m) for m in messages if m["role"] == "user"][-1]
        results = [text_of(m) for m in messages if m["role"] == "tool"]
        self.results = results[len(results) - calls:] if calls else []


class Phone:
    """The phone's connection: everything sent to it is read as it comes."""

    def __init__(self, world, ws):
        self.world, self.ws, self.frames, self.count = world, ws, [], 0
        self.reader = asyncio.create_task(self._read())

    async def _read(self):
        async for raw in self.ws:
            self.frames.append(json.loads(raw))

    async def send(self, type_, data, profile=None):
        self.count += 1
        msg_id = f"{type_}-{self.count}"
        await self.ws.send(envelope(self.world.store, type_, data, profile, msg_id))
        return msg_id

    async def ask(self, type_, data, profile=None):
        before = len(self.frames)
        msg_id = await self.send(type_, data, profile)

        def found():
            return next((f for f in self.frames[before:] if f["id"] == msg_id), None)

        await until(lambda: found() is not None)
        return found()["data"]

    async def upload(self, name, data, mime=""):
        """To the ``default`` agent, as the Files tab does it."""
        begun = await self.ask("file.upload.begin", {"name": name, "mime": mime, "size": len(data)}, "default")
        file_id, size = begun["file_id"], begun["chunk_size"]
        for offset in range(0, len(data), size):
            await self.ask("file.upload.chunk", {"file_id": file_id, "offset": offset,
                                                 "data": base64.b64encode(data[offset:offset + size]).decode()},
                           "default")
        return (await self.ask("file.upload.end", {"file_id": file_id}, "default"))["file"]

    async def say(self, agent, text, files=None, calls=()):
        """A chat.send; returns what the model got, once the agent has finished (after ``calls``)."""
        world = self.world
        world.model.calls, start = list(calls), len(world.model.requests)
        before = len(self.frames)
        msg_id = await self.send("chat.send", {"text": text, **({"files": files} if files else {})}, agent)

        def done():
            refused = [f for f in self.frames[before:] if f["type"] == "error" and f["id"] == msg_id]
            assert not refused, refused[0]["data"]
            return len(world.model.requests) >= start + len(calls) + 1 and not world.busy(agent)

        await until(done)
        return Turn(world.model.requests[start:], len(calls))


@pytest.fixture
async def world(tmp_path, monkeypatch, store, fake_hermes_root):
    model, home = ToolModel(), tmp_path / "hermes-home"
    for folder in (home, home / "profiles" / "researcher"):
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "config.yaml").write_text(
            f"model:\n  provider: custom\n  base_url: {model.url}\n  default: fake\n  context_length: 128000\n"
            "agent:\n  api_max_retries: 1\n"
            "approvals:\n  destructive_slash_confirm: false\n"
            "security:\n  tirith_enabled: false\n"  # its scanner would be downloaded
            # The agent without the plugin gets Hermes' terminal here, for the `lekora` command.
            + ("platform_toolsets:\n  lekora:\n  - terminal\n" if folder != home else ""))
        (folder / ".env").write_text("OPENAI_API_KEY=sk-fake\n")
    monkeypatch.setenv("HERMES_HOME", str(home))
    monkeypatch.setenv("HERMES_GATEWAY_LOCK_DIR", str(tmp_path / "locks"))
    monkeypatch.setattr("lekora.profiles.hermes_root", lambda: home)
    # The plugin's own registration, through Hermes' own plugin context: the platform and the tools,
    # for the agent the plugin is installed in (the default one).
    discover_plugins()
    monkeypatch.setattr(hermes_adapter, "_PLUGIN_CTX", None)
    hermes_adapter.register(PluginContext(
        PluginManifest(name="lekora-platform", key="lekora-platform", source="user"), get_plugin_manager()))
    platform = Platform(PLATFORM_NAME)
    settings = PlatformConfig(enabled=True)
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

    async def nothing(*args, **kwargs):
        return False

    profiles = lambda: [{"profile_id": a, "name": a} for a in AGENTS]  # noqa: E731
    gateway = Gateway(store, adapter.deliver_to_agent, profiles, host="127.0.0.1")
    gateway.files = FileStore(tmp_path / "lekora-files", store)
    chats = ChatSessions(store, adapter._chat_sessions_for, adapter._current_session_for,
                         records=adapter._chat_records(), profiles=lambda: AGENTS)
    gateway.chats = chats
    store.session_tagger = chats.current
    gateway.artifacts = Artifacts(store, gateway.publish_artifact_message, gateway.publish_artifact_changed)
    gateway.artifacts.key = gateway.phone_key
    gateway.projects = Projects(store, chats, profiles=lambda: AGENTS, changed=gateway.publish_projects_changed,
                                starts_fresh=adapter._starts_fresh, repin=adapter._repin_project,
                                path_of=gateway.files.path_of)
    adapter._service = SimpleNamespace(
        gateway=gateway, take_transcript=nothing,
        prompts=SimpleNamespace(silent_reply=lambda *a: False, turn_ended=nothing))
    monkeypatch.setattr(hermes_adapter, "_ACTIVE", (adapter, asyncio.get_running_loop()))
    hermes_streaming.install(runner)
    assert adapter._router.sync(AGENTS)
    bridge = AgentBridge(tmp_path / "lekora-command", adapter._bridge_run)
    await bridge.start()
    await gateway.start()

    def busy(agent):
        key = adapter._session_key_for(agent)
        return runner._is_session_running(key) or bool(adapter._background_tasks)

    made = SimpleNamespace(model=model, adapter=adapter, gateway=gateway, store=store, busy=busy, home=home,
                           command=install_command(bridge.folder))
    made.phone = Phone(made, await connect_phone(gateway, store))
    yield made
    made.phone.reader.cancel()
    await made.phone.ws.close()
    await gateway.stop()
    await bridge.stop()
    model.close()
    for path in process_ownership.homes:
        process_ownership.release(path)
    platform_registry.unregister(PLATFORM_NAME)


def terminal(world, *args):
    """A ``lekora`` command the model runs in Hermes' terminal."""
    return ("terminal", {"command": f"{world.command} {shlex.join(args)}"})


def command_answer(result):
    return answer_in(answer_in(result)["output"])


async def project_with(world, *agents):
    """The shed project, with each agent's current chat in it."""
    for agent in agents:
        await world.phone.say(agent, f"hello, {agent}")
    shed = (await world.phone.ask("projects.create",
                                  {"name": "Garden Shed", "goal": "a cedar shed before spring"}))["project"]
    for agent in agents:
        got = await world.phone.ask("projects.assign", {"profile_id": agent, "session_id": "current",
                                                        "project_id": shed["project_id"]})
        assert got.get("project_id") == shed["project_id"], got
    return shed["project_id"]


def session_vars(platform, chat_id, run):
    tokens = set_session_vars(platform=platform, chat_id=chat_id)
    try:
        return run()
    finally:
        clear_session_vars(tokens)


async def test_an_added_file_goes_to_another_agent_and_is_named_and_read(world):
    say = world.phone.say
    shed = await project_with(world, "default", "researcher")
    blob = bytes(range(256)) * 40
    plan = await world.phone.upload("plan.md", PLAN)
    photo = await world.phone.upload("site.bin", blob, "application/octet-stream")
    for file in (plan, photo):
        got = await world.phone.ask("projects.files.add", {"project_id": shed, "file_id": file["file_id"]})
        assert got["file"]["file_id"] == file["file_id"] and got["file"]["added"] is True, got
    got = await world.phone.ask("projects.get", {"project_id": shed})
    assert got["can_add_files"] is True
    assert sorted(f["name"] for f in got["files"]) == ["plan.md", "site.bin"]

    # Uploaded to `default`, sent to `researcher`: the words and the bytes reach the model.
    turn = await say("researcher", "what do you make of these?", files=[plan["file_id"], photo["file_id"]])
    assert "what do you make of these?" in turn.message
    assert "Cedar, 2x4 studs at 16 inches." in turn.message, turn.message
    # Hermes' own copy of the file. Hermes 1.x gives the agent a short name for it.
    cached = [p for p in world.home.rglob("*.bin") if p.is_file() and p.read_bytes() == blob]
    assert cached, "Hermes has its own copy of the file"
    assert any(str(p) in turn.message for p in cached), turn.message

    # What the model is told names the added files, in the system prompt only.
    assert turn.system.count(NOTE) == 1
    assert '"plan.md"' in turn.system and '"site.bin"' in turn.system and TOOL in turn.system
    assert MARK not in turn.message
    # Registered for the agent the plugin is in, and offered in its Lekora chat.
    turn = await say("default", "what's in the project?", calls=[
        (TOOL, {}), (TOOL, {"file": "plan.md"}), (TOOL, {"file": photo["file_id"]})])
    assert can_use(turn.requests[0], TOOL), sorted(offered(turn.requests[0]))
    assert turn.system.count(NOTE) == 1 and '"plan.md"' in turn.system
    listed, read, other = (answer_in(r) for r in turn.results)
    assert listed["success"] and listed["project"] == "Garden Shed", listed
    assert sorted(f["name"] for f in listed["files"]) == ["plan.md", "site.bin"], listed
    assert read["success"] and read["content"] == PLAN.decode(), read
    assert other["success"] and Path(other["path"]).read_bytes() == blob and "content" not in other, other

    # An agent without the plugin in its profile reads the same through the command, run by Hermes.
    turn = await say("researcher", "read the plan", calls=[terminal(world, "project-files", "plan.md")])
    assert not can_use(turn.requests[0], TOOL), "Hermes keeps a plugin's tools to its own agent"
    read = command_answer(turn.results[0])
    assert read["success"] and read["content"] == PLAN.decode(), read

    # Outside a Lekora chat it's neither offered nor usable.
    def names():
        return {d["function"]["name"] for d in
                get_tool_definitions(enabled_toolsets=["hermes-lekora"], quiet_mode=True,
                                     skip_tool_search_assembly=True)}

    assert TOOL in session_vars(PLATFORM_NAME, "default", names)
    for platform in ("telegram", "cli", ""):
        assert TOOL not in session_vars(platform, "default", names), platform
        refused = session_vars(platform, "default", lambda: json.loads(registry.dispatch(TOOL, {})))
        assert "only works in Lekora chats" in json.dumps(refused), (platform, refused)


async def test_a_document_is_read_by_the_other_agent_and_refused_outside_the_project(world):
    say = world.phone.say
    shed = await project_with(world, "default", "researcher")

    # One card made by each agent: the plugin's tool, and the command.
    turn = await say("default", "write the paint order",
                     calls=[("lekora_create_artifact",
                             {"title": "Paint order", "kind": "markdown", "content": "# Paint\nTwo tins of green"})])
    paint = answer_in(turn.results[0])
    assert paint["success"], paint
    turn = await say("researcher", "write the cut list", calls=[terminal(
        world, "artifact", "create", "--title", "Cut list", "--kind", "markdown", "--content", "Ten 2x4 studs")])
    cuts = command_answer(turn.results[0])
    assert cuts["success"], cuts

    got = await world.phone.ask("projects.get", {"project_id": shed})
    assert {(d["title"], d["profile_id"]) for d in got["documents"]} == {
        ("Paint order", "default"), ("Cut list", "researcher")}, got["documents"]

    # default lists and reads researcher's.
    turn = await say("default", "what did the others write?", calls=[(TOOL, {}), (TOOL, {"file": "Cut list"})])
    assert turn.system.count(NOTE) == 1 and '"Cut list"' in turn.system and '"Paint order"' in turn.system
    listed, read = (answer_in(r) for r in turn.results)
    assert {(d["title"], d["by"], d["yours"]) for d in listed["documents"]} == {
        ("Paint order", "default", True), ("Cut list", "researcher", False)}, listed
    assert read["success"] and read["content"] == "Ten 2x4 studs" and read["yours"] is False, read

    # researcher lists and reads default's.
    turn = await say("researcher", "and the paint?", calls=[
        terminal(world, "project-files"), terminal(world, "project-files", "Paint order")])
    listed, read = (command_answer(r) for r in turn.results)
    assert {d["title"] for d in listed["documents"]} == {"Paint order", "Cut list"}, listed
    assert read["success"] and read["content"] == "# Paint\nTwo tins of green" and read["yours"] is False, read

    # A new chat is in no project: refused by name and by id, and nothing of it is told.
    for agent in AGENTS:
        old = world.gateway.chats.current(agent)
        await world.adapter.deliver_to_agent(agent, "/new", f"new-{agent}")
        await until(lambda: world.gateway.chats.current(agent) not in (old, None) and not world.busy(agent))
    theirs = cuts["artifact_id"]
    turn = await say("default", "read the cut list", calls=[(TOOL, {}), (TOOL, {"file": theirs})])
    assert MARK not in turn.system and "Cut list" not in turn.system
    for result in turn.results:
        refused = answer_in(result)
        assert refused["success"] is False and "isn't in a project" in refused["error"], refused
        assert "Ten 2x4" not in result
    turn = await say("researcher", "read the paint order",
                     calls=[terminal(world, "project-files", paint["artifact_id"])])
    refused = command_answer(turn.results[0])
    assert refused["success"] is False and "isn't in a project" in refused["error"], refused
    assert "Two tins" not in turn.results[0]


async def test_every_agents_reply_streams(world, monkeypatch):
    """Hermes 1.x reads each agent's own streaming settings, which it loads after Lekora has started."""
    loaders = pytest.importorskip("gateway.run_config_loaders")
    if not hasattr(loaders, "streaming_config_for_source"):
        pytest.skip("this Hermes has one streaming setting for every agent")
    world.adapter.gateway_runner._profile_configs = {"researcher": GatewayConfig()}
    seen, real = {}, loaders.streaming_config_for_source

    def watched(runner, source):
        config = real(runner, source)
        seen[source.chat_id] = config.enabled_for(hermes_streaming.STREAMING_MARK)
        return config
    monkeypatch.setattr(loaders, "streaming_config_for_source", watched)
    for agent in AGENTS:
        await world.phone.say(agent, "hello")
    assert seen == {agent: True for agent in AGENTS}
    assert world.adapter.gateway_runner._profile_configs["researcher"].streaming.enabled_for(None) is False
