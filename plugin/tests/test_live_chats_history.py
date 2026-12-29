"""Several chats per agent: past chats and projects (docs/multiple-chats.md, "Seams between the parts")."""

import asyncio
import json
import time

import pytest

from lekora import project_files_tool
from lekora.chat_sessions import OPEN_ELSEWHERE, OPEN_ELSEWHERE_OLD_APP, ChatError, ChatSessions
from lekora.continuity import MemoryRecords
from lekora.hermes_chats import HermesRecords
from lekora.projects import NOTE_START, Projects
from lekora.threads import ChatRegistry, LiveChatError

AGENTS = ["ted", "ann"]
OTHER = "ted.c-" + "a" * 32


class Binder:
    """Hermes' routes: which conversation each chat is on."""

    def __init__(self, records):
        self.records, self.routes, self.busy, self.made = records, {}, set(), 0

    def current(self, key):
        return self.routes.get(key)

    def holder(self, profile_id, session_id):
        return next((k for k, v in self.routes.items() if v == session_id and k.split(".")[0] == profile_id), None)

    async def start(self, key):
        if key not in self.routes:
            self.made += 1
            self.routes[key] = f"new{self.made}"
        return self.routes[key]

    async def bind(self, key, session_id):
        if session_id in self.busy:
            raise LiveChatError("CHAT_ACTIVE", "still replying")
        profile = key.split(".")[0]
        row = self.records.sessions.get(profile, {}).get(session_id)
        if row is None:
            return False
        row["source"] = "lekora"  # as Hermes' switch_session records it
        self.routes[key] = session_id
        return True


class Allowed:
    def __init__(self, on=True):
        self.on = on

    def allowed(self):
        return self.on


class World:
    def __init__(self, store):
        self.store, self.records, self.sent, self.refusal = store, MemoryRecords(), [], None
        self.binder = Binder(self.records)
        self.continuity = Allowed()
        now = time.time()
        for sid, source, title, ago in (("s_main", "lekora", "Today", 60), ("s_old", "lekora", "Lumber prices", 900),
                                        ("s_desk", "desktop", "Fence", 600)):
            gateway = source == "lekora"
            self.records.add("ted", sid, source, title,
                             [("user", f"{title}?", now - ago, gateway), ("assistant", f"{title}!", now - ago + 1)])
        self.binder.routes["ted"] = "s_main"
        self.registry = ChatRegistry(store, self.binder, self.records.lekora_sessions)
        self.chats = ChatSessions(store, self.records.lekora_sessions, self.binder.current,
                                  send_command=self.command, records=self.records, profiles=lambda: AGENTS,
                                  continuity=self.continuity, resume_check=self.check, registry=self.registry)
        store.session_tagger = self.chats.current
        self.repinned = []
        self.projects = Projects(store, self.chats, profiles=lambda: AGENTS,
                                 repin=lambda key, sid, note: self.repinned.append((key, sid, note)))

    async def command(self, key, text):
        self.sent.append((key, text))
        if text == "/new":
            self.binder.made += 1
            self.binder.routes[key] = f"new{self.binder.made}"

    async def check(self, key, session_id):
        return self.refusal

    def say(self, key, text, session, role="user"):
        return self.store.append_event(key, "chat.message", {"role": role, "text": text, "session": session})

    def texts(self, key):
        return [e.payload["text"] for e in self.store.events_for_chat(key)]

    def project(self, name="Shed"):
        return self.projects.create({"name": name, "goal": "build it"})["project"]["project_id"]


@pytest.fixture
def world(store):
    return World(store)


# ---- opening a past chat ------------------------------------------------------------

async def test_a_past_chat_opens_beside_the_others(world):
    world.say("ted", "old words", "s_old")
    world.say("ted", "today", "s_main")
    opened = await world.chats.open("ted", "s_old")
    assert opened.created and opened.key.startswith("ted.c-")
    assert [e.payload["text"] for e in opened.moved] == ["old words"]
    assert world.texts(opened.key) == ["old words"] and world.texts("ted") == ["today"]
    assert world.binder.routes == {"ted": "s_main", opened.key: "s_old"}, "the main chat didn't move"
    assert world.sent == [], "no /new, no /resume"
    assert world.store.get_chat(opened.key)["last_at"] > 0, "listed among the chats used last"

    again = await world.chats.open("ted", "s_old")
    assert (again.key, again.created) == (opened.key, False)
    assert (await world.chats.open("ted", "s_main")).key == "ted", "the main chat's own: that chat"

    listed = {c["session_id"]: c for c in world.chats.list("ted")["chats"]}
    assert listed["s_old"]["chat_id"] == opened.key and not listed["s_old"]["current"]
    assert "chat_id" not in listed["s_main"] and listed["s_main"]["current"]
    assert "chat_id" not in listed["s_desk"]
    assert world.chats.find("ted", "s_old")["chat_id"] == opened.key
    assert world.chats.search("Lumber")["results"][0]["chat_id"] == opened.key


async def test_another_apps_chat_needs_the_ok_once_and_is_not_copied_in(world):
    world.continuity.on = False
    with pytest.raises(ChatError) as refused:
        await world.chats.open("ted", "s_desk")
    assert refused.value.code == "NEEDS_PERMISSION" and "Desktop" in refused.value.reason
    world.continuity.on, world.refusal = True, "not yours"
    with pytest.raises(ChatError) as refused:
        await world.chats.open("ted", "s_desk")
    assert (refused.value.code, refused.value.reason) == ("RESUME_REFUSED", "not yours")
    assert world.registry.list("ted") == []

    world.refusal = None
    opened = await world.chats.open("ted", "s_desk")
    assert world.sent == []
    events, words = world.chats.history("ted", world.chats.find("ted", "s_desk"))
    assert events == [] and [(w["text"], w["from_app"]) for w in words] == [("Fence?", "Desktop"), ("Fence!", "Desktop")]
    assert world.chats.sync(opened.key) == [], "its past comes with chat.history, not as new messages"

    world.records.say("ted", "s_desk", "user", "and a gate")
    world.records.say("ted", "s_desk", "assistant", "gate too")
    assert world.chats.sync("ted") == []
    assert [p["text"] for p, _ in world.chats.sync(opened.key)] == ["and a gate", "gate too"]


async def test_other_apps_turns_are_published_to_the_chat_they_belong_to(world):
    opened = await world.chats.open("ted", "s_desk")
    world.chats.sync("ted"), world.chats.sync(opened.key)
    world.records.say("ted", "s_desk", "user", "and a gate")
    got = []

    async def publish(key, payload, created_at):
        got.append((key, payload["text"]))

    watching = asyncio.create_task(world.chats.watch(publish, every=0.01))
    for _ in range(200):
        if got:
            break
        await asyncio.sleep(0.01)
    watching.cancel()
    assert got == [(opened.key, "and a gate")]


async def test_what_cannot_be_opened(world):
    with pytest.raises(ChatError) as error:
        await world.chats.open("ted", "nope")
    assert error.value.code == "UNKNOWN_CHAT"
    world.records.sessions["ted"]["s_old"]["active"] = True
    with pytest.raises(ChatError) as error:
        await world.chats.open("ted", "s_old")
    assert error.value.code == "CHAT_ACTIVE"
    world.records.sessions["ted"]["s_old"]["active"] = False
    world.binder.busy.add("s_old")
    with pytest.raises(LiveChatError) as error:
        await world.chats.open("ted", "s_old")
    assert error.value.code == "CHAT_ACTIVE"
    plain = ChatSessions(world.store, world.records.lekora_sessions, world.binder.current, records=world.records)
    with pytest.raises(ChatError) as error:
        await plain.open("ted", "s_old")
    assert error.value.code == "UNAVAILABLE"


async def test_a_compressed_chat_is_found_on_the_chat_that_has_it(world):
    opened = await world.chats.open("ted", "s_old")
    world.records.compress("ted", "s_old", "s_old2")
    world.binder.routes[opened.key] = "s_old2"
    again = await world.chats.open("ted", "s_old2")
    assert (again.key, again.created) == (opened.key, False)


async def test_resume_will_not_put_two_chats_on_one_conversation(world):
    opened = await world.chats.open("ted", "s_old")
    for multi_chat, words in ((False, OPEN_ELSEWHERE_OLD_APP), (True, OPEN_ELSEWHERE)):
        with pytest.raises(ChatError) as error:
            await world.chats.resume("ted", "s_old", world.chats.find("ted", "s_old"), multi_chat=multi_chat)
        assert (error.value.code, error.value.reason) == ("RESUME_REFUSED", words)
    assert "All Chats" not in OPEN_ELSEWHERE_OLD_APP and "Update the Lekora app" in OPEN_ELSEWHERE_OLD_APP
    assert world.sent == []
    await world.chats.resume(opened.key, "s_old", world.chats.find("ted", "s_old"))
    assert world.sent == [(opened.key, "/resume s_old")], "a chat's own: handed to that chat"


# ---- deleting -----------------------------------------------------------------------

async def test_deleting_a_conversation_on_another_chat_starts_nothing_new(world):
    world.say("ted", "old words", "s_old")
    opened = await world.chats.open("ted", "s_old")
    result = await world.chats.delete("ted", world.chats.find("ted", "s_old"))
    assert result["removed"] == [opened.key]
    assert world.sent == [] and world.binder.routes["ted"] == "s_main"
    assert world.registry.get(opened.key) is None


async def test_a_chat_with_older_messages_stays(world):
    opened = await world.chats.open("ted", "s_old")
    world.say(opened.key, "from before", "s_gone")
    result = await world.chats.delete("ted", world.chats.find("ted", "s_old"))
    assert result["removed"] == [] and world.store.get_chat(opened.key)["session_id"] is None


# ---- describing live chats ----------------------------------------------------------

async def test_describe(world):
    project_id = world.project()
    world.projects.assign({"profile_id": "ted", "session_id": "s_old", "project_id": project_id})
    opened = await world.chats.open("ted", "s_old")
    await world.registry.ready("ted.c-" + "b" * 32, project_id)
    got = world.chats.describe(["ted", opened.key, "ted.c-" + "b" * 32, "ann", "group:g1"])
    assert got["ted"] == {"session_id": "s_main", "title": "Today", "preview": "Today!"}
    assert got[opened.key] == {"session_id": "s_old", "title": "Lumber prices", "preview": "Lumber prices!",
                               "project_id": project_id}
    assert got["ted.c-" + "b" * 32] == {"session_id": "new1", "project_id": project_id}, "not put in it yet"
    assert got["ann"] == {} and got["group:g1"] == {}


# ---- projects -----------------------------------------------------------------------

async def test_a_chat_started_in_a_project_goes_in_and_nothing_else_moves(world):
    project_id = world.project()
    session = await world.registry.ready(OTHER, project_id)
    await world.projects.started(OTHER, session)
    assert [(r["profile_id"], r["session_id"], r["project_id"]) for r in world.store.project_chats()] \
        == [("ted", session, project_id)]
    assert world.sent == [] and world.binder.routes == {"ted": "s_main", OTHER: session}
    assert world.projects.note(OTHER).startswith(NOTE_START + 'Shed"')
    assert world.projects.note("ted") is None
    assert world.projects.has_chats(OTHER) and world.projects.has_chats("ted")
    assert (OTHER, session) in [(k, s) for k, s, n in world.repinned if n]
    assert [(k, n) for k, _, n in world.repinned if k == "ted"] == [("ted", None)]

    # A conversation Hermes hasn't saved yet stays in while a chat is on it, however long.
    world.store.put_project_chat("ted", session, project_id, [], added_at=0)
    assert [r["session_id"] for r in world.projects.follow()[0]] == [session]
    await world.projects.started(OTHER, session)  # once only
    assert len(world.store.project_chats()) == 1


async def test_a_project_start_waits_for_the_conversation(world):
    project_id = world.project()
    world.store.put_chat(OTHER, pending_project_id=project_id)
    await world.projects.started(OTHER, None)
    assert world.store.get_chat(OTHER)["pending_project_id"] == project_id
    world.projects.delete({"project_id": project_id})
    await world.projects.started(OTHER, "new9")
    assert world.store.project_chats() == []


async def test_current_means_the_chat_named(world):
    project_id = world.project()
    opened = await world.chats.open("ted", "s_old")
    got = world.projects.assign({"profile_id": "ted", "session_id": "current", "chat_id": opened.key,
                                 "project_id": project_id})
    assert got["session_id"] == "s_old"
    with pytest.raises(Exception) as error:
        world.projects.assign({"profile_id": "ann", "session_id": "current", "chat_id": opened.key,
                               "project_id": project_id})
    assert error.value.code == "INVALID_REQUEST"
    world.projects.typing(opened.key, True)
    assert world.projects.list()["projects"][0]["working"] == 1
    held = world.projects.get(project_id)
    assert [c["chat_id"] for c in held["chats"]] == [opened.key]


async def test_the_project_files_tool_in_another_chat(world):
    project_id = world.project()
    session = await world.registry.ready(OTHER, project_id)
    await world.projects.started(OTHER, session)
    got = json.loads(await asyncio.to_thread(project_files_tool.run_tool, {}, platform="lekora", chat_id=OTHER,
                                             gateway=type("G", (), {"projects": world.projects})()))
    assert got["success"] and got["project"] == "Shed"
    entry = project_files_tool._entry(("x", "Plan", True, {"profile_id": "ted"}), OTHER)
    assert entry["yours"] is True
    assert "Group chats" in project_files_tool.project_files({}, "g.abc.ted", world.projects)
    assert "Group chats" not in project_files_tool.project_files({}, "g.c-" + "a" * 32, world.projects)


# ---- Hermes' records ----------------------------------------------------------------

def test_an_agents_other_chats_are_its_own_in_hermes_records():
    main = "agent:ted:lekora:dm:ted"
    records = HermesRecords(lambda pid: None, lekora_key=lambda pid: main)
    mine = lambda key: records._mine("ted", {"source": "lekora", "session_key": key})  # noqa: E731
    assert mine(main) and mine(f"agent:ted:lekora:dm:{OTHER}") and mine(None)
    assert not mine("agent:ted:lekora:dm:g.x.ted") and not mine("agent:ted:lekora:dm:teddy")
