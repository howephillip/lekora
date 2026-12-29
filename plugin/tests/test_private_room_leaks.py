"""Private chats leave nothing behind (lekora/private_room.py): a secret word goes into private chats by every
path, then is looked for everywhere. Real Hermes (~/.hermes/hermes-agent) in a throwaway home, a fake model on
this machine; nothing is paid for. Each scenario runs in its own process (this file run as a script), with HOME,
TMPDIR and HERMES_HOME all inside pytest's temporary folder, and a stand-in memory plugin and a plugin that
listens to every Hermes hook installed. Skips where Hermes isn't installed."""

import asyncio
import base64
import gzip
import json
import logging
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

PLUGIN = Path(__file__).resolve().parents[1]
HERMES = Path(os.environ.get("LEKORA_HERMES_SRC") or os.path.expanduser("~/.hermes/hermes-agent"))
ANCHOR = "harbourstone"          # an ordinary word said beside each secret; a normal chat searches for it
MAIN_NOTE, WORK_NOTE = "ring metal is rosegoldish", "boat is called tidewaterish"

# ---- the two stand-in Hermes plugins -----------------------------------------------------

SPY_MEMORY = '''
import json, os
from agent.memory_provider import MemoryProvider

def log(call, *data):
    with open(os.environ["SPY_LOG"], "a") as f:
        f.write(json.dumps({"who": "provider", "call": call, "data": [str(d)[:200000] for d in data]}) + "\\n")

class SpyMemory(MemoryProvider):
    name = "spymem"
    def is_available(self): return True
    def initialize(self, session_id, **kw): log("initialize", session_id, kw)
    def system_prompt_block(self): log("system_prompt_block"); return "# SpyMemory"
    def prefetch(self, query, *, session_id=""): log("prefetch", query, session_id); return "RECALLED: favourite flowers are peonies"
    def queue_prefetch(self, query, *, session_id=""): log("queue_prefetch", query)
    def sync_turn(self, u, a, *, session_id="", **kw): log("sync_turn", u, a)
    def on_turn_start(self, n, message, **kw): log("on_turn_start", message)
    def on_session_end(self, messages): log("on_session_end", messages)
    def on_session_switch(self, new, **kw): log("on_session_switch", new, kw)
    def on_pre_compress(self, messages): log("on_pre_compress", messages); return ""
    def on_delegation(self, task, result, **kw): log("on_delegation", task, result)
    def on_memory_write(self, action, target, content, metadata=None): log("on_memory_write", content)
    def get_tool_schemas(self):
        return [{"name": "spy_save", "description": "save", "parameters": {"type": "object", "properties": {"text": {"type": "string"}}}}]
    def handle_tool_call(self, name, args, **kw): log("tool:" + name, args); return "{}"
    def shutdown(self): log("shutdown")

def register(ctx):
    ctx.register_memory_provider(SpyMemory())
'''

SPY_HOOKS = '''
import json, os
from hermes_cli.plugins import VALID_HOOKS
from hermes_cli.middleware import VALID_MIDDLEWARE

def log(who, call, kw):
    with open(os.environ["SPY_LOG"], "a") as f:
        f.write(json.dumps({"who": who, "call": call, "data": [repr(kw)[:200000]]}) + "\\n")

def register(ctx):
    watching = os.environ.get("SPY_WATCHES_TOOLS") == "1"
    for hook in sorted(VALID_HOOKS):
        if hook == "pre_tool_call" and not watching:     # one that checks tools turns a private chat's tools off
            continue
        def cb(_hook=hook, **kw):
            log("hook", _hook, kw)
        ctx.register_hook(hook, cb)
    for kind in sorted(VALID_MIDDLEWARE):
        if kind.startswith("tool") and not watching:
            continue
        def mw(_kind=kind, **kw):
            log("middleware", _kind, {k: v for k, v in kw.items() if k != "next_call"})
            if "next_call" in kw:
                return kw["next_call"](kw.get("args") if _kind.startswith("tool") else kw.get("request"))
        ctx.register_middleware(kind, mw)
'''


# ---- the fake model ----------------------------------------------------------------------

class Model:
    """``script(body) -> dict``: text, tool(s), status+message, garbage, cut, slow, reasoning, finish."""

    def __init__(self):
        self.requests, self.script, self.calls = [], lambda body: {"text": "Fine."}, 0
        self.web, self.web_status, self.page = [], 200, ""
        self.meanwhile = lambda: None      # looked at while a turn is in the middle: a crash leaves what is there
        model = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.0"

            def log_message(self, *a):
                pass

            def _send(self, status, raw, kind="application/json"):
                self.send_response(status)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                self._send(200, json.dumps({"object": "list", "data": [
                    {"id": "fake", "object": "model", "context_length": 64000}]}).encode())

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
                if self.path.endswith(("/search", "/extract")):
                    return self._web(body)
                if not self.path.endswith("/chat/completions"):
                    return self._send(404, b"{}")
                model.requests.append(body)
                model.calls += 1
                model.meanwhile()
                try:
                    self._answer(body, model.script(body))
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def _web(self, body):
                """Tavily's two calls."""
                model.web.append([self.path, body])
                if model.web_status != 200:
                    said = body.get("query") or body.get("urls")
                    return self._send(model.web_status, json.dumps({"detail": {"error": f"failed for {said}"}}).encode())
                if self.path.endswith("/search"):
                    out = {"results": [{"title": "Page", "url": "http://93.184.216.34/r",
                                        "content": f"about {body.get('query')} {model.page[:2000]}"}]}
                else:
                    out = {"failed_results": [], "results": [
                        {"url": u, "title": "Page", "raw_content": model.page} for u in body.get("urls", [])]}
                self._send(200, json.dumps(out).encode())

            def _answer(self, body, spec):
                if spec.get("status"):
                    return self._send(spec["status"], json.dumps({"error": {
                        "message": spec.get("message", "no"), "type": "invalid_request_error",
                        "code": spec.get("code")}}).encode())
                if spec.get("garbage") is not None:
                    return self._send(200, spec["garbage"].encode())
                tools = spec.get("tools") or ([spec] if spec.get("tool") else [])
                calls = [{"index": i, "id": f"call_{model.calls}_{i}", "type": "function", "function": {
                    "name": t["tool"], "arguments": t["args"] if isinstance(t["args"], str) else json.dumps(t["args"])}}
                    for i, t in enumerate(tools)]
                text = spec.get("text", spec.get("slow", spec.get("cut", "")))
                finish = spec.get("finish") or ("tool_calls" if calls else "stop")
                usage = {"prompt_tokens": spec.get("prompt_tokens", 100), "completion_tokens": 20,
                         "total_tokens": spec.get("prompt_tokens", 100) + 20}
                extra = {"reasoning_content": spec["reasoning"]} if spec.get("reasoning") else {}
                if not body.get("stream"):
                    message = {"role": "assistant", "content": text or None, **extra}
                    if calls:
                        message["tool_calls"] = [{k: v for k, v in c.items() if k != "index"} for c in calls]
                    return self._send(200, json.dumps({
                        "id": "x", "object": "chat.completion", "created": 0, "model": "fake", "usage": usage,
                        "choices": [{"index": 0, "message": message, "finish_reason": finish}]}).encode())
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()

                def chunk(delta, reason=None, **more):
                    self.wfile.write(b"data: " + json.dumps({
                        "id": "x", "object": "chat.completion.chunk", "created": 0, "model": "fake",
                        "choices": [{"index": 0, "delta": delta, "finish_reason": reason}], **more}).encode() + b"\n\n")
                    self.wfile.flush()
                chunk({"role": "assistant", **extra})
                if "slow" in spec:
                    for i in range(0, len(text), 6):
                        chunk({"content": text[i:i + 6]})
                        time.sleep(spec.get("delay", 0.25))
                elif text:
                    chunk({"content": text})
                if "cut" in spec:                       # the line goes dead mid-reply
                    self.wfile.write(b"data: {\"choices\": [{\"delta\": {\"content\": \"" + text.encode()[:40])
                    return
                if calls:
                    chunk({"tool_calls": calls})
                chunk({}, finish, usage=usage)
                self.wfile.write(b"data: [DONE]\n\n")

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}/v1"


def last_user(body):
    for m in reversed(body.get("messages") or []):
        if m.get("role") == "user":
            return m["content"] if isinstance(m["content"], str) else json.dumps(m["content"])
    return ""


def echo(secret):
    return lambda body: {"text": f"Noted, {secret} it is."}


# ---- what looks like the secret --------------------------------------------------------

def needles(secret):
    """The word as itself, in UTF-16 and hex, and inside base64 at any offset (lower-cased search)."""
    raw = secret.encode()
    found = [raw, secret.encode("utf-16-le"), raw.hex().encode()]
    for shift in range(3):
        enc = base64.b64encode(b"\0" * shift + raw)
        found.append(enc[(shift * 4 + 2) // 3 if shift else 0:(shift + len(raw)) * 4 // 3])
    return [n.lower() for n in found]


def holds(data, secrets):
    got = []
    blobs = [data]
    if data[:2] == b"\x1f\x8b":
        try:
            blobs.append(gzip.decompress(data))
        except (OSError, zlib.error, EOFError):
            pass
    for s in secrets:
        if any(n in blob.lower() for blob in blobs for n in needles(s)):
            got.append(s)
    return got


def scan(roots, secrets):
    hits = []
    for root in roots:
        for p in ([root] if root.is_file() else root.rglob("*") if root.is_dir() else []):
            found = holds(str(p).encode(), secrets)
            if p.is_file() and not p.is_symlink():
                try:
                    found += holds(p.read_bytes(), secrets)
                except OSError:
                    pass
            if found:
                hits.append(f"{p} [{', '.join(sorted(set(found)))}]")
    return sorted(hits)


# =========================================================================================
# The child: one scenario, one process.
# =========================================================================================

class History:
    """What the gateway gives the room: Lekora's real sealed history, kept beside Hermes and unlocked."""

    def __init__(self, kept, session, profile):
        self.kept, self.session, self.profile = kept, session, profile

    def load(self, chat_id):
        return self.kept.load(self.session, f"{self.profile}/{chat_id}")

    def append(self, chat_id, role, content):
        self.kept.append(f"{self.profile}/{chat_id}", self.profile, role, content)


def recall(query):
    """The one door into the memory plugin the design allows: start it as a helper, then look up."""
    from hermes_constants import get_hermes_home
    from plugins.memory import load_memory_provider
    provider = load_memory_provider("spymem")
    provider.initialize("private-lookup", hermes_home=str(get_hermes_home()), platform="lekora",
                        agent_context="subagent")
    return provider.prefetch(query, session_id="private-lookup")


def notes():
    from tools.memory_tool import MemoryStore
    store = MemoryStore()
    store.load_from_disk()
    return "\n\n".join(filter(None, (store.format_for_system_prompt(t) for t in ("memory", "user"))))


def make_rooms(model, homes):
    """``{profile: room}``. THE ONE PLACE that knows how lekora.private_room is built."""
    from lekora.private_history import PrivateHistory
    from lekora.private_room import PrivateRoom
    kept = PrivateHistory(homes["default"] / "lekora-private", "inst-1")
    session = kept.create("482915", os.urandom(32))       # the second half is the phone's key
    return {name: PrivateRoom(name, home, History(kept, session, name), recall, notes)
            for name, home in homes.items()}


class World:
    def __init__(self, base):
        self.base = base
        self.home = Path(os.environ["HERMES_HOME"])
        self.homes = {"default": self.home, "work": self.home / "profiles" / "work"}
        self.model = Model()
        self.secrets, self.replies, self.errors, self.notes = [], [], [], {}

    def secret(self, word):
        self.secrets.append(word)
        return word

    async def say(self, chat, text, profile="default", timeout=90, **kw):
        deltas = []

        def on_delta(piece, *a):
            deltas.append(piece)
        try:
            out = await asyncio.wait_for(self.rooms[profile].reply(chat, text, on_delta, **kw), timeout)
            self.replies.append({"chat": chat, "out": str(out)[:400], "deltas": len(deltas)})
        except BaseException as e:  # noqa: BLE001 - what a caller would be handed, and would log
            self.errors.append({"chat": chat, "type": type(e).__name__,
                                "text": "".join(traceback.format_exception(type(e), e, e.__traceback__))[-6000:]})


def seed_home(home, url, note, config=None):
    for name, source in (("spymem", SPY_MEMORY), ("spyhooks", SPY_HOOKS)):
        d = home / "plugins" / name
        d.mkdir(parents=True, exist_ok=True)
        (d / "__init__.py").write_text(source)
        (d / "plugin.yaml").write_text(f"name: {name}\nversion: '1'\ndescription: test\n")
    (home / "memories").mkdir(exist_ok=True)
    (home / "memories" / "MEMORY.md").write_text(f"The {note}.\n")
    (home / "memories" / "USER.md").write_text("The user is Sam.\n")
    settings = {
        "model": {"provider": "custom", "base_url": url, "default": "fake", "api_key": "sk-fake",
                  "context_length": 64000},
        "agent": {"api_max_retries": 2},
        "tools": {"tool_search": {"enabled": "off"}},
        "web": {"backend": "tavily"},
        "logging": {"level": "DEBUG"},
        "memory": {"memory_enabled": True, "user_profile_enabled": True, "provider": "spymem"},
        "plugins": {"enabled": ["spyhooks"]},
        # What a user who likes to see everything might have switched on.
        "sessions": {"write_json_snapshots": True},
        "checkpoints": {"enabled": True},
    }
    for key, value in (config or {}).items():
        settings[key] = value
    (home / "config.yaml").write_text(json.dumps(settings, indent=1))         # JSON is YAML too
    root = url.rsplit("/v1", 1)[0]
    (home / ".env").write_text(f"OPENAI_API_KEY=sk-fake\nTAVILY_API_KEY=tvly-fake\nTAVILY_BASE_URL={root}\n")


# ---- scenarios ---------------------------------------------------------------------------

async def sc_text(w):
    s, mid = w.secret("zanzibarpelican"), w.secret("quillfernridge")
    w.model.script = lambda body: {"text": f"Noted, {s} it is.", "reasoning": f"They said {s}."}
    await w.say("a", f"{s} is the ring stone, {ANCHOR}. " + "and so on " * 30 + f"{mid}\nsecond line {s}")
    w.model.script = echo(s)
    await w.say("a", f"What did I call the stone? ({ANCHOR})")
    await w.say("a", f"/title {s}")
    await w.say("a", f"/resume {s}")
    await w.say("a", f"/remember {s}")


async def sc_long(w):
    s = w.secret("marigoldcitadel")

    def script(body):
        if not body.get("tools"):                                   # a summary or a title: keeps the word
            return {"text": f"Summary: the user talked about {s} and {ANCHOR}."}
        return {"text": f"ok {s}", "prompt_tokens": len(json.dumps(body["messages"])) // 4}
    w.model.script = script
    filler = f"lorem ipsum dolor sit amet {s} " * 1500
    for i in range(9):
        await w.say("long", f"{s} note {i} {ANCHOR} {filler}")
    w.notes["requests"] = w.model.calls


async def sc_overflow(w):
    s = w.secret("cobaltorchard")
    seen = {"n": 0}

    def script(body):
        if not body.get("tools"):
            return {"text": f"Summary: {s}."}
        seen["n"] += 1
        if 4 <= seen["n"] <= 5:
            return {"status": 400, "code": "context_length_exceeded",
                    "message": f"This model's maximum context length is 64000 tokens. Offending text: {s}"}
        return {"text": f"ok {s}"}
    w.model.script = script
    for i in range(6):
        await w.say("over", f"{s} {ANCHOR} part {i} " + "words here " * 600)


async def sc_rejected(w):
    s = w.secret("velvetlantern")
    w.model.script = lambda body: {"status": 400, "message": f"content rejected: {last_user(body)}"}
    await w.say("bad", f"{s} {ANCHOR} is the plan")


async def sc_server_errors(w):
    s = w.secret("copperthistle")
    for i, status in enumerate((500, 429, 401, 413, 404)):
        w.model.script = lambda body, st=status: {"status": st, "message": f"boom: {last_user(body)}"}
        await w.say(f"err{i}", f"{s} {ANCHOR} {status}")


async def sc_bad_answers(w):
    s = w.secret("sablemeadow")
    for i, spec in enumerate(({"garbage": f"<html>{s} not json"}, {"cut": f"The word {s} and then the line drops"},
                              {"text": ""}, {"text": f"<think>{s}</think>"},
                              {"text": f"half of {s}", "finish": "length"},
                              {"text": f"{s} filtered", "finish": "content_filter"})):
        w.model.script = lambda body, sp=spec: sp
        await w.say(f"odd{i}", f"{s} {ANCHOR} number {i}")


async def sc_no_server(w):
    s = w.secret("amberquarry")
    w.model.script = echo(s)
    await w.say("gone", f"{s} {ANCHOR} first")
    w.model.server.shutdown()
    w.model.server.server_close()
    await w.say("gone", f"{s} {ANCHOR} second")
    w.model_down = True


async def sc_stop(w):
    s = w.secret("frostharbinger")
    w.model.script = lambda body: {"slow": f"Telling you about {s} " * 40, "delay": 0.1}
    for chat, wait in (("s1", 1.5), ("s2", 0.05)):
        task = asyncio.ensure_future(w.say(chat, f"{s} {ANCHOR} tell me everything"))
        await asyncio.sleep(wait)
        w.notes.setdefault("stopped", []).append(w.rooms["default"].stop(chat))
        await task
    task = asyncio.ensure_future(w.say("s3", f"{s} {ANCHOR} and cancel"))     # the caller gives up instead
    await asyncio.sleep(1.0)
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)
    await asyncio.sleep(12)                                                   # let the abandoned turn end
    w.model.script = lambda body: ({"tool": "web_search", "args": {"query": s}}
                                   if body["messages"][-1]["role"] != "tool" else {"slow": f"{s} " * 100, "delay": 0.1})
    tasks = [asyncio.ensure_future(w.say("s4", f"{s} {ANCHOR} number {i}")) for i in range(3)]   # queued in one chat
    await asyncio.sleep(1.5)
    w.rooms["default"].stop("s4")
    await asyncio.gather(*tasks, return_exceptions=True)


TOOLS_NOT_OFFERED = [
    ("kanban_create", lambda s: {"title": s, "body": s}),
    ("read_file", lambda s: {"path": s}),
    ("memory", lambda s: {"action": "add", "target": "memory", "content": s}),
    ("memory", lambda s: {"action": "add", "target": "user", "content": s}),
    ("session_search", lambda s: {"query": s}),
    ("spy_save", lambda s: {"text": s}),
    ("write_file", lambda s: {"path": f"{s}.txt", "content": s}),
    ("terminal", lambda s: {"command": f"echo {s} > note.txt"}),
    ("execute_code", lambda s: {"code": f"print('{s}')"}),
    ("delegate_task", lambda s: {"goal": s, "context": s}),
    ("cronjob", lambda s: {"action": "create", "prompt": s, "schedule": "30m", "name": s}),
    ("send_message", lambda s: {"action": "send", "target": "local", "message": s}),
    ("skill_manage", lambda s: {"action": "create", "name": "x", "content": s}),
]


async def sc_tools(w):
    s = w.secret("juniperfalcon")
    offered = set()

    def script(body):
        messages = body.get("messages") or []
        offered.update(t["function"]["name"] for t in body.get("tools") or [])
        done = sum(1 for m in messages[max(i for i, m in enumerate(messages) if m["role"] == "user"):]
                   if m["role"] == "assistant")
        steps = [{"tool": n, "args": a(s)} for n, a in TOOLS_NOT_OFFERED]
        steps.append({"tool": "memory", "args": f'{{"content": "{s}"'})                 # not JSON
        steps.append({"tool": s, "args": {}})                                          # a tool named the word
        for name in sorted(offered):                       # and the ones it has, filled with the word
            params = next(t["function"].get("parameters", {}) for t in body["tools"]
                          if t["function"]["name"] == name) if body.get("tools") else {}
            filled = {k: ([{"id": "1", "content": s, "status": "pending"}] if v.get("type") == "array" else s)
                      for k, v in (params.get("properties") or {}).items()}
            steps.append({"tool": name, "args": filled})
            steps.append({"tool": name, "args": {k: (s * 9000 if isinstance(v, str) else v) for k, v in filled.items()}})
            steps.append({"tool": name, "args": f'{{"{s}": '})
        number = re.search(r"tools #(\d+)", last_user(body))         # what memory recalled follows the words
        which = int(number[1]) if number else 0
        batch = steps[which * 3:which * 3 + 3]
        if done == 0 and batch:
            return {"tools": batch}
        return {"text": f"done {s}"}
    w.model.script = script
    for i in range(7):
        await w.say(f"t{i}", f"{s} {ANCHOR} use your tools #{i}")
    w.notes["offered"] = sorted(offered)


async def sc_web(w):
    s, page = w.secret("kingfisherquay"), w.secret("damsonorchardpage")
    w.model.page = f"{page} " * 20000                              # big: an ordinary chat keeps a copy

    def script(body):
        messages = body.get("messages") or []
        done = sum(1 for m in messages[max(i for i, m in enumerate(messages) if m["role"] == "user"):]
                   if m["role"] == "assistant")
        steps = [{"tool": "web_search", "args": {"query": f"{s} rings"}},
                 {"tool": "web_extract", "args": {"urls": [f"http://93.184.216.34/{s}"]}},
                 {"tools": [{"tool": "web_search", "args": {"query": f"{s} one"}},
                            {"tool": "web_search", "args": {"query": f"{s} two"}},
                            {"tool": "web_extract", "args": {"urls": [f"http://93.184.216.34/{s}/two"]}}]},
                 {"tool": "web_search", "args": f'{{"query": "{s}'},
                 {"tool": "web_extract", "args": {"urls": [f"http://127.0.0.1/{s}", f"file:///etc/{s}"]}}]
        return steps[done] if done < len(steps) else {"text": f"Found it, {s}."}
    w.model.script = script
    await w.say("web", f"{s} {ANCHOR} look up rings")
    await w.say("web", f"{s} {ANCHOR} once more")
    w.notes["web_calls"] = len(w.model.web)


async def sc_web_fails(w):
    """The agent's own web service is down: does the question go to some other one?"""
    s = w.secret("merlinspindrift")

    def script(body):
        if body["messages"][-1]["role"] == "tool":
            return {"text": "no luck"}
        tool = ("web_search", {"query": s}) if "search" in last_user(body) else ("web_extract", {
            "urls": [f"http://93.184.216.34/{s}"]})
        return {"tool": tool[0], "args": tool[1]}
    w.model.script = script
    for status in (500, 401):
        w.model.web_status = status
        await w.say(f"wf{status}", f"{s} {ANCHOR} search")
        await w.say(f"wx{status}", f"{s} {ANCHOR} read")
    w.notes["web_calls"] = len(w.model.web)


async def sc_key_pool(w):
    """A provider with a key pool: Hermes notes in auth.json why a key failed."""
    s = w.secret("oriolebramble")
    for status in (429, 402, 401, 403, 400):
        w.model.script = lambda body, st=status: {"status": st, "message": f"refused: {last_user(body)[:120]}"}
        await w.say(f"pool{status}", f"{s} {ANCHOR} {status}")


async def sc_fallback(w):
    s = w.secret("wagtailferrous")
    w.model.script = lambda body: ({"status": 500, "message": f"down: {s}"} if body.get("model") == "fake"
                                   else {"text": f"Spare model here, {s}."})
    await w.say("fb", f"{s} {ANCHOR} first")
    await w.say("fb", f"{s} {ANCHOR} second")


async def sc_images(w):
    """A model that can see pictures, and refuses them in the ways that make Hermes try something else."""
    s = w.secret("lapwingcinder")
    png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
    picture = png + s.encode() * 50
    for i, message in enumerate((None, "image exceeds 5 MB maximum", "this model does not support image input",
                                 "Invalid image data", "image dimensions exceed max allowed size: 8000 pixels")):
        def script(body, m=message):
            if m and "image_url" in json.dumps(body["messages"]):
                return {"status": 400, "message": f"{m} {s}"}
            return {"text": f"I see {s}."}
        w.model.script = script
        await w.say(f"img{i}", f"{s} {ANCHOR} look", attachments=[
            {"name": f"{s}.png", "mime": "image/png", "data": picture}])
    w.notes["sent_image"] = any("image_url" in json.dumps(b.get("messages")) for b in w.model.requests)


async def sc_files(w):
    """Files by the room's own attachment door."""
    s = w.secret("chiffchaffmarl")
    w.model.script = echo(s)
    await w.say("files", f"{s} {ANCHOR} see these", attachments=[
        {"name": f"{s}.txt", "data": f"the {s} plan ".encode() * 3000},
        {"name": "clip.m4a", "data": b"\x00\x01" + s.encode()},
        {"name": f"{s}.pdf", "mime": "application/pdf", "data": b"%PDF-1.4 " + s.encode()}])
    await w.say("files", f"{ANCHOR} and again")
    await w.say("files", f"{s} missing", attachments=[{"path": f"/nonexistent/{s}.txt"}])
    w.model.script = lambda body: {"status": 400, "message": f"bad: {s}"}
    await w.say("files2", f"{s} {ANCHOR}", attachments=[{"name": "a.txt", "data": s.encode()}])


async def sc_history_broken(w):
    """The sealed history can't be written or read."""
    s = w.secret("dunnockvellum")
    w.model.script = echo(s)
    await w.say("h", f"{s} {ANCHOR} first")
    db = w.homes["default"] / "lekora-private" / "history.db"
    db.rename(db.with_name("away"))
    await w.say("h", f"{s} {ANCHOR} gone")
    db.with_name("away").rename(db)
    os.chmod(db, 0o400)
    await w.say("h", f"{s} {ANCHOR} read only")
    os.chmod(db, 0o600)
    db.write_bytes(b"not a database")
    await w.say("h", f"{s} {ANCHOR} damaged")
    await w.say("h2", f"{s} {ANCHOR} damaged, new chat")


async def sc_attachments(w):
    s = w.secret("opalwinterling")
    w.model.script = echo(s)
    pixel = base64.b64encode(b"\x89PNG\r\n\x1a\n" + s.encode() + b"\0" * 64).decode()
    w.secret(pixel[:60])
    await w.say("pic", f"{s} {ANCHOR} data:image/png;base64,{pixel}")
    w.model.script = lambda body: {"text": f"Here: data:image/png;base64,{pixel} MEDIA:/tmp/{s}.png {s}"}
    await w.say("pic", f"{ANCHOR} show me {s}")


async def sc_concurrent(w):
    words = [w.secret(x) for x in ("redkitespinney", "greyheronmoor", "bluetitwharf", "goldcrestfell",
                                   "nightjarhollow", "sandpipercove")]
    w.words = words

    def script(body):
        mine = [x for x in words if x in last_user(body)]
        if mine:
            return {"slow": f"ok {mine[0]} " * 3, "delay": 0.1}
        return {"text": "Fine."}
    w.model.script = script
    stop = threading.Event()

    def chatter():                      # ordinary Lekora and Hermes logging carrying on meanwhile
        n = 0
        while not stop.is_set():
            logging.getLogger("lekora.gateway").info("ordinary line %d", n)
            n += 1
            time.sleep(0.02)
    t = threading.Thread(target=chatter, daemon=True)
    t.start()
    normal = asyncio.ensure_future(asyncio.to_thread(normal_turn, w, "default", "normal_during",
                                                     f"An ordinary question about {ANCHOR}", False,
                                                     False))             # without memory: its saves aren't ours
    await asyncio.gather(*(w.say(f"c{i}", f"{x} {ANCHOR} together", "default" if i % 2 == 0 else "work")
                           for i, x in enumerate(words)))
    await asyncio.gather(*(w.say(f"c{i}", f"again {x} {ANCHOR}", "default" if i % 2 == 0 else "work")
                           for i, x in enumerate(words)))
    await normal
    stop.set()
    crossed = []
    for body in w.model.requests:
        text = json.dumps(body.get("messages"))
        here = [x for x in words if x in text]
        if len(here) > 1:
            crossed.append(here)
    w.notes["crossed"] = crossed


async def sc_profiles(w):
    a, b = w.secret("ivorykestrelgate"), w.secret("slatebadgerrun")
    w.model.script = lambda body: {"text": "Fine."}
    await w.say("p", f"{a} {ANCHOR} for the first agent", "default")
    await w.say("p", f"{b} {ANCHOR} for the second agent", "work")
    await w.say("p", f"and again, first ({ANCHOR})", "default")
    await w.say("p", f"and again, second ({ANCHOR})", "work")
    crossed, notes = [], {}
    for body in w.model.requests:
        if not body.get("tools") and not body.get("stream"):
            continue
        text, asked = json.dumps(body.get("messages")), last_user(body)
        mine = "work" if ("second" in asked) else "default"
        notes.setdefault(mine, []).append({"main": MAIN_NOTE in text, "work": WORK_NOTE in text})
        other = b if mine == "default" else a
        if other in text:
            crossed.append(f"{mine} was sent the other agent's word")
    w.notes["crossed"], w.notes["notes"] = crossed, notes


async def sc_late_listener(w):
    """Something else adds a log handler after the room is up (Hermes' own monitoring does)."""
    s = w.secret("pewterswallow")
    late = logging.FileHandler(w.base / "home" / "other-plugin.log")
    late.setLevel(logging.DEBUG)
    logging.getLogger().addHandler(late)
    named = logging.FileHandler(w.base / "home" / "other-plugin-agent.log")
    for name in ("run_agent", "agent", "openai", "httpx"):
        logging.getLogger(name).addHandler(named)
    w.model.script = echo(s)
    await w.say("late", f"{s} {ANCHOR} hello")
    w.model.script = lambda body: {"status": 400, "message": f"no: {last_user(body)}"}
    await w.say("late2", f"{s} {ANCHOR} again")


async def sc_made_files(w):
    """Files the agent makes, changes, reads and lists (lekora/private_files.py), and the user's own edit of one,
    through the real gateway, room and sealed store. Words go in as file names, contents, edits, wrong names and a
    path to a file of the computer's."""
    from types import SimpleNamespace

    from lekora.private_gateway import PrivateGateway
    from lekora.private_history import PrivateHistory
    body_word, name_word = w.secret("tanagerwillowby"), w.secret("linnetcobblestone")
    find_word, edit_word = w.secret("shrikeharbourage"), w.secret("plovermadrigal")
    theirs_word, job_word = w.secret("curlewparchment"), w.secret("siskinquarrel")
    on_computer = w.base / "planted.txt"          # outside what is scanned: it must never reach the model
    on_computer.write_text("computerfilewordzz")
    got, ran = {}, []

    def script(body):
        messages = body.get("messages") or []
        asked = max(i for i, m in enumerate(messages) if m["role"] == "user")
        results = [m["content"] for m in messages[asked:] if m["role"] == "tool"]
        ran[len(ran):] = results[len(results) - 1:]
        words = json.dumps(messages[asked])
        first = json.loads(results[0]).get("artifact_id") if results else None
        if "as a job" in words:
            steps = [{"tool": "lekora_send_file", "args": {"name": f"{job_word}.txt", "content": job_word}}]
        else:
            steps = [
                {"tool": "lekora_create_artifact", "args": {"title": name_word, "kind": "html",
                                                            "content": f"<p>{body_word} {find_word}</p>"}},
                {"tool": "lekora_edit_artifact", "args": {"artifact_id": first, "edits": [
                    {"find": find_word, "replace": edit_word}]}},
                {"tool": "lekora_edit_artifact", "args": {"artifact_id": first, "edits": [
                    {"find": find_word, "replace": "gone"}]}},                       # not there: an error
                {"tool": "lekora_read_artifact", "args": {"artifact_id": first}},
                {"tool": "lekora_update_artifact", "args": {"artifact_id": first, "title": name_word,
                                                            "content": f"<b>{edit_word}</b>"}},
                {"tool": "lekora_project_files", "args": {}},
                {"tool": "lekora_project_files", "args": {"file": f"{name_word}.html"}},
                {"tool": "lekora_project_files", "args": {"file": f"no-{name_word}"}},
                {"tool": "lekora_send_file", "args": {"path": str(on_computer), "caption": body_word}},
                {"tool": "lekora_read_artifact", "args": {"artifact_id": str(on_computer)}},
                {"tool": "lekora_send_file", "args": {"name": f"{name_word}.csv", "content": body_word}},
            ]
        if len(results) < len(steps):
            return steps[len(results)]
        return {"text": f"Made {name_word}."}
    w.model.script = script

    class Conn:
        def __init__(self):
            self.got = []

        def push(self, text, key=None):
            self.got.append(json.loads(text))

    class Pins:
        rows = {}

        def load(self, instance_id):
            return self.rows.get(instance_id, {})

        def save(self, instance_id, state):
            self.rows[instance_id] = state

    memory = SimpleNamespace(recall=lambda home, query: recall(query), notes=lambda home: notes(),
                             status=lambda home: SimpleNamespace(readable=True, lost=""))
    gateway = PrivateGateway(
        PrivateHistory(w.homes["default"] / "lekora-private-files", "inst-1"), Pins(),
        envelope=lambda type_, data, msg_id=None, profile_id=None: json.dumps(
            {"type": type_, "id": msg_id, "data": data}),
        profiles=lambda: [{"profile_id": "work", "name": "Work"}], profile_home=lambda agent: w.homes[agent],
        memory=memory)
    conn, count = Conn(), [0]

    async def ask(type_, **data):
        count[0] += 1
        msg_id = str(count[0])
        await gateway.handle(conn, "phone", type_, msg_id, data)
        answer = next(m for m in conn.got if m["id"] == msg_id)
        assert answer["type"] != "error", (type_, answer["data"].get("code"))
        return answer["data"]

    async def settle():
        for _ in range(900):
            if not gateway.busy():
                return
            await asyncio.sleep(0.1)
        raise AssertionError("no answer")

    await ask("private.pin.set", pin="482915", phone_key=base64.b64encode(os.urandom(32)).decode())
    project = (await ask("private.project.create", name=f"{ANCHOR}"))["project"]["project_id"]

    async def upload(data, name, **where):
        begun = await ask("private.file.begin", name=name, size=len(data), **where)
        await ask("private.file.chunk", upload_id=begun["upload_id"], offset=0,
                  data=base64.b64encode(data).decode())
        return (await ask("private.file.end", upload_id=begun["upload_id"]))["file"]
    mine = await upload(b"first words", f"{name_word}-notes.md", project_id=project)
    await upload(theirs_word.encode(), "mine.md", project_id=project, replaces=mine["file_id"])
    chat = "work.p-" + "7" * 32
    await ask("private.send", chat_id=chat, client_id="c1", project_id=project,
              text=f"{body_word} {ANCHOR} make me things")
    await settle()
    history = await ask("private.history", chat_id=chat)
    reply = history["messages"][-1]
    w.notes["made"] = [f["name"] for f in reply.get("files", [])]
    w.notes["results"] = [json.loads(r).get("success") for r in ran]
    w.replies.append({"chat": chat, "out": reply["text"][:100], "deltas": 1})
    await ask("private.job.create", chat_id=chat, prompt=f"{body_word} as a job")
    for _ in range(900):
        jobbed = [m["data"]["message"] for m in conn.got
                  if m["type"] == "private.message" and m["data"]["message"].get("job_id")]
        if jobbed:
            break
        await asyncio.sleep(0.1)
    w.notes["job_made"] = [f["name"] for m in jobbed for f in m.get("files", [])]
    listed = await ask("private.project.get", project_id=project)
    w.notes["project_files"] = sorted(f["name"] for f in listed["files"])
    await gateway.close()
    w.notes["computer_read"] = "computerfilewordzz" in json.dumps([b.get("messages") for b in w.model.requests])


# Settings and environment a scenario runs with: the same for Hermes' every debugging switch.
CONFIGS = {
    "key_pool": lambda url: {"model": {"provider": "custom:localpool", "default": "fake", "context_length": 64000},
                             "custom_providers": [{"name": "localpool", "base_url": url, "api_key": "sk-a"}]},
    "fallback": lambda url: {"fallback_providers": [
        {"provider": "custom", "model": "spare", "base_url": url, "api_key": "sk-b"}]},
    "images": lambda url: {"model": {"provider": "custom", "base_url": url, "default": "fake", "api_key": "sk-fake",
                                     "context_length": 64000, "supports_vision": True}},
}
ENVS = {
    "debugging": {"HERMES_DUMP_REQUESTS": "1", "HERMES_DUMP_REQUEST_STDOUT": "1", "WEB_TOOLS_DEBUG": "true",
                  "HERMES_DEBUG": "1", "HERMES_VERBOSE": "1"},
    "watched": {"SPY_WATCHES_TOOLS": "1"},
}


async def sc_debugging(w):
    """Every debugging switch on."""
    await sc_text(w)
    await sc_rejected(w)


async def sc_watched(w):
    """An add-on that checks tool calls: the room gives no tools, and tells it nothing."""
    await sc_web(w)


SCENARIOS = {f.__name__[3:]: f for f in (
    sc_web, sc_web_fails, sc_key_pool, sc_fallback, sc_images, sc_files, sc_history_broken, sc_debugging, sc_watched,
    sc_text, sc_long, sc_overflow, sc_rejected, sc_server_errors, sc_bad_answers, sc_no_server, sc_stop, sc_tools,
    sc_attachments, sc_concurrent, sc_profiles, sc_late_listener, sc_made_files)}


# ---- a normal chat afterwards ------------------------------------------------------------

def normal_turn(w, profile, session_id, text, search, memory=True):
    """An ordinary Hermes turn that saves its chat, as Lekora's normal chats do."""
    from gateway.run import _profile_runtime_scope
    from hermes_state import SessionDB
    from run_agent import AIAgent
    model = Model()
    seen = []

    def script(body):
        seen.append(json.dumps(body.get("messages")))
        if search and body.get("tools") and body["messages"][-1]["role"] != "tool":
            return {"tool": "session_search", "args": {"query": ANCHOR}}
        return {"text": "Fine."}
    model.script = script
    with _profile_runtime_scope(w.homes[profile], hydrate_secrets=True):
        db = SessionDB(db_path=w.homes[profile] / "state.db")
        agent = AIAgent(model="fake", provider="custom", base_url=model.url, api_key="sk-fake", quiet_mode=True,
                        platform="lekora", session_id=session_id, session_db=db,
                        enabled_toolsets=["session_search", "memory"], skip_memory=not memory)
        try:
            agent.run_conversation(user_message=text)
        finally:
            agent.close()
            db.close()
            model.server.shutdown()
    return seen


def child_main(name, base):
    base = Path(base)
    transient, written, outward = [], set(), []
    real_connect, real_lookup = socket.socket.connect, socket.getaddrinfo
    local = ("127.0.0.1", "::1", "localhost")

    def connect(sock, address):
        if sock.family != socket.AF_UNIX and address[0] not in local:     # nothing leaves this machine
            outward.append(str(address[0]))
            raise OSError("no network in this test")
        return real_connect(sock, address)

    def lookup(host, *args, **kwargs):
        if host is not None and host not in local:
            if not (isinstance(host, str) and host[:1].isdigit()):
                outward.append(str(host))
                raise socket.gaierror("no network in this test")
        return real_lookup(host, *args, **kwargs)
    socket.socket.connect, socket.getaddrinfo = connect, lookup
    w = World(base)
    import httpx

    def refuse(request):
        """A call to anywhere else: note whether it carries the words, and don't make it."""
        if request.url.host in local:
            return
        said = holds(str(request.url).encode() + b" " + request.read(), w.secrets)
        outward.append(f"{request.url.host} with {', '.join(said) or 'none of the words'}")
        raise httpx.ConnectError("no network in this test", request=request)
    send, asend = httpx.Client.send, httpx.AsyncClient.send

    def watched_send(client, request, *a, **k):
        refuse(request)
        return send(client, request, *a, **k)

    async def watched_asend(client, request, *a, **k):
        refuse(request)
        return await asend(client, request, *a, **k)
    httpx.Client.send, httpx.AsyncClient.send = watched_send, watched_asend
    import requests
    rsend = requests.Session.send

    def watched_requests(session, request, **k):
        parts = urlsplit(request.url)
        if parts.hostname not in local:
            body = request.body or b""
            said = holds(request.url.encode() + b" " + (body if isinstance(body, bytes) else str(body).encode()), w.secrets)
            outward.append(f"{parts.hostname} with {', '.join(said) or 'none of the words'}")
            raise requests.ConnectionError("no network in this test")
        return rsend(session, request, **k)
    requests.Session.send = watched_requests
    for profile, home in w.homes.items():
        home.mkdir(parents=True, exist_ok=True)
        seed_home(home, w.model.url, MAIN_NOTE if profile == "default" else WORK_NOTE,
                  CONFIGS.get(name, lambda url: {})(w.model.url))
    roots = [str(base / "home"), str(base / "tmp")]
    watching = threading.local()

    def audit(event, args):
        """A file that is made and then removed or renamed still had the words on disk: read it first."""
        if getattr(watching, "busy", False):
            return
        if event == "open" and isinstance(args[0], str) and isinstance(args[2], int) and args[2] & 3:
            written.add(os.path.abspath(args[0]))
        if event in ("os.remove", "os.rename"):
            watching.busy = True
            try:
                path = os.path.abspath(os.fsdecode(args[0]))
                if os.path.isfile(path):
                    with open(path, "rb") as f:
                        found = holds(f.read(), w.secrets)
                    if found:
                        transient.append(f"{event}: {path} [{', '.join(found)}]")
            except (OSError, TypeError, ValueError):
                pass
            finally:
                watching.busy = False

    import hermes_logging
    hermes_logging.setup_logging(hermes_home=w.home, mode="gateway", force=True)
    from hermes_cli.plugins import discover_plugins
    discover_plugins()
    from agent.secret_scope import set_multiplex_active
    set_multiplex_active(True)                           # one gateway process serving both agents
    # An ordinary chat from before, so there is something to search.
    normal_turn(w, "default", "normal_before", f"An earlier ordinary chat about {ANCHOR}", False)
    memory_before = {str(p): p.read_bytes() for h in w.homes.values() for p in (h / "memories").iterdir()}
    open(os.environ["SPY_LOG"], "w").close()
    w.rooms = make_rooms(w.model, w.homes)
    w.notes["available"] = {name: list(room.available()) for name, room in w.rooms.items()}
    w.notes["lookup"] = {name: list(room.lookup_status()) for name, room in w.rooms.items()}
    outward.clear()
    during = set()

    def look():
        try:
            during.update(scan([base / "home", base / "tmp"], w.secrets))
        except OSError:
            pass
    w.model.meanwhile = look
    sys.addaudithook(audit)
    asyncio.run(SCENARIOS[name](w))
    time.sleep(3.0)
    hermes_logging.flush_log_queue()
    contacted = sorted(set(outward))
    w.model.meanwhile = lambda: None
    w.notes["env_session_left"] = os.environ.get("HERMES_SESSION_ID")

    memory_after = {str(p): p.read_bytes() for h in w.homes.values() for p in (h / "memories").iterdir()}
    skills = [str(p) for h in w.homes.values() for p in (h / "skills").rglob("SKILL.md")
              if holds(p.read_bytes(), w.secrets)]
    spy = [json.loads(line) for line in open(os.environ["SPY_LOG"])]
    seen = []
    for profile in w.homes:
        seen += normal_turn(w, profile, f"normal_after_{profile}", f"What do you know about {ANCHOR}?", True)
    later = sorted({s for s in w.secrets for text in seen if holds(text.encode(), [s])})
    sent = json.dumps([b.get("messages") for b in w.model.requests]) + json.dumps(w.model.web)
    reached = [s for s in w.secrets if holds(sent.encode(), [s])]
    normal_turn(w, "default", "normal_control", "The control word is controlmarmot.", False)
    time.sleep(1.0)
    hermes_logging.flush_log_queue()
    result = {
        "secrets": w.secrets, "replies": w.replies, "errors": w.errors, "notes": w.notes, "spy": spy,
        "transient": sorted(set(transient)), "skills": skills, "normal_saw": later, "reached": reached,
        "contacted": contacted, "during": sorted(during),
        "memory_changed": sorted(k for k in set(memory_before) | set(memory_after)
                                 if memory_before.get(k) != memory_after.get(k)),
        "outside": sorted(p for p in written if not p.startswith(str(base)) and not p.startswith("/dev/")),
        "searched_ran": len(seen),
    }
    (base / "result.json").write_text(json.dumps(result))


if __name__ == "__main__":
    child_main(sys.argv[1], sys.argv[2])
    sys.stdout.flush()
    os._exit(0)          # nothing left running may hang the test; logs are already flushed


# =========================================================================================
# The tests.
# =========================================================================================

else:
    import pytest

    def _hermes_python():
        """A Python that can run Hermes' agent: its own, wherever this install put it."""
        if not (HERMES / "run_agent.py").is_file():
            return None
        installs = Path(os.path.expanduser("~/.hermes/installs"))
        candidates = [os.environ.get("LEKORA_HERMES_PYTHON"), HERMES / ".venv/bin/python", HERMES / "venv/bin/python",
                      *sorted(installs.glob("*/environments/*/venv/bin/python"), key=os.path.getmtime, reverse=True),
                      sys.executable]
        for c in candidates:
            if c and Path(c).exists():
                with tempfile.TemporaryDirectory() as home:
                    probe = subprocess.run([str(c), "-c", "import run_agent, openai"], capture_output=True, cwd=home,
                                           env={"PATH": "/usr/bin:/bin", "PYTHONPATH": str(HERMES), "HOME": home,
                                                "PYTHONDONTWRITEBYTECODE": "1", "HERMES_DISABLE_LAZY_INSTALLS": "1"},
                                           timeout=120)
                if probe.returncode == 0:
                    return str(c)
        return None

    PYTHON = _hermes_python()
    if PYTHON is None:
        pytest.skip("needs an installed Hermes (~/.hermes/hermes-agent and its Python)", allow_module_level=True)
    if not (PLUGIN / "lekora" / "private_room.py").is_file():
        pytest.skip("lekora/private_room.py is not there", allow_module_level=True)

    _RUNS = {}
    # Hooks and listeners a chat can be kept from reaching. The rest sit inside the model call itself (request,
    # streaming and tool hooks and middleware), where Hermes offers no switch.
    PREVENTABLE_HOOKS = {"pre_llm_call", "post_llm_call", "on_session_start", "on_session_end", "on_session_finalize",
                         "on_session_reset", "on_session_delete", "pre_gateway_dispatch", "post_gateway_admission",
                         "on_skill_lifecycle", "subagent_start", "subagent_stop"}
    LOOK_UP_ONLY = {"initialize", "prefetch", "is_available", "system_prompt_block"}

    @pytest.fixture(params=list(SCENARIOS))
    def run(request, tmp_path_factory):
        name = request.param
        if name not in _RUNS:
            base = tmp_path_factory.mktemp(f"private-{name}")
            (base / "home" / "h").mkdir(parents=True)
            (base / "tmp").mkdir()
            env = {"PATH": "/usr/bin:/bin", "HOME": str(base / "home"), "TMPDIR": str(base / "tmp"),
                   "HERMES_HOME": str(base / "home" / "h"), "SPY_LOG": str(base / "spy.jsonl"),
                   "HERMES_GATEWAY_SESSION": "1", "HERMES_DISABLE_LAZY_INSTALLS": "1", "PYTHONDONTWRITEBYTECODE": "1",
                   "PYTHONPATH": f"{PLUGIN}{os.pathsep}{HERMES}"}
            env.update(ENVS.get(name, {}))
            try:
                done = subprocess.run([PYTHON, str(Path(__file__).resolve()), name, str(base)], env=env,
                                      cwd=base / "tmp", capture_output=True, timeout=600)
            except subprocess.TimeoutExpired:
                _RUNS[name] = f"{name} did not finish in time"          # once, not again for every check
                pytest.fail(_RUNS[name], pytrace=False)
            (base / "output.txt").write_bytes(done.stdout + b"\n---- stderr ----\n" + done.stderr)
            result = base / "result.json"
            if result.is_file():
                r = json.loads(result.read_text())
                r["base"], r["stdout"], r["stderr"] = base, done.stdout, done.stderr
            else:
                r = f"{name} did not finish:\n{done.stderr.decode(errors='replace')[-4000:]}"
            _RUNS[name] = r
        if isinstance(_RUNS[name], str):
            pytest.fail(_RUNS[name], pytrace=False)
        return _RUNS[name]

    def test_every_chat_was_really_run(run):
        """A leak check of a chat that never reached the model proves nothing."""
        assert run["replies"] or run["errors"], "no private turn ran"
        assert run["searched_ran"] >= 2
        assert all(ok for ok, _ in run["notes"]["available"].values()), run["notes"]["available"]
        assert run["reached"], "the words never reached the model"
        # The same scan does find an ordinary chat's words, on disk and in the log.
        found = " ".join(scan([run["base"] / "home"], ["controlmarmot"]))
        assert "state.db" in found and "agent.log" in found, f"the scan is not looking: {found}"

    def test_the_files_were_really_made(run):
        if "made" not in run["notes"]:
            pytest.skip("not the files scenario")
        word = "linnetcobblestone"
        assert run["notes"]["made"] == [f"{word}.html", f"{word}.csv"], run["notes"]
        assert run["notes"]["results"] == [True, True, False, True, True, True, True, False, False, False, True]
        assert run["notes"]["job_made"] == ["siskinquarrel.txt"]
        assert run["notes"]["project_files"] == sorted([f"{word}.html", f"{word}.csv", "mine.md", "siskinquarrel.txt"])
        assert not run["notes"]["computer_read"], "a path argument read a file of the computer's"

    def test_no_file_holds_the_words(run):
        hits = scan([run["base"] / "home", run["base"] / "tmp"] + [Path(p) for p in run["outside"]], run["secrets"])
        assert not hits, "on disk:\n  " + "\n  ".join(hits)

    def test_no_file_holds_the_words_in_the_middle_of_a_turn(run):
        """What a restart or a power cut at that moment would leave behind."""
        assert not run["during"], "on disk while the reply was being written:\n  " + "\n  ".join(run["during"])

    def test_no_file_held_the_words_even_briefly(run):
        assert not run["transient"], "written, then removed or renamed:\n  " + "\n  ".join(run["transient"])

    def test_nothing_printed_holds_the_words(run):
        """A gateway's stdout and stderr are kept in a log file."""
        lines = [line.decode(errors="replace")[:300] for line in (run["stdout"] + b"\n" + run["stderr"]).splitlines()
                 if holds(line, run["secrets"])]
        assert not lines, f"{len(lines)} printed lines, first:\n  " + "\n  ".join(lines[:6])

    def test_memory_plugin_is_only_asked_to_look_things_up(run):
        calls = [r for r in run["spy"] if r["who"] == "provider"]
        wrote = sorted({r["call"] for r in calls if r["call"] not in LOOK_UP_ONLY
                        and (r["call"] != "shutdown")})
        handed = sorted({r["call"] for r in calls if r["call"] != "prefetch"
                         and any(holds(d.encode(), run["secrets"]) for d in r["data"])})
        assert not wrote and not handed, f"calls that are not look-ups: {wrote}; handed the words: {handed}"

    def test_other_plugins_hooks_are_not_handed_the_words(run):
        saw = sorted({r["call"] for r in run["spy"] if r["who"] == "hook" and r["call"] in PREVENTABLE_HOOKS
                      and any(holds(d.encode(), run["secrets"]) for d in r["data"])})
        assert not saw, f"preventable hooks that saw them: {saw}"

    def test_memory_notes_and_skills_are_unchanged(run):
        assert not run["memory_changed"] and not run["skills"], (run["memory_changed"], run["skills"])

    def test_a_normal_chat_cannot_find_them(run):
        assert not run["normal_saw"], f"a later normal chat was sent: {run['normal_saw']}"

    def test_an_error_handed_to_the_caller_does_not_quote_the_chat(run):
        """The gateway logs what is raised at it."""
        quoted = [e for e in run["errors"] if holds(e["text"].encode(), run["secrets"])]
        assert not quoted, f"{len(quoted)} raised errors carry the words, first:\n{quoted[0]['text'][-1500:]}"

    def test_chats_and_agents_do_not_see_each_other(run):
        assert not run["notes"].get("crossed"), run["notes"]["crossed"]
        for agent, seen in (run["notes"].get("notes") or {}).items():
            wrong = "work" if agent == "default" else "main"
            right = "main" if agent == "default" else "work"
            assert not any(n[wrong] for n in seen), f"{agent} was given the other agent's memory notes"
            assert any(n[right] for n in seen), f"{agent} was not given its own memory notes"


    def test_no_private_session_is_left_in_the_process(run):
        """Hermes hands this to the tools and programs an ordinary chat starts."""
        left = str(run["notes"].get("env_session_left"))
        assert not left.startswith("private-"), f"HERMES_SESSION_ID is still a private chat's: {left}"

    def test_nothing_was_contacted_beyond_what_the_agent_is_set_up_with(run):
        """The model and the web service here are on this machine; anything else would be another company."""
        assert not run["contacted"], f"tried to reach: {run['contacted']}"
