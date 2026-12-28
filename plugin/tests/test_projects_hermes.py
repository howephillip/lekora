"""Projects against real Hermes (docs/projects.md): its compression lineage, its board, and its real gateway
for what the model is told. Runs only where Hermes is installed, alone, in a throwaway Hermes home with a
fake model on this machine; no real model is ever called."""

import asyncio
import json
import os
from types import SimpleNamespace

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("runs a whole Hermes gateway: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.run")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from gateway.config import GatewayConfig, Platform, PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402
from gateway.run import GatewayRunner, _multiplex_profile_homes, _profile_runtime_scope  # noqa: E402
from gateway.runtime_ownership import process_ownership  # noqa: E402
from hermes_state import SessionDB  # noqa: E402

from lekora import hermes_streaming  # noqa: E402
from lekora.chat_sessions import ChatSessions  # noqa: E402
from lekora.gateway import Gateway  # noqa: E402
from lekora.hermes_adapter import PLATFORM_NAME, LekoraAdapter  # noqa: E402
from lekora.hermes_chats import HermesRecords  # noqa: E402
from lekora.kanban import HermesBoards  # noqa: E402
from lekora.projects import Projects  # noqa: E402
from test_heard_hermes import FakeModel, until  # noqa: E402  (Hermes has a `tests` of its own)

AGENTS = ["default", "researcher"]
NOTE = 'This chat is part of the user\'s project "Garden Shed". Its goal: a cedar shed before spring'
MARK = "part of the user's project"


def test_the_conversations_ids_across_compression(tmp_path):
    home = tmp_path / "hermes-home"
    home.mkdir()
    db = SessionDB(db_path=home / "state.db")

    def session(sid, parent=None, **model_config):
        db.create_session(sid, source="lekora", parent_session_id=parent, model_config=model_config or None)
        db.append_message(sid, "user", "hello")

    def compress(parent, child):
        db.publish_compression_child(parent_session_id=parent, child_session_id=child, source="lekora",
                                     messages=[{"role": "user", "content": "the story so far"}],
                                     require_compression_lease=False)

    session("first")
    compress("first", "second")
    compress("second", "third")
    session("branch", parent="third", _branched_from="third")
    session("helper", parent="third", _delegate_from="third")
    session("alone")
    records = HermesRecords(lambda pid: home)
    for any_of in ("first", "second", "third"):
        assert records.lineage("default", any_of) == ["first", "second", "third"], any_of
    assert records.lineage("default", "branch") == ["branch"], "a branch is its own chat"
    assert records.lineage("default", "helper") == ["helper"]
    assert records.lineage("default", "alone") == ["alone"]
    assert records.lineage("default", "not-there-yet") == ["not-there-yet"]
    db.close()


def test_tasks_on_hermes_own_board(tmp_path, monkeypatch, store):
    home = tmp_path / "hermes-home"
    home.mkdir()
    monkeypatch.setenv("HERMES_HOME", str(home))
    for name in ("HERMES_KANBAN_DB", "HERMES_KANBAN_BOARD", "HERMES_KANBAN_HOME"):
        monkeypatch.delenv(name, raising=False)
    boards = HermesBoards()

    def make(title):
        return boards.create("default", title=title, body=None, assignee="default", priority=0, parents=[],
                             triage=False, author="Sam")["id"]

    nails, roof, gone = make("Buy nails"), make("Pick a roof"), make("Forget me")
    projects = Projects(store, ChatSessions(store, lambda *a: {}, lambda pid: None), profiles=lambda: ["default"],
                        boards=boards)
    shed = projects.create({"name": "Garden Shed"})["project"]["project_id"]
    for task in (nails, roof, gone):
        projects.task({"project_id": shed, "board": "default", "task_id": task, "on": True})
    boards.move("default", nails, "done", "Two boxes")
    boards.move("default", roof, "blocked", "Metal or shingles?")
    boards.delete("default", gone, lambda *a: None)
    got = projects.get(shed)
    assert [(t["task_id"], t["status"], t.get("detail")) for t in got["tasks"]] == [
        (roof, "blocked", "Metal or shingles?"), (nails, "done", "Two boxes")]
    assert got["project"]["needs_you"] == 1 and got["project"]["tasks_done"] == 1
    boards.move("default", nails, "archived")
    assert [t["status"] for t in projects.get(shed)["tasks"]] == ["blocked", "done"], "a finished task put away"
    with pytest.raises(Exception) as err:
        projects.task({"project_id": shed, "board": "default", "task_id": gone, "on": True})
    assert err.value.code == "UNKNOWN_TASK"


class Chat:
    """One agent's chat, driven through Lekora's gateway into Hermes' real one."""

    def __init__(self, world, agent):
        self.world, self.agent, self.count = world, agent, 0

    @property
    def session(self):
        return self.world.adapter._current_session_for(self.agent)

    def busy(self):
        adapter = self.world.adapter
        key = adapter._session_key_for(self.agent)
        return adapter.gateway_runner._is_session_running(key) or bool(adapter._background_tasks)

    async def command(self, text):
        self.count += 1
        await self.world.adapter.deliver_to_agent(self.agent, text, f"{self.agent}-c{self.count}")
        await asyncio.sleep(0.2)
        await until(lambda: not self.busy())

    async def say(self, text):
        """Sends a message as the phone does; returns (the system prompt, the message) the model got."""
        self.count += 1
        turn = len(self.world.model.requests) + 1
        await self.world.gateway._run_dispatch(None, f"{self.agent}-{self.count}", self.agent, text)
        await until(lambda: len(self.world.model.requests) >= turn and not self.busy())
        messages = self.world.model.requests[-1]["messages"]
        system = "\n".join(json.dumps(m["content"]) if not isinstance(m["content"], str) else m["content"]
                           for m in messages if m["role"] == "system")
        return system, [m["content"] for m in messages if m["role"] == "user"][-1]

    def saved(self):
        with _profile_runtime_scope(self.world.adapter._profile_home(self.agent), hydrate_secrets=False):
            db = SessionDB()
            try:
                return json.dumps([m["content"] for m in db.get_messages(self.session)])
            finally:
                db.close()


@pytest.fixture
async def world(tmp_path, monkeypatch, store, fake_hermes_root):
    model, home = FakeModel(), tmp_path / "hermes-home"
    for folder in (home, home / "profiles" / "researcher"):
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "config.yaml").write_text(
            f"model:\n  provider: custom\n  base_url: {model.url}\n  default: fake\n  context_length: 128000\n"
            "agent:\n  api_max_retries: 1\n"
            # /new runs at once here; the app answers Hermes' "Confirm /new" itself, and only then it runs.
            "approvals:\n  destructive_slash_confirm: false\n"
            # Compression into a new conversation id, the case a project has to follow.
            "compression:\n  in_place: false\n  protect_last_n: 2\n  protect_first_n: 1\n")
        (folder / ".env").write_text("OPENAI_API_KEY=sk-fake\n")
    monkeypatch.setenv("HERMES_HOME", str(home))
    monkeypatch.setenv("HERMES_GATEWAY_LOCK_DIR", str(tmp_path / "locks"))
    monkeypatch.setattr("lekora.profiles.hermes_root", lambda: home)
    platform_registry.register(PlatformEntry(
        name=PLATFORM_NAME, label="Lekora", adapter_factory=LekoraAdapter, check_fn=lambda: True,
        trusted_inbound=True, display_overrides={"streaming": hermes_streaming.STREAMING_MARK, "tool_progress": "off"}))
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

    gateway = Gateway(store, adapter.deliver_to_agent, lambda: [{"profile_id": a, "name": a} for a in AGENTS])
    chats = ChatSessions(store, adapter._chat_sessions_for, adapter._current_session_for,
                         records=adapter._chat_records(), profiles=lambda: AGENTS)
    gateway.chats = chats
    store.session_tagger = chats.current
    gateway.projects = Projects(store, chats, profiles=lambda: AGENTS, starts_fresh=adapter._starts_fresh)
    adapter._service = SimpleNamespace(
        gateway=gateway, take_transcript=nothing,
        prompts=SimpleNamespace(silent_reply=lambda *a: False, turn_ended=nothing))
    hermes_streaming.install(runner)
    assert adapter._router.sync(AGENTS)
    yield SimpleNamespace(model=model, adapter=adapter, gateway=gateway, projects=gateway.projects, store=store)
    model.close()
    for path in process_ownership.homes:
        process_ownership.release(path)
    platform_registry.unregister(PLATFORM_NAME)


@pytest.mark.parametrize("used", [True, False], ids=["agent-has-chatted", "agent-never-used"])
@pytest.mark.parametrize("agent", AGENTS)
async def test_new_chat_in_this_project(world, agent, used):
    """The phone's steps: /new, wait for chats.list to show another `current`, assign "current"."""
    chat, projects = Chat(world, agent), world.projects
    chats = world.gateway.chats
    if used:
        await chat.say("something from before")
    shed = projects.create({"name": "Garden Shed", "goal": "a cedar shed before spring"})["project"]["project_id"]
    old = chats.list(agent)["current"]
    assert bool(old) == used
    await world.gateway._run_dispatch(None, f"{agent}-new", agent, "/new")

    deadline = asyncio.get_running_loop().time() + 6
    while chats.list(agent)["current"] in (old, None):
        assert asyncio.get_running_loop().time() < deadline, "`current` never changed"
        await asyncio.sleep(0.05)
    new = chats.list(agent)["current"]
    with _profile_runtime_scope(world.adapter._profile_home(agent), hydrate_secrets=False):
        db = SessionDB()
        try:
            print(f"\nrow for the new chat before any message ({agent}, used={used}): {db.get_session(new) is not None}")
        finally:
            db.close()
    assigned = projects.assign({"profile_id": agent, "session_id": "current", "project_id": shed})
    assert assigned == {"profile_id": agent, "session_id": new, "project_id": shed}
    assert projects.get(shed)["project"]["chats"] == [{"profile_id": agent, "session_id": new}]
    system, message = await chat.say("the first message")
    assert system.count(NOTE) == 1 and MARK not in message
    assert chat.session == new, "the first message stayed in the chat that was put in the project"
    assert [c["session_id"] for c in projects.get(shed)["chats"]] == [new]


@pytest.mark.parametrize("agent", AGENTS)
async def test_the_model_is_told_in_a_projects_chats_and_nowhere_else(world, agent):
    chat, projects = Chat(world, agent), world.projects
    words = "Here is a long enough message about the shed. " * 150  # long, so compressing helps

    system, _ = await chat.say("one " + words)
    assert MARK not in system
    shed = projects.create({"name": "Garden Shed", "goal": "a cedar shed before spring"})["project"]["project_id"]
    system, _ = await chat.say("two " + words)
    assert MARK not in system, "a project with no chats in it"

    def put(project=shed, session="current"):
        return projects.assign({"profile_id": agent, "session_id": session, "project_id": project})

    first = put()["session_id"]
    system, message = await chat.say("three " + words)
    assert system.count(NOTE) == 1
    assert message.startswith("three ") and MARK not in message and MARK not in chat.saved()

    for n in ("four ", "five "):
        await chat.say(n + words)
    await chat.command("/compress")
    assert chat.session != first, "Hermes moved the chat to a new conversation"
    system, _ = await chat.say("six " + words)
    assert system.count(NOTE) == 1, "told after the move"
    assert [(r["session_id"], first in r["earlier"]) for r in world.store.project_chats()] == [(chat.session, True)]
    shortened = chat.session
    assert projects.get(shed)["project"]["chats"] == [{"profile_id": agent, "session_id": shortened}]

    other = "researcher" if agent == "default" else "default"
    system, _ = await Chat(world, other).say("hello from the other agent")
    assert MARK not in system

    await chat.command("/new")
    system, _ = await chat.say("a fresh chat")
    assert MARK not in system, "a new chat is in no project"
    await chat.command(f"/resume {shortened}")
    assert chat.session == shortened
    system, _ = await chat.say("back again")
    assert system.count(NOTE) == 1

    key = world.adapter._session_key_for(agent)
    world.adapter.gateway_runner.session_store.suspend_session(key)  # what /stop does
    assert world.adapter._starts_fresh(agent)
    system, _ = await chat.say("after stopping")
    assert chat.session != shortened and MARK not in system

    await chat.command(f"/resume {shortened}")
    put(None, shortened)
    system, _ = await chat.say("taken out")
    assert MARK not in system
    put(session=shortened)
    system, _ = await chat.say("put back")
    assert system.count(NOTE) == 1
    projects.delete({"project_id": shed})
    system, _ = await chat.say("deleted")
    assert MARK not in system
