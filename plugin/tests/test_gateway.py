import asyncio
import json
import uuid

import pytest
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed

from lekora.gateway import Gateway

PROFILES = [
    {"profile_id": "assistant", "name": "Hermes Assistant", "avatar": "sparkles"},
    {"profile_id": "coder", "name": "Coder", "avatar": "terminal"},
]


@pytest.fixture
async def gw(store):
    holder = {}

    async def dispatch(profile_id, text, message_id):
        if text == "Ping":
            await holder["gw"].publish_message(profile_id, "Pong from Hermes")
        elif text == "Boom":
            raise RuntimeError("agent down")

    g = Gateway(store, dispatch, lambda: PROFILES,
                endpoints=lambda p: [f"ws://127.0.0.1:{p}"],
                host="127.0.0.1", auth_timeout=0.4)
    holder["gw"] = g
    await g.start()
    yield g
    await g.stop()


def env(store, type_, data, profile_id=None, msg_id=None):
    e = {"v": 1, "id": msg_id or str(uuid.uuid4()), "type": type_,
         "instance_id": store.instance_id, "ts": "2026-11-07T12:00:00Z", "data": data}
    if profile_id:
        e["profile_id"] = profile_id
    return json.dumps(e)


async def open_ws(gw):
    return await connect(f"ws://127.0.0.1:{gw.port}")


async def recv(ws, timeout=2, everything=False):
    """The next frame; "replay.done" (test_delivery.py) only when asked for."""
    while True:
        frame = json.loads(await asyncio.wait_for(ws.recv(), timeout))
        if everything or frame["type"] != "replay.done":
            return frame


async def recv_reply(ws, timeout=2):
    """The next frame that isn't the echo of this phone's own chat.send."""
    while True:
        msg = await recv(ws, timeout)
        if not (msg["type"] == "chat.message" and msg["data"].get("role") == "user"):
            return msg


async def pair(gw, store):
    token = store.create_invite()
    ws = await open_ws(gw)
    await ws.send(env(store, "pair.request", {
        "pairing_token": token, "device_name": "iPhone",
        "client_version": "1.0.0", "supported_proto_versions": [1]}, msg_id="p1"))
    resp = await recv(ws)
    return ws, resp


async def hello(gw, store, device_id, device_token, last_seq=0):
    ws = await open_ws(gw)
    await ws.send(env(store, "hello", {
        "device_id": device_id, "device_token": device_token,
        "last_seq": last_seq, "client_version": "1.0.0", "proto_version": 1},
        msg_id="h1"))
    return ws


async def test_pair_flow(gw, store):
    ws, resp = await pair(gw, store)
    assert resp["type"] == "pair.response" and resp["id"] == "p1"
    d = resp["data"]
    assert d["status"] == "ok" and d["proto_version"] == 1
    assert d["device_id"].startswith("dev_") and d["device_token"]
    assert d["endpoints"] == [f"ws://127.0.0.1:{gw.port}"]
    assert store.verify_device_token(d["device_id"], d["device_token"])
    await ws.close()


async def test_pair_socket_can_continue_with_hello(gw, store):
    """The iOS client sends hello on the same socket right after pairing."""
    ws, resp = await pair(gw, store)
    d = resp["data"]
    await ws.send(env(store, "hello", {
        "device_id": d["device_id"], "device_token": d["device_token"],
        "last_seq": 0, "client_version": "1.0.0", "proto_version": 1}, msg_id="h1"))
    ack = await recv(ws)
    assert ack["type"] == "hello.ack" and ack["data"]["profiles"] == PROFILES
    await ws.close()


async def test_invite_cannot_be_reused(gw, store):
    token = store.create_invite()
    for expected in ("pair.response", "error"):
        ws = await open_ws(gw)
        await ws.send(env(store, "pair.request", {
            "pairing_token": token, "device_name": "x",
            "client_version": "1", "supported_proto_versions": [1]}))
        r = await recv(ws)
        assert r["type"] == expected
        if expected == "error":
            assert r["data"]["code"] == "TOKEN_INVALID"
        await ws.close()


async def test_expired_invite(gw, store, clock):
    token = store.create_invite()
    clock.advance(minutes=31)
    ws = await open_ws(gw)
    await ws.send(env(store, "pair.request", {
        "pairing_token": token, "supported_proto_versions": [1]}))
    r = await recv(ws)
    assert r["data"]["code"] == "TOKEN_EXPIRED"
    with pytest.raises(ConnectionClosed):
        await ws.recv()


async def test_incompatible_pair_version(gw, store):
    token = store.create_invite()
    ws = await open_ws(gw)
    await ws.send(env(store, "pair.request", {
        "pairing_token": token, "supported_proto_versions": [2]}))
    assert (await recv(ws))["data"]["code"] == "INCOMPATIBLE_VERSION"
    # token must not be burned by a version mismatch
    store.consume_invite(token)


async def test_hello_and_replay(gw, store):
    device_id, tok = store.register_device("iPhone", "1")
    for i in range(3):
        store.append_event("assistant", "chat.message", {"role": "assistant", "text": f"m{i}"})
    ws = await hello(gw, store, device_id, tok, last_seq=1)
    ack = await recv(ws)
    assert ack["type"] == "hello.ack"
    assert ack["data"]["current_seq"] == 3 and ack["id"] == "h1"
    replayed = [await recv(ws), await recv(ws)]
    assert [m["data"]["seq"] for m in replayed] == [2, 3]
    assert [m["data"]["text"] for m in replayed] == ["m1", "m2"]
    assert all(m["type"] == "chat.message" and m["profile_id"] == "assistant" for m in replayed)
    await ws.close()


async def test_bad_and_revoked_token_rejected(gw, store):
    device_id, tok = store.register_device()
    ws = await hello(gw, store, device_id, tok + "x")
    assert (await recv(ws))["data"]["code"] == "AUTH_FAILED"
    with pytest.raises(ConnectionClosed):
        await ws.recv()
    store.revoke_device(device_id)
    ws = await hello(gw, store, device_id, tok)
    assert (await recv(ws))["data"]["code"] == "AUTH_FAILED"


async def test_ping_pong(gw, store):
    device_id, tok = store.register_device()
    ws = await hello(gw, store, device_id, tok)
    await recv(ws)  # hello.ack
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant", msg_id="c-1"))
    echo = await recv(ws)  # its own message comes back with its seq, matched by client_id
    assert echo["data"] == {"seq": 1, "role": "user", "text": "Ping", "rev": 1, "client_id": "c-1",
                            "at": "2026-11-07T12:00:00Z"}   # when it was saved (test clock)
    msg = await recv(ws)
    assert msg["type"] == "chat.message" and msg["profile_id"] == "assistant"
    assert msg["data"]["text"] == "Pong from Hermes"
    assert msg["data"]["role"] == "assistant"
    assert msg["data"]["seq"] == 2  # seq 1 is the stored "Ping"
    events = store.fetch_events_since(0)
    assert [(e.seq, e.payload["role"], e.payload["text"]) for e in events] == [
        (1, "user", "Ping"), (2, "assistant", "Pong from Hermes")]
    await ws.close()


async def test_chat_goes_to_other_devices_too(gw, store):
    a_id, a_tok = store.register_device("a")
    b_id, b_tok = store.register_device("b")
    a = await hello(gw, store, a_id, a_tok)
    b = await hello(gw, store, b_id, b_tok)
    await recv(a); await recv(b)
    await a.send(env(store, "chat.send", {"text": "Ping"}, profile_id="coder"))
    got_b = [await recv(b), await recv(b)]
    assert [m["data"]["role"] for m in got_b] == ["user", "assistant"]
    got_a = [await recv(a), await recv(a)]
    assert [m["data"]["role"] for m in got_a] == ["user", "assistant"]  # sender gets its echo too
    await a.close(); await b.close()


async def test_duplicate_chat_id_is_ignored(gw, store):
    device_id, tok = store.register_device()
    ws = await hello(gw, store, device_id, tok)
    await recv(ws)
    for _ in range(2):
        await ws.send(env(store, "chat.send", {"text": "Ping"},
                          profile_id="assistant", msg_id="same"))
    await recv(ws)
    await asyncio.sleep(0.2)
    assert len(store.fetch_events_since(0)) == 2


async def test_unknown_profile_and_empty_text(gw, store):
    device_id, tok = store.register_device()
    ws = await hello(gw, store, device_id, tok)
    await recv(ws)
    await ws.send(env(store, "chat.send", {"text": "hi"}, profile_id="main"))
    assert (await recv(ws))["data"]["code"] == "UNKNOWN_PROFILE"
    await ws.send(env(store, "chat.send", {"text": "  "}, profile_id="assistant"))
    assert (await recv(ws))["data"]["code"] == "INVALID_MESSAGE"
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant"))
    assert (await recv_reply(ws))["data"]["text"] == "Pong from Hermes"  # still usable
    await ws.close()


async def test_agent_failure_reports_error(gw, store):
    device_id, tok = store.register_device()
    ws = await hello(gw, store, device_id, tok)
    await recv(ws)
    await ws.send(env(store, "chat.send", {"text": "Boom"}, profile_id="assistant"))
    err = await recv_reply(ws)
    assert err["data"]["code"] == "AGENT_ERROR" and err["data"]["recoverable"] is True
    await ws.close()


async def test_chat_before_auth_rejected(gw, store):
    ws = await open_ws(gw)
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant"))
    assert (await recv(ws))["data"]["code"] == "AUTH_FAILED"
    with pytest.raises(ConnectionClosed):
        await ws.recv()
    assert store.fetch_events_since(0) == []


async def test_unauthenticated_connection_times_out(gw):
    ws = await open_ws(gw)
    with pytest.raises(ConnectionClosed) as exc:
        await asyncio.wait_for(ws.recv(), 3)
    assert exc.value.rcvd.code == 1008


async def test_garbage_and_wrong_instance(gw, store):
    ws = await open_ws(gw)
    await ws.send("not json")
    assert (await recv(ws))["data"]["code"] == "INVALID_MESSAGE"
    ws = await open_ws(gw)
    bad = json.loads(env(store, "hello", {}))
    bad["instance_id"] = "inst_other"
    await ws.send(json.dumps(bad))
    assert (await recv(ws))["data"]["code"] == "INVALID_MESSAGE"


async def test_port_persisted_and_reused_after_restart(store):
    async def noop(*a): ...
    g1 = Gateway(store, noop, lambda: PROFILES, host="127.0.0.1")
    port = await g1.start()
    assert store.get_persisted_port() == port
    await g1.stop()
    g2 = Gateway(store, noop, lambda: PROFILES, host="127.0.0.1")
    assert await g2.start() == port
    await g2.stop()


async def test_busy_saved_port_falls_back_and_updates(store):
    async def noop(*a): ...
    blocker = Gateway(store.__class__(":memory:"), noop, lambda: PROFILES, host="127.0.0.1")
    busy = await blocker.start()
    store.set_persisted_port(busy)
    g = Gateway(store, noop, lambda: PROFILES, host="127.0.0.1")
    port = await g.start()
    assert port != busy and store.get_persisted_port() == port
    await g.stop(); await blocker.stop()


async def test_device_revoked_while_connected_is_cut_off(gw, store, db_path, clock):
    from lekora.store import Store
    device_id, tok = store.register_device()
    ws = await hello(gw, store, device_id, tok)
    await recv(ws)  # hello.ack
    cli = Store(db_path, clock=clock)  # the CLI runs in another process
    cli.revoke_device(device_id)
    cli.close()
    await ws.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant", msg_id="c1"))
    err = await recv(ws)
    assert err["type"] == "error" and err["data"]["code"] == "AUTH_FAILED" and err["id"] == "c1"
    with pytest.raises(ConnectionClosed):
        await ws.recv()
    assert store.fetch_events_since(0) == []  # the message was not accepted


async def test_revoked_device_gets_no_more_broadcasts(gw, store):
    a_id, a_tok = store.register_device("a")
    b_id, b_tok = store.register_device("b")
    a = await hello(gw, store, a_id, a_tok)
    b = await hello(gw, store, b_id, b_tok)
    await recv(a); await recv(b)
    store.revoke_device(b_id)
    await a.send(env(store, "chat.send", {"text": "Ping"}, profile_id="assistant"))
    assert (await recv_reply(a))["data"]["text"] == "Pong from Hermes"
    with pytest.raises(ConnectionClosed):
        await asyncio.wait_for(b.recv(), 2)  # closed without receiving the chat
    await a.close()


def unpair_env(store, device_id, token, msg_id="u1"):
    return env(store, "device.unpair", {"device_id": device_id, "device_token": token},
               msg_id=msg_id)


async def test_unpair_revokes_and_closes_all_device_sockets(gw, store):
    device_id, tok = store.register_device("iPhone")
    live = await hello(gw, store, device_id, tok)
    await recv(live)  # hello.ack
    ws = await open_ws(gw)  # fresh socket, no hello: unpair carries its own credentials
    await ws.send(unpair_env(store, device_id, tok))
    ack = await recv(ws)
    assert ack["type"] == "device.unpair.ack" and ack["id"] == "u1"
    assert ack["data"] == {"status": "ok", "device_id": device_id}
    assert not store.is_device_active(device_id)
    with pytest.raises(ConnectionClosed):
        await ws.recv()
    with pytest.raises(ConnectionClosed):
        await asyncio.wait_for(live.recv(), 2)  # the chat socket is closed too


async def test_unpair_with_bad_or_revoked_token(gw, store):
    device_id, tok = store.register_device()
    ws = await open_ws(gw)
    await ws.send(unpair_env(store, device_id, tok + "x"))
    assert (await recv(ws))["data"]["code"] == "AUTH_FAILED"
    assert store.is_device_active(device_id)  # a wrong token can't revoke anything
    store.revoke_device(device_id)
    ws = await open_ws(gw)
    await ws.send(unpair_env(store, device_id, tok))
    assert (await recv(ws))["data"]["code"] == "AUTH_FAILED"


async def test_unpair_does_not_touch_other_devices(gw, store):
    a_id, a_tok = store.register_device("a")
    b_id, _ = store.register_device("b")
    ws = await open_ws(gw)
    await ws.send(unpair_env(store, a_id, a_tok))
    await recv(ws)
    assert [d.active for d in store.list_devices()] == [False, True]


# ---- agent lifecycle (profile.create / profile.delete) ----------------------------

@pytest.fixture
async def admin_gw(store, fake_hermes_root, fake_cli, clock):
    from lekora.profile_admin import ProfileAdmin
    from lekora.profiles import discover_profiles

    async def dispatch(profile_id, text, message_id):
        pass

    g = Gateway(store, dispatch, lambda: discover_profiles(fake_hermes_root),
                endpoints=lambda p: [f"ws://127.0.0.1:{p}"], host="127.0.0.1",
                profile_admin=ProfileAdmin(store, lambda: fake_hermes_root, run_cli=fake_cli, clock=clock))
    await g.start()
    yield g
    await g.stop()


async def connected(gw, store, name="iPhone"):
    device_id, tok = store.register_device(name)
    ws = await hello(gw, store, device_id, tok)
    await recv(ws)  # hello.ack
    return ws


async def test_create_agent_acks_and_tells_every_phone(admin_gw, store):
    a = await connected(admin_gw, store, "a")
    b = await connected(admin_gw, store, "b")
    await a.send(env(store, "profile.create", {"name": "Research Assistant", "description": "Sources"},
                     msg_id="c1"))
    ack = await recv(a, timeout=5)
    assert ack["type"] == "profile.create.ack" and ack["id"] == "c1"
    assert ack["data"]["profile"]["profile_id"] == "research-assistant"
    for ws in (a, b):
        changed = await recv(ws, timeout=5)
        assert changed["type"] == "profiles.changed"
        assert [p["profile_id"] for p in changed["data"]["profiles"]] == ["default", "research-assistant"]
    await a.close(); await b.close()


async def test_delete_agent_acks_with_backup_and_broadcasts(admin_gw, store, fake_hermes_root):
    (fake_hermes_root / "profiles" / "bruce").mkdir(parents=True)
    (fake_hermes_root / "profiles" / "bruce" / "config.yaml").write_text("m: x\n")
    ws = await connected(admin_gw, store)
    await ws.send(env(store, "profile.delete", {"profile_id": "bruce", "confirm": "bruce"}, msg_id="d1"))
    ack = await recv(ws, timeout=5)
    assert ack["type"] == "profile.delete.ack" and ack["id"] == "d1"
    assert ack["data"]["backup"].startswith("lekora-backups/profiles/bruce-")
    changed = await recv(ws, timeout=5)
    assert [p["profile_id"] for p in changed["data"]["profiles"]] == ["default"]
    await ws.close()


@pytest.mark.parametrize("fails", [False, True])
async def test_a_phone_that_comes_back_learns_how_a_delete_ended(admin_gw, store, fake_hermes_root, fake_cli, fails):
    """The connection drops while an agent is being deleted: the phone is told it's still running, then the
    list once it's over, also when the backup failed (and so nothing was deleted)."""
    (fake_hermes_root / "profiles" / "bruce").mkdir(parents=True)
    (fake_hermes_root / "profiles" / "bruce" / "config.yaml").write_text("m: x\n")
    go, run = asyncio.Event(), admin_gw._profile_admin._run

    async def slow(args):
        await go.wait()
        return (1, "no space left") if fails else await run(args)
    admin_gw._profile_admin._run = slow
    device_id, tok = store.register_device("iPhone")
    ws = await hello(admin_gw, store, device_id, tok)
    assert (await recv(ws))["data"]["profile_op_running"] is False
    await ws.send(env(store, "profile.delete", {"profile_id": "bruce", "confirm": "bruce"}, msg_id="d1"))
    await asyncio.sleep(0.05)
    await ws.close()

    ws = await hello(admin_gw, store, device_id, tok)
    ack = (await recv(ws))["data"]
    assert ack["profile_op_running"] is True and len(ack["profiles"]) == 2
    go.set()
    changed = await recv(ws, timeout=5)
    assert changed["type"] == "profiles.changed" and changed["data"]["profile_op_running"] is False
    assert [p["profile_id"] for p in changed["data"]["profiles"]] == (["default", "bruce"] if fails else ["default"])
    await ws.close()


async def test_lifecycle_errors_come_back_with_the_request_id(admin_gw, store):
    ws = await connected(admin_gw, store)
    await ws.send(env(store, "profile.delete", {"profile_id": "default", "confirm": "default"}, msg_id="d2"))
    err = await recv(ws, timeout=5)
    assert err["type"] == "error" and err["id"] == "d2"
    assert err["data"]["code"] == "CANNOT_DELETE_DEFAULT" and err["data"]["recoverable"] is True
    await ws.send(env(store, "profile.create", {"name": "!!!"}, msg_id="c2"))
    assert (await recv(ws, timeout=5))["data"]["code"] == "INVALID_NAME"
    # The connection stays usable after an error.
    await ws.send(env(store, "profile.create", {"name": "Ok"}, msg_id="c3"))
    assert (await recv(ws, timeout=5))["type"] == "profile.create.ack"
    await ws.close()


async def test_lifecycle_unavailable_without_admin(gw, store):
    ws = await connected(gw, store)
    await ws.send(env(store, "profile.create", {"name": "Bruce"}, msg_id="c1"))
    err = await recv(ws)
    assert err["data"]["code"] == "PROFILE_ADMIN_UNAVAILABLE" and err["id"] == "c1"
    await ws.close()


async def test_lifecycle_needs_authentication(admin_gw, store):
    ws = await open_ws(admin_gw)
    await ws.send(env(store, "profile.create", {"name": "Bruce"}, msg_id="c1"))
    assert (await recv(ws))["data"]["code"] == "AUTH_FAILED"


# ---- streaming (docs/streaming.md) ------------------------------------------------

async def test_drafts_and_typing_reach_every_phone_and_are_never_stored(gw, store):
    a = await connected(gw, store, "a")
    b = await connected(gw, store, "b")
    await gw.publish_typing("bruce", True, "Searching the web")
    await gw.publish_draft("bruce", "live-1", "Hello")
    for ws in (a, b):
        typing = await recv(ws)
        assert typing["type"] == "chat.typing" and typing["profile_id"] == "bruce"
        assert typing["data"] == {"active": True, "status": "Searching the web"}
        draft = await recv(ws)
        assert draft["type"] == "chat.draft" and draft["data"] == {"draft_id": "live-1", "text": "Hello"}
    assert store.fetch_events_since(0) == []          # nothing saved, nothing to replay
    await gw.publish_typing("bruce", False, "ignored when inactive")
    assert (await recv(a))["data"] == {"active": False}
    await a.close(); await b.close()


async def test_saved_reply_carries_its_draft_id(gw, store):
    ws = await connected(gw, store)
    seq = await gw.publish_message("bruce", "Hello there.", draft_id="live-1")
    msg = await recv(ws)
    assert msg["data"] == {"seq": seq, "role": "assistant", "text": "Hello there.", "rev": seq,
                           "draft_id": "live-1", "at": "2026-11-07T12:00:00Z"}
    await ws.close()


async def test_corrected_message_is_resent_and_replayed_with_new_text(gw, store):
    device_id, tok = store.register_device()
    ws = await hello(gw, store, device_id, tok)
    await recv(ws)
    seq = await gw.publish_message("bruce", "Version one")
    assert (await recv(ws))["data"]["text"] == "Version one"
    assert await gw.update_message(seq, "Version two")
    again = await recv(ws)
    assert again["data"]["seq"] == seq and again["data"]["text"] == "Version two"
    await ws.close()
    # A phone catching up later gets the corrected text.
    ws2 = await hello(gw, store, device_id, tok, last_seq=0)
    await recv(ws2)
    assert (await recv(ws2))["data"]["text"] == "Version two"
    await ws2.close()
    assert not await gw.update_message(9999, "nope")
