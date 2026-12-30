"""The setup wizard's checks against Hermes' own code (docs/setup-wizard.md). Runs only where Hermes is installed,
alone, in a throwaway Hermes home. Every key is made up; only a pretend AI server on this computer is reached."""

import base64
import json
import logging
import os
import shutil
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("boots a Hermes gateway: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.run")
pytest.importorskip("hermes_cli.credential_lifecycle")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

import hermes_cli  # noqa: E402
from agent import auxiliary_client  # noqa: E402
from agent.secret_scope import is_multiplex_active, set_multiplex_active  # noqa: E402
from gateway.run import GatewayRunner  # noqa: E402
from hermes_cli.env_loader import load_hermes_dotenv  # noqa: E402
from hermes_cli.web_routers import config_env, oauth  # noqa: E402
from ruamel.yaml import YAML  # noqa: E402
from tui_gateway import launch_profile_policy  # noqa: E402

from lekora.hermes_keys import HermesKeys  # noqa: E402
from lekora.hermes_setup import HermesSetup  # noqa: E402
from lekora.keys import Keys  # noqa: E402
from lekora.routing_config import RoutingConfig  # noqa: E402
from lekora.setup_check import Setup, SetupProblem  # noqa: E402

KEY = "not-a-real-key-0000"
AGENTS = ["default", "scout", "ops"]
TEMPLATE = Path(hermes_cli.__file__).resolve().parents[1] / "cli-config.yaml.example"


@pytest.fixture(autouse=True)
def only_this_computer(monkeypatch):
    real_connect, real_lookup = socket.socket.connect, socket.getaddrinfo
    here = ("127.0.0.1", "localhost", "::1")

    def connect(self, address):
        if self.family == socket.AF_UNIX or address[0] in here:
            return real_connect(self, address)
        raise OSError("no network in this test")

    def lookup(host, *args, **kwargs):
        if host in here or host is None:
            return real_lookup(host, *args, **kwargs)
        raise socket.gaierror("no network in this test")
    monkeypatch.setattr(socket.socket, "connect", connect)
    monkeypatch.setattr(socket, "getaddrinfo", lookup)


class Brain:
    """An AI server: lists one model, answers in the OpenAI way, and fails as told."""

    def __init__(self):
        self.fail, self.key_status, self.chats, self.asked = None, 200, [], []
        brain = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def answer(self, status, data):
                raw = json.dumps(data).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                brain.asked.append((self.path, dict(self.headers)))
                if self.path == "/key":
                    return self.answer(brain.key_status, {})
                if self.path != "/v1/models":
                    return self.answer(404, {})
                self.answer(200, {"object": "list", "data": [
                    {"id": m, "object": "model", "context_length": 128000} for m in ("test-brain", "test-embed")]})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
                brain.chats.append((self.path, body, dict(self.headers)))
                if brain.fail:
                    status, message = brain.fail
                    return self.answer(status, {"error": {"message": message, "code": status}})
                usage = {"prompt_tokens": 9, "completion_tokens": 1, "total_tokens": 10}
                base = {"id": "t1", "created": 1, "model": body.get("model")}
                if not body.get("stream"):
                    return self.answer(200, {**base, "object": "chat.completion", "usage": usage, "choices": [
                        {"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": "ready"}}]})
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                for delta, done in (({"role": "assistant", "content": "ready"}, None), ({}, "stop")):
                    chunk = {**base, "object": "chat.completion.chunk", "usage": usage if done else None,
                             "choices": [{"index": 0, "delta": delta, "finish_reason": done}]}
                    self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
                self.wfile.write(b"data: [DONE]\n\n")
                self.close_connection = True
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()


@pytest.fixture
def brain():
    made = Brain()
    yield made
    made.httpd.shutdown()
    made.httpd.server_close()


class Hermes:
    def __init__(self, root):
        self.root = root
        self.backend = HermesSetup()
        keys = Keys(profiles=lambda: AGENTS, home_of=self.home, backend=HermesKeys(),
                    backups=root / "lekora-backups" / "keys")
        self.setup = Setup(profiles=lambda: [{"profile_id": p, "name": p} for p in AGENTS], home_of=self.home,
                           backend=self.backend, backup=RoutingConfig(root / "lekora-backups" / "config").backup,
                           keys=lambda: keys, models=lambda: None, versions=("x", "y"), test_seconds=30)

    def home(self, pid):
        return self.root if pid == "default" else self.root / "profiles" / pid

    def config(self, pid):
        return YAML(typ="safe").load((self.home(pid) / "config.yaml").read_text())

    def configure(self, pid, model, **env):
        (self.home(pid) / "config.yaml").write_text(json.dumps({"model": model, "display": {"skin": "mono"}}))
        (self.home(pid) / ".env").write_text("".join(f"{k}={v}\n" for k, v in env.items()))

    def agents(self):
        return {a["profile_id"]: a for a in self.setup.status()["agents"]}


@pytest.fixture
def hermes(tmp_path, monkeypatch):
    before, was_multiplex = dict(os.environ), is_multiplex_active()
    for name in list(os.environ):
        if name.endswith(("_API_KEY", "_TOKEN", "_BASE_URL")) or name.startswith(("AWS_", "HERMES_INFERENCE")):
            del os.environ[name]
    root = tmp_path / "hermes"
    monkeypatch.setattr(launch_profile_policy, "_snapshot", None)
    os.environ["HERMES_HOME"], os.environ["HOME"] = str(root), str(tmp_path / "person")
    os.environ["HERMES_SHARED_AUTH_DIR"] = str(tmp_path / "shared")  # where Hermes shares a Nous sign-in
    (tmp_path / "person").mkdir()
    for pid in AGENTS:  # as Hermes' installer leaves it
        home = root if pid == "default" else root / "profiles" / pid
        home.mkdir(parents=True)
        shutil.copy(TEMPLATE, home / "config.yaml")
    load_hermes_dotenv(hermes_home=root)
    GatewayRunner()
    set_multiplex_active(True)  # an unscoped read of a key now raises
    for name in ("_aux_unhealthy_until", "_AUX_UNHEALTHY_UNTIL"):
        if hasattr(auxiliary_client, name):
            getattr(auxiliary_client, name).clear()
    yield Hermes(root)
    os.environ.clear()
    os.environ.update(before)
    set_multiplex_active(was_multiplex)


def code(run, *args):
    with pytest.raises(SetupProblem) as caught:
        run(*args)
    assert KEY not in caught.value.reason
    return caught.value.code


# ---- a new Hermes -------------------------------------------------------------------


def test_a_brand_new_hermes_has_nothing(hermes):
    before = {pid: (hermes.home(pid) / "config.yaml").read_bytes() for pid in AGENTS}
    got = hermes.setup.status()
    assert [a["state"] for a in got["agents"]] == ["none"] * 3
    assert all(a["model"] == a["provider"] == "" for a in got["agents"])  # the installer's example isn't a choice
    assert [e["on"] for e in got["extras"]] == [False] * 3
    rows = hermes.setup.providers()["providers"]
    assert not any(r["ready"] for r in rows)
    assert [r["id"] for r in rows if r["popular"]] == [
        "nous", "openrouter", "anthropic", "openai-api", "openai-codex", "xai"]
    by = {r["id"]: r for r in rows}
    assert {by[i]["how"] for i in ("nous", "openai-codex", "xai-oauth", "minimax-oauth")} == {"sign_in"}
    assert {by[i]["how"] for i in ("bedrock", "vertex", "azure-foundry", "qwen-oauth")} == {"terminal"}
    assert by["custom"]["how"] == "address" and by["custom"]["name"] == "On Your Own Computer"
    assert by["anthropic"]["key_name"] == "ANTHROPIC_API_KEY" and by["anthropic"]["url"].startswith("https://")
    assert "moa" not in by and "lmstudio" not in by and len(rows) > 30
    refused = HermesKeys().refused
    assert not [r["id"] for r in rows if r["how"] == "key" and (not r.get("key_name") or refused(r["key_name"]))]
    assert hermes.setup.test("default")["problem"] == "model"
    assert before == {pid: (hermes.home(pid) / "config.yaml").read_bytes() for pid in AGENTS}


# ---- a key -----------------------------------------------------------------------------


def test_a_refused_key_saves_nothing(hermes, brain, monkeypatch, caplog):
    monkeypatch.setitem(config_env._CREDENTIAL_PROBES, "OPENROUTER_API_KEY", (brain.url + "/key", "bearer"))
    monkeypatch.setitem(config_env._CREDENTIAL_PROBES, "XAI_API_KEY", (brain.url + "/key", "query"))
    with caplog.at_level(logging.DEBUG):
        for status in (401, 403):
            brain.key_status = status
            assert code(hermes.setup.key, "openrouter", KEY, AGENTS) == "SETUP_KEY_REFUSED"
        assert not any(KEY in p.read_text(errors="ignore") for p in hermes.root.rglob("*") if p.is_file())
        assert brain.asked[0][1]["Authorization"] == f"Bearer {KEY}"
        for status, checked in ((429, True), (200, True), (500, False)):
            brain.key_status = status
            assert hermes.setup.key("openrouter", KEY, ["default"])[0]["checked"] is checked
        hermes.setup.key("xai", KEY, ["ops"])
        assert all(KEY not in path for path, _ in brain.asked)  # never in an address
        assert hermes.setup.key("anthropic", KEY, ["ops"])[0]["checked"] is False  # Hermes has no way to ask
    assert KEY not in caplog.text


def test_a_key_then_a_model_for_every_agent_without_one(hermes, caplog):
    mine = {"provider": "zai", "default": "glm-5.2"}
    hermes.configure("ops", mine, GLM_API_KEY=KEY)
    ops = (hermes.home("ops") / "config.yaml").read_bytes()
    before = {pid: hermes.config(pid) for pid in AGENTS}
    assert hermes.agents()["ops"]["state"] == "ready"
    waiting = [pid for pid, a in hermes.agents().items() if a["state"] == "none"]
    assert waiting == ["default", "scout"]
    with caplog.at_level(logging.DEBUG):
        got, changed = hermes.setup.key("deepseek", KEY, waiting)
        assert got == {"checked": False, "failed": [], "restart": got["restart"]} and changed
        assert hermes.agents()["default"]["state"] == "none"  # the example's Claude isn't DeepSeek's
        rows = {r["id"]: r for r in hermes.setup.providers()["providers"]}
        assert rows["deepseek"]["ready"] and rows["zai"]["ready"] and not rows["openrouter"]["ready"]
        models = hermes.setup.models("deepseek", "default")["models"]
        assert models[0]["recommended"] and [m["recommended"] for m in models].count(True) == 1
        got = hermes.setup.choose("deepseek", models[0]["id"], waiting)
    assert got["failed"] == [] and {a["state"] for a in got["agents"]} == {"ready"}
    for pid in waiting:
        now = hermes.config(pid)
        assert now["model"]["provider"] == "deepseek" and now["model"]["default"] == models[0]["id"]
        assert "openrouter" not in str(now["model"].get("base_url", ""))
        assert {k: v for k, v in now.items() if k != "model"} == {
            k: v for k, v in before[pid].items() if k != "model"}
        assert "# WAL is the normal default." in (hermes.home(pid) / "config.yaml").read_text()  # comments stay
        saved = hermes.root / "lekora-backups" / "config" / pid / "config.yaml.original"
        assert YAML(typ="safe").load(saved.read_text()) == before[pid]
    assert (hermes.home("ops") / "config.yaml").read_bytes() == ops
    assert KEY not in caplog.text and hermes.agents()["ops"]["provider_name"] == "Z.AI (GLM)"


def test_recommended_models_are_sensible(hermes, monkeypatch):
    for provider in ("anthropic", "openai-api", "xai", "zai", "openai-codex"):
        found = hermes.setup.models(provider, "default")["models"]
        assert found and found[0]["recommended"], provider
        assert not any(word in found[0]["id"] for word in ("opus", "fable", "batch", "embed", "mini")), provider


def test_a_provider_set_by_name_without_its_key(hermes):
    hermes.configure("scout", {"provider": "deepseek", "default": "deepseek-chat"})
    got = hermes.agents()["scout"]
    assert (got["state"], got["provider_name"], got["model"]) == ("no_key", "DeepSeek", "deepseek-chat")
    assert hermes.setup.test("scout")["problem"] == "key"
    (failed,) = hermes.setup.choose("zai", "glm-5.2", ["scout"])["failed"]
    assert failed["reason"] == "Z.AI (GLM) isn't set up for this agent yet"


def test_an_openrouter_key_with_the_installers_settings_works(hermes):
    (hermes.home("scout") / ".env").write_text(f"OPENROUTER_API_KEY={KEY}\n")
    found = hermes.agents()
    assert (found["scout"]["state"], found["scout"]["provider"]) == ("ready", "openrouter")
    assert found["default"]["state"] == found["ops"]["state"] == "none"  # each agent's own


# ---- a server of your own ------------------------------------------------------------------


def test_a_server_of_your_own(hermes, brain):
    found = hermes.setup.address(brain.url)
    assert found["address"] == brain.url + "/v1" and [m["id"] for m in found["models"]] == ["test-brain"]
    got = hermes.setup.choose("custom", "test-brain", AGENTS, found["address"])
    assert got["failed"] == []
    for agent in got["agents"]:
        assert (agent["state"], agent["provider"], agent["provider_name"], agent["model"]) == (
            "ready", "custom", "On Your Own Computer", "test-brain")
        assert hermes.config(agent["profile_id"])["model"]["base_url"] == found["address"]
    assert next(r for r in hermes.setup.providers()["providers"] if r["id"] == "custom")["ready"]
    assert [m["id"] for m in hermes.setup.models("custom", "scout")["models"]] == ["test-brain"]
    for pid in AGENTS:
        brain.chats.clear()
        got = hermes.setup.test(pid)
        assert got["ok"] is True, got
        ((path, body, _),) = brain.chats
        assert path == "/v1/chat/completions" and body["model"] == "test-brain"
        assert len(body["messages"]) == 1 and not body.get("tools")


# ---- the test message --------------------------------------------------------------------------


@pytest.mark.parametrize("status, words, problem", [
    (401, "Incorrect API key provided", "key"),
    (402, "Insufficient Balance", "credit"),
    (429, "You exceeded your current quota, please check your plan and billing details", "credit"),
    (429, "Too many requests, slow down", "busy"),
    (404, "The model `deepseek-chat` does not exist", "model"),
])
def test_why_a_test_fails(hermes, brain, caplog, status, words, problem):
    # Another agent, and a working backup: a failure must not be hidden by an answer from elsewhere.
    hermes.configure("scout", {"provider": "deepseek", "default": "deepseek-chat", "base_url": brain.url + "/v1"},
                     DEEPSEEK_API_KEY=KEY, OPENROUTER_API_KEY=KEY)
    path = hermes.home("scout") / "config.yaml"
    path.write_text(json.dumps({**json.loads(path.read_text()), "auxiliary": {"transient_retries": 0},
                                "fallback_providers": [{"provider": "custom", "model": "test-brain",
                                                        "base_url": brain.url + "/v1"}]}))
    brain.fail = (status, f"{words} ({KEY})")
    with caplog.at_level(logging.DEBUG, logger="lekora"):
        got = hermes.setup.test("scout")
    assert (got["ok"], got["problem"]) == (False, problem), got
    assert {body["model"] for _, body, _ in brain.chats} == {"deepseek-chat"}
    ours = "".join(r.getMessage() for r in caplog.records if r.name.startswith("lekora"))
    assert KEY not in json.dumps(got) + ours
    brain.fail = None  # put right: the next test isn't held back by what Hermes remembers of the last one
    assert hermes.setup.test("scout")["ok"] is True
    assert brain.chats[-1][2]["Authorization"] == f"Bearer {KEY}"


def test_a_server_that_is_off(hermes):
    with socket.socket() as held:
        held.bind(("127.0.0.1", 0))
        port = held.getsockname()[1]
    hermes.configure("scout", {"provider": "custom", "default": "test-brain", "base_url": f"http://127.0.0.1:{port}/v1"})
    got = hermes.setup.test("scout")
    assert (got["ok"], got["problem"]) == (False, "unreachable")
    assert code(hermes.setup.address, f"127.0.0.1:{port}") == "SETUP_UNREACHABLE"


# ---- signing in ------------------------------------------------------------------------------------


def token():
    part = lambda data: base64.urlsafe_b64encode(json.dumps(data).encode()).rstrip(b"=").decode()  # noqa: E731
    return f"{part({'alg': 'none'})}.{part({'exp': int(time.time()) + 86400, 'sub': 'nobody'})}.{part({})}"


@pytest.fixture
def chatgpt(monkeypatch):
    """OpenAI's side of Hermes' ChatGPT sign-in; the rest of the flow, and the saving, is Hermes' own."""
    class OpenAI:
        approve, answer, down, secret = threading.Event(), "ok", False, token()

    def begin(httpx):
        if OpenAI.down:
            raise RuntimeError(f"no answer {KEY}")
        return {"user_code": "ABCD-1234", "device_auth_id": "d1", "interval": 3}

    def wait(httpx, sess, session):
        assert OpenAI.approve.wait(20)
        if OpenAI.answer == "refused":
            raise RuntimeError("declined")
        return {"authorization_code": "a", "code_verifier": "b"} if OpenAI.answer == "ok" else None
    OpenAI.approve.clear()
    monkeypatch.setattr(oauth, "_codex_request_user_code", begin)
    monkeypatch.setattr(oauth, "_codex_poll_authorization", wait)
    monkeypatch.setattr(oauth, "_codex_exchange_tokens", lambda httpx, answer: {
        "access_token": OpenAI.secret, "refresh_token": "not-a-real-refresh-token"})
    yield OpenAI
    OpenAI.approve.set()


def ended(hermes, session):
    for _ in range(100):
        got = hermes.setup.sign_in_status(session)
        if got["state"] != "waiting":
            return got
        time.sleep(0.1)
    raise AssertionError("still waiting")


def test_one_sign_in_serves_every_agent(hermes, chatgpt, caplog):
    before = [t for t in threading.enumerate()]
    with caplog.at_level(logging.DEBUG):
        begun = hermes.setup.sign_in_start("openai-codex", ["scout", "ops"])
        assert set(begun) == {"session", "code", "url", "expires_in"} and begun["code"] == "ABCD-1234"
        assert begun["url"].startswith("https://") and begun["expires_in"] > 60
        assert hermes.setup.sign_in_status(begun["session"]) == {"state": "waiting"}
        chatgpt.approve.set()
        assert ended(hermes, begun["session"]) == {"state": "done"}
        assert next(r for r in hermes.setup.providers()["providers"] if r["id"] == "openai-codex")["ready"]
        got = hermes.setup.choose("openai-codex", "gpt-6-sol", ["scout", "ops"])
    assert got["failed"] == [] and {a["state"] for a in got["agents"]} == {"ready"}
    assert chatgpt.secret in (hermes.root / "auth.json").read_text()
    assert not any(chatgpt.secret in p.read_text(errors="ignore")
                   for p in (hermes.root / "profiles").rglob("*") if p.is_file())  # kept once, never copied
    assert chatgpt.secret not in caplog.text + json.dumps(got)
    assert len([t for t in threading.enumerate() if t not in before]) < 5


def test_signing_in_to_nous(hermes, monkeypatch, caplog):
    from hermes_cli import anon_auth, auth_device_flow
    secret, approve = token(), threading.Event()
    monkeypatch.setattr(auth_device_flow, "_request_device_code", lambda *a, **k: {
        "device_code": "d", "user_code": "WXYZ-9876", "verification_uri": "https://portal.example/device",
        "verification_uri_complete": "https://portal.example/device?code=WXYZ-9876", "expires_in": 600, "interval": 1})

    def wait(**kwargs):
        assert approve.wait(20)
        return {"access_token": secret, "refresh_token": "not-a-real-refresh-token", "expires_in": 86400,
                "scope": "inference:invoke"}
    monkeypatch.setattr(anon_auth, "_poll_for_token", wait)
    before = {pid: hermes.config(pid) for pid in AGENTS}
    with caplog.at_level(logging.DEBUG):
        begun = hermes.setup.sign_in_start("nous", ["scout"])
        assert begun["code"] == "WXYZ-9876" and hermes.setup.sign_in_status(begun["session"])["state"] == "waiting"
        approve.set()
        assert ended(hermes, begun["session"]) == {"state": "done"}
    assert {pid: hermes.config(pid) for pid in AGENTS} == before
    (failed,) = [hermes.setup.choose("nous", "z-ai/glm-5.2", AGENTS)["failed"]]
    assert failed == [] and {a["state"] for a in hermes.agents().values()} == {"ready"}
    assert hermes.config("scout")["model"]["provider"] == "nous" and secret not in caplog.text


def test_sign_ins_that_dont_work_out(hermes, chatgpt, caplog):
    for answer, state in (("refused", "failed"), ("late", "expired")):
        chatgpt.approve.clear()
        chatgpt.answer = answer
        begun = hermes.setup.sign_in_start("openai-codex", ["default"])
        chatgpt.approve.set()
        assert ended(hermes, begun["session"])["state"] == state
    chatgpt.approve.clear()
    chatgpt.answer = "ok"
    begun = hermes.setup.sign_in_start("openai-codex", ["default"])
    assert hermes.setup.sign_in_cancel(begun["session"]) == {}
    chatgpt.approve.set()  # approved in the browser after all: not kept
    time.sleep(0.5)
    assert code(hermes.setup.sign_in_status, begun["session"]) == "SETUP_SESSION_GONE"
    auth = hermes.root / "auth.json"
    assert not auth.exists() or chatgpt.secret not in auth.read_text()
    chatgpt.down = True
    assert code(hermes.setup.sign_in_start, "openai-codex", ["default"]) == "SETUP_UNREACHABLE"


def test_without_hermes_dashboard_sign_ins_are_for_the_terminal(hermes):
    hermes.backend._can_sign_in = False
    rows = {r["id"]: r["how"] for r in hermes.setup.providers()["providers"]}
    assert rows["nous"] == rows["openai-codex"] == "terminal" and rows["openrouter"] == "key"


# ---- what else works ----------------------------------------------------------------------------------


def test_extras_come_from_whats_really_set(hermes):
    (hermes.home("scout") / ".env").write_text(f"ELEVENLABS_API_KEY={KEY}\nFAL_KEY={KEY}\n")
    (hermes.home("ops") / ".env").write_text(f"FISH_AUDIO={KEY}\nVOICE_TOOLS_OPENAI_KEY={KEY}\n")
    from lekora.hermes_live import HermesLive
    hermes.setup._live = HermesLive(home_of=hermes.home, agent_name=lambda pid: pid)
    got = {e["id"]: e for e in hermes.setup.status()["extras"]}
    assert got["voices"]["by"] == ["ElevenLabs", "Fish Audio", "OpenAI"]
    assert got["live_calls"]["by"] == ["OpenAI", "Fish Audio"]
    assert got["pictures"] == {"id": "pictures", "on": True, "by": ["FAL"]}
