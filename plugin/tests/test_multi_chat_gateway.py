"""Several live chats per agent over the gateway (docs/multiple-chats.md, protocol.md §37): everything reaches the
right chat, and an app that keeps one chat per agent sees only the main one."""

import asyncio
import json
import threading
from types import SimpleNamespace

import pytest

from lekora.artifacts import Artifacts
from lekora.chat_sessions import ChatError
from lekora.files import FileStore
from lekora.gateway import Gateway
from lekora.groups import Groups
from lekora.live_calls import LiveCalls
from lekora.prompts import Prompts, Resolvers
from lekora.streaming import LiveReplies
from lekora.threads import ChatRegistry, LiveChatError, OpenedChat
from lekora.voice_replies import VoiceReplies
from lekora.voice_settings import VoiceSettings
from tests.test_gateway import env, open_ws, recv
from tests.test_threads import Binder

PROFILES = [{"profile_id": "ted", "name": "Ted"}, {"profile_id": "coder", "name": "Coder"}]
A = "ted.c-" + "a" * 32
B = "ted.c-" + "b" * 32


class Chats:
    """ChatSessions, as far as the gateway asks it."""

    continuity = None

    def __init__(self, registry):
        self.registry = registry
        self.titles, self.refuse, self.removed = {}, None, []

    def describe(self, keys):
        return {key: {"title": self.titles[key]} for key in keys if key in self.titles}

    def session_of(self, chat_key, payload, created_at):
        return payload.get("session")

    async def open(self, profile_id, session_id):
        if self.refuse:
            raise self.refuse
        return await self.registry.open(profile_id, session_id)

    def find(self, profile_id, session_id):
        return {"session_id": session_id}

    async def delete(self, profile_id, chat, name=None):
        self.registry.store.delete_session_events(profile_id, chat["session_id"])
        return {"removed": self.registry.forget_session(profile_id, [chat["session_id"]])}


class Projects:
    def __init__(self, registry):
        self.registry, self.started_with, self.busy, self.notes = registry, [], [], {}

    async def started(self, chat_key, session_id):
        self.started_with.append((chat_key, self.registry.take_project(chat_key), session_id))

    def typing(self, chat_key, active):
        self.busy.append((chat_key, active))

    async def switched(self, chat_key, text=None):
        return True

    def switching(self, chat_key, text):
        return False

    def has_chats(self, agent):
        return agent == "ted"

    def note(self, chat_key):
        return self.notes.get(chat_key)

    def forget_chat(self, agent, session_id):
        return False

    def lists_file(self, file_id):
        return False


@pytest.fixture
async def world(store, tmp_path):
    given = []

    async def dispatch(chat_key, text, message_id, **extra):
        given.append(SimpleNamespace(key=chat_key, text=text, session=binder.current(chat_key), **extra))

    binder = Binder()
    registry = ChatRegistry(store, binder, list_sessions=lambda p, n: {"sessions": []})
    gw = Gateway(store, dispatch, lambda: PROFILES, host="127.0.0.1", auth_timeout=0.4)
    gw.threads = registry
    gw.chats = Chats(registry)
    gw.projects = Projects(registry)
    gw.files = FileStore(tmp_path / "files", store)
    gw.artifacts = Artifacts(store, gw.publish_artifact_message, gw.publish_artifact_changed)
    gw.title_wait = 0.05
    store.session_tagger = binder.current
    await gw.start()
    yield SimpleNamespace(gw=gw, store=store, binder=binder, registry=registry, given=given)
    await gw.stop()


class Phone:
    def __init__(self, ws, store, ack, replay):
        self.ws, self.store, self.ack, self.replay = ws, store, ack, replay

    async def send(self, type_, data, agent=None, chat=None, msg_id=None):
        message = json.loads(env(self.store, type_, data, profile_id=agent, msg_id=msg_id))
        if chat is not None:
            message["chat_id"] = chat
        await self.ws.send(json.dumps(message))

    async def frames(self, quiet=0.25):
        got = []
        while True:
            try:
                got.append(await recv(self.ws, timeout=quiet))
            except asyncio.TimeoutError:
                return got

    async def next(self, *types):
        while True:
            frame = await recv(self.ws, timeout=3)
            if frame["type"] in types:
                return frame

    async def error(self):
        return (await self.next("error"))["data"]["code"]


async def phone(world, multi=True, since_rev=0, device=None):
    device_id, token = device or world.store.register_device("iPhone")
    ws = await open_ws(world.gw)
    data = {"device_id": device_id, "device_token": token, "last_seq": 0, "since_rev": since_rev,
            "client_version": "1", "proto_version": 1}
    if multi:
        data["multi_chat"] = True
    await ws.send(env(world.store, "hello", data, msg_id="h1"))
    ack = await recv(ws, everything=True)
    replay = []
    while True:
        frame = await recv(ws, everything=True)
        if frame["type"] == "replay.done":
            return Phone(ws, world.store, ack["data"], replay)
        replay.append(frame)


def chat_of(frame):
    return frame.get("chat_id") or frame.get("profile_id")


def messages(frames):
    return [(chat_of(f), f["data"]["role"], f["data"]["text"]) for f in frames if f["type"] == "chat.message"]


async def until(check, seconds=3):
    for _ in range(int(seconds / 0.02)):
        if check():
            return True
        await asyncio.sleep(0.02)
    return False


# ---- sending ------------------------------------------------------------------------------

async def test_a_new_chat_is_made_before_its_message_is_saved(world):
    new, old = await phone(world), await phone(world, multi=False)
    await new.send("chat.send", {"text": "hi", "project_id": "p1"}, "ted", A, msg_id="m1")
    assert await until(lambda: world.given)
    assert (world.given[0].key, world.given[0].session) == (A, "new1")
    assert world.store.events_for_chat(A)[0].payload["session"] == "new1"
    assert world.gw.projects.started_with == [(A, "p1", "new1")]
    got = await new.frames()
    assert messages(got) == [(A, "user", "hi")]
    echo = next(f for f in got if f["type"] == "chat.message")
    assert (echo["profile_id"], echo["chat_id"], echo["data"]["client_id"]) == ("ted", A, "m1")
    made = next(f for f in got if f["type"] == "chat.updated")
    assert made["data"]["chat_id"] == A and made["data"]["session_id"] == "new1"
    assert await old.frames() == []
    # Sent again after a lost connection: not saved or handed over twice.
    await new.send("chat.send", {"text": "hi"}, "ted", A, msg_id="m1")
    assert messages(await new.frames()) == [(A, "user", "hi")] and len(world.given) == 1


async def test_an_old_app_works_as_before_and_never_sees_other_chats(world):
    old = await phone(world, multi=False)
    assert "chats" not in old.ack and list(old.ack["read"]) == ["ted", "coder"]
    await old.send("chat.send", {"text": "main"}, "ted")
    assert await until(lambda: world.given)
    assert world.given[0].key == "ted"
    await world.registry.ready(A)
    await world.gw.publish_message("ted", "main reply")
    await world.gw.publish_message(A, "other reply")
    await world.gw.publish_draft(A, "d1", "typing")
    await world.gw.publish_typing(A, True)
    await world.gw.publish_typing("ted", True)
    await world.gw.publish_card(A, "question", "Asks", {"kind": "question", "id": "c1", "status": "pending"})
    await world.gw.publish_voice_reply(A, "k", "tts")
    got = await old.frames()
    assert messages(got) == [("ted", "user", "main"), ("ted", "assistant", "main reply")]
    assert [(f["type"], chat_of(f)) for f in got if f["type"] != "chat.message"] == [("chat.typing", "ted")]
    assert all("chat_id" not in f for f in got)
    for since in (0, 1):
        again = await phone(world, multi=False, since_rev=since)
        assert {chat_of(f) for f in again.replay} == {"ted"}
        assert "chats" not in again.ack and set(again.ack["status_updates"]) == {"ted", "coder"}


async def test_interleaved_replies_stay_in_their_own_chats(world):
    new = await phone(world)
    for key, text in ((A, "for a"), (B, "for b"), ("ted", "for main")):
        await new.send("chat.send", {"text": text}, "ted", key)
    assert await until(lambda: len(world.given) == 3)
    # Each chat gets its own; different chats needn't arrive in send order (see the next test).
    assert sorted((g.key, g.text) for g in world.given) == sorted([(A, "for a"), (B, "for b"), ("ted", "for main")])
    await new.frames()
    live = LiveReplies(lambda: world.gw)
    one = await live.send(A, "A1 ▉", True)
    two = await live.send(B, "B1 ▉", True)
    main = await live.send("ted", "M1 ▉", True)
    await asyncio.sleep(0.05)  # an unsent draft is replaced by the next: let each be sent
    await live.edit(B, two, "B1 B2 ▉", False)
    await asyncio.sleep(0.05)
    await live.edit(A, one, "A1 A2", True)
    await live.turn_ended("ted")  # only the main chat's turn: B's stays open
    await live.edit(B, two, "B1 B2 B3 ▉", False)
    await live.turn_ended(B)
    await live.turn_ended(A)
    got = await new.frames()
    drafts = [(chat_of(f), f["data"]["text"]) for f in got if f["type"] == "chat.draft"]
    assert [d for d in drafts if d[0] == A] == [(A, "A1")]
    assert [d for d in drafts if d[0] == B] == [(B, "B1"), (B, "B1 B2"), (B, "B1 B2 B3")]
    assert [d for d in drafts if d[0] == "ted"] == [("ted", "M1")]
    assert messages(got) == [(A, "assistant", "A1 A2"), ("ted", "assistant", "M1"), (B, "assistant", "B1 B2 B3")]
    assert [f["data"]["draft_id"] for f in got if f["type"] == "chat.message"] == [one, main, two]
    for key, text in ((A, "A1 A2"), (B, "B1 B2 B3"), ("ted", "M1")):
        assert world.store.events_for_chat(key)[-1].payload["text"] == text
    assert live.open_count == 0


async def test_one_chats_messages_reach_the_agent_in_send_order(world):
    """A hand-over that is slow to get ready isn't overtaken in its own chat, and holds up no other chat."""
    new = await phone(world)
    release, asked = threading.Event(), []

    def note(key):
        asked.append(key)
        if asked == [A]:
            release.wait(5)
    world.gw.projects.note = note
    await new.send("chat.send", {"text": "one"}, "ted", A)
    assert await until(lambda: asked == [A])
    await new.send("chat.send", {"text": "two"}, "ted", A)
    await new.send("chat.send", {"text": "elsewhere"}, "ted", B)
    assert await until(lambda: [(g.key, g.text) for g in world.given] == [(B, "elsewhere")])
    release.set()
    assert await until(lambda: len(world.given) == 3)
    assert [g.text for g in world.given if g.key == A] == ["one", "two"]


async def test_bad_chat_ids(world):
    new, old = await phone(world), await phone(world, multi=False)
    for chat in ("coder.c-" + "a" * 32, "ted~x", "coder", 7):
        await new.send("chat.send", {"text": "x"}, "ted", chat)
        assert await new.error() == "INVALID_REQUEST", chat
    await new.send("chat.send", {"text": "x"}, A)  # a chat goes in chat_id
    assert await new.error() == "UNKNOWN_PROFILE"
    await new.send("chat.send", {"text": "x"}, "nobody", "nobody.c-" + "a" * 32)
    assert await new.error() == "UNKNOWN_PROFILE"
    for type_, data in (("history.fetch", {}), ("chat.read", {"seq": 1}), ("settings.get", {}),
                        ("model.picker", {}), ("prompt.respond", {"card_id": "c"})):
        await new.send(type_, data, "ted", A)
        assert await new.error() == "UNKNOWN_CHAT", type_
    await old.send("chat.send", {"text": "x"}, "ted", A)
    assert await old.error() == "INVALID_REQUEST"
    assert world.store.events_for_profile("ted") == [] and world.store.list_chats() == []
    # "" and the agent's own id mean the main chat.
    await new.send("chat.send", {"text": "one"}, "ted", "")
    await new.send("chat.send", {"text": "two"}, "ted", "ted")
    assert await until(lambda: len(world.given) == 2)
    assert [g.key for g in world.given] == ["ted", "ted"]


async def test_a_chat_that_cannot_be_started_is_not_delivered(world):
    new = await phone(world)

    async def broken(key):
        raise RuntimeError("no")
    world.binder.start = broken
    await new.send("chat.send", {"text": "x"}, "ted", A, msg_id="m1")
    assert await new.error() == "UNAVAILABLE"
    assert world.given == [] and world.store.events_for_chat(A) == []
    await new.send("chat.send", {"text": "main still works"}, "ted")
    assert await until(lambda: world.given)


# ---- hello, reading, history ------------------------------------------------------------------

async def test_hello_lists_the_live_chats_and_replays_each(world):
    store = world.store
    first = await phone(world)
    for key, text in (("ted", "m"), (A, "a"), (B, "b")):
        await first.send("chat.send", {"text": text}, "ted", key)
    assert await until(lambda: len(world.given) == 3)
    world.gw.chats.titles[A] = "Trip"
    store.set_app_setting("ted", "status_updates", "all")
    await world.gw.publish_typing(A, True)
    await world.gw.publish_card(B, "approval", "Wants", {"kind": "approval", "id": "c1", "status": "pending"})
    store.mark_read(A, store.current_seq())
    for since in (0, 1):
        again = await phone(world, since_rev=since)
        chats = {c.get("chat_id", c["profile_id"]): c for c in again.ack["chats"]}
        assert set(chats) == {"ted", "coder", A, B}
        assert chats[A]["title"] == "Trip" and chats[A]["working"] and not chats[A]["needs_you"]
        assert chats[B]["needs_you"] and not chats[B]["working"]
        assert chats[A]["read"] == store.read_marker(A) != chats[B]["read"]
        assert chats[A]["session_id"] == world.binder.current(A)
        assert chats["coder"] == {"profile_id": "coder", "read": 0, "working": False, "needs_you": False}
        assert set(again.ack["read"]) == {"ted", "coder"}
        assert again.ack["status_updates"] == {"ted": "all", "coder": "minimal", A: "all", B: "all"}
        assert {A, B} <= {chat_of(f) for f in again.replay}


async def test_read_and_history_are_per_chat(world):
    one, two, old = await phone(world), await phone(world), await phone(world, multi=False)
    for key, text in (("ted", "m"), (A, "a"), (B, "b")):
        await one.send("chat.send", {"text": text}, "ted", key)
    assert await until(lambda: len(world.given) == 3)
    for p in (one, two, old):
        await p.frames()
    await one.send("chat.read", {"seq": world.store.current_seq()}, "ted", A)
    read = await two.next("chat.read")
    assert chat_of(read) == A
    assert world.store.read_marker(A) and not world.store.read_marker(B) and not world.store.read_marker("ted")
    assert await old.frames() == []
    await one.send("history.fetch", {}, "ted", B)
    page = await one.next("history.page")
    assert page["chat_id"] == B and [m["text"] for m in page["data"]["messages"]] == ["b"]


# ---- working, waiting ------------------------------------------------------------------------

async def test_chat_updated_follows_working_and_waiting(world):
    new, old = await phone(world), await phone(world, multi=False)
    await world.registry.ready(A)
    await world.gw.publish_typing(A, True)
    await world.gw.publish_typing(A, True, "Searching")
    got = await new.frames()
    updates = [f for f in got if f["type"] == "chat.updated"]
    assert [(chat_of(f), f["data"]["working"]) for f in updates] == [(A, True)]
    assert world.gw.projects.busy == [(A, True), (A, True)]
    world.gw.chats.titles[A] = "Named a moment later"
    await world.gw.publish_typing(A, False)
    updates = [f for f in await new.frames() if f["type"] == "chat.updated"]
    assert updates[-1]["data"]["working"] is False and updates[-1]["data"]["title"] == "Named a moment later"
    card = {"kind": "approval", "id": "c1", "status": "pending"}
    seq = await world.gw.publish_card("ted", "approval", "Wants", card)
    updates = [f for f in await new.frames() if f["type"] == "chat.updated"]
    assert [(chat_of(f), f["data"]["needs_you"]) for f in updates] == [("ted", True)]
    await world.gw.update_card(seq, dict(card, status="denied"))
    updates = [f for f in await new.frames() if f["type"] == "chat.updated"]
    assert [(chat_of(f), f["data"]["needs_you"]) for f in updates] == [("ted", False)]
    assert not [f for f in await old.frames() if f["type"] == "chat.updated"]


async def test_approvals_in_two_chats_are_answered_apart(world):
    answered = []
    prompts = Prompts(lambda: world.gw, Resolvers(
        approve=lambda session_key, choice, reason, request_id: answered.append((session_key, choice)) or 1,
        approval_request=lambda *a: None))
    world.gw.prompts = prompts
    new = await phone(world)
    await world.registry.ready(A)
    await world.registry.ready(B)
    await prompts.ask_approval(A, "key-a", "rm a", "", ["once", "deny"])
    await prompts.ask_approval(B, "key-b", "rm b", "", ["once", "deny"])
    cards = {chat_of(f): f["data"]["card"]["id"] for f in await new.frames()
             if f["type"] == "chat.message"}
    assert set(cards) == {A, B}
    # A's card, answered as if from B: it isn't one of B's.
    await new.send("prompt.respond", {"card_id": cards[A], "choice": "once"}, "ted", B)
    assert await new.error() == "UNKNOWN_CARD" and answered == []
    await new.send("prompt.respond", {"card_id": cards[B], "choice": "deny"}, "ted", B)
    ack = await new.next("prompt.respond.ack")
    assert ack["chat_id"] == B and answered == [("key-b", "deny")]
    await new.send("prompt.respond", {"card_id": cards[A], "choice": "once"}, "ted", A)
    await new.next("prompt.respond.ack")
    assert answered == [("key-b", "deny"), ("key-a", "once")]


async def test_a_card_whose_conversation_moved_is_closed_not_answered(world):
    picked = []

    async def pick(chat_id, value):
        picked.append(chat_id)
    prompts = Prompts(lambda: world.gw)
    await world.registry.ready("ted")
    world.binder.routes["ted"] = "old"
    await prompts.ask_choice("ted", "key", "Effort", [{"value": "high"}], pick)
    card = world.store.events_for_chat("ted")[-1].payload["card"]["id"]
    world.binder.routes["ted"] = "fresh"  # /new in the main chat; then "old" is opened as its own chat
    opened = await world.registry.open("ted", "old")
    assert await prompts.respond(opened.key, {"card_id": card, "choice": "high"}) == (card, "closed")
    assert picked == []


async def test_settings_and_commands_go_to_the_chat_asked_about(world):
    sent = []

    class Settings:
        def read(self, key):
            return {"key": key}

        async def act(self, key, action):
            sent.append((key, action))
            return {"action": action}

    class Delegations:
        async def stop(self, seq, helper_id):
            return ["h"]
    world.gw.settings, world.gw.delegations = Settings(), Delegations()
    new = await phone(world)
    await world.registry.ready(A)
    await new.send("settings.get", {}, "ted", A)
    got = await new.next("settings.get.result")
    assert got["data"] == {"key": A} and got["chat_id"] == A and got["profile_id"] == "ted"
    await new.send("settings.action", {"action": "undo"}, "ted", A)
    await new.next("settings.action.result")
    assert sent == [(A, "undo")]
    await new.send("delegation.stop", {"seq": 1}, "ted", A)
    assert (await new.next("delegation.stop.result"))["chat_id"] == A
    await new.send("status_updates.set", {"value": "all"}, "ted", A)
    assert (await new.next("status_updates.set.result"))["chat_id"] == A
    assert world.store.get_app_setting(A, "status_updates") == "all"
    assert world.store.get_app_setting("ted", "status_updates") is None


async def test_the_project_note_is_the_chats_own(world):
    new = await phone(world)
    world.gw.projects.notes = {A: "PROJECT A"}
    await new.send("chat.send", {"text": "one"}, "ted", A)
    await new.send("chat.send", {"text": "two"}, "ted", B)
    assert await until(lambda: len(world.given) == 2)
    assert [getattr(g, "instructions", None) for g in world.given] == ["PROJECT A", None]


# ---- files, artifacts -------------------------------------------------------------------------

async def test_files_belong_to_the_agent_and_post_to_the_chat(world, tmp_path):
    new = await phone(world)
    await new.send("file.upload.begin", {"name": "a.txt", "size": 0}, "ted")
    file_id = (await new.next("file.upload.begin.result"))["data"]["file_id"]
    await new.send("chat.send", {"text": "see", "files": [file_id]}, "ted", A)
    assert await until(lambda: world.given)
    assert world.given[0].key == A and world.given[0].files[0]["name"] == "a.txt"
    source = tmp_path / "out.bin"
    source.write_bytes(b"x")
    described = world.gw.files.add_agent_file(A, source)
    assert world.store.get_file(described["file_id"])["profile_id"] == "ted"
    await world.gw.publish_files(A, [described])
    assert messages(await new.frames())[-1][0] == A
    assert world.gw.files.ready(file_id, B)["file_id"] == file_id  # any of the agent's chats


async def test_artifacts_belong_to_the_agent_and_their_cards_to_the_chat(world):
    artifacts = world.gw.artifacts
    new, old = await phone(world), await phone(world, multi=False)
    await world.registry.ready(A)
    await world.registry.ready(B)
    made = await artifacts.create(A, "Plan", "markdown", "one")
    got = await new.frames()
    assert [chat_of(f) for f in got if f["type"] == "chat.message"] == [A]
    changed = next(f for f in got if f["type"] == "artifact.changed")
    assert changed["profile_id"] == "ted" and "chat_id" not in changed
    assert world.store.get_artifact(made["artifact_id"])["profile_id"] == "ted"
    assert [a["artifact_id"] for a in artifacts.list(B)] == [made["artifact_id"]]
    assert artifacts.read(B, made["artifact_id"])["content"] == "one"
    assert not [f for f in await old.frames() if f["type"] == "chat.message"]
    # The editor names only the agent: its card goes where the artifact was last shown.
    await new.send("artifact.save", {"artifact_id": made["artifact_id"], "content": "two"}, "ted")
    assert [chat_of(f) for f in await new.frames() if f["type"] == "chat.message"] == [A]
    await artifacts.update("ted", made["artifact_id"], "three")  # a tool in the main chat: there
    assert [chat_of(f) for f in await new.frames() if f["type"] == "chat.message"] == ["ted"]


# ---- opening, deleting ------------------------------------------------------------------------

async def test_opening_a_past_chat_sends_its_messages_again(world):
    store, binder = world.store, world.binder
    new, old = await phone(world), await phone(world, multi=False)
    binder.routes["ted"] = "old"
    await world.gw.publish_message("ted", "from before")
    binder.routes["ted"] = "now"
    await world.gw.publish_message("ted", "today")
    await new.frames()
    await old.frames()
    await new.send("chat.open", {"session_id": "old"}, "ted", msg_id="o1")
    got = []
    while not got or got[-1]["type"] != "chat.open.result":
        got.append(await recv(new.ws, timeout=3))
    result = got[-1]["data"]
    key = result["chat_id"]
    assert got[-1]["id"] == "o1" and result["created"] and result["session_id"] == "old"
    assert messages(got) == [(key, "assistant", "from before")]
    assert [chat_of(f) for f in got if f["type"] in ("chat.read", "chat.updated")] == [key, key]
    assert store.read_marker(key) == store.current_seq()
    assert await old.frames() == []
    # Again: the same chat. The main chat's conversation: the main chat.
    await new.send("chat.open", {"session_id": "old"}, "ted")
    again = (await new.next("chat.open.result"))["data"]
    assert again == {"session_id": "old", "created": False, "chat_id": key}
    await new.send("chat.open", {"session_id": "now"}, "ted")
    assert (await new.next("chat.open.result"))["data"] == {"session_id": "now", "created": False}
    # It takes messages like any chat.
    await new.send("chat.send", {"text": "go on"}, "ted", key)
    assert await until(lambda: world.given)
    assert (world.given[0].key, world.given[0].session) == (key, "old")


@pytest.mark.parametrize("error", [ChatError("NEEDS_PERMISSION", "no"), LiveChatError("CHAT_ACTIVE", "busy")])
async def test_opening_refused(world, error):
    new = await phone(world)
    world.gw.chats.refuse = error
    await new.send("chat.open", {"session_id": "s"}, "ted")
    assert await new.error() == error.code


async def test_deleting_the_conversation_of_a_chat_removes_the_chat(world):
    new, old = await phone(world), await phone(world, multi=False)
    await new.send("chat.send", {"text": "a"}, "ted", A)
    assert await until(lambda: world.given)
    await new.frames()
    await old.frames()
    await new.send("chat.delete", {"session_id": "new1"}, "ted")
    got = await new.frames()
    updated = next(f for f in got if f["type"] == "chat.updated")
    assert updated["chat_id"] == A and updated["data"] == {"profile_id": "ted", "chat_id": A, "removed": True}
    assert [f["type"] for f in await old.frames()] == ["chat.deleted"]


async def test_what_arrives_for_a_removed_chat_goes_to_the_main_chat(world):
    """A scheduled job or background result can outlive its chat: it isn't made again, nothing is lost."""
    world.gw.prompts = Prompts(lambda: world.gw, Resolvers(approve=lambda *a: 1, waiting=lambda *a: True,
                                                          answer=lambda *a: True))
    new, old = await phone(world), await phone(world, multi=False)
    await world.registry.ready(A)
    world.store.delete_chat(A)
    await world.gw.publish_typing("ted", True)
    await world.gw.publish_typing(A, True)
    await world.gw.publish_typing(A, False)  # must not say the main chat stopped
    await world.gw.publish_draft(A, "d1", "Wor")
    await world.gw.publish_message(A, "Job done.", draft_id="d1")
    await world.gw.publish_files(A, [], "a file")
    await world.gw.publish_artifact_message(A, {"role": "assistant", "text": "a page"})
    await world.gw.publish_helpers(A, "handed off", {"id": "x"})
    await world.gw.publish_from_app(A, {"role": "assistant", "text": "from elsewhere"}, None)
    await world.gw.prompts.ask_question(A, "sk", "Which one?", ["x", "y"], "q1")
    assert not world.registry.is_known(A) and world.store.events_for_chat(A) == []
    texts = ["Job done.", "a file", "a page", "handed off", "from elsewhere", "Asks: Which one?"]
    for app in (new, old):
        got = await app.frames()
        assert [(chat, text) for chat, _, text in messages(got)] == [("ted", text) for text in texts]
        assert [f["data"]["active"] for f in got if f["type"] == "chat.typing"] == [True]
        assert {chat_of(f) for f in got if f["type"] == "chat.draft"} == {"ted"}
        assert not [f for f in got if f["type"] == "chat.updated" and f["data"].get("chat_id") == A]
    # The question is answered from the main chat.
    card = next(e.payload["card"] for e in world.store.events_for_chat("ted") if e.payload.get("card"))
    await new.send("prompt.respond", {"card_id": card["id"], "answers": ["x"]}, "ted", msg_id="r1")
    assert (await new.next("prompt.respond.ack", "error"))["type"] == "prompt.respond.ack"


@pytest.mark.parametrize("multi", [True, False])
async def test_resume_is_told_whether_the_app_keeps_several_chats(world, multi):
    told = []

    async def resume(profile_id, session_id, chat=None, multi_chat=False):
        told.append(multi_chat)
    world.gw.chats.resume = resume
    app = await phone(world, multi=multi)
    await app.send("chat.resume", {"session_id": "s"}, "ted", msg_id="r1")
    assert await until(lambda: told)
    assert told == [multi]


# ---- voice and calls ---------------------------------------------------------------------------

async def test_voice_replies_in_two_chats(world, tmp_path):
    spoken, asked = [], []

    def synthesize(agent, script):
        asked.append(agent)
        out = tmp_path / f"s{len(asked)}.mp3"
        out.write_bytes(b"ID3 " + script.encode())
        spoken.append(script)
        return [out]
    settings = VoiceSettings(world.store, world.gw.files, hermes_voice=lambda p: {"available": p == "ted"},
                             speak=synthesize)
    world.gw.voice = settings
    world.gw.voice_replies = VoiceReplies(world.gw, settings, synthesize)
    new, old = await phone(world), await phone(world, multi=False)
    await world.registry.ready(A)
    await world.registry.ready(B)
    settings.set(A, {"speak": "voice_notes"})
    settings.set(B, {"speak": "voice_notes"})
    # A was spoken to with a voice note, B with typed words.
    world.gw.voice_replies.user_message(A, True)
    world.gw.voice_replies.user_message(B, False)
    await world.gw.publish_message(B, "Typed answer for B, long enough to be spoken if it were voice.")
    seq = await world.gw.publish_message(A, "Spoken answer for A, long enough to make a part.")
    assert await until(lambda: world.store.get_event(seq).payload.get("spoken") is not None)
    got = await new.frames()
    voice = [f for f in got if f["type"] in ("voice.reply", "voice.segment")]
    assert voice and {chat_of(f) for f in voice} == {A} and {f["profile_id"] for f in voice} == {"ted"}
    assert set(asked) == {"ted"} and "B" not in " ".join(spoken)
    part = world.store.get_event(seq).payload["spoken"][0]
    assert world.store.get_file(part["file_id"])["profile_id"] == "ted"
    assert await old.frames() == []


async def test_call_sound_only_reaches_the_call_in_that_chat(world):
    new, other, old = await phone(world), await phone(world), await phone(world, multi=False)
    await world.registry.ready(A)
    await new.send("call.state", {"on": True}, "ted", A)
    await other.send("call.state", {"on": True}, "ted")
    await until(lambda: len(world.gw._calls) == 2)
    assert await world.gw.publish_voice_stream(A, "k", 0, 0, 24000, b"aa")
    assert [chat_of(f) for f in await new.frames() if f["type"] == "voice.stream"] == [A]
    assert await other.frames() == [] and await old.frames() == []
    assert world.gw.voice_wanted("ted", "pcm") and world.gw.voice_wanted(A, "pcm")
    assert not world.gw.voice_wanted(B, "pcm")


async def test_a_live_call_belongs_to_its_chat(world):
    asked = []

    async def turn(chat_key, request):
        asked.append(chat_key)
        yield "ok"
    live = LiveCalls(world.store, lambda: PROFILES, turn)
    assert (await live.ask(A, "hello")) == {"text": "ok"} and asked == [A]
    live.set_engine(A, "fish-live")
    assert world.store.get_app_setting("ted", "call_engine") == "fish-live"
    assert live.engines(B)["engine"] == "fish-live"

    pieces = []

    async def reply():
        async for piece in world.gw.live_agent_turn(A, "what time is it?"):
            pieces.append(piece)
    other = asyncio.create_task(reply())
    assert await until(lambda: world.given)
    assert (world.given[0].key, world.given[0].session) == (A, "new1")
    await world.registry.ready(B)
    await world.gw.publish_message(B, "Not for this call.")
    await world.gw.publish_message(A, "It's noon.")
    await asyncio.wait_for(other, 3)
    assert pieces == ["It's noon."]
    assert [e.payload["text"] for e in world.store.events_for_chat(A)] == ["what time is it?", "It's noon."]


async def test_a_group_started_from_a_chat_takes_that_chats_messages(world):
    groups = Groups(world.store, lambda: PROFILES)
    world.store.append_event("ted", "chat.message", {"role": "user", "text": "main talk"})
    world.store.append_event(A, "chat.message", {"role": "user", "text": "chat talk"})
    group, made = await groups.start_from(A, ["coder"])
    assert made and group["members"] == ["ted", "coder"]
    texts = [e.payload["text"] for e in world.store.events_for_chat(groups.key(group["group_id"]))]
    assert texts[-1] == "chat talk" and "main talk" not in texts


async def test_a_chat_that_cannot_be_reopened_is_not_delivered_over(world):
    """Its conversation still exists: delivering anyway would start a new one in its place (main chat too)."""
    new = await phone(world)

    async def busy(key, project_id=None):
        raise LiveChatError("CHAT_ACTIVE", "That chat is busy. Try again in a moment.")
    world.registry.ready = busy
    await new.send("chat.send", {"text": "x"}, "ted", msg_id="m1")
    assert await new.error() == "CHAT_ACTIVE"
    said = [piece async for piece in world.gw.live_agent_turn("ted", "hello")]
    assert said == ["That chat is busy. Try again in a moment."]
    assert world.given == [] and world.store.events_for_chat("ted") == []


async def test_turning_voice_on_in_one_chat_leaves_the_others_alone(world, tmp_path):
    def synthesize(agent, script):
        out = tmp_path / "s.mp3"
        out.write_bytes(b"ID3 " + script.encode())
        return [out]
    settings = VoiceSettings(world.store, world.gw.files, hermes_voice=lambda p: {"available": p == "ted"},
                             speak=synthesize)
    world.gw.voice = settings
    world.gw.voice_replies = VoiceReplies(world.gw, settings, synthesize)
    new = await phone(world)
    await world.registry.ready(A)
    await world.registry.ready(B)

    await new.send("voice.settings.set", {"settings": {"speak": "always", "style": "personality"}}, "ted", A)
    done = await new.next("voice.settings.set.result")
    assert done["chat_id"] == A and done["data"]["settings"]["speak"] == "always"
    assert settings.get_settings(A)["speak"] == "always"
    assert settings.get_settings(B)["speak"] == "off" and settings.get_settings("ted")["speak"] == "off"
    assert settings.get_settings("ted")["style"] == "tts" and settings.get_settings(B)["style"] == "tts"

    # The main chat's switch doesn't reach the others, and the agent's voice is shared by all of them.
    await new.send("voice.settings.set", {"settings": {"speak": "voice_notes", "rate": 0.8}}, "ted")
    await new.next("voice.settings.set.result")
    assert settings.get_settings(A)["speak"] == "always" and settings.get_settings(B)["speak"] == "off"
    assert settings.get_settings(B)["rate"] == 0.8
    await new.send("voice.settings.set", {"settings": {"speak": "off", "rate": 0.2}}, "ted", B)
    await new.next("voice.settings.set.result")
    assert settings.get_settings("ted")["speak"] == "voice_notes" and settings.get_settings("ted")["rate"] == 0.2

    # A voice note in a chat with voice off is answered in text.
    world.gw.voice_replies.user_message(B, True)
    await world.gw.publish_message(B, "Typed answer for B, long enough to be spoken if voice were on.")
    await asyncio.sleep(0.2)
    assert not [f for f in await new.frames() if f["type"] == "voice.reply"]
