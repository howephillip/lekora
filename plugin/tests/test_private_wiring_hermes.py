"""Private chats as connected, with real Hermes: the service's own support check, the real sealed room for a
chat, a proposed call and a background job, a model and a web service that are fakes on this machine. A secret
word goes in and is then looked for in every file and in everything add-ons were told.

Like test_private_room.py: only where Hermes is installed, alone, in a throwaway home; no network, nothing
paid for, no real call."""

from __future__ import annotations

import asyncio
import logging
import os
import socket

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("boots Hermes' agent: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)

import test_private_room as hermes_world  # noqa: E402  (its throwaway home, made before Hermes is imported)
from test_private_actions import NUMBER, Service  # noqa: E402
from test_private_gateway import PHONE_KEY  # noqa: E402
from test_private_wiring import Hermes, Phone  # noqa: E402

from agent.secret_scope import set_multiplex_active  # noqa: E402
from conftest import pinned_client_ssl  # noqa: E402
from websockets.asyncio.client import connect  # noqa: E402

from lekora.plugin import LekoraConfig, LekoraService  # noqa: E402
from lekora.private_gateway import hermes_support  # noqa: E402

ROOT, HOME = hermes_world.ROOT, hermes_world.AGENTS["default"]
SECRET = "quillwort"


@pytest.fixture
def model():
    real_connect = socket.socket.connect

    def only_here(sock, address):
        if sock.family != socket.AF_UNIX and address[0] not in ("127.0.0.1", "::1", "localhost"):
            raise OSError("no network in this test")
        return real_connect(sock, address)

    socket.socket.connect = only_here
    server = hermes_world.Server()
    world = hermes_world.World(server)
    set_multiplex_active(True)
    yield server, world
    set_multiplex_active(False)
    server.server.shutdown()
    socket.socket.connect = real_connect


async def answered(service):
    for _ in range(3000):
        if not service.gateway.private.busy():
            return
        await asyncio.sleep(0.01)
    raise AssertionError("no answer")


async def pushed(phone, type_, check=lambda data: True):
    for message in phone.got:
        if message["type"] == type_ and check(message["data"]):
            return message["data"]
    while True:
        message = __import__("json").loads(await asyncio.wait_for(phone.ws.recv(), 30))
        phone.got.append(message)
        if message["type"] == type_ and check(message["data"]):
            return message["data"]


async def test_a_private_chat_a_call_card_and_a_job_with_real_hermes(model, caplog):
    server, world = model
    calls = Service()
    service = LekoraService(
        Hermes(),
        LekoraConfig(db_path=str(ROOT / "lekora.db"), listen_host="127.0.0.1", hermes_root=str(HOME),
                     profiles=[{"profile_id": "default", "name": "Hermes", "avatar": "sparkles"}]),
        check_version=False,
        hermes_private={"support": hermes_support, "calls": {"providers": {"fish": lambda settings: calls}}})
    caplog.set_level(logging.DEBUG)
    port = await service.start()
    try:
        assert service.gateway.private.supported and service.gateway.private.jobs is not None
        ws = await connect(f"wss://127.0.0.1:{port}", ssl=pinned_client_ssl())
        phone = Phone(service, ws)
        _, paired = await phone.ask("pair.request", {
            "pairing_token": service.store.create_invite(), "device_name": "iPhone", "client_version": "1",
            "supported_proto_versions": [1]})
        _, ack = await phone.ask("hello", {"device_id": paired["device_id"], "device_token": paired["device_token"],
                                           "last_seq": 0, "proto_version": 1})
        assert ack["private"] == {"pin_set": False, "rev": 0, "can_reset": False}
        await phone.ask("private.pin.set", {"pin": "274915", "phone_key": PHONE_KEY})
        _, listed = await phone.ask("private.list")
        assert listed["capabilities"] == ["talk", "lookup", "memos", "jobs", "calls"]
        _, agent = await phone.ask("private.agent", {"profile_id": "default"})
        assert agent["available"], agent
        await phone.ask("private.call.setup.save", {"profile_id": "default", "api_key": "sk-fake-key",
                                                    "agent_id": "voice_1", "phone_number_id": "num_1"})

        _, made = await phone.ask("private.project.create", {"name": "Plan", "goal": f"the {SECRET} evening"})
        chat_id = "default.p-" + "1" * 32
        server.script = hermes_world.steps(
            {"tool": "private_call", "args": {"number": NUMBER, "purpose": f"Ask about {SECRET}."}},
            {"text": f"A card is waiting about {SECRET}."})
        await phone.ask("private.send", {"chat_id": chat_id, "client_id": "c1", "text": f"ring them about {SECRET}",
                                         "project_id": made["project"]["project_id"]})
        card = (await pushed(phone, "private.card"))["card"]
        await answered(service)
        asked = server.requests[0]
        assert "private_call" in hermes_world.offered(asked), hermes_world.offered(asked)
        assert "default-persona" in hermes_world.system(asked)
        assert card["number"] == NUMBER and calls.placed == []
        _, history = await phone.ask("private.history", {"chat_id": chat_id})
        assert [m["role"] for m in history["messages"]] == ["user", "assistant"], history

        server.script = lambda body: {"text": f"Found {SECRET} florists."}
        _, job = await phone.ask("private.job.create", {"chat_id": chat_id, "prompt": f"find {SECRET} florists"})
        report = (await pushed(phone, "private.message", lambda d: d["message"].get("job_id")))["message"]
        assert report["job_id"] == job["job"]["id"] and f"Found {SECRET} florists." in report["text"], report
        await answered(service)
        assert f"ring them about {SECRET}" in str(server.requests[-1]["messages"])      # the job knew the chat
        assert "private_call" not in hermes_world.offered(server.requests[-1])
        await ws.close()
    finally:
        await service.stop()
    hermes_world.flush()
    assert service.gateway is None
    assert hermes_world.holding(SECRET, NUMBER, "sk-fake-key") == []
    assert SECRET not in world.told()
    said = {r.name for r in caplog.records if SECRET in r.getMessage()} - {"websockets.client"}   # our phone
    assert said == set(), said
