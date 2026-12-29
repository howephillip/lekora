"""Private chats on a server-like setup, end to end: the plugin installed in a Hermes home, the real gateway
started from config.yaml (several agents, Hindsight memory on each, any other add-ons), a phone on the socket,
and a model, memory server, web service and calling service that are fakes on this machine.

Needs ``LEKORA_TEST_ADDONS``: a folder with add-on code laid out as in a Hermes home (``plugins/<name>`` for the
default agent, ``profiles/<agent>/plugins/<name>`` for others; ``hindsight`` among them). Every add-on there is
installed and switched on. Like the other private tests with real Hermes: on its own, with LEKORA_TEST_ALONE=1,
in a throwaway home; no network, nothing paid for, no real call."""

from __future__ import annotations

import asyncio
import base64
import contextlib
import importlib
import json
import logging
import os
import shutil
import socket
import ssl
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

ADDONS = os.environ.get("LEKORA_TEST_ADDONS", "")
# The phone pins the certificate. Made before Hermes swaps in the system's certificate checks.
_PHONE_SSL = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
_PHONE_SSL.check_hostname = False
_PHONE_SSL.verify_mode = ssl.CERT_NONE
if os.environ.get("LEKORA_TEST_ALONE") != "1" or not ADDONS:
    pytest.skip("runs a whole Hermes gateway: on its own, with LEKORA_TEST_ALONE=1 and LEKORA_TEST_ADDONS",
                allow_module_level=True)

import test_private_room as hermes_world  # noqa: E402  (its throwaway home, made before Hermes is imported)
from websockets.asyncio.client import connect  # noqa: E402

from gateway.config import Platform, load_gateway_config  # noqa: E402
from gateway.run import GatewayRunner  # noqa: E402
from hermes_cli.plugins import discover_plugins, get_plugin_manager  # noqa: E402

ROOT = hermes_world.ROOT
NAMED = ["amber", "birch", "cedar", "dune", "elm", "fern"]
AGENTS = {"default": ROOT / "h", **{n: ROOT / "h" / "profiles" / n for n in NAMED}}
hermes_world.AGENTS.clear()
hermes_world.AGENTS.update(AGENTS)          # the fake model lists a model per agent

SECRET, OTHER = "quillwort", "bramblefinch"     # said only in private chats, always together
NUMBER, OURS, CALL_KEY = "+15555550123", "+15555550100", "sk-private-call-key-zzz"
PIN = "274915"
PHONE_BYTES = bytes(range(100, 132))
PHONE_KEY = base64.b64encode(PHONE_BYTES).decode()


class Memory:
    """A Hindsight server: answers searches, records everything asked of it."""

    def __init__(self):
        self.requests = []
        memory = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _serve(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                body = raw.decode("utf-8", "replace")
                memory.requests.append((self.command, self.path, body))
                if self.path.endswith("/version"):
                    out = {"api_version": "0.10.3", "features": {}}
                elif self.path.endswith("/memories/recall"):
                    bank = self.path.split("/banks/")[1].split("/")[0]
                    out = {"results": [{"id": "m1", "text": f"Recalled from {bank}: peonies.", "type": "world"}]}
                elif "/memories" in self.path and self.command == "POST":
                    out = {"success": True, "bank_id": "b", "items_count": 1, "async": False}
                else:
                    out = {}
                data = json.dumps(out).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _serve

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def searches(self, bank):
        return [b for m, p, b in self.requests if p.endswith(f"/banks/{bank}/memories/recall")]

    def saves(self):
        """Everything that could keep words: any request that isn't a search or a read."""
        return [(m, p, b) for m, p, b in self.requests if m != "GET" and not p.endswith("/memories/recall")]


def install(model, memory):
    """A Hermes home with the add-ons. The named agents here take the folder's profiles in name order."""
    plugin = Path(__file__).resolve().parents[1] / "lekora"
    shutil.copytree(plugin, AGENTS["default"] / "plugins" / "lekora-platform",
                    ignore=shutil.ignore_patterns("__pycache__"))
    addons = Path(ADDONS)
    sources = {"default": addons / "plugins", **dict(zip(NAMED, sorted(addons.glob("profiles/*/plugins"))))}
    for name, home in AGENTS.items():
        source = sources.get(name)
        for addon in sorted(source.iterdir()) if source and source.is_dir() else []:
            if addon.is_dir():
                shutil.copytree(addon, home / "plugins" / addon.name, dirs_exist_ok=True,
                                ignore=shutil.ignore_patterns("__pycache__"))
        (home / "plugins" / "spy").mkdir(parents=True, exist_ok=True)
        (home / "plugins" / "spy" / "__init__.py").write_text(hermes_world.SPY)
        (home / "plugins" / "spy" / "plugin.yaml").write_text("name: spy\nversion: '1'\n")
        (home / "memories").mkdir(exist_ok=True)
        (home / "memories" / "MEMORY.md").write_text(f"Notes of {name}: the ring metal is rosegold-{name}.\n")
        (home / "SOUL.md").write_text(f"You are the {name}-persona.\n")
        (home / ".env").write_text(f"TAVILY_API_KEY=tvly-{name}\nTAVILY_BASE_URL={model.url}\n"
                                   f"OPENAI_API_KEY=sk-{name}\n")
        (home / "hindsight").mkdir(exist_ok=True)
        (home / "hindsight" / "config.json").write_text(json.dumps(
            {"mode": "local_external", "api_url": memory.url, "bank_id": f"bank-{name}"}))
        enabled = [p.name for p in (home / "plugins").iterdir() if p.name != "hindsight"]
        config = {
            "model": {"provider": "custom", "base_url": model.url + "/v1", "default": f"fake-{name}",
                      "api_key": f"sk-{name}", "context_length": 128000},
            "agent": {"api_max_retries": 1},
            "web": {"backend": "tavily"}, "logging": {"level": "DEBUG"},
            "security": {"tirith_enabled": False},
            "memory": {"memory_enabled": True, "user_profile_enabled": True, "provider": "hindsight"},
            "plugins": {"enabled": sorted(enabled)}}
        if name == "default":
            config["gateway"] = {"multiplex_profiles": True}
            config["platforms"] = {"lekora": {"enabled": True, "extra": {"listen_host": "127.0.0.1"}}}
        (home / "config.yaml").write_text(json.dumps(config, indent=1))   # JSON is YAML too


class CallService:
    """The calling service: nothing here can ring a phone."""

    def __init__(self, calls):
        self.calls, self.placed, self.erased, self.settings = calls, [], [], None

    def check(self):
        return self.calls.Line(OURS, ("The phone company keeps the number.",))

    def place(self, number, brief, key):
        self.placed.append((number, brief))
        return "call1"

    def read(self, call_id):
        return self.calls.CallState(True, "answered", "human", 12, (("them", f"Yes, {SECRET} {OTHER} is fine."),))

    def hang_up(self, call_id):
        pass

    def erase(self, call_id):
        self.erased.append(call_id)
        return "erased"


class Phone:
    def __init__(self):
        self.ws, self.got, self.device, self.instance_id = None, [], {}, ""

    async def connect(self, port, instance_id):
        self.ws = await connect(f"wss://127.0.0.1:{port}", ssl=_PHONE_SSL, max_size=None)
        self.instance_id = instance_id

    async def send(self, type_, data=None, profile_id=None):
        msg_id = str(uuid.uuid4())
        env = {"v": 1, "id": msg_id, "type": type_, "instance_id": self.instance_id,
               "ts": "2026-12-28T12:00:00Z", "data": data or {}}
        if profile_id:            # an agent's main chat, or "<agent>.c-…": another chat with it
            agent, _, extra = profile_id.partition(".c-")
            env["profile_id"] = agent
            if extra:
                env["chat_id"] = profile_id
        await self.ws.send(json.dumps(env))
        return msg_id

    async def next(self, timeout=60):
        message = json.loads(await asyncio.wait_for(self.ws.recv(), timeout))
        self.got.append(message)
        return message

    async def ask(self, type_, data=None, profile_id=None):
        """The data of the answer; an error fails the test."""
        kind, out = await self.answer(type_, data, profile_id)
        assert kind != "error", (type_, out)
        return out

    async def answer(self, type_, data=None, profile_id=None):
        msg_id = await self.send(type_, data, profile_id)
        while True:
            message = await self.next(150)
            if message["id"] == msg_id:
                return message["type"], message["data"]

    async def pushed(self, type_, check=lambda m: True, since=0):
        """The first push of this type, among those received from ``since`` on."""
        for message in self.got[since:]:
            if message["type"] == type_ and check(message):
                return message["data"]
        while True:
            message = await self.next()
            if message["type"] == type_ and check(message):
                return message["data"]

    async def reply_to(self, chat_id, project_id, text, client_id):
        """Sends a private message and waits for the answer (or notice)."""
        since = len(self.got)
        sent = (await self.ask("private.send", {"chat_id": chat_id, "client_id": client_id, "text": text,
                                                "project_id": project_id}))["message"]
        said = await self.pushed("private.message", lambda m: m["data"]["message"]["chat_id"] == chat_id
                                 and m["data"]["message"].get("reply_to") == sent["seq"], since)
        return said["message"]


class Hermes:
    """One run of the real gateway, started from config.yaml as `hermes gateway run` does."""

    def __init__(self, calls_made):
        self.calls_made, self.runner, self.service, self.adapter = calls_made, None, None, None

    async def start(self):
        discover_plugins(force=True)
        manager = get_plugin_manager()
        loaded = {name: plugin for name, plugin in manager._plugins.items() if "lekora" in name}
        assert loaded and all(p.enabled and not p.error for p in loaded.values()), \
            {n: p.error for n, p in loaded.items()}
        module = next(iter(loaded.values())).module
        self.package = module.__name__
        adapter_module = importlib.import_module(self.package + ".hermes_adapter")
        calls = importlib.import_module(self.package + ".private_calls")
        real = adapter_module.LekoraAdapter._hermes_private
        if not hasattr(real, "with_fake_calls"):
            def private(adapter, _real=real):
                def make(settings):
                    service = CallService(calls)
                    service.settings = dict(settings)
                    self.calls_made.append(service)
                    return service
                return {**_real(adapter), "calls": {"providers": {"fish": make}}}
            private.with_fake_calls = True
            adapter_module.LekoraAdapter._hermes_private = private
        config = load_gateway_config()
        self.runner = GatewayRunner(config)
        assert await self.runner.start() is not False
        self.adapter = self.runner.adapters[Platform("lekora")]
        for _ in range(600):
            if self.adapter._service is not None and self.adapter._service.gateway is not None \
                    and self.adapter._service.gateway.port:
                break
            await asyncio.sleep(0.05)
        self.service = self.adapter._service
        return self.service.gateway.port

    async def stop(self):
        await self.runner.stop()
        self.runner = self.service = self.adapter = None


def fresh_process_tls():
    """A restart is a new process: Hermes hasn't swapped certificate checks yet when Lekora starts listening.
    (On a Mac, a listener made after the swap refuses every phone.)"""
    with contextlib.suppress(ImportError):
        import truststore
        truststore.extract_from_ssl()
        from agent import ssl_verify
        ssl_verify._installed = None


def lower_bytes(words):
    return [w.lower() if isinstance(w, bytes) else w.lower().encode() for w in words]


def holding(*words):
    """Every file under the throwaway home whose name or bytes contain one of the words."""
    needles, hits, count = lower_bytes(words), [], 0
    for path in ROOT.rglob("*"):
        if path.is_symlink() or not (path.is_file()):
            if any(n in str(path).lower().encode() for n in needles):
                hits.append(str(path.relative_to(ROOT)))
            continue
        count += 1
        data = str(path).encode() + (b"" if path.name == "spy.jsonl" else path.read_bytes())
        if any(n in data.lower() for n in needles):
            hits.append(str(path.relative_to(ROOT)))
    assert count > 20, count
    return sorted(hits)


def users_words(body):
    return json.dumps(body["messages"][-1]["content"])     # the newest message


def everything(body):
    return json.dumps(body["messages"])


async def until(ready, timeout=60, what="it"):
    end = time.monotonic() + timeout
    while not ready():
        assert time.monotonic() < end, f"never happened: {what}"
        await asyncio.sleep(0.05)


@pytest.fixture
def fakes(monkeypatch):
    real_connect = socket.socket.connect

    def only_here(sock, address):
        if sock.family != socket.AF_UNIX and address[0] not in ("127.0.0.1", "::1", "localhost"):
            raise OSError("no network in this test")
        return real_connect(sock, address)

    socket.socket.connect = only_here
    model, memory = hermes_world.Server(), Memory()
    install(model, memory)
    monkeypatch.setenv("SPY_LOG", str(ROOT / "spy.jsonl"))
    monkeypatch.setenv("HERMES_GATEWAY_LOCK_DIR", str(ROOT / "locks"))
    monkeypatch.setenv("HERMES_GATEWAY_SESSION", "1")
    yield model, memory
    model.server.shutdown()
    memory.server.shutdown()
    socket.socket.connect = real_connect


async def test_private_and_live_chats_on_a_setup_like_the_server(fakes, caplog):
    model, memory = fakes
    caplog.set_level(logging.DEBUG)
    calls_made: list = []
    hermes, phone = Hermes(calls_made), Phone()
    spy = ROOT / "spy.jsonl"
    problems: list[str] = []        # collected, so one failure doesn't hide the rest

    def check(ok, what):
        print(("ok    " if ok else "FAIL  ") + what, file=sys.__stderr__, flush=True)
        if not ok:
            problems.append(what)

    port = await hermes.start()
    try:
        instance = hermes.service.store.instance_id
        private = hermes.service.gateway.private
        check(private is not None and private.supported, "the gateway says private chats are supported")
        check(private.jobs is not None, "private jobs are on")

        await phone.connect(port, instance)
        paired = await phone.ask("pair.request", {
            "pairing_token": hermes.service.store.create_invite(), "device_name": "iPhone", "client_version": "1",
            "supported_proto_versions": [1]})
        phone.device = {"device_id": paired["device_id"], "device_token": paired["device_token"]}
        hello = {**phone.device, "last_seq": 0, "proto_version": 1, "multi_chat": True}
        ack = await phone.ask("hello", hello)
        offered_agents = sorted(p["profile_id"] for p in ack["profiles"])
        check(offered_agents == sorted(AGENTS), f"all the agents offered: {offered_agents}")
        check(ack.get("private", {}).get("pin_set") is False, f"hello offers private: {ack.get('private')}")

        # ---- a live chat first, so ordinary Hermes is running as usual
        async def live(chat, text):
            since = len(phone.got)
            sent_id = await phone.send("chat.send", {"text": text, "client_id": str(uuid.uuid4())}, profile_id=chat)
            try:
                got = await phone.pushed("chat.message", lambda m: m["data"].get("role") == "assistant"
                                     and (m.get("chat_id") or m.get("profile_id")) == chat and not m["data"].get("streaming")
                                         and "Fine" in (m["data"].get("text") or ""), since)
            except TimeoutError:
                seen = [(m["type"], m["id"] == sent_id, m.get("chat_id"), str(m["data"])[:150])
                        for m in phone.got[since:] if not m["type"].startswith("private.draft")]
                raise AssertionError(f"no answer to the live chat {chat}: {seen}") from None
            return got

        model.script = lambda body: {"text": "Fine."}
        await live("default", "hello from the main chat")
        for _ in range(200):
            if any("hello from the main chat" in b for _, _, b in memory.requests):
                break
            await asyncio.sleep(0.05)
        check(any("hello from the main chat" in b for _, _, b in memory.requests), "a live chat reaches Hindsight")

        # ---- PIN, project
        kind, got = await phone.answer("private.list")
        check(kind == "error" and got["code"] == "PRIVATE_LOCKED", "locked before the PIN")
        await phone.ask("private.pin.set", {"pin": PIN, "phone_key": PHONE_KEY})
        listed = await phone.ask("private.list")
        check(listed["capabilities"] == ["talk", "lookup", "memos", "jobs", "calls"], f"capabilities {listed['capabilities']}")
        for name in AGENTS:
            agent = await phone.ask("private.agent", {"profile_id": name})
            check(agent["available"] and agent["lookup"] and agent["memory_readable"],
                  f"{name}: available, web look-up, memory readable: {json.dumps(agent)}")
        project = (await phone.ask("private.project.create",
                                   {"name": f"{SECRET} plan", "goal": f"the {SECRET} {OTHER} evening"}))["project"]
        pid = project["project_id"]

        def chat_of(agent):
            return f"{agent}.p-{uuid.uuid4().hex}"

        # ---- send, reply, memory recall, web offered and used; the default agent and a named one
        chat_id = chat_of("default")
        for name in ("default", NAMED[0]):
            cid = chat_id if name == "default" else chat_of(name)
            before_web, before_req = len(model.web), len(model.requests)
            model.script = hermes_world.steps(
                {"tool": "web_search", "args": {"query": "peony florists"}}, {"text": f"Noted {SECRET} {OTHER}."})
            said = await phone.reply_to(cid, pid, f"remember {SECRET} {OTHER}", f"c-{name}")
            check(said["role"] == "assistant" and SECRET in said["text"], f"{name}: reply arrives: {said}")
            asked = model.requests[before_req]
            tools = hermes_world.offered(asked)
            print(f"      {name}: tools offered {tools}", file=sys.__stderr__)
            check({"web_search", "web_extract"} <= set(tools), f"{name}: web tools offered: {tools}")
            check("private_call" in tools or name != "default", f"{name}: call tool vs line: {tools}")
            check(f"Recalled from bank-{name}" in everything(asked), f"{name}: memory recall reaches the model")
            check(f"rosegold-{name}" in everything(asked) and f"{name}-persona" in everything(asked),
                  f"{name}: notes and persona")
            check(len(model.web) == before_web + 1, f"{name}: the web search really ran: {model.web[before_web:]}")
            if len(model.web) > before_web:
                check(model.web[-1][1] == f"Bearer tvly-{name}", f"{name}: with its own web key: {model.web[-1][1]}")

        # ---- stop, while a live chat runs beside it
        since = len(phone.got)

        def both(body):
            if "count slowly" in users_words(body):
                return {"slow": True}
            return {"text": "Fine."}
        model.script = both
        await phone.ask("private.send", {"chat_id": chat_id, "client_id": "c-slow", "text": f"count slowly {SECRET}",
                                         "project_id": pid})
        await phone.pushed("private.draft", lambda m: m["data"]["chat_id"] == chat_id, since)
        spy_before = len(spy.read_text()) if spy.exists() else 0
        second = hermes_adapter_threads(hermes).new_chat_key("default")
        await live(second, "a second live chat while private works")
        check(len(spy.read_text()) > spy_before, "add-ons still hear a live chat while a private reply is running")
        history = await phone.ask("private.history", {"chat_id": chat_id})
        check(history["working"] is True, "the private reply was still running beside the live chat")
        since = len(phone.got)
        stopped = await phone.ask("private.stop", {"chat_id": chat_id})
        check(stopped["stopped"] is True, f"stop: {stopped}")
        await until(lambda: not private.busy(), 30, "private idle after stop")
        history = await phone.ask("private.history", {"chat_id": chat_id})
        last = history["messages"][-1]
        check("word0" in last["text"] and "word399" not in last["text"], f"the partial reply is kept: {last}")

        # ---- a job, now and on demand
        model.script = lambda body: {"text": f"Found {SECRET} {OTHER} florists."}
        since = len(phone.got)
        job = (await phone.ask("private.job.create", {"chat_id": chat_id, "prompt": f"find {SECRET} florists"}))["job"]
        report = (await phone.pushed("private.message", lambda m: m["data"]["message"].get("job_id") == job["id"],
                                     since))["message"]
        check(SECRET in report["text"], f"background job reports: {report}")
        later = (await phone.ask("private.job.create", {
            "chat_id": chat_id, "prompt": f"check {SECRET} prices", "schedule": "every 2h"}))["job"]
        check(later["state"] == "scheduled" and later["next_run_at"], f"scheduled job: {later}")
        since = len(phone.got)
        before_req = len(model.requests)
        await phone.ask("private.job.run", {"job_id": later["id"]})
        report = (await phone.pushed("private.message", lambda m: m["data"]["message"].get("job_id") == later["id"],
                                     since))["message"]
        check(SECRET in report["text"], f"run now reports: {report}")
        tools = hermes_world.offered(model.requests[before_req])
        check("web_search" in tools and "private_call" not in tools, f"a job's tools: {tools}")
        check(f"Recalled from bank-default" in everything(model.requests[before_req]), "a job recalls memory")
        await until(lambda: not private.busy(), 30, "private idle after jobs")

        # ---- a call card, approved, with the fake calling service
        saved = await phone.ask("private.call.setup.save", {
            "profile_id": "default", "api_key": CALL_KEY, "agent_id": "voice_1", "phone_number_id": "num_1",
            "own_account": True})
        check(saved["available"] is True, f"calling line: {saved}")
        model.script = hermes_world.steps(
            {"tool": "private_call", "args": {"number": NUMBER, "purpose": f"Ask about {SECRET} {OTHER}."}},
            {"text": f"A card is waiting about {SECRET}."})
        since, before_req = len(phone.got), len(model.requests)
        said = await phone.reply_to(chat_id, pid, f"ring them about {SECRET}", "c-call")
        tools = hermes_world.offered(model.requests[before_req])
        check("private_call" in tools, f"call tool offered: {tools}")
        card = None
        if any(m["type"] == "private.card" for m in phone.got[since:]):
            card = (await phone.pushed("private.card", since=since))["card"]
        check(card is not None and card["number"] == NUMBER, f"a card is shown: {card}; reply: {said}")
        check(not any(s.placed for s in calls_made), "nothing dialled before the tap")
        if card is not None:
            since = len(phone.got)
            approved = await phone.ask("private.card.approve", {"card_id": card["card_id"]})
            check(approved["state"] == "placed", f"approve: {approved}")
            check(sum(len(s.placed) for s in calls_made) == 1, "dialled once")
            await phone.pushed("private.call.changed", lambda m: m["data"]["state"] == "erased", since)
            history = await phone.ask("private.history", {"chat_id": chat_id})
            check(any("Transcript" in m["text"] for m in history["messages"]), "the call's report is in the chat")

        # ---- lock
        await phone.ask("private.lock")
        kind, got = await phone.answer("private.history", {"chat_id": chat_id})
        check(kind == "error" and got["code"] == "PRIVATE_LOCKED", f"locked again: {got}")

        # ---- restart
        await phone.ws.close()
        await hermes.stop()
        fresh_process_tls()
        port = await hermes.start()
        private = hermes.service.gateway.private
        check(private is not None and private.supported, "supported after a restart")
        await phone.connect(port, instance)
        ack = await phone.ask("hello", hello)
        check(ack.get("private", {}).get("pin_set") is True, f"PIN kept over restart: {ack.get('private')}")
        kind, got = await phone.answer("private.history", {"chat_id": chat_id})
        check(kind == "error" and got["code"] == "PRIVATE_LOCKED", "locked after restart")
        await phone.ask("private.unlock", {"pin": PIN, "phone_key": PHONE_KEY})
        history = await phone.ask("private.history", {"chat_id": chat_id})
        texts = " | ".join(m["text"] for m in history["messages"])
        check(f"remember {SECRET}" in texts and "Transcript" in texts and "damaged" not in history,
              f"history kept: {texts[:300]}")
        jobs = (await phone.ask("private.job.list"))["jobs"]
        check({j["id"] for j in jobs} >= {later["id"]}, f"jobs kept: {jobs}")
        model.script = lambda body: {"text": "Still here."}
        said = await phone.reply_to(chat_id, pid, "and now?", "c-after")
        check(said["text"] == "Still here.", f"private chat answers after restart: {said}")
        check("A card is waiting" in everything(model.requests[-1]), "with the earlier chat in view")
        since = len(phone.got)
        await phone.ask("private.job.run", {"job_id": later["id"]})
        await phone.pushed("private.message", lambda m: m["data"]["message"].get("job_id") == later["id"], since)
        check(True, "a kept job runs after restart")
        await until(lambda: not private.busy(), 30, "private idle")

        # ---- the files, the memory server, add-ons and logs
        time.sleep(1)
        hermes_world.flush()
        found = holding(SECRET, OTHER, NUMBER, CALL_KEY, PHONE_KEY, PHONE_BYTES)
        check(found == [], f"nothing private in any file under the home: {found}")
        told = spy.read_text()
        check(SECRET not in told and OTHER not in told, "add-ons were told nothing private")
        kept = [(m, p) for m, p, b in memory.saves() if SECRET in b or OTHER in b]
        check(kept == [], f"Hindsight was asked to keep nothing private: {kept}")
        check(any("hello from the main chat" in b for _, _, b in memory.saves()),
              f"(a live chat is saved to Hindsight: {[(m, p) for m, p, _ in memory.saves()]})")
        check(len([b for b in memory.searches("bank-default") if SECRET in b]) > 0,
              "(as documented, Hindsight does receive the question)")
        stray = [everything(b)[:200] for b in model.requests
                 if SECRET in everything(b) and "This is a private chat" not in everything(b)]
        check(stray == [], f"the model got private words only inside private requests: {stray}")
        said_in = {r.name for r in caplog.records if SECRET in r.getMessage() or OTHER in r.getMessage()}
        check(said_in <= {"websockets.client"}, f"nothing private logged: {said_in}")

        # ---- a normal chat can't find it, neither in what its model is given nor in Hermes' past-chat search
        from hermes_state import SessionDB
        for name in ("default", NAMED[0]):
            chat = hermes_adapter_threads(hermes).new_chat_key(name)
            model.script = lambda body: {"text": "Fine."}
            before_req = len(model.requests)
            await live(chat, "what do you know about the evening?")
            seen = " ".join(everything(b) for b in model.requests[before_req:])
            check("what do you know" in seen and OTHER not in seen,
                  f"{name}: another live chat works and its model never sees private words")
            db = SessionDB(db_path=AGENTS[name] / "state.db", read_only=True)
            try:
                control = db.search_messages("evening")
                private_hits = db.search_messages(SECRET) + db.search_messages(OTHER)
            finally:
                db.close()
            check(bool(control) and private_hits == [],
                  f"{name}: past-chat search finds an ordinary message ({len(control)}) and nothing private: "
                  f"{private_hits[:2]}")

        # ---- locked
        await phone.ask("private.lock")
    finally:
        try:
            if phone.ws is not None:
                await phone.ws.close()
        finally:
            if hermes.runner is not None:
                await hermes.stop()
    assert problems == [], "\n".join(problems)


def hermes_adapter_threads(hermes):
    return importlib.import_module(hermes.package + ".threads")
