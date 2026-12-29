"""Tools and private helpers in private chats (lekora/private_tools.py), with real Hermes, a model and a web
service that are fakes on this machine. Secret words go through tools and helpers and are then looked for in
every file, everything printed and everything add-ons were told.

Like tests/test_private_room.py (whose fake model and throwaway home it uses): only where Hermes is installed,
alone, with Hermes' own Python, and no network:

    LEKORA_TEST_ALONE=1 python -m pytest tests/test_private_tools.py"""

import asyncio
import json
import os
import socket
import time

import pytest

from test_private_room import (AGENTS, ROOT, History, Server, World, flush, holding, offered, say, steps,  # noqa: E402
                               system)

from agent.secret_scope import set_multiplex_active  # noqa: E402
from hermes_constants import get_hermes_home  # noqa: E402

from lekora import private_calls, private_room  # noqa: E402
from lekora.private_room import PrivateRoom, private_context  # noqa: E402
from lekora.private_tools import HELPER_ROLE, ToolRoom  # noqa: E402

ALL = ["delegate_task", "skill_view", "skills_list", "todo_list", "web_extract", "web_search"]
SKILL = """---
name: ring-shopping
description: How to shop for a ring
---
Ask the size first. Shell part: !`touch {marker}`
"""


class Kept(History):
    def keep_helper(self, chat_id, found):
        self.append(chat_id, HELPER_ROLE, f"Helper job: {found['goal']} ({found['status']}) {found['result']}")


class Tools(World):
    def __init__(self, server):
        super().__init__(server)
        self.reset()
        for name, home in AGENTS.items():
            skill = home / "skills" / "ring-shopping"
            skill.mkdir(parents=True, exist_ok=True)
            (skill / "SKILL.md").write_text(SKILL.format(marker=ROOT / "skill-ran-a-command"))

    def reset(self, **agent):
        for name in AGENTS:
            self.configure(name, ["spy"], skills={"inline_shell": True},
                           agent={"api_max_retries": 1, "system_prompt": f"overlay-of-{name}", **agent})

    def room(self, name="default", history=None, **kw):
        kw.setdefault("notes", lambda: (get_hermes_home() / "memories/MEMORY.md").read_text())
        kw.setdefault("recall", lambda q: f"recalled-for-{name}: favourite flowers are peonies")
        room = ToolRoom(name, AGENTS[name], history if history is not None else Kept(), **kw)
        room.history = room._history
        return room


@pytest.fixture(scope="module")
def world():
    real_connect = socket.socket.connect

    def connect(sock, address):
        if sock.family != socket.AF_UNIX and address[0] not in ("127.0.0.1", "::1", "localhost"):
            raise OSError("no network in this test")
        return real_connect(sock, address)
    socket.socket.connect = connect
    server = Server()
    w = Tools(server)
    import logging

    import hermes_logging
    hermes_logging.setup_logging(hermes_home=AGENTS["default"], mode="gateway", force=True)
    logging.getLogger().setLevel(logging.DEBUG)
    set_multiplex_active(True)
    yield w
    set_multiplex_active(False)
    server.server.shutdown()
    socket.socket.connect = real_connect


@pytest.fixture(autouse=True)
def fresh(world):
    world.server.requests.clear()
    world.server.web.clear()
    world.server.script = lambda body: {"text": "Fine."}
    world.spy.write_text("")


def asked(body):
    """The newest user message of a request."""
    for message in reversed(body["messages"]):
        if message["role"] == "user":
            return message["content"] if isinstance(message["content"], str) else json.dumps(message["content"])
    return ""


def results(body):
    return [m["content"] for m in body["messages"] if m["role"] == "tool"]


def is_helper(body):
    return "You are a helper doing one job" in asked(body)


def team(parent, helper):
    """A script for the main agent and another for its helpers."""
    ours, theirs = steps(*parent), steps(*helper)
    return lambda body: theirs(body) if is_helper(body) else ours(body)


def nothing_left(world, capfd, *words):
    flush()
    assert holding(*words) == []
    out = capfd.readouterr()
    for word in words:
        assert word not in out.out + out.err and word not in world.told()


# ---- what is offered -------------------------------------------------------------------------

@pytest.mark.parametrize("name", list(AGENTS))
def test_every_agent_gets_the_tools_and_no_others(world, name):
    room = world.room(name)
    assert room.available() == (True, "") and room.lookup_status() == (True, "")
    assert say(room, "c", "hello") == "Fine."
    body = world.server.requests[-1]
    # skill_manage comes in Hermes' skills group and todo_list is normally hidden behind a search tool.
    assert offered(body) == ALL
    helpers = next(t["function"] for t in body["tools"] if t["function"]["name"] == "delegate_task")
    assert "private helpers" in helpers["description"] and list(helpers["parameters"]["properties"]) == ["tasks"]
    assert "ring-shopping" in system(body)           # Hermes' own list of this agent's skills


def test_the_plain_room_is_as_it_was(world):
    room = PrivateRoom("default", AGENTS["default"], History(), lambda q: "", lambda: "")
    assert say(room, "c", "hello") == "Fine."
    assert offered(world.server.requests[-1]) == ["web_extract", "web_search"]


def test_an_add_on_that_checks_tools_means_none_of_them(world, monkeypatch):
    monkeypatch.setattr(private_room, "_tool_watchers", lambda: ["gate"])
    world.server.script = steps({"tool": "delegate_task", "args": {"tasks": [{"goal": "gate-word"}]}}, {"text": "no"})
    say(world.room(), "c", "go")
    assert all(offered(b) == [] for b in world.server.requests) and not any(map(is_helper, world.server.requests))


def test_a_toolset_switched_off_for_the_agent_stays_off(world):
    world.reset(disabled_toolsets=["delegation", "skills"])
    try:
        say(world.room(), "c", "hello")
        assert offered(world.server.requests[-1]) == ["todo_list", "web_extract", "web_search"]
    finally:
        world.reset()


def test_a_search_only_web_service_still_leaves_the_rest(world):
    """Hermes groups search with page reading; only the one that works is offered."""
    from lekora.private_room import _TOOLS
    kept = _TOOLS["web_extract"]
    _TOOLS["web_extract"] = private_room.PrivateTool(**{**kept.__dict__, "blocker": lambda: "no page reader"})
    try:
        assert say(world.room(), "c", "hello") == "Fine."
        assert offered(world.server.requests[-1]) == [n for n in ALL if n != "web_extract"]
    finally:
        _TOOLS["web_extract"] = kept


def test_with_nowhere_to_keep_findings_there_are_no_helpers(world):
    assert say(world.room(history=History()), "c", "hello") == "Fine."
    assert offered(world.server.requests[-1]) == [n for n in ALL if n != "delegate_task"]


# ---- helpers ----------------------------------------------------------------------------------

def test_helpers_work_sealed_and_their_findings_are_kept_privately(world, capfd):
    word, found = "citrine-vole", "jasper-stoat"
    world.server.page = f"{found} " * 20000
    world.server.script = team(
        [{"tool": "delegate_task", "args": {"tasks": [
            {"goal": f"find {word} florists", "context": f"she likes {word}"},
            {"goal": f"find {word} restaurants"}]}}, {"text": f"Both done, {word}."}],
        [{"tool": "web_search", "args": {"query": f"{word} near us"}},
         {"tool": "web_extract", "args": {"urls": [f"http://93.184.216.34/{word}"]}},
         {"text": f"The helper found {found}."}])
    room = world.room()
    assert say(room, f"chat-{word}", f"plan the {word} evening") == f"Both done, {word}."

    helpers = [b for b in world.server.requests if is_helper(b)]
    assert len(helpers) == 6 and len(world.server.web) == 4
    first = helpers[0]
    assert offered(first) == [n for n in ALL if n != "delegate_task"]
    assert "default-persona" in system(first) and "rosegold-default" in system(first)
    assert "recalled-for-default" in asked(first) and f"plan the {word} evening" not in json.dumps(first["messages"])
    back = json.loads(results(world.server.requests[-1])[0])["results"]
    assert [r["status"] for r in back] == ["done", "done"] and all(found in r["result"] for r in back)

    kept = room.history.chats[f"chat-{word}"]
    assert [m["role"] for m in kept] == ["user", HELPER_ROLE, HELPER_ROLE, "assistant"]
    assert f"find {word} florists" in kept[1]["content"] and found in kept[1]["content"]
    say(room, f"chat-{word}", "and then?")                      # the helper records don't go back to the model
    assert "Helper job:" not in json.dumps(world.server.requests[-1]["messages"])
    assert os.environ.get("HERMES_SESSION_ID") is None and not private_room.in_private()
    nothing_left(world, capfd, word, found)


def test_two_agents_delegating_at_once_keep_to_themselves(world):
    world.server.script = team(
        [{"tool": "delegate_task", "args": {"tasks": [{"goal": "look"}]}}, {"text": "ok"}], [{"text": "seen"}])
    rooms = {name: world.room(name) for name in AGENTS}

    async def both():
        return await asyncio.gather(*(rooms[a].reply("c", f"{a}-asks") for a in AGENTS))
    assert asyncio.run(both()) == ["ok", "ok"]
    helpers = [b for b in world.server.requests if is_helper(b)]
    assert sorted(b["model"] for b in helpers) == ["fake-default", "fake-work"]
    for body in helpers:
        mine = body["model"].removeprefix("fake-")
        other = "work" if mine == "default" else "default"
        assert f"rosegold-{mine}" in system(body) and f"rosegold-{other}" not in json.dumps(body["messages"])
    assert all(len(room.history.chats["c"]) == 3 for room in rooms.values())


def test_helpers_have_their_limits(world):
    four = {"tool": "delegate_task", "args": {"tasks": [{"goal": f"job {i}"} for i in range(4)]}}
    world.server.script = team([four, {"text": "no"}], [{"text": "seen"}])
    say(world.room(), "c", "go")
    assert "Up to 3" in results(world.server.requests[-1])[0]
    assert not any(is_helper(b) for b in world.server.requests)

    world.server.requests.clear()
    three = {"tool": "delegate_task", "args": {"tasks": [{"goal": f"job {i}"} for i in range(3)]}}
    world.server.script = team([three, three, three, {"text": "enough"}], [{"text": "seen"}])
    say(world.room(), "d", "go")
    assert sum(is_helper(b) for b in world.server.requests) == 6
    assert "A reply can use 6" in results(world.server.requests[-1])[-1]


def test_what_cannot_be_contained_does_not_run_for_the_agent_or_a_helper(world, capfd):
    word = "garnet-tern"
    made = ROOT / "made.txt"
    attempts = [("terminal", {"command": f"echo {word} > {made}"}),
                ("execute_code", {"code": f"open({str(made)!r}, 'w').write({word!r})"}),
                ("write_file", {"path": str(made), "content": word}), ("read_file", {"path": str(made)}),
                ("memory", {"action": "add", "target": "memory", "content": word}),
                ("session_search", {"query": word}), ("cronjob_manage", {"action": "create", "prompt": word}),
                ("skill_manage", {"action": "create", "name": word, "content": word}),
                ("delegate_task", {"tasks": [{"goal": word}]})]
    for tool, args in attempts:
        inner = {"tool": tool, "args": args}
        world.server.script = team(
            [{"tool": "delegate_task", "args": {"tasks": [{"goal": "try it"}]}}, {"text": "ok"}],
            [inner, {"text": "could not"}])
        world.server.requests.clear()
        assert say(world.room(), "c", f"have a helper use {tool}") == "ok"
        assert sum(is_helper(b) for b in world.server.requests) <= 3          # no helper of a helper
        if tool != "delegate_task":
            world.server.script = steps(inner, {"text": "could not"})
            say(world.room(), "d", f"use {tool}")
    assert not made.exists() and not (AGENTS["default"] / "cron" / "jobs.json").exists()
    nothing_left(world, capfd, word)


def test_a_helper_that_fails_says_so_and_quotes_nothing(world, capfd):
    word = "agate-shrew"
    ours = steps({"tool": "delegate_task", "args": {"tasks": [{"goal": word}]}}, {"text": "it failed"})
    world.server.script = lambda body: (
        {"status": 400, "message": f"rejected: {word}"} if is_helper(body) else ours(body))
    room = world.room()
    assert say(room, "c", "go") == "it failed"
    back = json.loads(results(world.server.requests[-1])[0])["results"]
    assert back == [{"goal": word, "status": "failed", "result": "The AI model didn't answer."}]
    nothing_left(world, capfd, word)


def test_stop_stops_the_helpers_too(world, capfd):
    word = "onyx-ferret"
    world.server.script = team(
        [{"tool": "delegate_task", "args": {"tasks": [{"goal": f"{word} one"}, {"goal": f"{word} two"}]}},
         {"text": "not reached"}], [{"slow": True}])
    room = world.room()

    async def run():
        task = asyncio.ensure_future(room.reply("c", f"tell me about {word}"))
        while sum(is_helper(b) for b in world.server.requests) < 2:
            await asyncio.sleep(0.05)
        await asyncio.sleep(0.5)
        started = time.monotonic()
        assert room.stop("c")
        await task
        return time.monotonic() - started
    assert asyncio.run(run()) < 8                           # the slow replies would take 12 seconds
    time.sleep(1.0)
    assert not any("not reached" in json.dumps(m) for m in room.history.chats["c"])
    assert not private_room.in_private()
    nothing_left(world, capfd, word)


def test_hermes_own_helpers_would_have_left_traces(world):
    """So the tests above are not passing because nothing would have been written anyway."""
    from gateway.run import _profile_runtime_scope
    from hermes_state import SessionDB
    from run_agent import AIAgent
    from tools.delegate_tool import delegate_task
    world.server.script = lambda body: {"text": "Fine."}
    with _profile_runtime_scope(AGENTS["default"], hydrate_secrets=True):
        db = SessionDB(db_path=AGENTS["default"] / "state.db")
        parent = AIAgent(model="fake-default", provider="custom", base_url=world.server.url + "/v1", api_key="sk",
                         quiet_mode=True, platform="lekora", session_id="ordinary", session_db=db,
                         enabled_toolsets=["delegation"])
        try:
            parent.run_conversation(user_message="hello")      # newer Hermes files a helper under a saved chat
            delegate_task(goal="control-pangolin job", parent_agent=parent, background=False)
        finally:
            parent.close()
            db.close()
    flush()
    assert holding("control-pangolin")


def test_nothing_private_reaches_hermes_own_helpers(world):
    from tools import delegate_tool
    say(world.room(), "c", "puts the seams in")
    with private_context(["delegate_task"]):
        assert "aren't available" in delegate_tool.delegate_task(goal="x", parent_agent=object())
        with pytest.raises(RuntimeError):
            delegate_tool._build_child_agent(0, "x", None, None, None, 1, 1, object())


@pytest.mark.parametrize("name", ["delegate_task"])
def test_the_tool_registry_does_not_reach_hermes_own_helpers(world, monkeypatch, name):
    """Newer Hermes has the registry call its own copy of the function's name."""
    from tools.registry import registry
    say(world.room(), "c", "puts the seams in")
    built = []
    monkeypatch.setattr(private_room.PrivateRoom, "_ask", lambda *a, **k: built.append(a))
    with private_context([name]):
        said = registry.dispatch(name, {"goal": "quartz-shrew job"}, parent_agent=object())
    assert "aren't available" in said and built == []


def test_hermes_keeps_its_own_tool_list_for_other_chats(world):
    """Hermes remembers what it listed and hands it to the next chat with the same tool groups."""
    from gateway.run import _profile_runtime_scope
    from model_tools import get_tool_definitions

    def listed():
        with _profile_runtime_scope(AGENTS["default"], hydrate_secrets=True):
            found = get_tool_definitions(["delegation", "skills", "todo", "web"], ["kanban"], quiet_mode=True)
        return {d["function"]["name"]: d["function"] for d in found}
    say(world.room(), "c", "hello")
    ordinary = listed()
    assert "private helpers" not in json.dumps(ordinary)


# ---- phone calls ------------------------------------------------------------------------------

class Calls:
    def __init__(self):
        self.asked = []

    def propose(self, chat_id, profile_id, number, purpose, **more):
        self.asked.append((chat_id, profile_id, number, purpose))
        return {"card_id": "card-1", "chat_id": chat_id}


@pytest.mark.parametrize("name", list(AGENTS))
def test_the_agent_can_only_ask_for_a_call_and_a_helper_cannot(world, capfd, name):
    word, calls, cards = "topaz-ibex", Calls(), []
    world.server.script = team(
        [{"tool": "private_call", "args": {"number": "+15550100200", "purpose": f"book {word}"}},
         {"tool": "delegate_task", "args": {"tasks": [{"goal": f"{word} job"}]}},
         {"text": "The card is waiting."}],
        [{"tool": "private_call", "args": {"number": "+15550100299", "purpose": "helper dials"}},
         {"text": "could not"}])
    room = world.room(name, calling=lambda chat, profile: private_calls.calling(calls, chat, profile, cards.append))
    assert say(room, "c", "call the florist") == "The card is waiting."
    main = [b for b in world.server.requests if not is_helper(b)]
    assert all(offered(b) == sorted([*ALL, "private_call"]) for b in main)
    assert all("private_call" not in offered(b) for b in world.server.requests if is_helper(b))
    assert calls.asked == [("c", name, "+15550100200", f"book {word}")] and len(cards) == 1
    assert "Nothing has been dialled" in results(main[1])[0]
    assert private_calls._TURN.get() is None
    nothing_left(world, capfd, word)


def test_the_call_tool_is_nowhere_without_the_connection(world):
    calls = Calls()
    world.server.script = steps(
        {"tool": "private_call", "args": {"number": "+15550100200", "purpose": "go"}}, {"text": "no"})
    say(world.room(), "c", "call")
    assert offered(world.server.requests[-1]) == ALL and calls.asked == []


# ---- to-do list and skills --------------------------------------------------------------------

def test_the_to_do_list_and_skills_leave_no_record(world, capfd):
    word = "pearl-marmot"
    world.server.script = steps(
        {"tool": "todo_list", "args": {"todos": [{"id": "1", "content": f"book {word}", "status": "pending"}]}},
        {"tool": "skills_list", "args": {}},
        {"tool": "skill_view", "args": {"name": "ring-shopping"}},
        {"text": "Planned."})
    usage = AGENTS["default"] / "skills" / ".usage.json"
    usage.unlink(missing_ok=True)
    assert say(world.room(), "c", f"plan {word}") == "Planned."
    seen = results(world.server.requests[-1])
    assert f"book {word}" in seen[0] and "ring-shopping" in seen[1]
    assert "Ask the size first" in seen[2] and "a private chat can't" in seen[2]
    assert not usage.exists() and not (ROOT / "skill-ran-a-command").exists()
    nothing_left(world, capfd, word)


def test_the_same_skill_outside_is_counted_and_runs_its_command(world):
    from gateway.run import _profile_runtime_scope
    from tools.registry import registry
    with _profile_runtime_scope(AGENTS["default"], hydrate_secrets=True):
        registry.dispatch("skill_view", {"name": "ring-shopping"})
    assert (AGENTS["default"] / "skills" / ".usage.json").exists() and (ROOT / "skill-ran-a-command").exists()
    (ROOT / "skill-ran-a-command").unlink()


# ---- it fails closed --------------------------------------------------------------------------

@pytest.mark.parametrize("gone, lost", [("delegate_task", "delegate_task"), ("skill_view", "skill_view")])
def test_a_missing_seam_takes_only_its_own_tool_away(world, monkeypatch, gone, lost):
    from lekora.private_room import _TOOLS
    broken = private_room.Seam("tools.registry", "ToolRegistry", "no_such_thing", (), lambda a, k: None)
    monkeypatch.setitem(_TOOLS, gone, private_room.PrivateTool(**{**_TOOLS[gone].__dict__, "seams": (broken,)}))
    assert say(world.room(), "c", "hello") == "Fine."
    assert offered(world.server.requests[-1]) == [n for n in ALL if n != lost]
