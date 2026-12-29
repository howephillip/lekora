"""Private chats as connected to Lekora: hello, the gateway's routing, pairing, disconnects, restarts, agent
deletion and copying an ordinary chat in. A real service and socket; the sealed room's model is a fake."""

from __future__ import annotations

import asyncio
import json
import uuid
from types import SimpleNamespace

import pytest
from conftest import pinned_client_ssl
from websockets.asyncio.client import connect

pytest.importorskip("cryptography")

from lekora import private_history  # noqa: E402
from lekora.plugin import LekoraConfig, LekoraService  # noqa: E402
from lekora.restart import BOOT, Restart  # noqa: E402
from test_private_gateway import OTHER, PHONE_KEY, PIN, SECRET, Memory, Room, chat  # noqa: E402

AGENTS = [{"profile_id": "ted", "name": "Ted", "avatar": "sparkles"}]


@pytest.fixture(autouse=True)
def quick_scrypt(monkeypatch):
    monkeypatch.setattr(private_history, "_SCRYPT", {"n": 2 ** 10, "r": 8, "p": 1})


class Hermes:
    def __init__(self):
        self.received = []

    async def deliver_to_agent(self, profile_id, text, message_id, *args, **kwargs):
        self.received.append((profile_id, text))


class Runner:
    _restart_requested = False

    def request_restart(self, **kwargs):
        self._restart_requested = True

    def stop(self):
        pass

    def _active_work_count(self):
        return 1


class Phone:
    def __init__(self, service, ws):
        self.service, self.ws, self.got, self.device = service, ws, [], {}

    async def send(self, type_, data=None, profile_id=None):
        msg_id = str(uuid.uuid4())
        env = {"v": 1, "id": msg_id, "type": type_, "instance_id": self.service.store.instance_id,
               "ts": "2026-12-28T12:00:00Z", "data": data or {}}
        if profile_id:
            env["profile_id"] = profile_id
        await self.ws.send(json.dumps(env))
        return msg_id

    async def ask(self, type_, data=None, profile_id=None):
        """(type, data) of the answer."""
        msg_id = await self.send(type_, data, profile_id)
        while True:
            answer = json.loads(await asyncio.wait_for(self.ws.recv(), 10))
            self.got.append(answer)
            if answer["id"] == msg_id:
                return answer["type"], answer["data"]


class World:
    """A run of Lekora. ``start`` again is a restart of Hermes."""

    def __init__(self, tmp_path):
        self.tmp = tmp_path
        self.asked, self.fail, self.hold, self.unavailable = [], None, None, ""
        self.helper, self.propose, self.proposed = None, "", ""
        self.why = ""
        self.hermes = Hermes()
        self.restart = Restart(lambda: self.runner, lambda: True)
        self.runner = Runner()
        self.service = None
        self.sockets = []

    async def start(self, private=True):
        if self.service is not None:
            await self.service.stop()
        config = LekoraConfig(db_path=str(self.tmp / "lekora.db"), listen_host="127.0.0.1", profiles=AGENTS,
                              hermes_root=str(self.tmp / "hermes"))
        options = {"support": lambda: self.why, "memory": Memory(),
                   "room": lambda agent, home, history, recall, notes: Room(self, agent, history)}
        if private == "broken":
            options["support"] = lambda: (_ for _ in ()).throw(RuntimeError(SECRET))
        self.service = LekoraService(self.hermes, config, check_version=False, hermes_restart=self.restart,
                                     hermes_private=options if private else None)
        self.port = await self.service.start()
        return self.service

    async def connect(self):
        ws = await connect(f"wss://127.0.0.1:{self.port}", ssl=pinned_client_ssl())
        self.sockets.append(ws)
        return Phone(self.service, ws)

    async def pair(self):
        phone = await self.connect()
        _, got = await phone.ask("pair.request", {
            "pairing_token": self.service.store.create_invite(), "device_name": "iPhone", "client_version": "1",
            "supported_proto_versions": [1]})
        phone.device = {"device_id": got["device_id"], "device_token": got["device_token"]}
        return phone

    async def hello(self, phone=None, device=None):
        device = device or phone.device
        phone = phone or await self.connect()
        phone.device = device
        _, ack = await phone.ask("hello", {**device, "last_seq": 0, "proto_version": 1})
        return phone, ack

    async def close(self):
        for ws in self.sockets:
            await ws.close()
        if self.service is not None:
            await self.service.stop()


@pytest.fixture
async def world(tmp_path):
    w = World(tmp_path)
    yield w
    await w.close()


async def test_hello_routing_locking_and_a_chat(world):
    service = await world.start()
    phone, ack = await world.hello(await world.pair())
    assert ack["private"] == {"pin_set": False, "rev": 0, "can_reset": False}
    assert (await phone.ask("private.list"))[1]["code"] == "PRIVATE_LOCKED"
    assert await phone.ask("private.pin.set", {"pin": PIN, "phone_key": PHONE_KEY}) == ("private.pin.set.result", {})
    _, made = await phone.ask("private.project.create", {"name": f"{SECRET} plan"})
    project_id, chat_id = made["project"]["project_id"], chat()
    _, sent = await phone.ask("private.send", {"chat_id": chat_id, "client_id": "c1", "text": f"{SECRET} rose",
                                               "project_id": project_id})
    assert sent["message"]["role"] == "user"
    while service.gateway.private.busy():
        await asyncio.sleep(0.01)
    _, history = await phone.ask("private.history", {"chat_id": chat_id})
    assert [m["role"] for m in history["messages"]] == ["user", "assistant"]
    assert world.hermes.received == []                       # Hermes' message path never saw it

    # The ordinary requests don't know it, and hear nothing of it.
    for type_, data in (("chat.send", {"text": "x", "client_id": "c2"}), ("history.fetch", {}),
                        ("chats.list", {})):
        kind, got = await phone.ask(type_, data, profile_id=chat_id)
        assert kind == "error", type_
    for path in world.tmp.rglob("*"):
        if path.is_file():
            assert SECRET.encode() not in path.read_bytes(), path

    # A new connection is locked, and the old one's end left nothing open.
    await phone.ws.close()
    again, ack = await world.hello(device=phone.device)
    assert ack["private"]["pin_set"] is True
    assert (await again.ask("private.history", {"chat_id": chat_id}))[1]["code"] == "PRIVATE_LOCKED"
    assert not service.gateway.private._sessions


async def test_pairing_lets_a_forgotten_pin_be_replaced_but_hello_does_not(world):
    await world.start()
    old, _ = await world.hello(await world.pair())
    await old.ask("private.pin.set", {"pin": PIN, "phone_key": PHONE_KEY})
    old, ack = await world.hello(device=old.device)
    assert ack["private"]["can_reset"] is False
    new = await world.pair()
    new, ack = await world.hello(device=new.device)
    assert ack["private"]["can_reset"] is True
    assert await new.ask("private.pin.reset", {"new": OTHER, "erase": True, "phone_key": PHONE_KEY}) == ("private.pin.reset.result", {})


async def test_the_restart_count_includes_private_work(world):
    service = await world.start()
    phone, ack = await world.hello(await world.pair())
    assert ack["restart"] is True
    await phone.ask("private.pin.set", {"pin": PIN, "phone_key": PHONE_KEY})
    _, made = await phone.ask("private.project.create", {"name": "p"})
    world.hold = asyncio.Event()
    await phone.ask("private.send", {"chat_id": chat(), "client_id": "c1", "text": "one",
                                     "project_id": made["project"]["project_id"]})
    _, status = await phone.ask("hermes.restart.status")
    assert status["busy"] == 2                               # Hermes' one, and the private reply
    locked, _ = await world.hello(await world.pair())        # hasn't opened Private: hears only of Hermes' one
    assert (await locked.ask("hermes.restart.status"))[1]["busy"] == 1
    assert service.gateway.private.jobs is None or service.gateway.private._may_start_jobs()
    await phone.ask("hermes.restart", {"boot": BOOT})
    assert not service.gateway.private._may_start_jobs()
    world.hold.set()


async def test_without_private_support_lekora_is_as_before(world):
    for private, expected in ((False, None), (True, "off"), ("broken", None)):
        world.why = "This version of Hermes changed something." if expected == "off" else ""
        service = await world.start(private=private)
        phone, ack = await world.hello(await world.pair())
        assert "private" not in ack and ack["status"] == "ok"
        kind, got = await phone.ask("private.pin.set", {"pin": PIN, "phone_key": PHONE_KEY})
        assert (kind, got["code"]) == ("error", "PRIVATE_UNAVAILABLE")
        await phone.send("chat.send", {"text": f"still here {expected} {private}", "client_id": str(uuid.uuid4())},
                         profile_id="ted")
        for _ in range(500):
            if world.hermes.received and world.hermes.received[-1][1].endswith(f"{expected} {private}"):
                break
            await asyncio.sleep(0.01)
        assert world.hermes.received[-1] == ("ted", f"still here {expected} {private}")
        assert not (world.tmp / "hermes" / "lekora-private").exists()
        assert (service.gateway.private is None) == (private is False or private == "broken")


async def test_the_store_is_outside_the_plugin_and_lekora_db(world):
    await world.start()
    phone, _ = await world.hello(await world.pair())
    await phone.ask("private.pin.set", {"pin": PIN, "phone_key": PHONE_KEY})
    assert (world.tmp / "hermes" / "lekora-private" / "history.db").is_file()
    state = world.service.store.get_app_setting("_private", "pin")
    assert not {"pin", "hash", "salt"} & set(state or {})


async def test_an_ordinary_chat_is_copied_without_cards_or_notices(world):
    service = await world.start()

    def event(role, text, **more):
        return SimpleNamespace(payload={"role": role, "text": text, **more}, created_at="2026-12-28T10:00:00Z")

    service.gateway.chats = SimpleNamespace(
        find=lambda agent, session: {"title": "Flowers", "session_id": session} if session == "s1" else None,
        history=lambda agent, found: (
            [event("user", "peonies?"), event("assistant", "Card", card={"kind": "approval"}),
             event("system", "busy"), event("assistant", "Yes."), event("user", "", transcript="heard words")],
            [{"role": "user", "text": "from the desktop"}]))
    title, said = await service._read_chat("ted", "s1")
    assert title == "Flowers"
    assert [m["text"] for m in said] == ["from the desktop", "peonies?", "Yes.", "heard words"]
    assert await service._read_chat("ted", "nope") is None
    service.gateway.chats = None


async def test_deleting_an_agent_tells_private(world):
    service = await world.start()
    told = []

    async def deleted(profile_id):
        told.append(profile_id)

    class Admin:
        async def delete(self, profile_id, confirm):
            return "backup.tar.gz"

    async def send(conn, text):
        return None

    service.gateway.private.agent_deleted = deleted
    service.gateway._profile_admin, service.gateway.groups, service.gateway._send = Admin(), None, send
    assert await service.gateway._run_profile_op(None, "m", "profile.delete", {"profile_id": "ted"})
    assert told == ["ted"]


async def test_making_an_agent_tells_private_so_it_takes_over_no_old_chats(world):
    service = await world.start()
    told = []

    async def deleted(profile_id):
        told.append(profile_id)

    class Admin:
        async def create(self, name, description):
            return {"profile_id": "ted", "name": name}

    async def send(conn, text):
        return None

    service.gateway.private.agent_deleted = deleted
    service.gateway._profile_admin, service.gateway._send = Admin(), send
    assert await service.gateway._run_profile_op(None, "m", "profile.create", {"name": "Ted"})
    assert told == ["ted"]
