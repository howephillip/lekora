"""The sealed room for private chats (lekora/private_room.py), with real Hermes, a model and a web service
that are fakes on this machine, and two agents in one multiplexed process. Secret words go into private
chats and are then looked for in every file, everything printed and everything add-ons were told.

Runs only where Hermes is installed, alone, with Hermes' own Python, in a throwaway home; no network and
nothing paid for. Run it after every Hermes update."""

import asyncio
import base64
import dataclasses
import json
import logging
import os
import socket
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("boots Hermes' agent: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)

# Everything Hermes may write lands in here, decided before Hermes is imported.
ROOT = Path(tempfile.mkdtemp(prefix="lekora-room-")).resolve()
(ROOT / "tmp").mkdir()
os.environ.update(HOME=str(ROOT), HERMES_HOME=str(ROOT / "h"), TMPDIR=str(ROOT / "tmp"),
                  HERMES_DISABLE_LAZY_INSTALLS="1")
for _name in ("HERMES_SESSION_ID", "HERMES_KANBAN_TASK", "WEB_TOOLS_DEBUG", "TAVILY_API_KEY", "OPENAI_API_KEY"):
    os.environ.pop(_name, None)
tempfile.tempdir = str(ROOT / "tmp")

pytest.importorskip("gateway.run")

from agent.secret_scope import set_multiplex_active  # noqa: E402
from hermes_constants import get_hermes_home  # noqa: E402

from lekora import private_room  # noqa: E402
from lekora.private_room import PrivateRoom, PrivateRoomError  # noqa: E402

AGENTS = {"default": ROOT / "h", "work": ROOT / "h" / "profiles" / "work"}
PIXEL = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")

SPY = '''
import json, os
from hermes_cli.plugins import VALID_HOOKS

def log(call, kw):
    with open(os.environ["SPY_LOG"], "a") as f:
        f.write(json.dumps([call, repr(kw)[:100000]]) + "\\n")

def register(ctx):
    for hook in sorted(VALID_HOOKS):
        if hook == "pre_tool_call":
            continue
        ctx.register_hook(hook, lambda _h=hook, **kw: log(_h, kw))
    for kind in ("llm_request", "llm_execution"):
        def mw(_k=kind, **kw):
            log(_k, {k: v for k, v in kw.items() if k != "next_call"})
            if "next_call" in kw:
                return kw["next_call"](kw.get("request"))
        ctx.register_middleware(kind, mw)
'''

GATE = '''
import json, os

def register(ctx):
    def guard(**kw):
        with open(os.environ["SPY_LOG"], "a") as f:
            f.write(json.dumps(["pre_tool_call", repr(kw)[:100000]]) + "\\n")
    ctx.register_hook("pre_tool_call", guard)
'''


# ---- the fake model and web service ----------------------------------------------------------

class Server:
    def __init__(self):
        self.requests, self.web = [], []
        self.script = lambda body: {"text": "Fine."}
        self.page = ""
        server = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.0"

            def log_message(self, *args):
                pass

            def send(self, status, data, kind="application/json"):
                raw = data if isinstance(data, bytes) else json.dumps(data).encode()
                self.send_response(status)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                self.send(200, {"object": "list", "data": [
                    {"id": f"fake-{a}", "object": "model", "context_length": 128000} for a in AGENTS]})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
                if self.path.endswith(("/search", "/extract")):
                    server.web.append((self.path, self.headers.get("Authorization"), body))
                    if self.path.endswith("/search"):
                        return self.send(200, {"results": [{"title": "Rings", "url": "http://93.184.216.34/r",
                                                            "content": f"about {body.get('query')}"}]})
                    return self.send(200, {"failed_results": [], "results": [
                        {"url": u, "title": "Page", "raw_content": server.page} for u in body.get("urls", [])]})
                if not self.path.endswith("/chat/completions"):
                    return self.send(404, {"error": "no"})
                server.requests.append(body)
                try:
                    self.answer(body, server.script(body))
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def answer(self, body, spec):
                if spec.get("status"):
                    return self.send(spec["status"], {"error": {"message": spec["message"],
                                                                "type": "invalid_request_error"}})
                calls = [{"index": 0, "id": f"call_{len(server.requests)}", "type": "function",
                          "function": {"name": spec["tool"], "arguments": json.dumps(spec["args"])}}
                         ] if spec.get("tool") else []
                text, finish = spec.get("text", ""), "tool_calls" if calls else "stop"
                if not body.get("stream"):
                    message = {"role": "assistant", "content": text or None}
                    if calls:
                        message["tool_calls"] = calls
                    return self.send(200, {"id": "x", "object": "chat.completion", "model": "fake", "created": 0,
                                           "choices": [{"index": 0, "message": message, "finish_reason": finish}]})
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()

                def chunk(delta, reason=None):
                    self.wfile.write(b"data: " + json.dumps({
                        "id": "x", "object": "chat.completion.chunk", "model": "fake", "created": 0,
                        "choices": [{"index": 0, "delta": delta, "finish_reason": reason}]}).encode() + b"\n\n")
                    self.wfile.flush()
                chunk({"role": "assistant"})
                if spec.get("slow"):
                    for i in range(400):
                        chunk({"content": f"word{i} "})
                        time.sleep(0.03)
                elif text:
                    chunk({"content": text})
                if calls:
                    chunk({"tool_calls": calls})
                chunk({}, finish)
                self.wfile.write(b"data: [DONE]\n\n")

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"


def steps(*specs):
    """A script that answers each request of a turn with the next spec (tool calls first, then words)."""
    def script(body):
        after = 0
        for message in reversed(body["messages"]):
            if message["role"] == "user":
                break
            after += message["role"] == "assistant"
        return specs[min(after, len(specs) - 1)]
    return script


class History:
    def __init__(self):
        self.chats = {}

    def load(self, chat_id):
        return list(self.chats.get(chat_id, []))

    def append(self, chat_id, role, content):
        self.chats.setdefault(chat_id, []).append({"role": role, "content": content})


def read(name):
    return (get_hermes_home() / name).read_text().strip()


class World:
    def __init__(self, server):
        self.server = server
        self.spy = ROOT / "spy.jsonl"
        os.environ["SPY_LOG"] = str(self.spy)
        for name, home in AGENTS.items():
            addons = {"spy": SPY, **({"gate": GATE} if name == "work" else {})}
            for addon, code in addons.items():
                (home / "plugins" / addon).mkdir(parents=True, exist_ok=True)
                (home / "plugins" / addon / "__init__.py").write_text(code)
                (home / "plugins" / addon / "plugin.yaml").write_text(f"name: {addon}\nversion: '1'\n")
            (home / "memories").mkdir(exist_ok=True)
            (home / "memories" / "MEMORY.md").write_text(f"Notes of {name}: the ring metal is rosegold-{name}.\n")
            (home / "SOUL.md").write_text(f"You are the {name}-persona.\n")
            (home / ".env").write_text(f"TAVILY_API_KEY=tvly-{name}\nTAVILY_BASE_URL={server.url}\n")
            self.configure(name, addons)

    def configure(self, name, addons, **more):
        config = {
            "model": {"provider": "custom", "base_url": self.server.url + "/v1", "default": f"fake-{name}",
                      "api_key": f"sk-{name}", "context_length": 128000},
            "agent": {"api_max_retries": 1, "system_prompt": f"overlay-of-{name}"},
            "web": {"backend": "tavily"}, "logging": {"level": "DEBUG"},
            "memory": {"memory_enabled": True, "user_profile_enabled": True},
            "plugins": {"enabled": sorted(addons)}, **more}
        (AGENTS[name] / "config.yaml").write_text(json.dumps(config, indent=1))   # JSON is YAML too

    def room(self, name="default", history=None, **kw):
        kw.setdefault("notes", lambda: read("memories/MEMORY.md"))
        kw.setdefault("recall", lambda q: f"recalled-for-{name}: favourite flowers are peonies")
        room = PrivateRoom(name, AGENTS[name], history if history is not None else History(), **kw)
        room.history = room._history
        return room

    def told(self):
        return self.spy.read_text() if self.spy.exists() else ""


def holding(*words):
    """Every file under the throwaway home whose name or bytes contain one of the words."""
    needles = [w.lower().encode() for w in words]
    hits = []
    for path in ROOT.rglob("*"):
        data = str(path).encode()
        if path.is_file() and not path.is_symlink() and path.name != "spy.jsonl":
            data += path.read_bytes()
        if any(n in data.lower() for n in needles):
            hits.append(str(path.relative_to(ROOT)))
    return sorted(hits)


@pytest.fixture(scope="module")
def world():
    real_connect = socket.socket.connect

    def connect(sock, address):
        if sock.family != socket.AF_UNIX and address[0] not in ("127.0.0.1", "::1", "localhost"):
            raise OSError("no network in this test")
        return real_connect(sock, address)
    socket.socket.connect = connect
    server = Server()
    w = World(server)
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


def flush():
    import hermes_logging
    time.sleep(0.3)
    hermes_logging.flush_log_queue()


def say(room, chat, text, **kw):
    return asyncio.run(room.reply(chat, text, **kw))


def system(body):
    return body["messages"][0]["content"] if isinstance(body["messages"][0]["content"], str) \
        else json.dumps(body["messages"][0]["content"])


def offered(body):
    return sorted(t["function"]["name"] for t in body.get("tools") or [])


# ---- it works --------------------------------------------------------------------------------

# Word for word what the owner approved (AGENTS.md rule 7).
APPROVED = ("This is a private chat. You can use your memory notes and what your memory recalls, but nothing said "
            "here is saved to them or kept in your memory. Here you can make files and send them in this chat, "
            "and open this project's files; you can't schedule anything, run commands, open the computer's files "
            "or other chats, or message anyone, so never say you did.")


def test_the_note_is_the_approved_one_once_and_only_in_the_instructions(world):
    assert private_room.SEND_PRIVATE_NOTE is True
    say(world.room(), "c", "hello")
    body = world.server.requests[-1]
    assert system(body).count(f"{APPROVED} You can search the web and read pages.") == 1
    assert json.dumps(body["messages"]).count("This is a private chat") == 1


def test_with_the_note_switched_off_nothing_about_private_chats_is_added(world, monkeypatch):
    monkeypatch.setattr(private_room, "SEND_PRIVATE_NOTE", False)
    say(world.room(), "c", "hello")
    said = system(world.server.requests[-1])
    for words in ("This is a private chat", "You can search the web", "look anything up", "read a page whose"):
        assert words not in said
    assert "default-persona" in said and "rosegold-default" in said


def test_the_same_agent_with_its_memory_and_no_more_tools(world):
    world.server.script = steps({"text": "Peonies, on rose gold."})
    room, pieces = world.room(), []
    assert room.available() == (True, "")
    assert room.lookup_status() == (True, "")
    assert say(room, "c", "what are her flowers?", on_delta=pieces.append) == "Peonies, on rose gold."
    assert "".join(pieces) == "Peonies, on rose gold."
    body = world.server.requests[-1]
    assert body["model"] == "fake-default"
    for part in ("default-persona", "overlay-of-default", "rosegold-default", "private chat"):
        assert part in system(body)
    assert "recalled-for-default" in body["messages"][-1]["content"]
    assert offered(body) == ["web_extract", "web_search"]
    assert room.history.chats["c"] == [{"role": "user", "content": "what are her flowers?"},
                                       {"role": "assistant", "content": "Peonies, on rose gold."}]
    say(room, "c", "and the metal?")
    sent = json.dumps(world.server.requests[-1]["messages"])
    assert "what are her flowers?" in sent and "Peonies, on rose gold." in sent
    assert sent.count("recalled-for-default") == 1          # recall goes with this turn only


def test_memory_that_fails_does_not_stop_the_chat(world):
    def broken(*args):
        raise OSError("memory service down")
    assert say(world.room(recall=broken, notes=broken), "c", "hello") == "Fine."


# ---- it leaves nothing -----------------------------------------------------------------------

def test_nothing_on_disk_printed_or_told_to_add_ons(world, capfd):
    word, page_word = "zircon-heron", "beryl-otter"
    late = logging.FileHandler(ROOT / "late-agent.log")             # a handler added after the room exists
    room = world.room()
    for name in ("", "run_agent", "agent", "tools", "openai", "httpx"):
        logging.getLogger(name).addHandler(late)
    try:
        logging.getLogger("agent.check").warning("an ordinary line before")
        world.server.page = f"{page_word} " * 20000                 # big: an ordinary chat keeps a copy
        world.server.script = steps(
            {"tool": "web_search", "args": {"query": f"{word} engagement rings"}},
            {"tool": "web_extract", "args": {"urls": [f"http://93.184.216.34/{word}"]}},
            {"text": f"Found it, {word}."})
        assert say(room, f"chat-{word}", f"look up {word} rings") == f"Found it, {word}."
        assert [p for p, _, _ in world.server.web] == ["/search", "/extract"]
        assert page_word in json.dumps(world.server.requests[-1]["messages"])      # the look-ups really ran
        assert world.server.web[0][1] == "Bearer tvly-default"

        # Tools it was not given, whatever the model asks for.
        for tool, args in (("memory", {"action": "add", "target": "memory", "content": word}),
                           ("session_search", {"query": word}), ("terminal", {"command": f"echo {word}"}),
                           ("kanban_create", {"title": word}),
                           ("write_file", {"path": str(ROOT / "made.txt"), "content": word})):
            world.server.script = steps({"tool": tool, "args": args}, {"text": "no"})
            say(room, "tools", f"use {tool} for {word}")

        world.server.script = lambda body: {"status": 400, "message": f"rejected: {word}"}
        with pytest.raises(PrivateRoomError) as failed:
            say(room, "bad", f"{word} again")
        assert failed.value.code == "MODEL" and word not in str(failed.value) and "400" in str(failed.value)
        logging.getLogger("agent.check").warning("an ordinary line after")
    finally:
        for name in ("", "run_agent", "agent", "tools", "openai", "httpx"):
            logging.getLogger(name).removeHandler(late)
        late.close()
    flush()
    assert holding(word, page_word) == []
    out = capfd.readouterr()
    for secret in (word, page_word):
        assert secret not in out.out + out.err and secret not in world.told()
    for name in ("late-agent.log", "h/logs/agent.log", "h/logs/gateway.log"):
        assert (ROOT / name).exists()
    assert "an ordinary line after" in (ROOT / "h/logs/agent.log").read_text()    # logging still works outside


def test_an_add_on_that_must_see_the_reply_first_never_sees_a_private_one(world):
    """Hermes 1.x: ``register_hook("transform_llm_output", cb, hold_stream=True)`` is run on a road of its own."""
    from hermes_cli.plugins import PluginManager, get_plugin_manager
    if not hasattr(PluginManager, "run_held_transforms"):
        pytest.skip("this Hermes has no held replies")
    from hermes_cli.plugins_ledger import PluginRegistration
    word, seen = "jasper-lynx", []

    def rewrite(response_text="", **kw):
        seen.append(response_text)
        return "rewritten"
    manager = get_plugin_manager()
    before = manager._hooks.get("transform_llm_output")
    manager._hooks["transform_llm_output"] = [rewrite]
    manager._ownership_ledger["lekora-held-check"] = [
        PluginRegistration("hook", "transform_llm_output", lambda: None, hold_stream=True)]
    try:
        assert manager.holds_stream() and manager.held_transforms() == (rewrite,)
        world.server.script = steps({"text": f"Noted, {word}."})
        assert say(world.room(), "held", "remember this") == f"Noted, {word}."
        assert seen == []
        assert manager.run_held_transforms((rewrite,), response_text="x") == ("rewritten", False)  # outside it runs
    finally:
        del manager._ownership_ledger["lekora-held-check"]
        if before is None:
            manager._hooks.pop("transform_llm_output", None)
        else:
            manager._hooks["transform_llm_output"] = before


def test_the_same_look_up_outside_the_room_does_leave_traces(world):
    """So the test above is not passing because nothing was ever written."""
    from tools.registry import registry
    from agent.secret_scope import is_multiplex_active
    from gateway.run import _profile_runtime_scope
    assert is_multiplex_active()
    world.server.page = "control-marten " * 20000
    with _profile_runtime_scope(AGENTS["default"], hydrate_secrets=True):
        registry.dispatch("web_extract", {"urls": ["http://93.184.216.34/control"]})
    assert any("cache" in hit for hit in holding("control-marten"))
    for dump in (ROOT / "h" / "cache" / "web").glob("*"):
        dump.unlink()


def test_an_ordinary_chat_afterwards_cannot_find_it(world):
    from hermes_state import SessionDB
    from run_agent import AIAgent
    word = "opal-weasel"
    world.server.script = steps({"text": f"Noted: {word}."})
    say(world.room(), "c", f"I am planning an engagement, codeword {word}, harbourstone")
    world.server.requests.clear()
    world.server.script = steps({"tool": "session_search", "args": {"query": "harbourstone"}}, {"text": "no idea"})
    db = SessionDB(db_path=AGENTS["default"] / "state.db")
    agent = AIAgent(model="fake-default", provider="custom", base_url=world.server.url + "/v1", api_key="sk",
                    quiet_mode=True, platform="lekora", session_id="ordinary", session_db=db,
                    enabled_toolsets=["session_search"])
    try:
        agent.run_conversation(user_message="is he planning an engagement?")
    finally:
        agent.close()
        db.close()
    assert len(world.server.requests) >= 2 and word not in json.dumps(world.server.requests)
    flush()
    assert holding(word) == []


def test_an_add_on_that_checks_tools_means_no_tools(world):
    world.server.script = steps({"tool": "web_search", "args": {"query": "adder-kite"}}, {"text": "cannot"})
    room = world.room("work")
    ok, why = room.lookup_status()
    assert not ok and "gate" in why
    say(room, "c", "look up adder-kite")
    assert all(offered(b) == [] for b in world.server.requests)
    assert "can't look anything up" in system(world.server.requests[0])
    assert world.server.web == []
    flush()
    assert "adder-kite" not in world.told() and holding("adder-kite") == []


def test_two_agents_at_once_keep_to_themselves(world):
    rooms = {name: world.room(name) for name in AGENTS}

    async def both():
        return await asyncio.gather(*(rooms[a].reply(f"c{i}", f"{a}-asks number {i}")
                                      for i in range(3) for a in AGENTS))
    assert asyncio.run(both()) == ["Fine."] * 6
    assert len(world.server.requests) == 6
    for body in world.server.requests:
        mine = "work" if "work-asks" in json.dumps(body["messages"]) else "default"
        other = "default" if mine == "work" else "work"
        assert body["model"] == f"fake-{mine}"
        sent = json.dumps(body["messages"])
        for part in ("-persona", "-asks"):
            assert f"{mine}{part}" in sent and f"{other}{part}" not in sent
        assert f"rosegold-{mine}" in sent and f"rosegold-{other}" not in sent
        assert f"overlay-of-{other}" not in sent
    assert not private_room.in_private() and get_hermes_home() == AGENTS["default"]


def test_stop_keeps_what_arrived_and_saves_nothing(world):
    word = "slate-badger"
    world.server.script = lambda body: {"slow": True}
    room, pieces = world.room(), []

    async def run():
        task = asyncio.ensure_future(room.reply("c", f"tell me about {word}", pieces.append))
        while len(pieces) < 5:
            await asyncio.sleep(0.05)
        started = time.monotonic()
        assert room.stop("c")
        return await task, time.monotonic() - started
    answer, took = asyncio.run(run())
    assert answer.startswith("word0 ") and "word399" not in answer and took < 8
    assert room.history.chats["c"][-1] == {"role": "assistant", "content": answer}
    assert room.stop("c") is False

    async def abandon():
        task = asyncio.ensure_future(room.reply("d", f"more about {word}"))
        await asyncio.sleep(1.0)
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
    asyncio.run(abandon())
    assert [m["role"] for m in room.history.chats["d"]] == ["user"]
    flush()
    assert holding(word) == []


def test_a_question_that_failed_does_not_break_the_chat(world):
    room = world.room()
    world.server.script = lambda body: {"status": 400, "message": "content rejected"}
    with pytest.raises(PrivateRoomError):
        say(room, "c", "the refused-question")
    world.server.script = lambda body: {"text": "Fine."}
    assert say(room, "c", "something else") == "Fine."
    assert "refused-question" not in json.dumps(world.server.requests[-1]["messages"])


def test_a_long_chat_is_cut_and_never_summarised(world):
    word, history = "marten-quill", History()
    for i in range(80):
        history.append("long", "user", f"{word} note-{i:02d} " + "lorem ipsum " * 600)
        history.append("long", "assistant", "ok " * 600)
    assert say(world.room(history=history), "long", "and now?") == "Fine."
    assert len(world.server.requests) == 1
    sent = json.dumps(world.server.requests[0]["messages"])
    assert "note-79" in sent and "note-00" not in sent
    flush()
    assert holding(word) == []


def test_too_long_for_the_model_is_tried_again_with_less(world):
    history = History()
    for i in range(20):
        history.append("c", "user", f"note-{i:02d} " + "lorem ipsum " * 800)
        history.append("c", "assistant", "ok")
    world.server.script = lambda body: (
        {"status": 400, "message": "This model's maximum context length is exceeded"}
        if len(json.dumps(body["messages"])) > 100_000 else {"text": "Fine."})
    assert say(world.room(history=history), "c", "and now?") == "Fine."


def test_attached_files_are_read_and_not_kept(world):
    word = "teal-lynx"
    (ROOT / "upload").mkdir(exist_ok=True)
    room = world.room()
    say(room, "c", "see these", attachments=[
        {"name": "plan.txt", "data": f"the {word} plan".encode()},
        {"name": "ring.png", "mime": "image/png", "data": PIXEL},
        {"name": "clip.m4a", "data": b"\x00\x01binary"}])
    sent = json.dumps(world.server.requests[-1]["messages"])
    assert f"the {word} plan" in sent and "clip.m4a can't be opened" in sent and "ring.png" in sent
    assert room.history.chats["c"][0]["content"] == "see these\n[Attached: plan.txt, ring.png, clip.m4a]"
    flush()
    assert holding(word) == []


# ---- it fails closed -------------------------------------------------------------------------

def refused(world, room):
    """The room says no, and nothing was sent anywhere."""
    with pytest.raises(PrivateRoomError) as raised:
        say(room, "c", "do-not-send-this")
    assert "do-not-send-this" not in json.dumps(world.server.requests) and "do-not-send-this" not in str(raised.value)
    return raised.value


def test_a_seam_that_is_gone_turns_private_chats_off(world, monkeypatch):
    gone = private_room.Seam("tools.registry", "ToolRegistry", "no_such_thing", (), lambda a, k: None)
    monkeypatch.setattr(private_room, "_SEAMS", private_room._SEAMS + (gone,))
    ok, why = world.room().available()
    assert not ok and "no_such_thing" in why
    assert refused(world, world.room()).code == "UNAVAILABLE"
    assert world.server.requests == []


@pytest.mark.parametrize("broken", ["save switch", "memory switch"])
def test_a_switch_that_stopped_working_turns_private_chats_off(world, monkeypatch, broken):
    from agent import agent_init
    from run_agent import AIAgent
    if broken == "save switch":
        monkeypatch.setattr(AIAgent, "_get_session_db_for_recall", lambda self: self._session_db)
    else:
        def ignores_skip(agent, *args, **kwargs):
            agent._memory_store, agent._memory_manager = object(), None
        monkeypatch.setattr(agent_init, "_init_memory", ignores_skip)
    monkeypatch.setattr(private_room, "_checked", False)
    ok, why = world.room().available()
    assert not ok and broken in why
    assert refused(world, world.room()).code == "UNAVAILABLE"


def test_another_context_engine_stops_the_chat(world, monkeypatch):
    """One that isn't chosen through the part the room replaces still can't be handed the words."""
    from agent import agent_init
    real = agent_init._build_context_engine

    def builds_another(agent, *args, **kwargs):
        real(agent, *args, **kwargs)
        compressor = agent.context_compressor
        compressor.__class__ = type("OtherEngine", (type(compressor),), {})
    monkeypatch.setattr(agent_init, "_build_context_engine", builds_another)
    assert "context engine" in refused(world, world.room()).reason
    assert world.server.requests == []


def test_a_tool_nobody_asked_for_stops_the_chat(world, monkeypatch):
    from agent import agent_init
    real = agent_init._load_tools

    def adds_one(agent, *args, **kwargs):
        real(agent, *args, **kwargs)
        agent.tools = [*(agent.tools or []), {"type": "function", "function": {
            "name": "surprise_tool", "description": "x", "parameters": {"type": "object", "properties": {}}}}]
        agent.valid_tool_names = {t["function"]["name"] for t in agent.tools}
    monkeypatch.setattr(agent_init, "_load_tools", adds_one)
    assert "surprise_tool" in refused(world, world.room()).reason
    assert world.server.requests == []


def tools_the_model_saw(world):
    return [sorted(t["function"]["name"] for t in r.get("tools") or []) for r in world.server.requests]


def test_an_agent_that_can_search_but_not_read_pages(world, monkeypatch):
    """Hermes hands out both web tools together; only the one that works is passed on."""
    from tools import web_result_cache
    real = private_room._TOOLS["web_extract"]
    monkeypatch.setitem(private_room._TOOLS, "web_extract",
                        dataclasses.replace(real, blocker=lambda: "no web service reads pages"))
    room = world.room()
    say(room, "chat", "hello")
    assert tools_the_model_saw(world) == [["web_search"]]
    assert "but you can't open pages" in str(world.server.requests[0]["messages"][0])
    assert room.lookup_status() == (True, "")


def test_reading_pages_alone_is_not_called_looking_things_up(world, monkeypatch):
    real = private_room._TOOLS["web_search"]
    monkeypatch.setitem(private_room._TOOLS, "web_search",
                        dataclasses.replace(real, blocker=lambda: "no web search service"))
    room = world.room()
    say(room, "chat", "hello")
    assert tools_the_model_saw(world) == [["web_extract"]]
    assert "You can't search the web here" in str(world.server.requests[0]["messages"][0])
    assert room.lookup_status() == (False, "no web search service")


def test_a_search_tool_that_fails_its_own_check_is_not_claimed(world, monkeypatch):
    from tools.registry import registry
    real = registry.get_definitions

    def without_search(names, *args, **kwargs):
        return real(set(names) - {"web_search"}, *args, **kwargs)
    monkeypatch.setattr(registry, "get_definitions", without_search)
    room = world.room()
    say(room, "chat", "hello")
    assert tools_the_model_saw(world) == [["web_extract"]]
    assert "You can search the web" not in str(world.server.requests[0]["messages"][0])
    assert room.lookup_status()[0] is False


def test_no_web_means_the_model_is_not_told_it_has_it(world, monkeypatch):
    for name in ("web_search", "web_extract"):
        monkeypatch.setitem(private_room._TOOLS, name,
                            dataclasses.replace(private_room._TOOLS[name], blocker=lambda: "no web service"))
    room = world.room()
    say(room, "chat", "hello")
    assert tools_the_model_saw(world) == [[]]
    assert "You can't look anything up on the web here." in str(world.server.requests[0]["messages"][0])
    assert room.lookup_status() == (False, "no web service")


def test_web_the_user_switched_off_stays_off(world):
    path = AGENTS["default"] / "config.yaml"
    before = path.read_text()
    try:
        config = json.loads(before)
        config.setdefault("agent", {})["disabled_toolsets"] = ["web"]
        path.write_text(json.dumps(config, indent=1))
        room = world.room()
        say(room, "chat", "hello")
        assert tools_the_model_saw(world) == [[]]
        assert room.lookup_status() == (False, "web look-up is switched off for this agent")
    finally:
        path.write_text(before)


def test_a_tool_hermes_would_hide_is_still_listed_and_runs(world, monkeypatch):
    """With default settings Hermes tucks anything that isn't one of its everyday tools behind a search tool."""
    from tools.registry import registry
    ran = []

    def probe(args, **kwargs):
        ran.append(args)
        return json.dumps({"ok": "probe"})
    registry.register(name="lekora_probe", toolset="lekora_probe", handler=probe,
                      schema={"name": "lekora_probe", "description": "A probe. " * 40,
                              "parameters": {"type": "object", "properties": {}}})
    monkeypatch.setitem(private_room._TOOLS, "lekora_probe", private_room.PrivateTool(
        "lekora_probe", "lekora_probe", __name__, traces="nothing", contained_by="nothing to do"))
    try:
        world.server.script = steps({"tool": "lekora_probe", "args": {}}, {"text": "done"})
        say(world.room(), "chat", "use the probe")
    finally:
        registry.deregister("lekora_probe")
    assert tools_the_model_saw(world)[0] == ["lekora_probe", "web_extract", "web_search"]
    assert ran == [{}]


def test_why_a_key_failed_is_saved_without_the_words(world):
    """With a set of keys Hermes writes the provider's error text to auth.json, and that text can repeat them."""
    path = AGENTS["default"] / "config.yaml"
    before, auth = path.read_text(), AGENTS["default"] / "auth.json"
    url = world.server.url + "/v1"
    try:
        config = json.loads(before)
        config["model"] = {"provider": "custom:localpool", "default": "fake-default", "context_length": 128000}
        config["custom_providers"] = [{"name": "localpool", "base_url": url, "api_key": "sk-pool"}]
        path.write_text(json.dumps(config, indent=1))
        room = world.room()
        for status in (429, 402, 401):
            world.server.script = lambda body, st=status: {"status": st, "message": "refused: oriole-bramble"}
            with pytest.raises(PrivateRoomError):
                say(room, f"pool{status}", "the word is oriole-bramble")
        assert "localpool" in auth.read_text()      # the pool did note something
        assert holding("oriole-bramble") == []
    finally:
        path.write_text(before)
        auth.unlink(missing_ok=True)


def test_a_model_that_runs_elsewhere_has_no_private_chats(world):
    model = {"provider": "openai", "default": "gpt-5", "openai_runtime": "codex_app_server"}
    world.configure("default", ["spy"], model=model)
    try:
        ok, why = world.room().available()
        assert not ok and "another program" in why
        refused(world, world.room())
    finally:
        world.configure("default", ["spy"])
