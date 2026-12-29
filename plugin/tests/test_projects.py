"""Projects (docs/projects.md, protocol §33): every message and error, over a stand-in Hermes."""

import asyncio
import json
import threading
import time
from datetime import datetime, timedelta, timezone

import pytest

from lekora.chat_sessions import ChatSessions
from lekora.continuity import MemoryRecords
from lekora.plugin import LekoraConfig, LekoraService
from lekora.projects import DEFAULT_ICON, Projects, renote
from lekora.voice_replies import CALL_NOTE
from tests.test_files import ask, fgw, file_store, phone, upload  # noqa: F401  (fixtures)
from tests.test_gateway import PROFILES, recv
from tests.test_kanban import FakeBoards

AGENTS = [p["profile_id"] for p in PROFILES]  # "assistant", "coder"
SHED = "\U0001F6E0"
NOTE = 'This chat is part of the user\'s project "Garden Shed". Its goal: a cedar shed before spring'


def chat(records, profile, sid, title, *, ago=600, lines=("hello", "hi there")):
    now = time.time()
    records.add(profile, sid, "lekora", title, [("user" if i % 2 == 0 else "assistant", text, now - ago + i, i % 2 == 0)
                                                for i, text in enumerate(lines)])


class World:
    """A gateway with past chats, a board and projects, as LekoraService sets them up."""

    def __init__(self, gw, store):
        self.gw, self.store = gw, store
        self.records, self.boards, self.fresh = MemoryRecords(), FakeBoards(), set()
        chat(self.records, "coder", "c-shed", "Lumber prices")
        chat(self.records, "coder", "c-paint", "Which paint?", ago=900)
        chat(self.records, "coder", "c-now", "Today", ago=60)
        chat(self.records, "assistant", "a-permit", "Permit rules", ago=300)
        self.records.current_ids.update(coder="c-now", assistant="a-permit")
        gw.chats = ChatSessions(store, self.records.lekora_sessions, self.records.current,
                                records=self.records, profiles=lambda: AGENTS)
        store.session_tagger = gw.chats.current
        self.repinned: list[tuple] = []
        gw.projects = Projects(store, gw.chats, profiles=lambda: AGENTS, boards=self.boards,
                               changed=gw.publish_projects_changed, starts_fresh=lambda pid: pid in self.fresh,
                               repin=lambda pid, sid, note: self.repinned.append((pid, sid, note)),
                               path_of=gw.files.path_of)
        self.ws = None

    async def ask(self, type_, data=None):
        """One request and its answer (skipping what's pushed meanwhile)."""
        if self.ws is None:
            self.ws = await phone(self.gw, self.store)
        got = await ask(self.ws, self.store, type_, data or {}, profile=None)
        while got["type"] not in (type_ + ".result", "error"):
            got = await recv(self.ws)
        return got["data"]

    async def project(self, name="Garden Shed", goal="a cedar shed before spring", **more):
        return (await self.ask("projects.create", {"name": name, "goal": goal, **more}))["project"]

    async def put(self, project, profile, session):
        return await self.ask("projects.assign", {"profile_id": profile, "session_id": session,
                                                  "project_id": project and project["project_id"]})

    async def get(self, project):
        return await self.ask("projects.get", {"project_id": project["project_id"]})

    def task(self, title, status="todo", assignee="coder", **more):
        card = self.boards.create("default", title=title, body=None, assignee=assignee, priority=0, parents=[],
                                  triage=False, author="Sam")
        self.boards.tasks_[card["id"]].update(status=status, **more)
        return card["id"]

    async def say(self, profile, text, **data):
        """A message as the phone sends it; returns what Hermes was given: (text, instructions)."""
        if self.ws is None:
            self.ws = await phone(self.gw, self.store)
        before = len(self.gw.received)
        await ask(self.ws, self.store, "chat.send", {"text": text, **data}, profile=profile,
                  msg_id=f"m{time.monotonic()}")
        for _ in range(200):
            if len(self.gw.received) > before:
                return self.gw.received[-1][1], self.gw.received[-1][3]
            await asyncio.sleep(0.01)
        raise AssertionError("Hermes never got it")

    async def pushed(self, type_="projects.changed", within=0.5):
        try:
            while True:
                got = await recv(self.ws, within)
                if got["type"] == type_:
                    return got
        except asyncio.TimeoutError:
            return None


@pytest.fixture
async def world(fgw, store):
    made = World(fgw, store)
    yield made
    if made.ws is not None:
        await made.ws.close()


async def test_making_changing_and_deleting_projects(world, store, clock):
    assert await world.ask("projects.list") == {"projects": []}
    shed = await world.project(icon=SHED)
    assert shed == {
        "instance_id": store.instance_id, "profile_id": "default", "project_id": shed["project_id"],
        "name": "Garden Shed", "icon": SHED, "goal": "a cedar shed before spring",
        "created_at": int(clock().timestamp()), "updated_at": int(clock().timestamp()),
        "agents": [], "chats": [], "tasks_done": 0, "tasks_total": 0, "needs_you": 0, "working": 0}
    clock.advance(minutes=1)
    trip = (await world.ask("projects.create", {"name": "  Japan \n Trip "}))["project"]
    assert (trip["name"], trip["icon"], trip["goal"]) == ("Japan Trip", DEFAULT_ICON, "")
    assert [p["name"] for p in (await world.ask("projects.list"))["projects"]] == ["Japan Trip", "Garden Shed"]

    clock.advance(minutes=1)
    changed = (await world.ask("projects.update", {"project_id": shed["project_id"], "name": "Shed", "goal": ""}))["project"]
    assert (changed["name"], changed["goal"], changed["icon"]) == ("Shed", "", SHED), "only what was sent changes"
    assert [p["name"] for p in (await world.ask("projects.list"))["projects"]] == ["Shed", "Japan Trip"], "changed last first"

    assert await world.ask("projects.delete", {"project_id": trip["project_id"]}) == {"project_id": trip["project_id"]}
    assert [p["name"] for p in (await world.ask("projects.list"))["projects"]] == ["Shed"]


async def test_every_error(world, fgw, monkeypatch):
    shed = await world.project()

    async def code(type_, data):
        return (await world.ask(type_, data)).get("code")

    pid = shed["project_id"]
    for type_ in ("projects.get", "projects.update", "projects.delete", "projects.task"):
        assert await code(type_, {"project_id": "p_nope"}) == "UNKNOWN_PROJECT", type_
    assert await code("projects.assign", {"profile_id": "coder", "session_id": "c-shed", "project_id": "p_nope"}) \
        == "UNKNOWN_PROJECT"
    assign = {"profile_id": "coder", "session_id": "c-shed", "project_id": pid}
    assert await code("projects.assign", {**assign, "session_id": "a-permit"}) == "UNKNOWN_CHAT", "another agent's"
    assert await code("projects.assign", {**assign, "session_id": ""}) == "UNKNOWN_CHAT"
    assert await code("projects.assign", {**assign, "session_id": "a-permit", "project_id": None}) == "UNKNOWN_CHAT"
    assert await code("projects.assign", {**assign, "profile_id": "nobody"}) == "UNKNOWN_PROFILE"
    assert await code("projects.assign", {**assign, "profile_id": "g.group"}) == "UNKNOWN_PROFILE"
    del world.records.current_ids["assistant"]
    assert await code("projects.assign", {**assign, "profile_id": "assistant", "session_id": "current"}) == "UNKNOWN_CHAT"
    assert await code("projects.create", {"name": "X", "chat": {"profile_id": "nobody", "session_id": "c-shed"}}) \
        == "UNKNOWN_PROFILE"
    assert await code("projects.create", {"name": "X", "chat": {"profile_id": "coder", "session_id": "gone"}}) \
        == "UNKNOWN_CHAT"
    assert await code("projects.create", {"name": "X", "chat": "c-shed"}) == "INVALID_REQUEST"
    for bad in ({}, {"name": "   "}, {"name": "x" * 61}, {"name": 4}, {"name": "ok", "goal": "g" * 201},
                {"name": "ok", "goal": 3}):
        assert await code("projects.create", bad) == "INVALID_REQUEST", bad
    assert await code("projects.update", {"project_id": pid, "name": " "}) == "INVALID_REQUEST"
    assert await code("projects.update", {"project_id": pid, "goal": "g" * 201}) == "INVALID_REQUEST"
    assert (await world.ask("projects.create", {"name": "x" * 60, "goal": "g" * 200}))["project"]["name"] == "x" * 60
    assert len((await world.ask("projects.list"))["projects"]) == 2, "nothing was made by a refused request"

    task = world.task("Buy nails")
    assert await code("projects.task", {"project_id": pid, "board": "default", "task_id": "t_99", "on": True}) == "UNKNOWN_TASK"
    assert await code("projects.task", {"project_id": pid, "board": "nope", "task_id": task, "on": True}) == "UNKNOWN_TASK"
    assert await code("projects.task", {"project_id": pid, "board": "default", "task_id": "", "on": True}) == "UNKNOWN_TASK"
    assert await code("projects.task", {"project_id": pid, "board": "default", "task_id": task}) == "INVALID_REQUEST"
    fgw.projects.boards = None
    assert await code("projects.task", {"project_id": pid, "board": "default", "task_id": task, "on": True}) == "UNAVAILABLE"
    fgw.projects.boards = world.boards

    for n in range(98):
        world.store.add_project(f"p_{n}", "default", f"n{n}", DEFAULT_ICON, "")
    assert await code("projects.create", {"name": "One too many"}) == "INVALID_REQUEST"

    monkeypatch.setattr(fgw.projects, "list", lambda: 1 / 0)
    assert await code("projects.list", {}) == "UNAVAILABLE"
    fgw.projects = None
    assert await code("projects.list", {}) == "UNAVAILABLE"


async def test_chats_go_in_move_and_come_out(world):
    shed, trip = await world.project(), await world.project("Japan Trip", "")
    assert await world.put(shed, "coder", "c-shed") == {
        "profile_id": "coder", "session_id": "c-shed", "project_id": shed["project_id"]}
    await world.put(shed, "coder", "c-paint")
    await world.put(shed, "assistant", "a-permit")
    got = await world.get(shed)
    assert [c["session_id"] for c in got["chats"]] == ["a-permit", "c-shed", "c-paint"], "newest first"
    assert got["chats"][1]["title"] == "Lumber prices" and got["chats"][1]["profile_id"] == "coder"
    assert got["project"]["agents"] == ["assistant", "coder"]
    assert {"profile_id": "coder", "session_id": "c-shed"} in got["project"]["chats"]

    await world.put(trip, "coder", "c-shed")  # a chat is in one project at most
    assert [c["session_id"] for c in (await world.get(shed))["chats"]] == ["a-permit", "c-paint"]
    assert [c["session_id"] for c in (await world.get(trip))["chats"]] == ["c-shed"]

    assert (await world.put(None, "coder", "c-shed"))["project_id"] is None
    assert (await world.get(trip))["chats"] == []
    assert (await world.put(None, "coder", "c-shed"))["project_id"] is None, "taking out what isn't in is fine"

    assert (await world.put(shed, "coder", "current"))["session_id"] == "c-now"
    made = (await world.ask("projects.create", {"name": "Paint", "chat": {"profile_id": "coder", "session_id": "c-paint"}}))
    assert made["project"]["profile_id"] == "coder" and made["project"]["chats"] == [
        {"profile_id": "coder", "session_id": "c-paint"}]


async def test_deleting_a_project_keeps_everything_and_a_deleted_chat_leaves_it(world):
    shed = await world.project()
    await world.put(shed, "coder", "c-shed")
    await world.put(shed, "coder", "c-paint")
    task = world.task("Buy nails")
    await world.ask("projects.task", {"project_id": shed["project_id"], "board": "default", "task_id": task, "on": True})

    got = await ask(world.ws, world.store, "chat.delete", {"session_id": "c-paint"}, profile="coder")
    while got["type"] == "projects.changed":  # the earlier changes
        got = await recv(world.ws)
    assert got["type"] == "chat.delete.result", got
    assert await world.pushed() is not None, "after the delete's answer"
    assert (await world.get(shed))["project"]["chats"] == [{"profile_id": "coder", "session_id": "c-shed"}]

    await world.ask("projects.delete", {"project_id": shed["project_id"]})
    assert world.records.get("coder", "c-shed") is not None and task in world.boards.tasks_
    assert world.store.project_chats() == [] and world.store.project_tasks() == []


async def test_tasks_added_from_the_board_and_handed_off(world, fgw):
    shed = await world.project()
    pid = shed["project_id"]
    nails = world.task("Buy nails", "done", summary="Bought 2 boxes")
    roof = world.task("Pick a roof", "blocked", "assistant", needs="Metal or shingles?")
    hardware = world.task("Find hardware", "running", "assistant", doing="Picked up by assistant")
    later = world.task("Paint it", "review", None)

    async def add(task, on=True, board="default"):
        return await world.ask("projects.task", {"project_id": pid, "board": board, "task_id": task, "on": on})

    for task in (nails, roof, later):
        summary = (await add(task))["project"]
    assert (summary["tasks_done"], summary["tasks_total"], summary["needs_you"], summary["working"]) == (1, 3, 1, 0)

    # A hand-off made in the project's chat shows by itself; a sub-agent's work isn't a task.
    await world.put(shed, "coder", "c-now")
    await fgw.publish_helpers("coder", "Delegated", {"status": "working", "helpers": [
        {"id": hardware, "task": hardware, "goal": "Find hardware", "agent": "assistant"},  # no board named yet
        {"id": "h1", "goal": "a sub-agent", "status": "working"}]})
    got = await world.get(shed)
    assert got["tasks"] == [
        {"board": "default", "task_id": roof, "title": "Pick a roof", "status": "blocked",
         "profile_id": "assistant", "detail": "Metal or shingles?", "added": "board"},
        {"board": "default", "task_id": hardware, "title": "Find hardware", "status": "working",
         "profile_id": "assistant", "detail": "Picked up by assistant", "added": "handoff"},
        {"board": "default", "task_id": later, "title": "Paint it", "status": "waiting", "added": "board"},
        {"board": "default", "task_id": nails, "title": "Buy nails", "status": "done",
         "profile_id": "coder", "detail": "Bought 2 boxes", "added": "board"}]
    assert got["needs"] == [{"kind": "task", "profile_id": "assistant", "board": "default", "task_id": roof,
                             "title": "Pick a roof", "detail": "Metal or shingles?"}]
    assert got["project"]["agents"] == ["assistant", "coder"]
    assert (got["project"]["tasks_done"], got["project"]["tasks_total"], got["project"]["working"]) == (1, 4, 1)

    assert (await add(hardware, on=False))["code"] == "INVALID_REQUEST", "a hand-off can't be removed"
    await add(hardware)  # also added by hand: still a hand-off, and only once
    assert [t["added"] for t in (await world.get(shed))["tasks"] if t["task_id"] == hardware] == ["handoff"]

    assert (await add(later, on=False))["project"]["tasks_total"] == 3
    assert (await add(later, on=False))["project"]["tasks_total"] == 3, "removing twice is fine"
    del world.boards.tasks_[nails]  # deleted on the board: left out
    assert [t["task_id"] for t in (await world.get(shed))["tasks"]] == [roof, hardware]
    world.boards.tasks_[roof].update(status="archived")  # put away unfinished: left out
    world.boards.tasks_[hardware].update(status="archived", completed_at=time.time())
    assert [(t["task_id"], t["status"]) for t in (await world.get(shed))["tasks"]] == [(hardware, "done")]


async def test_a_board_that_was_removed_is_left_alone(world):
    shed = await world.project()
    world.boards.create_board("Side", None, None, None)
    task = world.boards.create("side", title="On the side", body=None, assignee="coder", priority=0, parents=[],
                               triage=False, author="Sam")["id"]
    data = {"project_id": shed["project_id"], "board": "side", "task_id": task}
    assert (await world.ask("projects.task", {**data, "on": True}))["project"]["tasks_total"] == 1
    world.boards.archive_board("side")
    assert (await world.get(shed))["tasks"] == []
    assert (await world.ask("projects.task", {**data, "on": False}))["project"]["tasks_total"] == 0
    assert world.store.project_tasks() == []


async def test_files_are_those_sent_in_the_projects_chats(world, fgw):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    ws = await phone(fgw, world.store)
    plan = await upload(ws, world.store, "plan.txt", b"walls", profile="coder")
    voice = await upload(ws, world.store, "note.m4a", b"sound", "audio/mp4", profile="coder")
    await world.say("coder", "here is the plan", files=[plan["file_id"]])
    await world.say("coder", "", files=[voice["file_id"]], voice={"duration": 1.0, "waveform": [0.5]})
    cut = world.gw.files.add_agent_file("coder", world.store.path, "Cut list.pdf", "application/pdf")
    await fgw.publish_files("coder", [cut], "The cut list")
    elsewhere = world.gw.files.add_agent_file("assistant", world.store.path, "other.pdf", "application/pdf")
    await fgw.publish_files("assistant", [elsewhere])  # in a chat that isn't in the project
    files = (await world.get(shed))["files"]
    assert [f["name"] for f in files] == ["Cut list.pdf", "plan.txt"], "newest first; a voice note isn't a file"
    assert files[1] == {**plan, "profile_id": "coder", "session_id": "c-now", "at": files[1]["at"], "added": False,
                        "by_user": True}
    assert isinstance(files[1]["at"], int) and "by_user" not in files[0], "the agent's own"
    await ws.close()


async def test_waiting_cards_need_you(world, fgw):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    later = (datetime.now(timezone.utc) + timedelta(minutes=5)).strftime("%Y-%m-%dT%H:%M:%SZ")
    card = {"kind": "approval", "id": "c_1", "status": "pending", "command": "rm x", "description": "Deletes x",
            "expires_at": later}
    seq = await fgw.publish_card("coder", "approval", "Wants to run: rm x", card)
    await fgw.publish_card("coder", "question", "Asks: Roof?", {"kind": "question", "id": "c_2", "status": "pending",
                                                              "question": "Metal or shingles?"})
    await fgw.publish_card("coder", "model", "Choose a model", {"kind": "model", "id": "c_3", "status": "pending"})
    await fgw.publish_card("coder", "approval", "Wants to run: ls", {**card, "id": "c_4",
                                                                    "expires_at": "2020-01-01T00:00:00Z"})
    await fgw.publish_card("assistant", "question", "Asks: other", {"kind": "question", "id": "c_5", "status": "pending",
                                                                    "question": "not this project's"})
    got = await world.get(shed)
    assert got["needs"] == [
        {"kind": "card", "profile_id": "coder", "session_id": "c-now", "title": "Metal or shingles?"},
        {"kind": "card", "profile_id": "coder", "session_id": "c-now", "title": "Wants to run: rm x", "detail": "Deletes x"}]
    assert got["project"]["needs_you"] == 2
    await fgw.update_card(seq, {**card, "status": "denied"})
    assert (await world.get(shed))["project"]["needs_you"] == 1


async def test_working_counts_busy_chats_and_running_tasks(world, fgw):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    await world.put(shed, "assistant", "a-permit")

    async def working():
        return (await world.get(shed))["project"]["working"]

    assert await working() == 0
    await fgw.publish_typing("coder", True)
    assert await working() == 1
    await fgw.publish_typing("coder", False)
    assert await working() == 0
    world.records.sessions["assistant"]["a-permit"]["active"] = True  # Hermes says a turn is running
    assert await working() == 1


async def test_a_chat_stays_when_hermes_shortens_it(world, fgw):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    plan = world.gw.files.add_agent_file("coder", world.store.path, "plan.pdf", "application/pdf")
    await fgw.publish_files("coder", [plan])
    world.records.compress("coder", "c-now", "c-now-2")
    world.records.compress("coder", "c-now-2", "c-now-3")
    got = await world.get(shed)
    assert got["project"]["chats"] == [{"profile_id": "coder", "session_id": "c-now-3"}]
    assert [c["session_id"] for c in got["chats"]] == ["c-now-3"]
    assert [(f["name"], f["session_id"]) for f in got["files"]] == [("plan.pdf", "c-now-3")], "older messages still count"
    assert [(r["session_id"], r["earlier"]) for r in world.store.project_chats()] == [
        ("c-now-3", ["c-now", "c-now-2"])], "saved, so it holds even once Hermes prunes the old ones"

    # Taking it out by an old id works too, and an old id put in again is the live chat.
    await world.put(None, "coder", "c-now")
    assert world.store.project_chats() == []
    assert (await world.put(shed, "coder", "c-now"))["session_id"] == "c-now-3"
    assert (await world.get(shed))["files"], "its earlier files come with it"


async def _next(ws):
    try:
        return await recv(ws, 0.2)
    except asyncio.TimeoutError:
        return None


async def test_every_phone_hears_when_something_changes(world, fgw):
    shed = await world.project()
    other = await phone(fgw, world.store)
    while await world.pushed(within=0.2) is not None:  # what the create sent
        pass
    while await _next(other) is not None:
        pass
    for type_, data in (("projects.update", {"project_id": shed["project_id"], "name": "Shed"}),
                        ("projects.assign", {"profile_id": "coder", "session_id": "c-now", "project_id": shed["project_id"]})):
        await world.ask(type_, data)
        for ws in (world.ws, other):
            got = await recv(ws)
            while got["type"] != "projects.changed":
                got = await recv(ws)
            assert got["data"] == {} and "profile_id" not in got

    await world.ask("projects.list")  # what the phone knows now
    await fgw.projects.check()
    assert await world.pushed(within=0.2) is None, "nothing changed"
    await fgw.publish_card("coder", "question", "Asks: ok?", {"kind": "question", "id": "c_9", "status": "pending",
                                                              "question": "ok?"})
    await fgw.projects.check()
    assert await world.pushed() is not None, "a card now waits"
    await fgw.projects.check()
    assert await world.pushed(within=0.2) is None
    task = world.task("Nails", "running")
    await world.ask("projects.task", {"project_id": shed["project_id"], "board": "default", "task_id": task, "on": True})
    assert await world.pushed() is not None
    await fgw.projects.check()
    world.boards.tasks_[task]["status"] = "done"
    await fgw.projects.check()
    assert await world.pushed() is not None, "a task finished"
    await other.close()


async def test_an_agent_that_is_deleted_leaves_its_projects(world, store):
    made = await world.ask("projects.create", {"name": "Mine", "chat": {"profile_id": "coder", "session_id": "c-shed"}})
    await world.put(made["project"], "assistant", "a-permit")
    store.delete_profile_events("coder")
    project = (await world.get(made["project"]))["project"]
    assert project["profile_id"] == "default" and project["chats"] == [{"profile_id": "assistant", "session_id": "a-permit"}]


# ---- what the agent is told (AGENTS.md rule 7 exception) ----------------------------------

async def test_only_a_chat_in_a_project_is_told_its_name_and_goal(world, fgw):
    assert await world.say("coder", "hello") == ("hello", None), "no projects: nothing added"
    shed = await world.project()
    assert await world.say("coder", "hello") == ("hello", None), "this chat isn't in it"
    await world.put(shed, "coder", "c-shed")  # another chat of the same agent
    assert await world.say("coder", "hello") == ("hello", None)

    await world.put(shed, "coder", "current")  # New Chat in This Project
    assert await world.say("coder", "how much wood?") == ("how much wood?", NOTE), "the message itself is untouched"
    assert await world.say("assistant", "hello") == ("hello", None), "other agents' chats"
    world.records.current_ids["coder"] = "c-paint"
    assert await world.say("coder", "hello") == ("hello", None), "switched to a chat outside"
    await world.put(shed, "coder", "c-paint")  # added later, by its own id: told from the next message
    assert await world.say("coder", "hello") == ("hello", NOTE)

    await world.ask("projects.update", {"project_id": shed["project_id"], "name": 'The "big" shed', "goal": ""})
    assert await world.say("coder", "hi") == ("hi", 'This chat is part of the user\'s project "The \'big\' shed".')

    trip = await world.project("Japan Trip", "two weeks\nin April")
    await world.put(trip, "coder", "c-paint")  # moved
    assert (await world.say("coder", "hi"))[1] == \
        'This chat is part of the user\'s project "Japan Trip". Its goal: two weeks in April'
    await world.put(None, "coder", "c-paint")
    assert await world.say("coder", "hi") == ("hi", None), "taken out"
    await world.put(trip, "coder", "c-paint")
    await world.ask("projects.delete", {"project_id": trip["project_id"]})
    assert await world.say("coder", "hi") == ("hi", None), "project deleted"


async def test_the_note_follows_compression_and_not_a_new_chat(world):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    world.records.compress("coder", "c-now", "c-now-2")
    assert (await world.say("coder", "still there?"))[1] == NOTE
    world.fresh.add("coder")  # a chat Hermes gave up on: it answers this one in a new conversation
    assert (await world.say("coder", "hi"))[1] is None
    world.fresh.clear()
    chat(world.records, "coder", "c-next", "A new one", ago=1)
    world.records.current_ids["coder"] = "c-next"  # /new
    assert (await world.say("coder", "hi"))[1] is None


class Voice:
    """Stands in for voice replies: the chat's Personality Voice instruction."""

    async def turn_instructions(self, profile_id):
        return "VOICE"

    def user_message(self, *args):
        pass

    def cut_in(self, *args, **kwargs):
        return None

    async def begin(self, *args):
        return None


async def test_the_note_adds_to_the_call_and_voice_notes(world, fgw):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    fgw.voice_replies = Voice()
    assert (await world.say("coder", "typed"))[1] == f"VOICE\n\n{NOTE}"
    assert (await world.say("coder", "spoken", hands_free=True))[1] == f"{CALL_NOTE}\n\nVOICE\n\n{NOTE}"
    await world.put(None, "coder", "c-now")
    assert (await world.say("coder", "typed"))[1] == "VOICE", "outside a project: as before"


async def test_a_live_call_turn_is_told_too(world, fgw):
    from lekora.live_calls import LIVE_NOTE
    shed = await world.project()
    await world.put(shed, "coder", "c-now")

    async def turn():
        before = len(fgw.received)
        pieces = fgw.live_agent_turn("coder", "what's left to buy?")
        first = asyncio.ensure_future(pieces.__anext__())
        for _ in range(200):
            if len(fgw.received) > before:
                break
            await asyncio.sleep(0.01)
        first.cancel()
        with pytest.raises((asyncio.CancelledError, StopAsyncIteration)):
            await first
        await pieces.aclose()
        return fgw.received[-1]

    assert (await turn())[1::2] == ("what's left to buy?", f"{LIVE_NOTE}\n\n{NOTE}")
    await world.put(None, "coder", "c-now")
    assert (await turn())[3] == LIVE_NOTE


# ---- a message right behind /new, /resume or /branch ---------------------------------------

async def _move_later(world, profile, session, delay=0.2):
    await asyncio.sleep(delay)
    world.records.current_ids[profile] = session


@pytest.mark.parametrize("command", ["/new", "/reset", "/resume c-paint", "/sessions all c-paint", "/branch side", "/fork"])
async def test_a_message_behind_a_switch_is_not_told_about_the_chat_being_left(world, command):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    assert await world.say("coder", command) == (command, None), "the command itself"
    moving = asyncio.create_task(_move_later(world, "coder", "c-paint"))  # Hermes switches a moment later
    assert await world.say("coder", "right behind it") == ("right behind it", None)
    assert world.records.current_ids["coder"] == "c-paint", "it waited for the switch"
    await moving


async def test_a_message_behind_a_switch_into_a_project_is_told(world):
    shed = await world.project()
    await world.put(shed, "coder", "c-paint")
    await world.say("coder", "/resume c-paint")
    moving = asyncio.create_task(_move_later(world, "coder", "c-paint"))
    assert (await world.say("coder", "right behind it"))[1] == NOTE
    await moving


async def test_a_switch_that_never_happens_says_nothing_and_only_once(world, fgw, monkeypatch):
    monkeypatch.setattr("lekora.projects.SWITCH_WAIT_SECONDS", 0.3)
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    await world.say("coder", "/new")  # Hermes asks to confirm, say, and nobody does
    started = time.monotonic()
    assert (await world.say("coder", "hello?"))[1] is None, "which chat it lands in isn't known"
    assert time.monotonic() - started < 2
    assert (await world.say("coder", "still here"))[1] == NOTE

    await world.say("coder", "/new")  # and nothing more is said until long after
    await asyncio.sleep(0.4)
    world.repinned.clear()
    await world.ask("projects.update", {"project_id": shed["project_id"], "goal": "a cedar shed before spring"})
    for _ in range(100):
        if any(pid == "coder" for pid, _, _ in world.repinned):
            break
        await asyncio.sleep(0.01)
    assert ("coder", "c-now", NOTE) in world.repinned, "an old /new holds nothing up"
    assert (await world.say("coder", "much later"))[1] == NOTE

    monkeypatch.setattr("lekora.projects.SWITCH_WAIT_SECONDS", 30)
    await world.say("coder", "/new")
    started = time.monotonic()
    assert (await world.say("coder", "/approve"))[1] is None, "the answer /new waits for isn't held up"
    assert time.monotonic() - started < 2
    fgw.projects._switching.clear()
    for command in ("/resume", "/resume c-now", "/sessions", "/sessions search shed", "/sessions all",
                    "/compress"):  # none of these leaves the chat
        await world.say("coder", command)
        assert (await world.say("coder", "and?"))[1] == NOTE, command


async def test_a_switch_lekora_makes_itself_is_waited_for(tmp_path):
    """Past Chats' resume and Chat Settings' New Chat hand Hermes the command without a chat.send."""
    records = MemoryRecords()
    chat(records, "coder", "c-now", "Today")
    records.current_ids["coder"] = "c-now"
    config = LekoraConfig(db_path=str(tmp_path / "lekora.db"), listen_host="127.0.0.1", profiles=PROFILES)
    service = LekoraService(Bridge(), config, check_version=False, chat_sessions_reader=records.lekora_sessions,
                            current_session_reader=records.current, chat_records=records)
    await service.start()
    try:
        projects = service.gateway.projects
        projects.create({"name": "Shed", "chat": {"profile_id": "coder", "session_id": "c-now"}})
        await service.prompts.send_command("coder", "/new")
        assert projects._switching["coder"][0] == "c-now"
    finally:
        await service.stop()


# ---- speed, and chats deleted elsewhere -----------------------------------------------------

async def test_hermes_is_asked_little_and_never_while_the_lock_is_held(world, fgw, monkeypatch):
    shed = await world.project()
    for n in range(20):
        chat(world.records, "coder", f"old-{n}", f"Old {n}")
        await world.put(shed, "coder", f"old-{n}")
    await world.put(shed, "coder", "c-now")
    asked = []

    def watched(name):
        real = getattr(world.records, name)

        def call(*args, **kwargs):
            assert not fgw.projects._lock._is_owned(), f"{name} read with the lock held"
            asked.append(name)
            return real(*args, **kwargs)
        monkeypatch.setattr(world.records, name, call)

    for name in ("lineage", "states", "get"):
        watched(name)
    assert fgw.projects.note("coder")
    assert asked == [], "the chat is known: nothing of Hermes' to read"
    await world.ask("projects.list")
    assert asked.count("states") == 1 and "lineage" not in asked and "get" not in asked
    world.records.compress("coder", "old-3", "old-3b")
    asked.clear()
    await world.ask("projects.list")
    assert asked.count("lineage") == 1, "only the one that was compressed"
    world.records.current_ids["coder"] = "c-paint"  # a chat in no project
    asked.clear()
    assert fgw.projects.note("coder") is None and asked == ["lineage"], "only its own history"
    asked.clear()
    assert (await world.put(shed, "coder", "c-paint"))["project_id"] == shed["project_id"]

    threads = []
    monkeypatch.setattr(fgw.projects, "forget_chat",
                        lambda *a: threads.append(threading.current_thread()) or False)
    await ask(world.ws, world.store, "chat.delete", {"session_id": "old-1"}, profile="coder")
    for _ in range(100):
        if threads:
            break
        await asyncio.sleep(0.01)
    assert threads and threads[0] is not threading.main_thread(), "off the event loop"


async def test_a_chat_deleted_elsewhere_leaves_its_project(world, fgw, clock, monkeypatch):
    shed = await world.project()
    await world.put(shed, "coder", "c-shed")
    await world.put(shed, "coder", "c-paint")
    await world.put(shed, "coder", "current")
    read = []
    monkeypatch.setattr(fgw.chats, "find", lambda pid, sid, real=fgw.chats.find: read.append(sid) or real(pid, sid))
    del world.records.sessions["coder"]["c-paint"]  # deleted on the desktop
    del world.records.sessions["coder"]["c-now"]    # no row, but it's what the chat is on: a new chat
    got = await world.get(shed)
    assert [c["session_id"] for c in got["project"]["chats"]] == ["c-shed", "c-now"]
    assert "c-paint" not in read, "not looked for among the saved messages"
    assert len(world.store.project_chats()) == 3, "kept for a little while"
    clock.advance(minutes=11)
    await world.get(shed)
    assert [r["session_id"] for r in world.store.project_chats()] == ["c-shed", "c-now"]

    monkeypatch.setattr(world.records, "states", lambda *a: None)  # Hermes' records can't be read
    del world.records.sessions["coder"]["c-shed"]
    clock.advance(minutes=11)
    assert len((await world.get(shed))["project"]["chats"]) == 2
    monkeypatch.setattr(world.records, "states", lambda *a: {})  # or are suddenly empty
    await world.get(shed)
    assert len(world.store.project_chats()) == 2, "nothing is thrown away on the word of an empty database"


# ---- the copy Hermes keeps for its own turns ------------------------------------------------

async def test_what_hermes_keeps_is_put_right_when_a_project_changes(world):
    shed = await world.project()

    async def of_coder():
        while await world.pushed(within=0.2) is not None:  # it's done just after the request's answer
            pass
        got = [(sid, note) for pid, sid, note in world.repinned if pid == "coder"]
        world.repinned.clear()
        return got[-1:]

    await of_coder()

    await world.put(shed, "coder", "current")
    assert await of_coder() == [("c-now", NOTE)]
    await world.ask("projects.update", {"project_id": shed["project_id"], "name": "Shed", "goal": ""})
    assert await of_coder() == [("c-now", 'This chat is part of the user\'s project "Shed".')]
    await world.put(None, "coder", "c-now")
    assert await of_coder() == [("c-now", None)]
    await world.put(shed, "coder", "c-now")
    await of_coder()
    await world.ask("projects.delete", {"project_id": shed["project_id"]})
    assert await of_coder() == [("c-now", None)]


def test_swapping_the_project_part_leaves_call_and_voice_notes():
    other = 'This chat is part of the user\'s project "Old". Its goal: x'
    for before, note, after in [
            (None, None, None), (None, NOTE, NOTE), (NOTE, None, None), (other, NOTE, NOTE), (NOTE, NOTE, NOTE),
            (f"{CALL_NOTE}\n\nVOICE\n\n{other}", NOTE, f"{CALL_NOTE}\n\nVOICE\n\n{NOTE}"),
            (f"{CALL_NOTE}\n\n{other}", None, CALL_NOTE), ("a\n\n\n\nb", None, "a\n\n\n\nb")]:
        assert renote(before, note) == after, (before, note)


# ---- in the service -----------------------------------------------------------------------

class Bridge:
    async def deliver_to_agent(self, profile_id, text, message_id, **more):
        pass


async def test_the_service_offers_projects_when_it_can_read_chats(tmp_path):
    records = MemoryRecords()
    config = LekoraConfig(db_path=str(tmp_path / "lekora.db"), listen_host="127.0.0.1", profiles=PROFILES)
    service = LekoraService(Bridge(), config, check_version=False, kanban_boards=FakeBoards(),
                            chat_sessions_reader=records.lekora_sessions, current_session_reader=records.current,
                            chat_records=records)
    await service.start()
    try:
        assert service.gateway.projects.boards is not None and service.gateway.projects.list() == {"projects": []}
    finally:
        await service.stop()
    assert service._projects_watch.cancelling() or service._projects_watch.done()

    without = LekoraService(Bridge(), LekoraConfig(db_path=str(tmp_path / "other.db"), listen_host="127.0.0.1",
                                                   profiles=PROFILES), check_version=False)
    await without.start()
    try:
        assert without.gateway.projects is None
    finally:
        await without.stop()


def test_what_is_saved_carries_the_instance_and_agent(store):
    store.add_project("p_1", "coder", "Shed", DEFAULT_ICON, "")
    store.put_project_chat("coder", "s", "p_1", [])
    store.add_project_task("coder", "p_1", "default", "t_1")
    for table in ("projects", "project_chats", "project_tasks"):
        row = store._db.execute(f"SELECT instance_id, profile_id FROM {table}").fetchone()
        assert (row["instance_id"], row["profile_id"]) == (store.instance_id, "coder"), table
    json.dumps(store.list_projects())
