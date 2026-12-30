"""The setup wizard's checks (docs/setup-wizard.md, protocol.md §38). A pretend Hermes; every key is made up and
the only servers asked are pretend ones on this computer."""

import json
import logging
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from types import SimpleNamespace

import pytest

from lekora import setup_check
from lekora.keys import KeyProblem
from lekora.live_calls import LiveError
from lekora.plugin import LekoraConfig, LekoraService
from lekora.routing_config import RoutingConfig
from lekora.setup_check import AgentModel, Provider, Setup, SetupProblem, clean_address, runs_chat
from tests.test_gateway import env, gw, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain, hello_rev

KEY = "not-a-real-key-0000"
PASSWORD = "not-a-real-password"

PROVIDERS = [Provider("custom", "On Your Own Computer", "address"),
             Provider("zai", "Z.AI (GLM)", "key", "GLM_API_KEY", "http://not-https.example"),
             Provider("deepseek", "DeepSeek", "key", "DEEPSEEK_API_KEY", "https://platform.deepseek.com/"),
             Provider("bedrock", "AWS Bedrock", "terminal"),
             Provider("openrouter", "OpenRouter", "key", "OPENROUTER_API_KEY", "https://openrouter.ai/keys"),
             Provider("nous", "Nous Research", "sign_in")]
LABELS = {p.id: p.name for p in PROVIDERS}


class FakeHermes:
    """Keeps each agent's ``config.yaml`` as JSON, and who has a key or sign-in for what."""

    def __init__(self):
        self.has = {}                  # agent folder -> {provider}
        self.verdict = True            # what a provider says of a key
        self.offers = {"deepseek": ["deepseek-reasoner", "deepseek-chat", "deepseek-embed"]}
        self.best = "deepseek-chat"
        self.refuses = set()           # models Hermes turns down
        self.broken = set()            # agent folders whose settings can't be written
        self.answer = None             # what comes of a test message
        self.sessions, self.cancelled, self.started = {}, [], []
        self.tried, self.tested = [], []
        self.voice, self.picture = {}, {}
        self.before_write = lambda path: None

    def providers(self, home):
        return PROVIDERS

    def agent(self, home):
        block = self.read(home / "config.yaml").get("model")
        if not isinstance(block, dict) or not block.get("default"):
            return AgentModel()
        provider = block["provider"]
        ready = provider in ("custom", "bedrock") or provider in self.has.get(home.name, ())
        return AgentModel("ready" if ready else "no_key", provider, LABELS[provider], block["default"])

    def usable(self, home, ids):
        return self.has.get(home.name, set()) & set(ids) - {"custom", "bedrock"}

    def try_key(self, home, provider, value):
        self.tried.append((home.name, provider))
        if isinstance(self.verdict, Exception):
            raise self.verdict
        return self.verdict

    def models(self, home, provider):
        return self.offers.get(provider, [])

    def recommended(self, home, provider, ids):
        return self.best

    def address(self, home):
        block = self.read(home / "config.yaml").get("model") or {}
        return block.get("base_url", "")

    def read(self, path):
        return json.loads(path.read_text()) if path.exists() else {}

    def write(self, path, config):
        self.before_write(path)
        if path.parent.name in self.broken:
            path.write_text("half a file")
            raise RuntimeError(f"something about {KEY}")
        path.write_text(json.dumps(config))

    def model_block(self, home, config, provider, model, address):
        if model in self.refuses:
            raise SetupProblem("UNKNOWN_MODEL", "Hermes can't use that model with this provider")
        return {"provider": provider, "default": model, **({"base_url": address} if address else {})}

    def test(self, home, provider, model, seconds):
        self.tested.append((home.name, provider, model))
        if isinstance(self.answer, Exception):
            raise self.answer
        return self.answer(seconds) if callable(self.answer) else self.answer

    def sign_in_start(self, home, provider):
        self.started.append((home.name, provider))
        if self.answer == "down":
            raise RuntimeError(f"no answer, and a token {KEY}")
        self.sessions["s1"] = "waiting"
        return {"session": "s1", "code": "ABCD-1234", "url": "https://portal.example/device", "expires_in": 600}

    def sign_in_state(self, session):
        return self.sessions.get(session)

    def sign_in_cancel(self, session):
        self.cancelled.append(session)
        self.sessions.pop(session, None)

    def voices(self, home):
        return self.voice.get(home.name, [])

    def pictures(self, home):
        return self.picture.get(home.name, [])


class FakeKeys:
    def __init__(self, hermes):
        self.hermes, self.saved, self.failing, self.restart = hermes, [], set(), []

    def set(self, name, value, agents, label=None, group=None):
        good = [a for a in agents if a not in self.failing]
        if not good:
            raise KeyProblem("KEYS_FAILED", "Its settings file has an error")
        provider = next(p.id for p in PROVIDERS if p.key_name == name)
        for pid in good:
            self.saved.append((name, pid))
            self.hermes.has.setdefault(pid, set()).add(provider)
        return {"key": {}, "changed": good, "restart": self.restart,
                "failed": [{"profile_id": a, "reason": "no"} for a in agents if a in self.failing]}


class Clock:
    now = 1000.0

    def __call__(self):
        return self.now


AGENTS = ["default", "scout", "ops"]


@pytest.fixture
def root(tmp_path):
    root = tmp_path / "homes"
    for pid in AGENTS:
        (root / pid).mkdir(parents=True)
    return root


@pytest.fixture
def hermes():
    return FakeHermes()


@pytest.fixture
def ticks():
    return Clock()


@pytest.fixture
def keys(hermes):
    return FakeKeys(hermes)


@pytest.fixture
def setup(root, hermes, keys, ticks):
    return Setup(profiles=lambda: [{"profile_id": p, "name": p.title()} for p in AGENTS],
                 home_of=lambda pid: root / pid, backend=hermes,
                 backup=RoutingConfig(root / "lekora-backups" / "config").backup,
                 keys=lambda: keys, models=lambda: None, versions=("1.1.2", "0.1.0"), clock=ticks, test_seconds=1)


def give(root, pid, **config):
    (root / pid / "config.yaml").write_text(json.dumps(config))


def config(root, pid):
    return json.loads((root / pid / "config.yaml").read_text())


def problem(run, *args):
    with pytest.raises(SetupProblem) as caught:
        run(*args)
    return caught.value.code


@pytest.fixture
def server():
    """A pretend model server. ``answers``: path -> (status, body)."""
    made = []

    def start(answers):
        seen = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                seen.append((self.path, dict(self.headers)))
                status, body = answers.get(self.path, (404, {}))
                raw = json.dumps(body).encode()
                self.send_response(status)
                if 300 <= status < 400:
                    self.send_header("Location", "/elsewhere")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
        httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        made.append(httpd)
        return f"http://127.0.0.1:{httpd.server_address[1]}", seen
    yield start
    for httpd in made:
        httpd.shutdown()
        httpd.server_close()


# ---- what's there now ----------------------------------------------------------


def test_a_brand_new_hermes(setup):
    got = setup.status()
    assert got["hermes"] == "1.1.2" and got["plugin"] == "0.1.0"
    assert got["agents"] == [{"profile_id": p, "name": p.title(), "state": "none", "provider": "",
                              "provider_name": "", "model": ""} for p in AGENTS]
    assert got["extras"] == [{"id": i, "on": False, "by": []} for i in ("voices", "live_calls", "pictures")]


def test_each_agents_state(setup, root, hermes):
    give(root, "default", model={"provider": "deepseek", "default": "deepseek-chat"})
    give(root, "scout", model={"provider": "deepseek", "default": "deepseek-chat"})
    (root / "ops" / "config.yaml").write_text("not json")  # can't be read: said to have none, the others still show
    hermes.has = {"default": {"deepseek"}}
    default, scout, ops = setup.status()["agents"]
    assert default["state"] == "ready" and default["provider_name"] == "DeepSeek" and default["model"] == "deepseek-chat"
    assert scout["state"] == "no_key" and ops["state"] == "none"


def test_extras_name_what_turns_them_on(setup, hermes):
    class Live:
        def gpt_setup(self, pid, history):
            if pid != "scout":
                raise LiveError("NO_KEY", "no")
            return {"key": KEY}

        def fish_key(self, pid):
            return KEY if pid == "ops" else None
    setup._live = Live()
    hermes.voice = {"default": ["OpenAI"], "ops": ["ElevenLabs", "OpenAI"]}
    hermes.pictures = lambda home: 1 / 0  # one that can't be checked is off, and the rest still answer
    got = setup.status()["extras"]
    assert got == [{"id": "voices", "on": True, "by": ["OpenAI", "ElevenLabs"]},
                   {"id": "live_calls", "on": True, "by": ["OpenAI", "Fish Audio"]},
                   {"id": "pictures", "on": False, "by": []}]


def test_providers_popular_first_then_by_name(setup, root, hermes):
    hermes.has = {"scout": {"deepseek"}}
    give(root, "ops", model={"provider": "bedrock", "default": "us.model"})  # set up in the terminal
    rows = setup.providers()["providers"]
    assert [r["id"] for r in rows] == ["nous", "openrouter", "bedrock", "deepseek", "custom", "zai"]
    by = {r["id"]: r for r in rows}
    assert by["deepseek"] == {"id": "deepseek", "name": "DeepSeek", "how": "key", "popular": False, "ready": True,
                              "key_name": "DEEPSEEK_API_KEY", "url": "https://platform.deepseek.com/"}
    assert by["nous"] == {"id": "nous", "name": "Nous Research", "how": "sign_in", "popular": True, "ready": False}
    assert by["bedrock"]["ready"] and "url" not in by["zai"] and by["custom"]["how"] == "address"


# ---- a key -----------------------------------------------------------------------


def test_a_key_is_tried_then_saved_for_every_agent_asked(setup, hermes, keys):
    got, changed = setup.key("deepseek", f"  {KEY} ", ["default", "scout"])
    assert got == {"checked": True, "failed": [], "restart": []} and changed
    assert keys.saved == [("DEEPSEEK_API_KEY", "default"), ("DEEPSEEK_API_KEY", "scout")]
    assert hermes.tried == [("default", "deepseek")]


def test_a_refused_key_is_not_saved(setup, hermes, keys):
    hermes.verdict = False
    with pytest.raises(SetupProblem) as caught:
        setup.key("deepseek", KEY, ["default"])
    assert caught.value.code == "SETUP_KEY_REFUSED" and KEY not in caught.value.reason and keys.saved == []


def test_a_key_that_cant_be_checked_is_saved(setup, hermes, keys, caplog):
    for verdict in (None, RuntimeError(f"about {KEY}")):
        hermes.verdict = verdict
        assert setup.key("deepseek", KEY, ["default"])[0]["checked"] is False
    assert len(keys.saved) == 2 and KEY not in caplog.text


def test_a_key_saved_for_only_some(setup, keys):
    keys.failing, keys.restart = {"scout"}, ["default"]
    got, changed = setup.key("deepseek", KEY, ["default", "scout"])
    assert got == {"checked": True, "failed": ["scout"], "restart": ["default"]} and changed
    with pytest.raises(SetupProblem) as caught:
        setup.handle("setup.key", {"provider": "deepseek", "value": KEY, "agents": ["scout"]})
    assert caught.value.code == "SETUP_FAILED" and caught.value.reason == "Its settings file has an error"


def test_wrong_key_requests(setup, hermes):
    ask = lambda **data: problem(setup.handle, "setup.key", {"provider": "deepseek", "value": KEY,  # noqa: E731
                                                             "agents": ["default"], **data})
    assert ask(provider="nobody") == "UNKNOWN_PROVIDER"
    assert ask(provider="nous") == ask(provider="custom") == ask(provider="bedrock") == "INVALID_REQUEST"
    assert ask(agents=[]) == ask(agents=None) == ask(value="") == ask(value=5) == ask(value="two words") == \
        "INVALID_REQUEST"
    assert ask(agents=["ghost"]) == ask(agents=["default", 3]) == "UNKNOWN_PROFILE"
    assert hermes.tried == []  # nothing Keys would turn down goes to a provider
    setup._keys = lambda: None
    assert ask() == "SETUP_UNAVAILABLE"


# ---- a server of your own ----------------------------------------------------------

MODELS = {"object": "list", "data": [{"id": "nomic-embed-text"}, {"id": "qwen3:8b"}, {"id": "llama4"}]}


def test_an_address_is_found_under_v1(setup, server):
    base, seen = server({"/v1/models": (200, MODELS)})
    want = {"address": base + "/v1", "models": [{"id": "qwen3:8b", "name": "qwen3:8b", "recommended": True},
                                                {"id": "llama4", "name": "llama4", "recommended": False}]}
    for typed in (base, base + "/", base + "/v1/", base + "/v1/models", base.removeprefix("http://"), f" {base} "):
        assert setup.address(typed) == want, typed
    base, _ = server({"/api/models": (200, MODELS)})
    assert setup.address(base + "/api")["address"] == base + "/api"


def test_an_address_that_doesnt_work(setup, server):
    locked, _ = server({"/v1/models": (401, {}), "/models": (401, {})})
    odd, _ = server({"/v1/models": (200, {"error": "unexpected"})})
    moved, seen = server({"/v1/models": (302, {}), "/elsewhere": (200, MODELS)})
    gone, _ = server({})
    for address in (locked, odd, moved, "http://127.0.0.1:1"):
        assert problem(setup.address, address) == "SETUP_UNREACHABLE", address
    assert "/elsewhere" not in [path for path, _ in seen]
    empty, _ = server({"/v1/models": (200, {"data": []})})
    assert setup.address(empty) == {"address": empty + "/v1", "models": []}


def test_an_address_with_a_password_is_turned_down_without_repeating_it(setup, caplog):
    for bad in (f"http://me:{PASSWORD}@localhost:11434", f"me:{PASSWORD}@host/v1", f"http://host/v1?key={PASSWORD}",
                f"http://host/#{PASSWORD}", f"http://host:{PASSWORD}/v1"):
        with pytest.raises(SetupProblem) as caught:
            setup.address(bad)
        assert caught.value.code == "INVALID_REQUEST" and PASSWORD not in caught.value.reason
        assert caught.value.__cause__ is None
        assert problem(setup.choose, "custom", "llama4", ["default"], bad) == "INVALID_REQUEST"
    assert PASSWORD not in caplog.text
    for bad in ("", None, 5, "ftp://host", "http://", "two words", "http://" + "a" * 400, "http://${HOME}"):
        assert problem(setup.address, bad) == "INVALID_REQUEST", bad
    assert clean_address("HTTPS://My-Mac.local:1234/v1/chat/completions") == "https://My-Mac.local:1234/v1"


def test_a_key_never_follows_a_redirect(server):
    base, seen = server({"/v1": (302, {}), "/elsewhere": (200, MODELS)})
    assert setup_check.ask(base + "/v1", {"Authorization": f"Bearer {KEY}"})[0] == 302
    assert [path for path, _ in seen] == ["/v1"]


# ---- models ---------------------------------------------------------------------------


def test_models_recommended_first_and_only_ones_that_chat(setup):
    got = setup.models("deepseek", "default")["models"]
    assert got == [{"id": "deepseek-chat", "name": "deepseek-chat", "recommended": True},
                   {"id": "deepseek-reasoner", "name": "deepseek-reasoner", "recommended": False}]
    assert problem(setup.models, "deepseek", "ghost") == "UNKNOWN_PROFILE"
    assert problem(setup.models, "nobody", "default") == "UNKNOWN_PROVIDER"


def test_models_without_a_recommendation(setup, hermes):
    hermes.recommended = lambda *a: 1 / 0
    assert setup.models("deepseek", "default")["models"][0] == {
        "id": "deepseek-reasoner", "name": "deepseek-reasoner", "recommended": True}
    hermes.offers = {}
    assert setup.models("deepseek", "default") == {"models": []}


def test_openrouters_list_is_lekoras_own(setup, hermes):
    rows = [{"id": "a/one", "name": "One"}, {"id": "a/two:batch", "name": "Two"}, {"id": "z/three", "name": "Three"}]
    setup._models = lambda: SimpleNamespace(
        catalog=lambda provider, ids=None: {"models": rows if provider == "openrouter" else [
            {"id": i, "name": i.title()} for i in ids or []]})
    hermes.best = "z/three"
    assert setup.models("openrouter", "default")["models"] == [
        {"id": "z/three", "name": "Three", "recommended": True}, {"id": "a/one", "name": "One", "recommended": False}]
    hermes.best = "deepseek-chat"
    assert setup.models("deepseek", "default")["models"][0]["name"] == "Deepseek-Chat"
    hermes.has = {"default": {"openrouter"}}
    assert problem(setup.choose, "openrouter", "a/nothing", ["default"]) == "UNKNOWN_MODEL"
    assert problem(setup.choose, "openrouter", "a/two:batch", ["default"]) == "UNKNOWN_MODEL"
    assert setup.choose("openrouter", "a/one", ["default"])["failed"] == []


def test_models_of_the_server_an_agent_uses(setup, root, server):
    base, _ = server({"/v1/models": (200, MODELS)})
    assert setup.models("custom", "default") == {"models": []}
    give(root, "default", model={"provider": "custom", "default": "x", "base_url": base + "/v1"})
    assert [m["id"] for m in setup.models("custom", "default")["models"]] == ["qwen3:8b", "llama4"]


def test_which_names_can_chat():
    for good in ("anthropic/claude-sonnet-5.6", "gpt-6.2-sol", "qwen3:8b", "gemini-3.8-flash", "kimi-k3",
                 "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning"):
        assert runs_chat(good), good
    for bad in ("openai/gpt-5:batch", "text-embedding-3-small", "nomic-embed-text", "gpt-4o-mini-tts", "whisper-1",
                "gpt-image-1", "gpt-realtime", "qwen3-reranker", "omni-moderation-latest"):
        assert not runs_chat(bad), bad


# ---- saving the choice -------------------------------------------------------------------


def test_choosing_for_the_agents_without_one(setup, root, hermes):
    hermes.has = {pid: {"deepseek"} for pid in AGENTS}
    mine = {"provider": "openrouter", "default": "a/one"}
    give(root, "ops", model=mine, tools={"x": 1})                     # already works: not asked for, so left alone
    give(root, "default", model="", display={"theme": "dark"}, memory=[1, 2])
    before = (root / "ops" / "config.yaml").read_bytes()
    got = setup.choose("deepseek", "deepseek-chat", ["default", "scout"])
    assert got["failed"] == [] and [a["profile_id"] for a in got["agents"]] == ["default", "scout"]
    assert all(a["state"] == "ready" and a["model"] == "deepseek-chat" for a in got["agents"])
    chosen = {"provider": "deepseek", "default": "deepseek-chat"}
    assert config(root, "default") == {"model": chosen, "display": {"theme": "dark"}, "memory": [1, 2]}
    assert config(root, "scout") == {"model": chosen}
    assert (root / "ops" / "config.yaml").read_bytes() == before
    backups = root / "lekora-backups" / "config"
    assert json.loads((backups / "default" / "config.yaml.original").read_text())["model"] == ""
    assert not (backups / "ops").exists()
    count = len(list((backups / "default").iterdir()))
    setup.choose("deepseek", "deepseek-chat", ["default"])  # nothing to change: nothing written
    assert len(list((backups / "default").iterdir())) == count


def test_choosing_a_server_of_your_own(setup, root):
    got = setup.choose("custom", "qwen3:8b", ["default"], "http://localhost:11434/v1/")
    assert got["failed"] == [] and got["agents"][0]["state"] == "ready"
    assert config(root, "default")["model"] == {"provider": "custom", "default": "qwen3:8b",
                                                "base_url": "http://localhost:11434/v1"}
    assert problem(setup.choose, "custom", "qwen3:8b", ["default"]) == "INVALID_REQUEST"
    assert problem(setup.choose, "deepseek", "deepseek-chat", ["default"], "http://localhost") == "INVALID_REQUEST"


def test_one_agent_that_fails_doesnt_stop_the_others(setup, root, hermes, caplog):
    hermes.has = {"default": {"deepseek"}, "scout": {"deepseek"}}
    give(root, "scout", keep=True)
    before = (root / "scout" / "config.yaml").read_bytes()
    hermes.broken = {"scout"}
    got = setup.choose("deepseek", "deepseek-chat", AGENTS)
    assert [f["profile_id"] for f in got["failed"]] == ["scout", "ops"]
    assert got["failed"][0]["reason"] == "Its settings file couldn't be changed"
    assert got["failed"][1]["reason"] == "DeepSeek isn't set up for this agent yet"
    assert [a["state"] for a in got["agents"]] == ["ready", "none", "none"]
    assert (root / "scout" / "config.yaml").read_bytes() == before  # put back
    assert KEY not in caplog.text and KEY not in json.dumps(got)


def test_a_change_made_meanwhile_is_kept(setup, root, hermes):
    hermes.has = {"default": {"deepseek"}}
    give(root, "default", a=1)
    real, times = hermes.model_block, []

    def slow(home, *args):
        if not times:
            give(root, "default", a=2, model={"provider": "openrouter", "default": "a/one"})
        times.append(1)
        return real(home, *args)
    hermes.model_block = slow
    assert setup.choose("deepseek", "deepseek-chat", ["default"])["failed"] == []
    assert config(root, "default") == {"a": 2, "model": {"provider": "deepseek", "default": "deepseek-chat"}}
    assert len(times) == 2


def test_a_deleted_agent_is_not_brought_back(setup, root, hermes):
    (root / "ops").rmdir()
    assert setup.choose("custom", "x", ["ops"], "localhost:1")["failed"] == [
        {"profile_id": "ops", "reason": "That agent is gone"}]
    assert not (root / "ops").exists()


def test_wrong_models(setup, hermes):
    hermes.has = {"default": {"deepseek"}}
    for bad in ("", None, 7, "two words", "a\nb", "x" * 300, "~", "${HOME}", "text-embedding-3"):
        assert problem(setup.choose, "deepseek", bad, ["default"]) == "UNKNOWN_MODEL", bad
    hermes.refuses = {"made-up"}
    assert setup.choose("deepseek", "made-up", ["default"])["failed"] == [
        {"profile_id": "default", "reason": "Hermes can't use that model with this provider"}]
    assert problem(setup.choose, "deepseek", "deepseek-chat", []) == "INVALID_REQUEST"


# ---- the test message -----------------------------------------------------------------------


@pytest.fixture
def ready(root, hermes):
    hermes.has = {"default": {"deepseek"}}
    for pid in ("default", "scout"):
        give(root, pid, model={"provider": "deepseek", "default": "deepseek-chat"})


def test_the_test_message(setup, hermes, ready):
    got = setup.test("default")
    assert got["ok"] is True and set(got) == {"ok", "seconds"} and got["seconds"] < 1
    assert hermes.tested == [("default", "deepseek", "deepseek-chat")]
    for why in ("key", "credit", "model", "busy", "unreachable", "other"):
        hermes.answer = why
        got = setup.test("default")
        assert got["ok"] is False and got["problem"] == why and "DeepSeek" in got["reason"]
    assert "credit" in setup.REASONS["credit"]


def test_a_test_that_breaks_or_never_ends(setup, hermes, ready, caplog):
    hermes.answer = RuntimeError(f"about {KEY}")
    got = setup.test("default")
    assert got["problem"] == "other" and KEY not in json.dumps(got) + caplog.text
    hermes.answer = lambda seconds: time.sleep(seconds + 1)
    began = time.monotonic()
    got = setup.test("default")
    assert got["problem"] == "unreachable" and time.monotonic() - began < 1.9


def test_nothing_to_test(setup, hermes, ready):
    assert setup.test("ops")["problem"] == "model" and setup.test("scout")["problem"] == "key"
    assert hermes.tested == [] and problem(setup.test, "ghost") == problem(setup.test, None) == "UNKNOWN_PROFILE"


# ---- signing in ------------------------------------------------------------------------------


def test_signing_in(setup, root, hermes):
    give(root, "default", model="mine")
    got = setup.sign_in_start("nous", ["scout"])
    assert got == {"session": "s1", "code": "ABCD-1234", "url": "https://portal.example/device", "expires_in": 600}
    assert hermes.started == [("default", "nous")]  # Default's, which every agent can use
    assert (root / "lekora-backups" / "config" / "default" / "config.yaml.original").exists()
    assert setup.sign_in_status("s1") == {"state": "waiting"}
    hermes.sessions["s1"] = "done"
    hermes.has = {"scout": {"nous"}}
    assert setup.sign_in_status("s1") == {"state": "done"}
    hermes.sessions.clear()  # Hermes forgets it; a phone that asks again still hears how it ended
    assert setup.sign_in_status("s1") == {"state": "done"}


def test_a_sign_in_the_agents_cant_use(setup, hermes):
    setup.sign_in_start("nous", ["scout"])
    hermes.sessions["s1"] = "done"
    got = setup.sign_in_status("s1")
    assert got["state"] == "failed" and "hermes auth add nous" in got["reason"]


def test_sign_ins_that_dont_work_out(setup, hermes, ticks):
    for theirs in ("failed", "expired"):
        setup.sign_in_start("nous", ["default"])
        hermes.sessions["s1"] = theirs
        got = setup.sign_in_status("s1")
        assert got["state"] == theirs and got["reason"]
    setup.sign_in_start("nous", ["default"])
    ticks.now += 700  # Hermes never said
    assert setup.sign_in_status("s1")["state"] == "expired"
    ticks.now += 5000
    setup.sign_in_start("nous", ["default"])
    del hermes.sessions["s1"]
    assert problem(setup.sign_in_status, "s1") == "SETUP_SESSION_GONE"
    assert problem(setup.sign_in_status, "s1") == problem(setup.sign_in_status, None) == "SETUP_SESSION_GONE"


def test_cancelling_a_sign_in(setup, hermes):
    setup.sign_in_start("nous", ["default"])
    assert setup.sign_in_cancel("s1") == {} and hermes.cancelled == ["s1"]
    assert setup.sign_in_cancel("s1") == setup.sign_in_cancel(None) == {} and hermes.cancelled == ["s1"]
    assert problem(setup.sign_in_status, "s1") == "SETUP_SESSION_GONE"


def test_a_sign_in_page_that_doesnt_answer(setup, hermes, caplog):
    hermes.answer = "down"
    with pytest.raises(SetupProblem) as caught:
        setup.sign_in_start("nous", ["default"])
    assert caught.value.code == "SETUP_UNREACHABLE" and KEY not in caught.value.reason + caplog.text
    assert problem(setup.sign_in_start, "deepseek", ["default"]) == "INVALID_REQUEST"


# ---- from a phone -------------------------------------------------------------------------------


async def phone(gw, store):
    device_id, token = store.register_device("iPhone")
    ws = await hello_rev(gw, store, device_id, token, since_rev=store.current_rev())
    return ws, await recv(ws)


async def ask(store, ws, type_, data):
    msg_id = str(uuid.uuid4())
    await ws.send(env(store, type_, data, msg_id=msg_id))
    for _ in range(20):  # answered from the background
        for message in await drain(ws):
            if message.get("id") == msg_id:
                return message
    raise AssertionError(f"no answer to {type_}")


async def test_the_phone_sets_up_a_model(gw, store, root, hermes, keys, db_path, caplog, capsys):  # noqa: F811
    pid = gw._profiles()[0]["profile_id"]
    (root / pid).mkdir(exist_ok=True)
    gw.setup = Setup(profiles=gw._profiles, home_of=lambda p: root / p, backend=hermes,
                     backup=RoutingConfig(root / "backups").backup, keys=lambda: keys, models=lambda: None,
                     versions=("1.1.2", "0.1.0"))
    replies = []

    async def said(type_, data):
        got = await ask(store, ws, type_, data)
        replies.append(got)
        return got["data"] if got["type"] == type_ + ".result" else got["data"]["code"]
    with caplog.at_level(logging.DEBUG):
        ws, ack = await phone(gw, store)
        other, _ = await phone(gw, store)
        assert ack["data"]["setup"] is True
        assert (await said("setup.status", {}))["agents"][0]["state"] == "none"
        assert len((await said("setup.providers", {}))["providers"]) == len(PROVIDERS)
        hermes.verdict = False
        assert await said("setup.key", {"provider": "deepseek", "value": KEY, "agents": [pid]}) == "SETUP_KEY_REFUSED"
        assert "keys.changed" not in [m["type"] for m in await drain(other)]
        hermes.verdict = True
        assert (await said("setup.key", {"provider": "deepseek", "value": KEY, "agents": [pid]}))["checked"] is True
        assert "keys.changed" in [m["type"] for m in await drain(other)]
        model = (await said("setup.models", {"provider": "deepseek", "profile_id": pid}))["models"][0]["id"]
        got = await said("setup.choose", {"provider": "deepseek", "model": model, "agents": [pid]})
        assert got["agents"][0]["state"] == "ready" and got["failed"] == []
        assert (await said("setup.test", {"profile_id": pid}))["ok"] is True
        session = (await said("setup.sign_in.start", {"provider": "nous", "agents": [pid]}))["session"]
        assert await said("setup.sign_in.status", {"session": session}) == {"state": "waiting"}
        assert await said("setup.sign_in.cancel", {"session": session}) == {}
        assert await said("setup.sign_in.status", {"session": session}) == "SETUP_SESSION_GONE"
        assert await said("setup.address", {"address": f"http://me:{PASSWORD}@localhost"}) == "INVALID_REQUEST"
        hermes.providers = lambda home: 1 / int(KEY[-1])  # Hermes breaks in a way nobody expected
        assert await said("setup.key", {"provider": "deepseek", "value": KEY, "agents": [pid]}) == "SETUP_FAILED"
    out = capsys.readouterr()
    ours = "".join(r.getMessage() + str(r.exc_text or "") for r in caplog.records if r.name.startswith("lekora"))
    kept = b"".join(p.read_bytes() for p in db_path.parent.glob("lekora.db*"))
    for secret in (KEY, PASSWORD):
        assert secret not in ours + out.out + out.err + json.dumps(replies) and secret.encode() not in kept
    assert "profile_id" not in replies[0]


async def test_a_slow_test_doesnt_hold_up_the_phone(gw, store, root, hermes, keys):  # noqa: F811
    pid = gw._profiles()[0]["profile_id"]
    (root / pid).mkdir(exist_ok=True)
    give(root, pid, model={"provider": "custom", "default": "x"})
    hermes.answer = lambda seconds: time.sleep(1.5)
    gw.setup = Setup(profiles=gw._profiles, home_of=lambda p: root / p, backend=hermes, backup=lambda *a: None,
                     keys=lambda: keys, models=lambda: None)
    ws, _ = await phone(gw, store)
    slow, quick = str(uuid.uuid4()), str(uuid.uuid4())
    await ws.send(env(store, "setup.test", {"profile_id": pid}, msg_id=slow))
    await ws.send(env(store, "setup.status", {}, msg_id=quick))
    seen = []
    while len(seen) < 2:
        message = await recv(ws)
        if message.get("id") in (slow, quick):
            seen.append(message["id"])
    assert seen == [quick, slow]


async def test_without_setup(gw, store):  # noqa: F811
    ws, ack = await phone(gw, store)
    assert "setup" not in ack["data"]
    got = await ask(store, ws, "setup.status", {})
    assert got["type"] == "error" and got["data"]["code"] == "SETUP_UNAVAILABLE"


async def test_the_service_offers_it_when_hermes_can(tmp_path, hermes, fake_hermes_root):
    class Bridge:
        async def deliver_to_agent(self, *a, **k):
            pass
    (fake_hermes_root / "config.yaml").unlink()
    cfg = LekoraConfig(db_path=str(tmp_path / "lekora.db"), listen_host="127.0.0.1")
    svc = LekoraService(Bridge(), cfg, hermes_version="0.22.5", hermes_setup=hermes)
    await svc.start()
    try:
        got = svc.gateway.setup.status()
        assert got["hermes"] == "0.22.5" and got["plugin"] and got["agents"][0]["state"] == "none"
        (fake_hermes_root / "config.yaml").write_text(json.dumps({"keep": 1}))
        svc.gateway.setup.choose("custom", "x", ["default"], "localhost:9")
        assert json.loads((fake_hermes_root / "config.yaml").read_text())["keep"] == 1
        assert (fake_hermes_root / "lekora-backups" / "config" / "default" / "config.yaml.original").is_file()
        with pytest.raises(SetupProblem) as caught:  # no Keys on this Hermes
            svc.gateway.setup.key("deepseek", KEY, ["default"])
        assert caught.value.code == "SETUP_UNAVAILABLE"
    finally:
        await svc.stop()
