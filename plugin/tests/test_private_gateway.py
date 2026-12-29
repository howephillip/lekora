"""The ``private.*`` messages (lekora/private_gateway.py), with the real encrypted store and PIN, and a fake
for the sealed room's model."""

import asyncio
import base64
import json
import logging
import threading
import uuid
from pathlib import Path

import pytest

pytest.importorskip("cryptography")

from lekora import private_calls, private_files, private_history  # noqa: E402
from lekora.private_gateway import INTERRUPTED, PrivateGateway, _room, _RoomHistory  # noqa: E402
from lekora.private_history import PrivateHistory  # noqa: E402
from lekora.private_jobs import HermesTimes  # noqa: E402
from lekora.private_room import PrivateRoomError  # noqa: E402
from lekora.private_tools import ToolRoom  # noqa: E402
from test_private_actions import NUMBER, Service  # noqa: E402
from test_private_jobs import Times  # noqa: E402

PIN, OTHER = "274915", "602288"
PHONE_KEY = base64.b64encode(bytes(range(100, 132))).decode()
SECRET = "zebrawick"
AGENTS = [{"profile_id": "ted", "name": "Ted"}, {"profile_id": "default", "name": "Hermes"}]


@pytest.fixture(autouse=True)
def quick_scrypt(monkeypatch):
    monkeypatch.setattr(private_history, "_SCRYPT", {"n": 2 ** 10, "r": 8, "p": 1})


class Storage:
    """PrivatePin's storage, as lekora.db keeps it."""

    def __init__(self):
        self.rows = {}

    def load(self, instance_id):
        return json.loads(self.rows.get(instance_id, "{}"))

    def save(self, instance_id, state):
        self.rows[instance_id] = json.dumps(state)


class Conn:
    def __init__(self):
        self.got = []

    def push(self, text, key=None):
        self.got.append(json.loads(text))

    def of(self, type_):
        return [m["data"] for m in self.got if m["type"] == type_]


class Room:
    """The room's contract: the history it is given, deltas, stop, errors."""

    def __init__(self, world, profile_id, history):
        self.world, self.profile_id, self.history = world, profile_id, history
        self.running = {}

    def available(self):
        return (False, self.world.unavailable) if self.world.unavailable else (True, "")

    def lookup_status(self):
        return False, "no web service is set up for this agent"

    def stop(self, chat_id):
        event = self.running.get(chat_id)
        if event:
            event.set()
        return event is not None

    async def reply(self, chat_id, text, on_delta=None, attachments=()):
        world = self.world
        stopped = self.running[chat_id] = asyncio.Event()
        try:
            past = await asyncio.to_thread(self.history.load, chat_id)
            await asyncio.to_thread(self.history.append, chat_id, "user", text)
            world.asked.append({"agent": self.profile_id, "chat_id": chat_id, "text": text, "past": past,
                                "attachments": {a["name"]: bytes(a["data"]) for a in attachments}})
            if world.propose:       # the agent's tool: it can only ask (private_calls.py)
                world.proposed = private_calls.handle({"number": NUMBER, "purpose": world.propose})
            if world.helper:
                await asyncio.to_thread(self.history.keep_helper, chat_id, dict(world.helper))
            if world.fail:
                raise world.fail
            said = f"Reply to {text}"
            on_delta(said[:5])
            if world.hold is not None:
                waits = [asyncio.ensure_future(world.hold.wait()), asyncio.ensure_future(stopped.wait())]
                try:
                    await asyncio.wait(waits, return_when=asyncio.FIRST_COMPLETED)
                finally:
                    for wait in waits:
                        wait.cancel()
            if stopped.is_set():
                said = said[:5]
            else:
                on_delta(said[5:])
            await asyncio.to_thread(self.history.append, chat_id, "assistant", said)
            return said
        finally:
            self.running.pop(chat_id, None)


class Memory:
    def recall(self, home, query):
        return ""

    def notes(self, home):
        return ""

    def status(self, home):
        from lekora.private_memory import Status
        return Status("mem0", False, "Ted only has its memory notes.")


class World:
    def __init__(self, tmp_path):
        self.tmp = tmp_path
        self.storage = Storage()
        self.asked, self.fail, self.hold, self.unavailable = [], None, None, ""
        self.copies = {}
        self.helper = None
        self.propose, self.proposed = "", ""
        self.gateway = self.make()

    def make(self, **kwargs):
        def envelope(type_, data, msg_id=None, profile_id=None):
            return json.dumps({"type": type_, "id": msg_id, "data": data, "profile_id": profile_id})

        kwargs.setdefault("room", lambda agent, home, history, recall, notes: Room(self, agent, history))
        return PrivateGateway(
            PrivateHistory(self.tmp / "private", "inst_a"), self.storage, envelope=envelope,
            profiles=lambda: AGENTS, profile_home=lambda agent: self.tmp / "home" / agent,
            read_chat=lambda agent, session_id: self.copies.get((agent, session_id)), memory=Memory(), **kwargs)

    async def ask(self, conn, type_, _device="phone", **data):
        """The answer's data; an error's data has "code"."""
        msg_id = uuid.uuid4().hex
        if type_ in ("private.pin.set", "private.unlock", "private.pin.change", "private.pin.reset"):
            data.setdefault("phone_key", PHONE_KEY)        # as the user's iPhones send it
            if data["phone_key"] is None:
                del data["phone_key"]
        await self.gateway.handle(conn, _device, type_, msg_id, data)
        answers = [m for m in conn.got if m["id"] == msg_id]
        assert len(answers) == 1, answers
        assert answers[0]["type"] in (f"{type_}.result", "error")
        return answers[0]["data"]

    async def phone(self, device="phone", pin=PIN):
        conn = Conn()
        if self.gateway.pin.is_set():
            assert await self.ask(conn, "private.unlock", device, pin=pin) == {}
        else:
            assert await self.ask(conn, "private.pin.set", device, pin=pin) == {}
        return conn

    async def project(self, conn, name="Engagement", goal=""):
        return (await self.ask(conn, "private.project.create", name=name, goal=goal))["project"]["project_id"]

    async def send(self, conn, chat_id, text, project_id=None, **more):
        more.setdefault("client_id", uuid.uuid4().hex)
        if project_id:
            more["project_id"] = project_id
        return await self.ask(conn, "private.send", chat_id=chat_id, text=text, **more)

    async def upload(self, conn, data, name, mime="text/plain", **where):
        begun = await self.ask(conn, "private.file.begin", name=name, mime=mime, size=len(data), **where)
        step = begun["chunk_size"]
        for offset in range(0, len(data), step):
            piece = base64.b64encode(data[offset:offset + step]).decode()
            await self.ask(conn, "private.file.chunk", upload_id=begun["upload_id"], offset=offset, data=piece)
        return (await self.ask(conn, "private.file.end", upload_id=begun["upload_id"]))["file"]

    async def settle(self):
        for _ in range(500):
            if not self.gateway.busy():
                return
            await asyncio.sleep(0.01)
        raise AssertionError("a turn didn't finish")

    async def until(self, check):
        for _ in range(500):
            if check():
                return
            await asyncio.sleep(0.01)
        raise AssertionError("never happened")

    async def messages(self, conn, chat_id):
        return (await self.ask(conn, "private.history", chat_id=chat_id))["messages"]

    def on_disk(self, word):
        return [p for p in self.tmp.rglob("*") if p.is_file() and word.encode() in p.read_bytes()]


@pytest.fixture
async def world(tmp_path):
    w = World(tmp_path)
    yield w
    await w.gateway.close()


def chat(agent="ted"):
    return f"{agent}.p-{uuid.uuid4().hex}"


def said(messages):
    return [(m["role"], m["text"]) for m in messages]


# ---- the PIN ---------------------------------------------------------------

async def test_locked_connections_get_nothing(world):
    owner = await world.phone()
    project_id, chat_id = await world.project(owner), chat()
    stranger = Conn()
    world.gateway.disconnect(Conn())
    for type_, (_, needs_unlock) in PrivateGateway._REQUESTS.items():
        if needs_unlock:
            answer = await world.ask(stranger, type_, chat_id=chat_id, project_id=project_id, text=SECRET,
                                     client_id="c1", name="x", size=1, profile_id="ted")
            assert answer["code"] == "PRIVATE_LOCKED", type_
    await world.send(owner, chat_id, f"the {SECRET} is under the stairs", project_id)
    await world.settle()
    assert [m["type"] for m in stranger.got] == ["error"] * len(stranger.got)
    assert SECRET not in json.dumps(stranger.got) and "Engagement" not in json.dumps(stranger.got)
    assert not world.asked[0]["past"]


async def test_lock_and_disconnect_end_access(world):
    conn = await world.phone()
    assert await world.ask(conn, "private.lock") == {}
    assert (await world.ask(conn, "private.list"))["code"] == "PRIVATE_LOCKED"
    assert await world.ask(conn, "private.unlock", pin=PIN) == {}
    world.gateway.disconnect(conn)
    assert (await world.ask(conn, "private.list"))["code"] == "PRIVATE_LOCKED"


async def test_status_and_hello(world):
    conn = Conn()
    assert await world.ask(conn, "private.status") == {"pin_set": False, "unlocked": False, "wait_seconds": 0,
                                                       "can_reset": False}
    assert (await world.ask(conn, "private.unlock", pin=PIN))["code"] == "PIN_NOT_SET"
    assert (await world.ask(conn, "private.pin.set", pin="12"))["code"] == "PIN_FORMAT"
    await world.ask(conn, "private.pin.set", pin=PIN)
    assert (await world.ask(conn, "private.pin.set", pin=OTHER))["code"] == "PIN_ALREADY_SET"
    assert world.gateway.hello("phone") == {"pin_set": True, "rev": 0, "can_reset": False}


async def test_the_store_is_the_only_pin_check(world):
    await world.phone()
    stored = world.storage.rows.get("inst_a", "{}")
    assert not {"pin", "hash", "salt"} & set(json.loads(stored))
    # Whatever lekora.db says, only the store's key decides.
    world.storage.rows["inst_a"] = json.dumps({"pin": {"salt": "00", "hash": "00", "n": 2, "r": 8, "p": 1}})
    assert (await world.ask(Conn(), "private.unlock", pin=OTHER))["code"] == "PIN_WRONG"
    assert await world.ask(Conn(), "private.unlock", pin=PIN) == {}
    world.storage.rows.clear()
    assert (await world.ask(Conn(), "private.pin.set", pin=OTHER))["code"] == "PIN_ALREADY_SET"


async def test_wrong_tries_wait_even_after_a_restart(world):
    await world.phone()
    conn = Conn()
    for left in (4, 3, 2, 1, 0):
        answer = await world.ask(conn, "private.unlock", pin=OTHER)
        assert (answer["code"], answer["tries_left"]) == ("PIN_WRONG", left)
    assert answer["wait_seconds"] == 60
    world.gateway = world.make()
    assert (await world.ask(conn, "private.unlock", pin=PIN))["code"] == "PIN_WAIT"
    assert (await world.ask(conn, "private.pin.change", old=PIN, new=OTHER))["code"] == "PIN_WAIT"


async def test_changing_the_pin_locks_the_others(world):
    one, two = await world.phone(), await world.phone("tablet")
    project_id = await world.project(one)
    assert (await world.ask(one, "private.pin.change", old=OTHER, new=OTHER))["code"] == "PIN_WRONG"
    assert await world.ask(one, "private.pin.change", old=PIN, new=OTHER) == {}
    assert two.of("private.locked") == [{}] and not one.of("private.locked")
    assert (await world.ask(two, "private.list"))["code"] == "PRIVATE_LOCKED"
    assert [p["project_id"] for p in (await world.ask(one, "private.list"))["projects"]] == [project_id]
    assert (await world.ask(two, "private.unlock", pin=PIN))["code"] == "PIN_WRONG"
    assert await world.ask(two, "private.unlock", pin=OTHER) == {}
    assert len((await world.ask(two, "private.list"))["projects"]) == 1


async def test_a_forgotten_pin_erases_and_needs_a_fresh_pairing(world):
    conn = await world.phone()
    chat_id = chat()
    await world.send(conn, chat_id, SECRET, await world.project(conn))
    await world.settle()
    other = Conn()
    assert (await world.ask(other, "private.pin.reset", new=OTHER))["code"] == "INVALID_REQUEST"
    assert (await world.ask(other, "private.pin.reset", new=OTHER, erase=True))["code"] == "PIN_NO_RESET"
    world.gateway.paired("phone2")
    assert (await world.ask(other, "private.status", "phone2"))["can_reset"] is True
    assert await world.ask(other, "private.pin.reset", "phone2", new=OTHER, erase=True) == {}
    listed = await world.ask(other, "private.list", "phone2")
    assert listed["projects"] == [] and listed["chats"] == []
    assert (await world.ask(conn, "private.list"))["code"] == "PRIVATE_LOCKED"
    assert (await world.ask(other, "private.pin.reset", "phone2", new=PIN, erase=True))["code"] == "PIN_NO_RESET"


async def test_a_lost_store_is_not_no_pin(world):
    await world.phone()
    (world.tmp / "private" / "history.db").unlink()
    conn = Conn()
    assert (await world.ask(conn, "private.status"))["pin_set"] is True
    assert (await world.ask(conn, "private.pin.set", pin=OTHER))["code"] == "PRIVATE_DAMAGED"
    assert (await world.ask(conn, "private.unlock", pin=PIN))["code"] == "PRIVATE_DAMAGED"
    world.gateway.paired("phone")
    assert await world.ask(conn, "private.pin.reset", new=OTHER, erase=True) == {}


# ---- projects and chats ----------------------------------------------------

async def test_projects_and_a_chat(world):
    conn, other = await world.phone(), await world.phone("tablet")
    project_id = await world.project(conn, "Engagement", "Plan the evening")
    assert other.of("private.changed") == [{"what": "projects", "project_id": project_id}]
    assert not conn.of("private.changed")
    chat_id = chat()
    sent = await world.send(conn, chat_id, "Her favourite flowers?", project_id, client_id="c1")
    assert sent["message"]["role"] == "user" and sent["message"]["client_id"] == "c1"
    await world.settle()

    reply = conn.of("private.message")[0]["message"]
    assert (reply["role"], reply["text"], reply["reply_to"]) == \
        ("assistant", "Reply to Her favourite flowers?", sent["message"]["seq"])
    assert conn.of("private.draft")[-1] == {"chat_id": chat_id, "draft_id": reply["draft_id"],
                                            "text": "Reply to Her favourite flowers?"}
    assert [t["active"] for t in conn.of("private.typing")] == [True, False]
    assert [m["message"]["role"] for m in other.of("private.message")] == ["user", "assistant"]
    assert said(await world.messages(conn, chat_id)) == [
        ("user", "Her favourite flowers?"), ("assistant", "Reply to Her favourite flowers?")]

    listed = await world.ask(conn, "private.list")
    try:        # jobs need Hermes' own reading of times ("every 2h"): without Hermes they aren't offered
        HermesTimes()
        jobs = ["jobs"]
    except ImportError:
        jobs = []
    assert listed["capabilities"] == ["talk", "lookup", "memos", *jobs, "calls"]
    (project,), (summary,) = listed["projects"], listed["chats"]
    assert (project["name"], project["goal"], project["chats"], project["files"]) == \
        ("Engagement", "Plan the evening", 1, 0)
    assert (summary["chat_id"], summary["profile_id"], summary["project_id"], summary["title"], summary["working"]) \
        == (chat_id, "ted", project_id, "Her favourite flowers?", False)

    assert (await world.ask(conn, "private.rename", chat_id=chat_id, title="Flowers"))["title"] == "Flowers"
    updated = await world.ask(conn, "private.project.update", project_id=project_id, name="The plan")
    assert (updated["project"]["name"], updated["project"]["goal"]) == ("The plan", "Plan the evening")
    got = await world.ask(conn, "private.project.get", project_id=project_id)
    assert (got["project"]["name"], got["chats"][0]["title"], got["files"]) == ("The plan", "Flowers", [])


async def test_a_chat_needs_a_private_project(world):
    conn = await world.phone()
    assert (await world.send(conn, chat(), "hi"))["code"] == "UNKNOWN_CHAT"
    assert (await world.send(conn, chat(), "hi", "pp_" + "0" * 32))["code"] == "UNKNOWN_PROJECT"
    assert (await world.send(conn, chat("nobody"), "hi"))["code"] == "UNKNOWN_PROFILE"
    assert (await world.send(conn, "ted.c-" + "a" * 32, "hi"))["code"] == "INVALID_REQUEST"
    assert (await world.ask(conn, "private.history", chat_id=chat()))["code"] == "UNKNOWN_CHAT"
    assert world.asked == []


async def test_sending_again_does_not_ask_twice(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    first = await world.send(conn, chat_id, "once", project_id, client_id="c1")
    await world.settle()
    again = await world.send(conn, chat_id, "once", client_id="c1")
    await world.settle()
    assert again["message"]["seq"] == first["message"]["seq"] and len(world.asked) == 1


async def test_a_second_message_waits_and_the_model_sees_them_in_order(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "one", project_id)
    await world.until(lambda: world.asked)
    await world.send(conn, chat_id, "two")
    shown = await world.ask(conn, "private.history", chat_id=chat_id)
    assert said(shown["messages"]) == [("user", "one"), ("user", "two")] and shown["working"]
    assert shown["draft"]["text"] == "Reply"
    assert world.gateway.busy() == 2 and len(world.asked) == 1
    world.hold.set()
    await world.settle()
    assert world.asked[1]["past"] == [{"role": "user", "content": "one"},
                                      {"role": "assistant", "content": "Reply to one"}]
    await world.send(conn, chat_id, "three")
    await world.settle()
    assert [m["content"] for m in world.asked[2]["past"]] == ["one", "Reply to one", "two", "Reply to two"]


async def test_stop_keeps_the_partial_reply(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "one", project_id)
    await world.until(lambda: world.asked)
    await world.send(conn, chat_id, "two")
    assert (await world.ask(conn, "private.stop", chat_id=chat_id))["stopped"] is True
    await world.settle()
    shown = await world.messages(conn, chat_id)
    assert said(shown) == [("user", "one"), ("user", "two"), ("assistant", "Reply"), ("notice", "Stopped.")]
    assert len(world.asked) == 1
    assert (await world.ask(conn, "private.stop", chat_id=chat_id))["stopped"] is False


async def test_slash_commands(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    assert (await world.send(conn, chat_id, "/new", project_id))["code"] == "NOT_SUPPORTED"
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "/etc/hosts is a file", project_id)
    await world.until(lambda: world.asked)
    assert (await world.send(conn, chat_id, "/stop"))["stopped"] is True
    await world.settle()
    assert [m["text"] for m in await world.messages(conn, chat_id)] == ["/etc/hosts is a file", "Reply"]


async def test_locking_mid_reply_saves_it_and_pushes_nothing(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "one", project_id)
    await world.send(conn, chat_id, "two")
    await world.until(lambda: world.asked)
    await world.ask(conn, "private.lock")
    before = len(conn.got)
    world.hold.set()
    await world.settle()
    assert len(conn.got) == before
    again = await world.phone()
    assert [m["role"] for m in await world.messages(again, chat_id)] == ["user", "user", "assistant", "assistant"]


async def test_a_restart_mid_reply_says_so(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "one", project_id)
    await world.until(lambda: world.asked)
    await world.gateway.close()
    world.gateway, world.hold = world.make(), None
    again = await world.phone()
    shown = await world.messages(again, chat_id)
    assert said(shown) == [("user", "one"), ("notice", INTERRUPTED)]
    assert shown[1]["notice"] == "interrupted" and shown[1]["seq"] == shown[0]["seq"]
    await world.send(again, chat_id, "one again")
    await world.settle()
    assert world.asked[-1]["past"] == []


async def test_a_reply_that_fails_is_said_once_and_kept(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    world.fail = PrivateRoomError("The AI model didn't answer (error 500).", "MODEL")
    await world.send(conn, chat_id, "one", project_id)
    await world.settle()
    notice = conn.of("private.message")[-1]["message"]
    assert (notice["notice"], notice["code"]) == ("failed", "MODEL")
    world.fail = RuntimeError(SECRET)
    await world.send(conn, chat_id, "two")
    await world.settle()
    shown = await world.messages(conn, chat_id)
    assert [m["role"] for m in shown] == ["user", "notice", "user", "notice"]
    assert SECRET not in json.dumps(shown)


async def test_nothing_is_saved_when_private_chats_cannot_run(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    world.unavailable = "Private chats are paused until Lekora is updated."
    answer = await world.send(conn, chat_id, "one", project_id)
    assert (answer["code"], answer["reason"]) == ("PRIVATE_UNAVAILABLE", world.unavailable)
    assert (await world.ask(conn, "private.list"))["chats"] == []
    agent = await world.ask(conn, "private.agent", profile_id="ted")
    assert (agent["available"], agent["reason"], agent["lookup"]) == (False, world.unavailable, False)
    world.unavailable = ""
    agent = await world.ask(conn, "private.agent", profile_id="ted")
    assert (agent["available"], agent["memory_readable"], agent["memory_note"]) == \
        (True, False, "Ted only has its memory notes.")


# ---- files -----------------------------------------------------------------

async def test_files_reach_the_agent_and_can_be_read_back(world):
    conn = await world.phone()
    project_id, chat_id = await world.project(conn, goal="A ring"), chat()
    shared = await world.upload(conn, b"Budget: 4000", "budget.txt", project_id=project_id)
    assert (shared["source"], shared["kind"], shared["size"]) == ("upload", "document", 12)
    big = bytes(range(256)) * 4000
    attached = await world.upload(conn, big, "ring.jpg", "image/jpeg", chat_id=chat_id, project_id=project_id)
    assert (await world.ask(conn, "private.list"))["chats"] == []          # not a chat until something is said

    assert (await world.send(conn, chat_id, "x", files=["pf_nope"]))["code"] == "UNKNOWN_FILE"
    sent = await world.send(conn, chat_id, "", files=[attached["file_id"]])
    assert sent["message"]["files"][0]["name"] == "ring.jpg"
    await world.settle()
    got = world.asked[-1]["attachments"]
    assert got["ring.jpg"] == big and got["Project file - budget.txt"] == b"Budget: 4000"
    assert b"A ring" in got["About this project.txt"]
    await world.send(conn, chat_id, "and now?")
    await world.settle()
    assert world.asked[-1]["past"][0]["content"] == "[Attached: ring.jpg]"
    assert world.asked[-1]["attachments"]["Earlier in this chat - ring.jpg"] == big

    read, offset = b"", 0
    while True:
        piece = await world.ask(conn, "private.file.read", file_id=attached["file_id"], offset=offset)
        read += base64.b64decode(piece["data"])
        offset = len(read)
        if piece["done"]:
            break
    assert read == big

    assert (await world.ask(conn, "private.project.file.remove", project_id=project_id,
                            file_id=attached["file_id"]))["code"] == "UNKNOWN_FILE"   # a chat's, not the project's
    await world.ask(conn, "private.project.file.remove", project_id=project_id, file_id=shared["file_id"])
    left = (await world.ask(conn, "private.project.get", project_id=project_id))["files"]
    assert left == [{**attached, "added": False}]                             # what was sent in its chats
    assert (await world.ask(conn, "private.file.read", file_id=shared["file_id"], offset=0))["code"] == "UNKNOWN_FILE"


async def test_uploads_are_checked_and_belong_to_one_connection(world):
    conn, other = await world.phone(), await world.phone("tablet")
    project_id = await world.project(conn)
    assert (await world.ask(conn, "private.file.begin", name="a", size=60 * 1024 * 1024,
                            project_id=project_id))["code"] == "FILE_TOO_LARGE"
    assert (await world.ask(conn, "private.file.begin", name="a", size=1))["code"] == "UNKNOWN_PROJECT"
    begun = await world.ask(conn, "private.file.begin", name="../../a.txt", size=4, project_id=project_id)
    upload_id = begun["upload_id"]
    assert (await world.ask(other, "private.file.chunk", upload_id=upload_id, offset=0,
                            data="YWI="))["code"] == "UNKNOWN_FILE"
    assert (await world.ask(conn, "private.file.chunk", upload_id=upload_id, offset=2,
                            data="YWI="))["code"] == "INVALID_FILE"
    assert (await world.ask(conn, "private.file.end", upload_id=upload_id))["code"] == "INVALID_FILE"
    await world.ask(conn, "private.file.chunk", upload_id=upload_id, offset=0, data="YWJjZA==")
    assert (await world.ask(conn, "private.file.end", upload_id=upload_id))["file"]["name"] == "a.txt"
    begun = await world.ask(conn, "private.file.begin", name="b", size=4, project_id=project_id)
    await world.ask(conn, "private.lock")
    await world.ask(conn, "private.unlock", pin=PIN)
    assert (await world.ask(conn, "private.file.end", upload_id=begun["upload_id"]))["code"] == "UNKNOWN_FILE"


async def test_an_ordinary_chat_copied_in(world):
    conn = await world.phone()
    project_id, chat_id = await world.project(conn), chat()
    world.copies[("ted", "s1")] = ("Flowers", [{"role": "user", "text": "She loves peonies"},
                                              {"role": "assistant", "text": "Noted."}])
    assert (await world.ask(conn, "private.project.chat.copy", project_id=project_id, profile_id="ted",
                            session_id="gone"))["code"] == "UNKNOWN_CHAT"
    copied = (await world.ask(conn, "private.project.chat.copy", project_id=project_id, profile_id="ted",
                              session_id="s1"))["file"]
    assert (copied["name"], copied["source"]) == ("Flowers.txt", "chat_copy")
    await world.send(conn, chat_id, "what did I say?", project_id)
    await world.settle()
    body = world.asked[-1]["attachments"]["Project file - Flowers.txt"].decode()
    assert "You: She loves peonies" in body and "Ted: Noted." in body


# ---- deleting --------------------------------------------------------------

async def test_deleting_a_chat_mid_reply_leaves_nothing(world):
    conn, other = await world.phone(), await world.phone("tablet")
    project_id, chat_id = await world.project(conn), chat()
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "one", project_id)
    await world.send(conn, chat_id, "two")
    await world.until(lambda: world.asked)
    assert await world.ask(conn, "private.delete", chat_id=chat_id) == {"chat_id": chat_id}
    assert world.gateway.busy() == 0
    assert other.of("private.changed")[-1] == {"what": "chats", "project_id": project_id, "chat_id": chat_id}
    assert (await world.ask(conn, "private.history", chat_id=chat_id))["code"] == "UNKNOWN_CHAT"
    session = world.gateway._sessions[conn]
    assert world.gateway.history.load(session, chat_id) == []


async def test_deleting_a_project_takes_everything_in_it(world):
    conn = await world.phone()
    project_id, keep = await world.project(conn), await world.project(conn, "Other")
    chat_id, only_upload, kept = chat(), chat(), chat()
    await world.upload(conn, b"x", "a.txt", project_id=project_id)
    await world.upload(conn, b"y", "b.txt", chat_id=only_upload, project_id=project_id)
    await world.send(conn, chat_id, "one", project_id)
    await world.send(conn, kept, "stays", keep)
    await world.settle()
    await world.ask(conn, "private.project.delete", project_id=project_id)
    session = world.gateway._sessions[conn]
    left = {row["chat_id"] for row in world.gateway.history.list_chats(session)}
    assert left == {keep, kept}


# ---- what stays ------------------------------------------------------------

async def test_no_private_word_is_readable_on_disk_or_logged(world, caplog):
    caplog.set_level(logging.DEBUG)
    conn = await world.phone()
    project_id, chat_id = await world.project(conn, f"{SECRET} name", f"{SECRET} goal"), chat()
    await world.upload(conn, f"{SECRET} file".encode(), f"{SECRET}.txt", project_id=project_id)
    await world.upload(conn, f"{SECRET} attached".encode(), "a.txt", chat_id=chat_id, project_id=project_id)
    world.copies[("ted", "s1")] = (f"{SECRET} title", [{"role": "user", "text": SECRET}])
    await world.ask(conn, "private.project.chat.copy", project_id=project_id, profile_id="ted", session_id="s1")
    await world.send(conn, chat_id, f"{SECRET} said")
    await world.settle()
    await world.ask(conn, "private.rename", chat_id=chat_id, title=f"{SECRET} renamed")
    world.fail = ValueError(f"{SECRET} in an error")
    await world.send(conn, chat_id, f"{SECRET} again")
    await world.settle()
    assert world.on_disk(SECRET) == []
    assert SECRET not in caplog.text and SECRET not in json.dumps(world.storage.rows)


async def test_revoked_phones_hear_nothing(world):
    revoked = set()
    world.gateway = world.make(is_active=lambda device: device not in revoked)
    conn, other = await world.phone(), await world.phone("tablet")
    revoked.add("tablet")
    await world.project(conn)
    assert other.of("private.changed") == []


async def test_nonsense_is_answered_not_raised(world, caplog):
    conn = await world.phone()
    project_id = await world.project(conn)
    for type_ in [*PrivateGateway._REQUESTS, "private.nope"]:
        for junk in ({}, {"chat_id": 5, "project_id": [], "file_id": {}, "upload_id": [], "profile_id": {}},
                     {"chat_id": chat(), "project_id": project_id, "name": None, "size": "9", "limit": "a",
                      "pin": 123456, "old": None, "new": [], "text": 4, "files": "x", "title": 0}):
            if type_ == "private.lock":
                continue
            answer = await world.ask(conn, type_, **junk)
            if type_ not in ("private.list", "private.status", "private.project.get", "private.project.delete", "private.stop"):
                assert answer.get("code"), (type_, junk, answer)
    assert "TypeError" not in caplog.text and "request failed" not in caplog.text


# ---- helpers ---------------------------------------------------------------

async def test_what_a_helper_found_is_kept_and_stays_out_of_the_chat(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    world.helper = {"goal": "find florists", "status": "done", "result": f"{SECRET} and Sons"}
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "one", project_id)
    await world.until(lambda: world.asked)
    (summary,) = (await world.ask(conn, "private.list"))["chats"]
    assert (summary["title"], summary["preview"]) == ("one", "one")
    await world.gateway.close()                       # restarted before the reply: only the helper finished
    world.gateway, world.hold, world.helper = world.make(), None, None
    conn = await world.phone()
    assert said(await world.messages(conn, chat_id)) == [("user", "one"), ("notice", INTERRUPTED)]
    session = world.gateway._sessions[conn]
    (kept,) = [r for r in world.gateway.history.load(session, chat_id) if r["role"] == "helper"]
    assert kept["kind"] == "result" and kept["content"]["result"] == f"{SECRET} and Sons"
    assert "reply_to" not in kept["content"] and world.on_disk(SECRET) == []

    await world.send(conn, chat_id, "two")
    await world.settle()
    await world.send(conn, chat_id, "three")
    await world.settle()
    assert [m["content"] for m in world.asked[-1]["past"]] == ["two", "Reply to two"]
    assert SECRET not in json.dumps(conn.got)


async def test_a_helper_of_a_deleted_chat_writes_nothing(world):
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "one", project_id)
    await world.until(lambda: world.asked)
    history = _RoomHistory(world.gateway, "ted")
    await world.ask(conn, "private.delete", chat_id=chat_id)
    history.keep_helper(chat_id, {"goal": "g", "status": "done", "result": "r"})
    history.keep_helper(chat(), {"goal": "g", "status": "done", "result": "r"})   # no reply being written
    assert world.gateway.history.load(world.gateway._sessions[conn], chat_id) == []


def test_the_room_used_can_keep_what_helpers_find(tmp_path):
    room = _room("ted", tmp_path, _RoomHistory(None, "ted"), lambda q: "", lambda: "")
    assert isinstance(room, ToolRoom) and room._keep is not None


# ---- with the real room ----------------------------------------------------

class RealRoom(ToolRoom):
    """The real room's turn handling and history calls, without Hermes or a model."""

    heard: list = []

    def available(self):
        return True, ""

    def _in_profile(self, work):
        return work()

    def _ask(self, turn, chat_id, text, files, past, notes, recalled, offered, share, streamed, emit):
        RealRoom.heard.append((text, past, [name for name, _, _ in files]))
        self._keep(chat_id, {"goal": text, "status": "done", "result": "found"})
        streamed.append(f"Reply to {text}")
        emit(streamed[-1])
        return streamed[-1], ""


async def test_the_real_room_reads_and_writes_the_store(world):
    RealRoom.heard = []
    world.gateway = world.make(room=RealRoom)
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    await world.send(conn, chat_id, "one", project_id)
    await world.send(conn, chat_id, "two")
    await world.settle()
    assert sorted(m["role"] for m in await world.messages(conn, chat_id)) == ["assistant", "assistant", "user", "user"]
    records = world.gateway.history.load(world.gateway._sessions[conn], chat_id)
    assert [r["content"]["goal"] for r in records if r["role"] == "helper"] == ["one", "two"]
    assert RealRoom.heard[1] == ("two", [{"role": "user", "content": "one"},
                                         {"role": "assistant", "content": "Reply to one"}],
                                 ["About this project.txt"])
    assert Path(world.tmp, "private", "history.db").is_file()


# ---- jobs ------------------------------------------------------------------

async def _planned(world, clock, **kwargs):
    """A gateway whose jobs go by a clock the test sets, and a chat to put them in."""
    await world.gateway.close()
    world.gateway = world.make(times=Times(clock), **kwargs)
    conn = await world.phone()
    project_id, chat_id = await world.project(conn, goal="A ring"), chat()
    await world.send(conn, chat_id, "her favourite flowers are peonies", project_id)
    await world.settle()
    return conn, project_id, chat_id


def _said_by_jobs(conn):
    return [m["message"] for m in conn.of("private.message") if m["message"].get("job_id")]


async def test_a_background_job_runs_and_reports_into_its_chat(world, clock):
    conn, _, chat_id = await _planned(world, clock)
    stranger = Conn()
    job = (await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="find florists", name="Florists"))["job"]
    assert (job["chat_id"], job["profile_id"], job["name"]) == (chat_id, "ted", "Florists")
    await world.until(lambda: _said_by_jobs(conn) and not world.gateway.busy())
    (report,) = _said_by_jobs(conn)
    assert report["role"] == "assistant" and "Reply to find florists" in report["text"]
    assert world.asked[-1]["past"][0]["content"] == "her favourite flowers are peonies"
    assert b"A ring" in world.asked[-1]["attachments"]["About this project.txt"]
    assert conn.of("private.job.delta")[-1]["job_id"] == job["id"]
    assert conn.of("private.job.changed")[-1]["job"]["last_status"] == "ok"
    assert stranger.got == []
    (listed,) = (await world.ask(conn, "private.job.list", chat_id=chat_id))["jobs"]
    assert listed["id"] == job["id"]
    assert said(await world.messages(conn, chat_id))[-1] == ("assistant", report["text"])
    assert [c["chat_id"] for c in (await world.ask(conn, "private.list"))["chats"]] == [chat_id]
    await world.send(conn, chat_id, "which one?")
    await world.settle()
    assert world.asked[-1]["past"][-1] == {"role": "assistant", "content": report["text"]}
    assert world.on_disk("florists") == []


async def test_jobs_run_locked_and_go_with_their_chat(world, clock):
    conn, project_id, chat_id = await _planned(world, clock)
    job = (await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="check prices",
                           schedule="every 1h"))["job"]
    await world.ask(conn, "private.lock")
    heard = len(conn.got)
    clock.advance(hours=1, seconds=1)
    world.gateway.jobs._wake.set()
    await world.until(lambda: len(world.asked) == 2 and not world.gateway.busy())
    assert len(conn.got) == heard
    assert (await world.ask(conn, "private.job.list"))["code"] == "PRIVATE_LOCKED"
    conn = await world.phone()
    assert "Reply to check prices" in (await world.messages(conn, chat_id))[-1]["text"]
    assert (await world.ask(conn, "private.job.pause", job_id=job["id"]))["job"]["state"] == "paused"
    assert (await world.ask(conn, "private.job.resume", job_id=job["id"]))["job"]["state"] == "scheduled"
    assert (await world.ask(conn, "private.job.stop", job_id=job["id"]))["stopped"] is False
    await world.ask(conn, "private.delete", chat_id=chat_id)
    assert (await world.ask(conn, "private.job.list"))["jobs"] == []
    session = world.gateway._sessions[conn]
    left = {row["chat_id"] for row in world.gateway.history.list_chats(session)}
    assert left == {project_id}


async def test_a_job_can_start_a_new_chat_of_a_project(world, clock):
    conn, project_id, _ = await _planned(world, clock)
    other, new = await world.phone("phone2"), chat()
    assert (await world.ask(conn, "private.job.create", chat_id=new, prompt="x"))["code"] == "UNKNOWN_CHAT"
    assert (await world.ask(conn, "private.job.create", chat_id=new, prompt="x",
                            project_id="pp_" + "0" * 32))["code"] == "UNKNOWN_PROJECT"
    refused = await world.ask(conn, "private.job.create", chat_id=new, prompt="x", project_id=project_id,
                              schedule="whenever")
    assert refused["code"] == "INVALID_SCHEDULE"
    session = world.gateway._sessions[conn]
    assert new not in {row["chat_id"] for row in world.gateway.history.list_chats(session)}
    job = (await world.ask(conn, "private.job.create", chat_id=new, prompt="compare rings", schedule="in 1h",
                           project_id=project_id))["job"]
    assert job["chat_id"] == new
    assert other.of("private.changed")[-1]["chat_id"] == new
    listed = {c["chat_id"]: c for c in (await world.ask(conn, "private.list"))["chats"]}
    assert (listed[new]["title"], listed[new]["project_id"], listed[new]["preview"]) == ("compare rings",
                                                                                         project_id, "")
    assert await world.messages(conn, new) == []
    clock.advance(hours=2)
    world.gateway.jobs._wake.set()
    await world.until(lambda: _said_by_jobs(conn) and not world.gateway.busy())
    assert b"A ring" in world.asked[-1]["attachments"]["About this project.txt"]
    assert conn.of("private.job.changed")[-1]["job"]["running"] is False
    await world.send(conn, new, "and the price?")
    await world.settle()
    assert [role for role, _ in said(await world.messages(conn, new))] == ["assistant", "user", "assistant"]


async def test_job_requests_are_checked(world, clock):
    conn, project_id, chat_id = await _planned(world, clock)
    assert (await world.ask(conn, "private.job.create", chat_id=chat(), prompt="x"))["code"] == "UNKNOWN_CHAT"
    assert (await world.ask(conn, "private.job.create", chat_id=chat_id, prompt=""))["code"] == "INVALID_REQUEST"
    assert (await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="x",
                            schedule="whenever"))["code"] == "INVALID_SCHEDULE"
    for type_ in ("private.job.run", "private.job.stop", "private.job.pause", "private.job.delete"):
        assert (await world.ask(conn, type_, job_id="pj_nope"))["code"] == "UNKNOWN_JOB"
        assert (await world.ask(conn, type_))["code"] == "INVALID_REQUEST"
    assert (await world.ask(conn, "private.job.nope", job_id="x"))["code"] == "INVALID_REQUEST"
    world.unavailable = "Private chats are paused until Lekora is updated."
    assert (await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="x"))["code"] == "PRIVATE_UNAVAILABLE"
    world.unavailable = ""
    job = (await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="x", schedule="in 2h"))["job"]
    assert await world.ask(conn, "private.job.delete", job_id=job["id"]) == {"job_id": job["id"]}
    assert conn.of("private.job.deleted")[-1]["job_id"] == job["id"]


async def test_restarting_holds_jobs_and_running_ones_count_as_busy(world, clock):
    restarting = [True]
    conn, _, chat_id = await _planned(world, clock, restarting=lambda: restarting[0])
    await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="later")
    await asyncio.sleep(0.05)
    assert len(world.asked) == 1
    world.hold, restarting[0] = asyncio.Event(), False
    world.gateway.jobs._wake.set()
    await world.until(lambda: len(world.asked) == 2)
    assert world.gateway.busy() == 1
    world.hold.set()
    await world.until(lambda: not world.gateway.busy())


async def test_deleting_a_project_or_an_agent_or_everything_ends_the_jobs(world, clock):
    conn, project_id, chat_id = await _planned(world, clock)
    make = lambda cid: world.ask(conn, "private.job.create", chat_id=cid, prompt="x", schedule="every 1h")  # noqa: E731
    await make(chat_id)
    await world.ask(conn, "private.project.delete", project_id=project_id)
    assert (await world.ask(conn, "private.job.list"))["jobs"] == []

    other = chat()
    await world.send(conn, other, "hello", await world.project(conn))
    await world.settle()
    await make(other)
    await world.gateway.agent_deleted("ted")
    assert (await world.ask(conn, "private.job.list"))["jobs"] == []
    assert [c["chat_id"] for c in (await world.ask(conn, "private.list"))["chats"]] == [other]

    await make(other)
    world.gateway.paired("phone2")
    new = Conn()
    assert await world.ask(new, "private.pin.reset", "phone2", new=OTHER, erase=True) == {}
    assert (await world.ask(new, "private.job.list", "phone2"))["jobs"] == []


async def test_after_a_restart_jobs_wait_for_private_to_be_opened(world, clock):
    conn, _, chat_id = await _planned(world, clock)
    await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="due", schedule="in 1h")
    await world.gateway.close()
    world.gateway = world.make(times=Times(clock))
    clock.advance(hours=2)
    await asyncio.sleep(0.05)
    assert len(world.asked) == 1
    conn = await world.phone()
    await world.until(lambda: len(world.asked) == 2 and not world.gateway.busy())
    assert "Late:" in (await world.messages(conn, chat_id))[-1]["text"]


# ---- calls -----------------------------------------------------------------

def _calls(world):
    service, later = Service(), []
    return service, later, {"providers": {"fish": lambda settings: service}, "sleep": lambda seconds: None,
                            "spawn": later.append}


async def test_a_call_is_proposed_in_a_reply_approved_by_tap_and_reported(world):
    service, later, options = _calls(world)
    world.gateway = world.make(calls=options)
    conn = await world.phone()
    project_id, chat_id = await world.project(conn), chat()
    saved = await world.ask(conn, "private.call.setup.save", profile_id="ted", api_key="sk-peony",
                            agent_id="voice_1", phone_number_id="num_1")
    assert saved["available"] and "sk-peony" not in json.dumps(conn.got)
    world.propose = "Ask whether they have peonies."
    await world.send(conn, chat_id, "call the florist", project_id)
    await world.settle()
    await world.until(lambda: conn.of("private.card"))
    assert "Nothing has been dialled" in world.proposed and service.placed == []
    card = conn.of("private.card")[0]["card"]
    assert [m["role"] for m in await world.messages(conn, chat_id)] == ["user", "assistant"]

    listed = await world.ask(conn, "private.call.list", chat_id=chat_id)
    assert [c["card_id"] for c in listed["cards"]] == [card["card_id"]]
    assert (await world.ask(Conn(), "private.card.approve", card_id=card["card_id"]))["code"] == "PRIVATE_LOCKED"
    assert (await world.ask(conn, "private.card.approve", card_id=card["card_id"]))["state"] == "placed"
    assert service.placed == [NUMBER]
    for follow in later:
        follow()
    await world.until(lambda: conn.of("private.call.changed") and conn.of("private.call.changed")[-1]["state"]
                      == "erased")
    shown = await world.messages(conn, chat_id)
    assert [m["role"] for m in shown] == ["user", "assistant", "assistant"] and "Yes, we do." in shown[-1]["text"]
    world.propose = ""
    await world.send(conn, chat_id, "what did they say?")
    await world.settle()
    assert "Yes, we do." in world.asked[-1]["past"][-1]["content"]
    assert (await world.ask(conn, "private.card.approve", card_id=card["card_id"]))["code"] == "CALL_EXPIRED"
    assert (await world.ask(conn, "private.call.nope"))["code"] == "INVALID_REQUEST"
    assert world.on_disk("sk-peony") == [] and world.on_disk("5550123") == []


async def test_calls_cannot_be_proposed_outside_a_private_reply(world):
    assert "aren't connected" in private_calls.handle({"number": NUMBER, "purpose": "x"})


# ---- a Hermes that can't run private chats ---------------------------------

async def test_unsupported_hermes_offers_nothing_new_but_keeps_what_is_there(world, clock):
    world.gateway = world.make(supported=False)
    assert world.gateway.hello("phone") is None
    assert (await world.ask(Conn(), "private.pin.set", pin=PIN))["code"] == "PRIVATE_UNAVAILABLE"
    assert not (world.tmp / "private").exists()

    world.gateway = world.make()
    await world.phone()
    world.gateway = world.make(supported=False)
    assert world.gateway.hello("phone") == {"pin_set": True, "rev": 0, "can_reset": False}
    conn = await world.phone()
    assert (await world.ask(conn, "private.list"))["projects"] == []


# ---- the phone key ---------------------------------------------------------

ELSE_KEY = base64.b64encode(bytes(range(32))).decode()


async def test_every_pin_request_needs_the_phone_key(world):
    conn = Conn()
    for bad in (None, "", "abc", base64.b64encode(bytes(31)).decode(), "*" * 44, 7):
        answer = await world.ask(conn, "private.pin.set", pin=PIN, phone_key=bad)
        assert answer["code"] == "INVALID_REQUEST", bad
    assert not (world.tmp / "private").exists()
    await world.phone()
    for type_, data in (("private.unlock", {"pin": PIN}), ("private.pin.change", {"old": PIN, "new": OTHER}),
                        ("private.pin.reset", {"new": OTHER, "erase": True})):
        assert (await world.ask(conn, type_, phone_key=None, **data))["code"] == "INVALID_REQUEST"
    assert not world.storage.load("inst_a").get("fails")


async def test_a_phone_without_the_key_is_told_and_not_counted(world, caplog):
    caplog.set_level(logging.DEBUG)
    owner = await world.phone()
    other = Conn()
    for pin in (OTHER, PIN) * 4:
        refused = await world.ask(other, "private.unlock", pin=pin, phone_key=ELSE_KEY)
        assert (refused["code"], refused["reason"]) == ("PRIVATE_PHONE_KEY", private_history.NO_PHONE_KEY)
    changed = await world.ask(owner, "private.pin.change", old=PIN, new=OTHER, phone_key=ELSE_KEY)
    assert changed["code"] == "PRIVATE_PHONE_KEY"
    assert await world.ask(other, "private.unlock", pin=PIN) == {}
    assert await world.ask(owner, "private.pin.change", old=PIN, new=OTHER) == {}

    # It is in no answer, log, stored row or file.
    ours = base64.b64decode(PHONE_KEY)
    said = json.dumps([owner.got, other.got]) + caplog.text + json.dumps(world.storage.rows)
    for key in (PHONE_KEY, ELSE_KEY, ours.hex()):
        assert key not in said and not world.on_disk(key)
    assert not any(ours in p.read_bytes() for p in world.tmp.rglob("*") if p.is_file())


# ---- a locked connection is told nothing -----------------------------------

async def test_an_answer_is_dropped_if_the_connection_was_locked_meanwhile(world):
    conn = await world.phone()
    real = world.gateway._memory.status

    def locks_meanwhile(home):
        world.gateway._lock_out(conn)
        return real(home)

    world.gateway._memory.status = locks_meanwhile
    answer = await world.ask(conn, "private.agent", profile_id="ted")
    assert answer["code"] == "PRIVATE_LOCKED" and "memory_note" not in answer
    assert await world.ask(conn, "private.lock") == {}                    # PIN requests are answered
    assert (await world.ask(conn, "private.status"))["unlocked"] is False


async def test_a_pin_change_waits_for_the_request_under_way(world):
    reading, changer = await world.phone("a"), await world.phone("b")
    started, go = threading.Event(), threading.Event()
    real = world.gateway._memory.status

    def slow(home):
        started.set()
        go.wait(5)
        return real(home)

    world.gateway._memory.status = slow
    asking = asyncio.create_task(world.ask(reading, "private.agent", "a", profile_id="ted"))
    await world.until(started.is_set)
    changing = asyncio.create_task(world.ask(changer, "private.pin.change", "b", old=PIN, new=OTHER))
    await asyncio.sleep(0.1)
    assert not changing.done()
    go.set()
    assert (await asking)["profile_id"] == "ted"      # answered whole, then locked
    assert await changing == {}
    assert reading.got[-1]["type"] == "private.locked"


# ---- nothing removed stays in a job's memory --------------------------------

async def test_what_is_removed_or_changed_leaves_the_jobs_memory(world, clock):
    conn, project_id, chat_id = await _planned(world, clock)
    held = lambda: str(world.gateway.jobs._context)  # noqa: E731
    paper = await world.upload(conn, SECRET.encode(), "plan.txt", project_id=project_id)
    await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="x", schedule="every 1h")
    assert SECRET in held() and "A ring" in held()

    await world.ask(conn, "private.project.file.remove", project_id=project_id, file_id=paper["file_id"])
    assert SECRET not in held() and "A ring" in held()

    await world.ask(conn, "private.project.update", project_id=project_id, goal="A necklace")
    assert "A ring" not in held() and "A necklace" in held()

    other = chat()
    await world.send(conn, other, "secondchat words", project_id)
    await world.settle()
    await world.ask(conn, "private.job.create", chat_id=other, prompt="y", schedule="every 1h")
    assert "secondchat" in held()
    await world.ask(conn, "private.delete", chat_id=other)
    assert "secondchat" not in held() and "peonies" in held()
    await world.ask(conn, "private.project.delete", project_id=project_id)
    assert world.gateway.jobs._context == {}


# ---- a deleted agent's chats -----------------------------------------------

async def test_a_new_agent_of_the_same_name_does_not_take_over_the_old_ones_chats(world):
    conn = await world.phone()
    project_id, old = await world.project(conn), chat()
    await world.send(conn, old, "for the first ted", project_id)
    await world.settle()
    world.gateway.disconnect(conn)                      # nothing is unlocked: nothing is read
    opened, real = [], world.gateway.history.load
    world.gateway.history.load = lambda *a: opened.append(a)
    await world.gateway.agent_deleted("ted")
    world.gateway.history.load = real
    assert opened == []

    conn = await world.phone()
    (listed,) = (await world.ask(conn, "private.list"))["chats"]
    assert listed["agent_deleted"] is True
    history = await world.ask(conn, "private.history", chat_id=old)
    assert history["agent_deleted"] is True and history["messages"][0]["text"] == "for the first ted"
    asked = len(world.asked)
    refused = await world.send(conn, old, "hello again")
    assert refused["code"] == "UNKNOWN_PROFILE" and "deleted" in refused["reason"]
    upload = await world.ask(conn, "private.file.begin", name="a", size=1, chat_id=old)
    assert upload["code"] == "UNKNOWN_PROFILE"
    assert len(world.asked) == asked

    new = chat()
    await world.send(conn, new, "for the new one", project_id)
    await world.settle()
    assert world.asked[-1]["past"] == []
    chats = {c["chat_id"]: c.get("agent_deleted") for c in (await world.ask(conn, "private.list"))["chats"]}
    assert chats == {old: True, new: None}
    assert "agent_deleted" not in await world.ask(conn, "private.history", chat_id=new)
    assert await world.ask(conn, "private.delete", chat_id=old) == {"chat_id": old}


async def test_jobs_not_read_yet_never_run_for_a_new_agent_of_the_same_name(world, clock):
    conn, _, chat_id = await _planned(world, clock)
    await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="x", schedule="every 1h")
    await world.gateway.close()
    world.gateway = world.make(times=Times(clock))       # Hermes restarted: the jobs aren't read
    await world.gateway.agent_deleted("ted")
    clock.advance(hours=3)
    asked = len(world.asked)
    conn = await world.phone()
    assert (await world.ask(conn, "private.job.list"))["jobs"] == []
    await asyncio.sleep(0.05)
    assert len(world.asked) == asked
    assert (await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="x"))["code"] == "UNKNOWN_PROFILE"
    with world.gateway.history.unlock(PIN, base64.b64decode(PHONE_KEY)) as session:
        assert not [c for c in world.gateway.history.list_chats(session) if c["chat_id"].startswith("~job.")]


async def test_deleting_an_agent_stops_its_reply_and_drops_its_call_cards(world):
    conn = await world.phone()
    project_id, chat_id = await world.project(conn), chat()
    world.hold = asyncio.Event()
    await world.send(conn, chat_id, "hello", project_id)
    await world.until(lambda: world.asked)
    forgotten = []
    world.gateway.actions.forget = forgotten.append
    await world.gateway.agent_deleted("ted")
    assert world.gateway.busy() == 0 and forgotten == [chat_id] and "ted" not in world.gateway._rooms


async def test_deleting_an_agent_before_there_is_a_pin_keeps_nothing(world):
    await world.gateway.agent_deleted("ted")
    assert not (world.tmp / "private").exists()


# ---- what the restart may say ----------------------------------------------

async def test_private_work_is_counted_only_for_an_unlocked_connection(world):
    conn = await world.phone()
    project_id = await world.project(conn)
    world.hold = asyncio.Event()
    await world.send(conn, chat(), "hello", project_id)
    assert world.gateway.busy_for(conn) == 1 and world.gateway.busy_for(Conn()) == 0
    await world.ask(conn, "private.lock")
    assert world.gateway.busy_for(conn) == 0
    world.hold.set()


# ---- the call tool ---------------------------------------------------------

class CallingRoom(RealRoom):
    """The real tool room, whose "model" asks for a call from the thread the room answers on."""

    said: list = []

    def _ask(self, *args):
        CallingRoom.said.append(private_calls.handle({"number": NUMBER, "purpose": "Book a table"}))
        return super()._ask(*args)


async def test_the_real_room_can_propose_a_call(world):
    """The gateway's wrap reaches the room's own thread, so the agent can put a card up (never dial)."""
    CallingRoom.said, RealRoom.heard = [], []
    service, _, options = _calls(world)
    world.gateway = world.make(room=CallingRoom, calls=options)
    conn = await world.phone()
    chat_id, project_id = chat(), await world.project(conn)
    await world.ask(conn, "private.call.setup.save", profile_id="ted", api_key="sk-peony",
                    agent_id="voice_1", phone_number_id="num_1")
    await world.send(conn, chat_id, "call the bistro", project_id)
    await world.settle()
    await world.until(lambda: conn.of("private.card"))
    assert "Nothing has been dialled" in CallingRoom.said[0] and service.placed == []
    assert conn.of("private.card")[0]["card"]["chat_id"] == chat_id


# ---- what a project's card says --------------------------------------------

async def test_a_project_has_an_emoji_kept_only_encrypted(world):
    conn = await world.phone()
    made = (await world.ask(conn, "private.project.create", name="Trip", icon="🦩"))["project"]
    assert made["icon"] == "🦩" and not world.on_disk("🦩")
    plain = (await world.ask(conn, "private.project.create", name="Other", icon="words"))["project"]
    assert plain["icon"] == "📁"                       # as an ordinary project, and when none is sent
    project_id = made["project_id"]
    renamed = await world.ask(conn, "private.project.update", project_id=project_id, name="Japan")
    assert renamed["project"]["icon"] == "🦩"          # an app from before this keeps it
    changed = await world.ask(conn, "private.project.update", project_id=project_id, icon="🗼")
    assert changed["project"]["icon"] == "🗼" and changed["project"]["name"] == "Japan"
    listed = (await world.ask(conn, "private.list"))["projects"]
    assert {p["icon"] for p in listed} == {"🗼", "📁"}
    assert not world.on_disk("🗼") and not world.on_disk("🦩")


async def test_the_lists_say_what_waits_for_the_user(world):
    conn = await world.phone()
    project_id, chat_id = await world.project(conn), chat()
    await world.send(conn, chat_id, "hello", project_id)
    await world.settle()
    assert not {"waiting", "waiting_until", "calling"} & set((await world.ask(conn, "private.list"))["chats"][0])
    card = {"card_id": "c1", "chat_id": chat_id, "expires_at": 4_000_000_000.0}
    world.gateway.actions.calls._cards = {"c1": card}
    listed = (await world.ask(conn, "private.list"))["chats"][0]
    assert listed["waiting"] == 1 and listed["waiting_until"] == 4_000_000_000.0
    opened = await world.ask(conn, "private.project.get", project_id=project_id)
    assert opened["chats"][0]["waiting"] == 1
    world.gateway.actions.calls.cancel("c1")
    assert "waiting" not in (await world.ask(conn, "private.list"))["chats"][0]


# ---- voice memos ------------------------------------------------------------

SOUND = b"RIFFxxxxWAVE" + b"zebrasound" * 90_000        # more than one piece


async def record(world, conn, chat_id, client_id, project_id=None, data=SOUND):
    """A memo's recording, uploaded as the app does it: in pieces, and never ended."""
    begun = await world.ask(conn, "private.file.begin", chat_id=chat_id, name="Voice memo.wav", mime="audio/wav",
                            size=len(data), voice_for=client_id, **({"project_id": project_id} if project_id else {}))
    step = begun["chunk_size"]
    for offset in range(0, len(data), step):
        piece = base64.b64encode(data[offset:offset + step]).decode()
        await world.ask(conn, "private.file.chunk", upload_id=begun["upload_id"], offset=offset, data=piece)
    return begun["upload_id"]


async def memo(world, conn, chat_id, words, client_id, project_id=None):
    upload_id = await record(world, conn, chat_id, client_id, project_id)
    return await world.send(conn, chat_id, words, project_id, client_id=client_id,
                            voice={"upload_id": upload_id, "duration": 2.5, "waveform": [0.1, 1, 0]})


async def fetch(world, conn, file_id):
    data = b""
    while True:
        part = await world.ask(conn, "private.file.read", file_id=file_id, offset=len(data))
        if "code" in part:
            return part["code"]
        data += base64.b64decode(part["data"])
        if part["done"]:
            return data


async def test_a_voice_memo_is_kept_with_its_chat_and_is_none_of_its_files(world):
    conn, other = await world.phone(), await world.phone("ipad")
    project_id = await world.project(conn)
    chat_id = "ted.p-" + "a" * 32
    world.hold = asyncio.Event()
    message = (await memo(world, conn, chat_id, "buy peonies", "m1", project_id))["message"]
    note = message["voice"]
    assert (note["duration"], note["waveform"], message["text"]) == (2.5, [0.1, 1, 0], "buy peonies")
    assert "files" not in message and not world.gateway._uploads
    assert other.of("private.message")[0]["message"]["voice"] == note
    await world.until(lambda: world.asked)
    assert list(world.asked[0]["attachments"]) == ["About this project.txt"]       # the model gets the words only

    # An agent's file tools don't see it: not listed, not found by id or name.
    shelf = _RoomHistory(world.gateway, "ted").files(chat_id)
    with private_files.shelving(shelf):
        for tool in ("lekora_project_files", "lekora_list_artifacts"):
            assert note["file_id"] not in private_files._run(tool, {})
        for tool, args in (("lekora_project_files", {"file": note["file_id"]}),
                           ("lekora_read_artifact", {"artifact_id": "Voice memo.wav"}),
                           ("lekora_send_file", {"file_id": note["file_id"]})):
            assert json.loads(private_files._run(tool, args))["success"] is False
    assert not shelf.made
    world.hold.set()
    await world.settle()

    detail = await world.ask(conn, "private.project.get", project_id=project_id)
    assert detail["files"] == [] and detail["project"]["files"] == 0 and len(detail["chats"]) == 1
    removed = await world.ask(conn, "private.project.file.remove", project_id=project_id, file_id=note["file_id"])
    assert removed["code"] == "UNKNOWN_FILE"
    edited = await world.ask(conn, "private.file.begin", name="a", size=1, replaces=note["file_id"])
    assert edited["code"] == "INVALID_FILE"

    # It's there after locking, and nothing of it is readable on the computer.
    later = await world.phone("later")
    assert (await world.messages(later, chat_id))[0]["voice"] == note
    assert await fetch(world, later, note["file_id"]) == SOUND
    assert not world.on_disk("zebrasound") and not world.on_disk("peonies")


async def test_a_memo_sent_again_keeps_one_recording_and_goes_with_its_chat_or_project(world):
    conn = await world.phone()
    project_id = await world.project(conn)
    first, second = "ted.p-" + "a" * 32, "ted.p-" + "b" * 32
    sent = (await memo(world, conn, first, "one", "m1", project_id))["message"]
    await world.settle()
    again = (await memo(world, conn, first, "one", "m1", project_id))["message"]       # after a lost answer
    await world.settle()
    assert again["voice"] == sent["voice"] and len(world.asked) == 1 and not world.gateway._uploads
    session = world.gateway._sessions[conn]
    assert len(world.gateway.history.list_files(session, private_history.recordings_of(first))) == 1
    other = (await memo(world, conn, second, "two", "m2", project_id))["message"]
    await world.settle()

    assert (await world.ask(conn, "private.delete", chat_id=first)) == {"chat_id": first}
    assert await fetch(world, conn, sent["voice"]["file_id"]) == "UNKNOWN_FILE"
    await world.ask(conn, "private.project.delete", project_id=project_id)
    assert await fetch(world, conn, other["voice"]["file_id"]) == "UNKNOWN_FILE"
    assert world.gateway.history.list_chats(session) == []


async def test_a_recording_can_only_ever_be_a_voice_memo(world):
    conn = await world.phone()
    project_id = await world.project(conn)
    chat_id = "ted.p-" + "a" * 32
    assert (await world.ask(conn, "private.file.begin", name="a", size=1, voice_for="m1",
                            project_id=project_id))["code"] == "INVALID_REQUEST"
    upload_id = await record(world, conn, chat_id, "m1", project_id, b"abc")
    assert (await world.ask(conn, "private.file.end", upload_id=upload_id))["code"] == "INVALID_FILE"
    voice = {"upload_id": upload_id, "duration": 1, "waveform": []}
    wrong = await world.send(conn, chat_id, "words", project_id, client_id="m2", voice=voice)
    assert wrong["code"] == "INVALID_FILE"
    for bad in ("x", {**voice, "duration": -1}, {**voice, "waveform": [2]}, {**voice, "upload_id": 1}):
        assert (await world.send(conn, chat_id, "words", project_id, client_id="m1", voice=bad))["code"] \
            == "INVALID_REQUEST"
    assert (await world.ask(conn, "private.list"))["chats"] == [] and not world.asked
    # A second try of the same memo drops the first one's bytes.
    newer = await record(world, conn, chat_id, "m1", project_id, b"abc")
    assert list(world.gateway._uploads) == [newer]
    gone = await world.send(conn, chat_id, "words", project_id, client_id="m1", voice=voice)
    assert gone["code"] == "UNKNOWN_FILE"
    assert "voice" in (await world.send(conn, chat_id, "words", project_id, client_id="m1",
                                        voice={**voice, "upload_id": newer}))["message"]
    await world.settle()
