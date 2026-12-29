"""Keys: the API keys in each agent's ``.env`` (docs/keys.md, protocol.md §34). A pretend Hermes; every key
here is made up."""

import asyncio
import json
import logging
import re
import stat
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace

import pytest

from lekora import keys as keys_module
from lekora.keys import AgentKeys, KeyInfo, KeyProblem, Keys, build_catalog, looks_like_a_key
from lekora.plugin import LekoraConfig, LekoraService
from tests.test_gateway import env, gw, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain, hello_rev

KEY = "not-a-real-key-0000"
KEY2 = "not-a-real-key-1111"
SECRETS = (KEY, KEY2)

# ---- what a pretend Hermes lists -------------------------------------------

ENV_VARS = {
    "OPENROUTER_API_KEY": {"prompt": "OpenRouter API key", "password": True, "category": "provider",
                           "url": "https://openrouter.ai/keys"},
    "GLM_API_KEY": {"prompt": "Z.AI / GLM API key", "password": True, "category": "provider"},
    "ZAI_API_KEY": {"prompt": "Z.AI API key", "password": True, "category": "provider"},
    "EXA_API_KEY": {"prompt": "Exa API key", "password": True, "category": "tool"},
    "GITHUB_TOKEN": {"prompt": "GitHub Token", "password": True, "category": "tool"},
    "NOTION_API_KEY": {"prompt": "Notion API key", "password": True, "category": "skill"},
    "ELEVENLABS_API_KEY": {"prompt": "ElevenLabs API key", "password": True, "category": "tool"},
    "TELEGRAM_BOT_TOKEN": {"prompt": "Telegram bot token", "password": True, "category": "messaging"},
    "TELEGRAM_ALLOWED_USERS": {"prompt": "Allowed users", "password": False, "category": "messaging"},
    "VERTEX_CREDENTIALS_PATH": {"prompt": "Path", "password": False, "category": "provider"},
    "API_SERVER_KEY": {"prompt": "API server auth key", "password": True, "category": "messaging"},
    "SUDO_PASSWORD": {"prompt": "Sudo password", "password": True, "category": "setting"},
    "OLLAMA_BASE_URL": {"prompt": "Ollama base URL", "password": False, "category": "provider"},
}
EXTRA = ("OPENAI_API_KEY", "OPENAI_BASE_URL", "BLUEBUBBLES_PASSWORD", "TERMINAL_SSH_KEY", "IRC_PORT")


def provider(label, *names, url=""):
    return SimpleNamespace(label=label, api_key_env_vars=names, signup_url=url)


PROVIDERS = (provider("OpenRouter", "OPENROUTER_API_KEY"),
             provider("Z.AI (GLM)", "GLM_API_KEY", "ZAI_API_KEY"),
             provider("Vertex", "VERTEX_CREDENTIALS_PATH"),
             provider("GitHub Copilot", "COPILOT_GITHUB_TOKEN", "GITHUB_TOKEN"))


def read_env(path):
    if not path.exists():
        return {}
    pairs = (line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)
    return {k: v for k, v in pairs if v}


class FakeHermes:
    """Keeps real ``.env`` files, as Hermes' writer would."""

    def __init__(self):
        self.outside, self.manager, self.signed_in = {}, {}, {}  # by agent folder name
        self.administrator, self.read_only = set(), set()
        self.unreadable, self.broken, self.ignores, self.half = set(), set(), set(), set()
        self.restart = set()
        self.calls, self.refreshed = [], 0
        self.commands = set()  # names Hermes was told terminal commands may be handed
        self.before_write = lambda home: None

    def catalog(self):
        return build_catalog(ENV_VARS, EXTRA, PROVIDERS)

    def refused(self, name):
        return name in ("PATH", "HERMES_HOME", "LD_PRELOAD", "NODE_OPTIONS") or name.startswith("LD_")

    def token_names(self, home):
        path = Path(home) / "config.yaml"  # written as JSON by the tests that set it
        text = path.read_text() if path.exists() else ""
        if not text.startswith("{"):
            return set()
        data = json.loads(text)
        return {node[manager][key] for node in (data.get("secrets", {}), data.get("vault", {}))
                for manager in node for key in node[manager]}

    def env(self, home):
        if Path(home).name in self.unreadable:
            raise PermissionError(f"can't read {KEY}")
        return read_env(Path(home) / ".env")

    def read(self, home, names):
        who = Path(home).name
        return AgentKeys(env=self.env(home), outside=set(self.outside.get(who, ())),
                         password_manager=set(self.manager.get(who, ())), administrator=set(self.administrator),
                         signed_in=set(self.signed_in.get(who, ())), read_only=who in self.read_only)

    def _write(self, home, name, value):
        who = Path(home).name
        self.before_write(Path(home))
        self.calls.append((who, name, value is not None))
        if who in self.broken:
            raise RuntimeError(f"Hermes failed on {value}")
        if who in self.ignores:
            return
        data = read_env(Path(home) / ".env")
        data.pop(name, None)
        if value is not None:
            data[name] = value
        Path(home).mkdir(parents=True, exist_ok=True)
        (Path(home) / ".env").write_text("".join(f"{k}={v}\n" for k, v in data.items()))
        if who in self.half:
            raise RuntimeError(f"stopped after writing {value}")

    def save(self, home, name, value):
        self._write(home, name, value)

    def remove(self, home, name):
        self._write(home, name, None)

    def restart_needed(self, home, name, value):
        return Path(home).name in self.restart

    def refresh(self):
        self.refreshed += 1

    def allow_in_commands(self, names):
        self.commands.update(names)


class Clock:
    def __init__(self):
        self.now = datetime(2026, 1, 1, tzinfo=timezone.utc)

    def __call__(self):
        self.now += timedelta(seconds=1)
        return self.now


@pytest.fixture
def root(tmp_path):
    return tmp_path / "pretend-hermes"


@pytest.fixture
def home(root):
    def of(pid):
        folder = root / pid
        folder.mkdir(parents=True, exist_ok=True)
        return folder
    return of


@pytest.fixture
def backend():
    return FakeHermes()


@pytest.fixture
def keys(home, backend, root):
    return Keys(profiles=lambda: ["default", "scout"], home_of=home, backend=backend,
                backups=root / "lekora-backups" / "keys", clock=Clock(), name_of=str.title)


def put(home, pid, **values):
    (home(pid) / ".env").write_text("".join(f"{k}={v}\n" for k, v in values.items()))


def row(result, name):
    return next((k for k in result["keys"] if k["name"] == name), None)


def refused(call, *args):
    with pytest.raises(KeyProblem) as caught:
        call(*args)
    for secret in SECRETS:
        assert secret not in caught.value.reason
    return caught.value.code


def files(folder):
    return {p.name: p.read_text() for p in Path(folder).iterdir()}


# ---- what is listed ---------------------------------------------------------

def test_the_catalog_has_the_secrets_in_their_groups():
    catalog = {i.name: i for i in build_catalog(ENV_VARS, EXTRA, PROVIDERS)}
    groups = {name: i.group for name, i in catalog.items()}
    assert groups["OPENROUTER_API_KEY"] == groups["OPENAI_API_KEY"] == groups["AIMLAPI_API_KEY"] == "models"
    assert groups["FISH_API_KEY"] == groups["ELEVENLABS_API_KEY"] == "voice"
    assert groups["EXA_API_KEY"] == groups["GITHUB_TOKEN"] == "tools" and groups["NOTION_API_KEY"] == "skills"
    assert groups["TELEGRAM_BOT_TOKEN"] == groups["BLUEBUBBLES_PASSWORD"] == "chat_apps"
    for ordinary in ("TELEGRAM_ALLOWED_USERS", "VERTEX_CREDENTIALS_PATH", "OLLAMA_BASE_URL", "OPENAI_BASE_URL",
                     "IRC_PORT"):
        assert ordinary not in catalog
    assert catalog["ZAI_API_KEY"].alias and not catalog["GLM_API_KEY"].alias and not catalog["GITHUB_TOKEN"].alias
    assert catalog["OPENROUTER_API_KEY"].label == "OpenRouter" and catalog["EXA_API_KEY"].label == "Exa"
    assert catalog["AIMLAPI_API_KEY"].label == "AIML API" and catalog["FISH_API_KEY"].label == "Fish Audio"
    assert catalog["OPENROUTER_API_KEY"].url == "https://openrouter.ai/keys"


def test_list_says_who_has_what_and_never_a_value(keys, home, backend, root):
    put(home, "default", OPENROUTER_API_KEY=KEY, EXA_API_KEY="short-one", HOME_SERVER_TOKEN=KEY2,
        HOME_ADDRESS="somewhere", API_SERVER_KEY=KEY, HERMES_OWN_TOKEN=KEY)
    put(home, "scout", OPENROUTER_API_KEY=KEY2, ZAI_API_KEY=KEY)
    backend.outside = {"default": {"NOTION_API_KEY"}}
    backend.manager = {"scout": {"EXA_API_KEY"}}
    backend.signed_in = {"scout": {"GLM_API_KEY"}}
    got = keys.list()
    assert got["unreadable"] == []
    openrouter = row(got, "OPENROUTER_API_KEY")
    assert openrouter == {"name": "OPENROUTER_API_KEY", "label": "OpenRouter", "group": "models",
                          "url": "https://openrouter.ai/keys", "one_agent": False, "same": False,
                          "agents": [{"profile_id": "default", "last4": "0000"},
                                     {"profile_id": "scout", "last4": "1111"}]}
    assert row(got, "EXA_API_KEY")["agents"] == [{"profile_id": "default"},
                                                {"profile_id": "scout", "from": "password_manager"}]
    assert row(got, "NOTION_API_KEY")["agents"] == [{"profile_id": "default", "from": "outside"}]
    assert row(got, "GLM_API_KEY")["agents"] == [{"profile_id": "scout", "signed_in": True, "set": False}]
    assert row(got, "ZAI_API_KEY")["label"] == "Z.AI"
    assert row(got, "HOME_SERVER_TOKEN")["group"] == "own" and row(got, "TELEGRAM_BOT_TOKEN")["one_agent"] is True
    assert row(got, "ANTHROPIC_API_KEY") is None and row(got, "FISH_API_KEY")["agents"] == []
    for hidden in ("HOME_ADDRESS", "API_SERVER_KEY", "SUDO_PASSWORD", "TERMINAL_SSH_KEY", "HERMES_OWN_TOKEN"):
        assert row(got, hidden) is None
    text = json.dumps(got)
    assert KEY not in text and KEY2 not in text and "short-one" not in text
    assert not (root / "lekora-backups").exists()  # looking makes nothing


def test_a_second_spelling_shows_only_when_set(keys, home):
    assert row(keys.list(), "ZAI_API_KEY") is None and row(keys.list(), "GLM_API_KEY") is not None


def test_an_agent_that_cant_be_read_is_said(keys, home, backend):
    put(home, "default", EXA_API_KEY=KEY)
    backend.unreadable = {"scout"}
    got = keys.list()
    assert got["unreadable"] == ["scout"]
    assert row(got, "EXA_API_KEY")["agents"] == [{"profile_id": "default", "last4": "0000"}]


# ---- names and values ----------------------------------------------------------

@pytest.mark.parametrize("name", [None, 5, "", "AB", "lower_key", "1_KEY", "HAS SPACE_KEY", "A" * 61 + "_KEY",
                                  "sk-not-a-real-key", "X_KEY\n", "A_KEY=B"])
def test_a_name_that_isnt_one(keys, backend, name):
    assert refused(keys.set, name, KEY, ["default"]) == "INVALID_REQUEST"
    assert refused(keys.remove, name, ["default"]) == "INVALID_REQUEST"
    assert not backend.calls


@pytest.mark.parametrize("name", [
    "PATH", "LD_PRELOAD", "HERMES_HOME", "NODE_OPTIONS", "SUDO_PASSWORD", "API_SERVER_KEY", "GATEWAY_PROXY_KEY",
    "WEBHOOK_SECRET", "TERMINAL_SSH_KEY", "LEKORA_TOKEN", "OPENAI_BASE_URL", "TELEGRAM_ALLOWED_USERS",
    "HERMES_THING_TOKEN", "DYLD_THING_KEY", "GIT_THING_TOKEN", "PYTHON_THING_KEY", "NODE_AUTH_TOKEN",
    "NPM_TOKEN", "SSH_PRIVATE_KEY", "BASH_THING_KEY", "XDG_THING_KEY", "SUDO_THING_PASSWORD", "IDP_SECRET",
    "HOME_ADDRESS"])
def test_names_lekora_never_writes(keys, backend, name, caplog):
    with caplog.at_level(logging.DEBUG):
        assert refused(keys.set, name, KEY, ["default"]) == "KEY_REFUSED"
        assert refused(keys.remove, name, ["default"]) == "KEY_REFUSED"
    assert not backend.calls and name not in caplog.text


@pytest.mark.parametrize("value", [None, 7, "", "   ", "a" * 4097, "not-a-réal-key", "two\nlines", "tab\there",
                                   "has a space", "${OTHER_KEY}", "nbsp\u00a0inside", "zero\u200bwidth"])
def test_values_refused_before_hermes_sees_them(keys, backend, value, capsys):
    assert refused(keys.set, "EXA_API_KEY", value, ["default"]) == "INVALID_REQUEST"
    assert not backend.calls and capsys.readouterr() == ("", "")


def test_a_value_is_trimmed_and_a_password_may_have_spaces(keys, home):
    keys.set("EXA_API_KEY", f"  {KEY}\n", ["default"])
    keys.set("HOME_SERVER_PASSWORD", "not a real password", ["default"])
    assert read_env(home("default") / ".env") == {"EXA_API_KEY": KEY,
                                                  "HOME_SERVER_PASSWORD": "not a real password"}


@pytest.mark.parametrize("agents,code", [(None, "INVALID_REQUEST"), ([], "INVALID_REQUEST"),
                                         ("default", "INVALID_REQUEST"), (["ghost"], "UNKNOWN_PROFILE"),
                                         (["group:1"], "UNKNOWN_PROFILE"), ([{}], "UNKNOWN_PROFILE")])
def test_the_agents_asked_for(keys, backend, agents, code):
    assert refused(keys.set, "EXA_API_KEY", KEY, agents) == code
    assert refused(keys.remove, "EXA_API_KEY", agents) == code
    assert not backend.calls


def test_a_chat_app_token_goes_to_one_agent(keys, home, backend):
    assert refused(keys.set, "TELEGRAM_BOT_TOKEN", KEY, ["default", "scout"]) == "INVALID_REQUEST"
    got = keys.set("TELEGRAM_BOT_TOKEN", KEY, ["scout"])
    assert got["restart"] == ["scout"] and got["changed"] == ["scout"]
    assert keys.remove("TELEGRAM_BOT_TOKEN", ["scout"])["restart"] == ["scout"]


# ---- changing -------------------------------------------------------------------

def test_set_replace_and_remove(keys, home, backend):
    got = keys.set("EXA_API_KEY", KEY, ["default", "scout", "default"])
    assert got == {"key": {"name": "EXA_API_KEY", "label": "Exa", "group": "tools", "one_agent": False,
                           "same": True, "agents": [{"profile_id": "default", "last4": "0000"},
                                                    {"profile_id": "scout", "last4": "0000"}]},
                   "changed": ["default", "scout"], "failed": [], "restart": []}
    assert keys.set("EXA_API_KEY", KEY2, ["scout"])["key"]["same"] is False
    backend.restart = {"default"}
    got = keys.remove("EXA_API_KEY", ["default", "scout"])
    assert got["removed"] == ["default", "scout"] and got["restart"] == ["default"] and got["key"]["agents"] == []
    assert read_env(home("default") / ".env") == {} and backend.refreshed == 3
    assert refused(keys.remove, "EXA_API_KEY", ["default"]) == "NOT_FOUND"


def test_a_key_of_your_own_comes_and_goes(keys):
    got = keys.set("HOME_SERVER_TOKEN", KEY, ["default"])
    assert got["key"]["group"] == "own" and got["key"]["label"] == "HOME_SERVER_TOKEN"
    got = keys.remove("HOME_SERVER_TOKEN", ["default", "scout"])
    assert got["removed"] == ["default"] and got["key"]["agents"] == [] and got["failed"] == []


def test_the_files_are_copied_first_and_privately(keys, home, backend, root):
    folder = home("default")
    (folder / ".env").write_text("# mine\nEXA_API_KEY=before-the-first\n")
    (folder / "auth.json").write_text("{}")
    (folder / "config.yaml").write_text("model: test\n")
    copies = root / "lekora-backups" / "keys" / "default"
    seen = []
    backend.before_write = lambda _: seen.append(sorted(p.name for p in copies.iterdir()))
    keys.set("EXA_API_KEY", KEY, ["default"])
    assert len(seen[0]) == 2 and seen[0][1] == "original"
    before = {".env": "# mine\nEXA_API_KEY=before-the-first\n", "auth.json": "{}", "config.yaml": "model: test\n"}
    assert files(copies / "original") == before and files(copies / seen[0][0]) == before
    for path in [copies.parent, copies, *copies.rglob("*")]:
        assert stat.S_IMODE(path.stat().st_mode) == (0o700 if path.is_dir() else 0o600), path

    for n in range(14):
        keys.set("EXA_API_KEY", f"{KEY}{n}", ["default"])
    dated = sorted(p for p in copies.iterdir() if p.name != "original")
    assert len(dated) == 10 and files(copies / "original") == before
    assert files(dated[-1])[".env"].endswith(f"EXA_API_KEY={KEY}12\n")
    assert not (root / "lekora-backups" / "keys" / "scout").exists()  # only what changes


def test_the_copy_just_made_is_never_pruned(keys, home, root):
    put(home, "default", EXA_API_KEY=KEY)
    for _ in range(10):
        keys.set("EXA_API_KEY", KEY, ["default"])
    keys._clock = lambda: datetime(2000, 1, 1, tzinfo=timezone.utc)  # the computer's clock went back
    keys.set("EXA_API_KEY", KEY2, ["default"])
    copies = root / "lekora-backups" / "keys" / "default"
    dated = sorted(p.name for p in copies.iterdir() if p.name != "original")
    assert len(dated) == 10 and dated[0].startswith("20000101")


def test_an_agent_with_no_files_yet_still_gets_an_original(keys, home, root):
    keys.set("EXA_API_KEY", KEY, ["scout"])
    original = root / "lekora-backups" / "keys" / "scout" / "original"
    assert original.is_dir() and files(original) == {}
    keys.set("EXA_API_KEY", KEY2, ["scout"])
    assert files(original) == {}  # never made again from what Lekora wrote


def test_a_failed_copy_means_no_change(keys, home, backend, root, caplog):
    put(home, "default", EXA_API_KEY=KEY)
    (home("scout") / "auth.json").mkdir()  # can't be read as a file
    with caplog.at_level(logging.DEBUG):
        assert refused(keys.set, "EXA_API_KEY", KEY2, ["default", "scout"]) == "KEYS_FAILED"
    assert not backend.calls and read_env(home("default") / ".env") == {"EXA_API_KEY": KEY}
    assert KEY2 not in caplog.text
    assert not list((root / "lekora-backups" / "keys" / "scout").glob(".part-*"))


@pytest.mark.parametrize("fault,reason", [("broken", "Hermes couldn't save it"), ("ignores", "Hermes didn't keep it"),
                                          ("half", "couldn't finish"), ("unreadable", "Couldn't read")])
def test_one_agent_failing_is_said_and_quietly(keys, backend, fault, reason, caplog, capsys):
    getattr(backend, fault).add("scout")
    with caplog.at_level(logging.DEBUG):
        got = keys.set("EXA_API_KEY", KEY, ["default", "scout"])
    assert got["changed"] == ["default"] and [f["profile_id"] for f in got["failed"]] == ["scout"]
    assert reason in got["failed"][0]["reason"]
    printed = capsys.readouterr()
    for secret in SECRETS:
        assert secret not in caplog.text + printed.out + printed.err + json.dumps(got)


@pytest.mark.parametrize("fault", ["broken", "ignores"])
def test_every_agent_failing_is_an_error(keys, home, backend, fault, caplog):
    put(home, "default", EXA_API_KEY=KEY)
    getattr(backend, fault).add("default")
    with caplog.at_level(logging.DEBUG):
        assert refused(keys.set, "EXA_API_KEY", KEY2, ["default"]) == "KEYS_FAILED"
        assert refused(keys.remove, "EXA_API_KEY", ["default"]) == "KEYS_FAILED"
    assert KEY not in caplog.text and KEY2 not in caplog.text


def test_the_backend_can_refuse_in_its_own_words(keys, backend):
    def save(home, name, value):
        raise KeyProblem("KEYS_FAILED", "Its settings file has an error")
    backend.save = save
    with pytest.raises(KeyProblem) as err:
        keys.set("EXA_API_KEY", KEY, ["default"])
    assert err.value.reason == "Default: Its settings file has an error. Check the list."


def test_locked_keys(keys, home, backend, root):
    put(home, "default", EXA_API_KEY=KEY)
    backend.manager = {"scout": {"EXA_API_KEY"}}
    got = keys.set("EXA_API_KEY", KEY2, ["default", "scout"])
    assert got["changed"] == ["default"]
    assert got["failed"] == [{"profile_id": "scout", "reason": "From your password manager"}]
    assert refused(keys.set, "EXA_API_KEY", KEY, ["scout"]) == "KEY_LOCKED"
    assert refused(keys.remove, "EXA_API_KEY", ["scout"]) == "KEY_LOCKED"
    assert not (root / "lekora-backups" / "keys" / "scout").exists()
    backend.administrator = {"EXA_API_KEY"}
    assert refused(keys.set, "EXA_API_KEY", KEY, ["default", "scout"]) == "KEY_LOCKED"
    assert row(keys.list(), "EXA_API_KEY")["agents"][0] == {"profile_id": "default", "from": "administrator"}
    backend.administrator, backend.read_only = set(), {"default"}
    assert refused(keys.set, "FISH_API_KEY", KEY, ["default"]) == "KEY_LOCKED"
    assert refused(keys.remove, "FISH_API_KEY", ["default"]) == "NOT_FOUND"


def test_the_aiml_key_sets_up_its_provider(keys, home):
    keys.set("AIMLAPI_API_KEY", KEY, ["scout"])
    folder = home("scout") / "plugins" / "model-providers" / "aimlapi"
    assert (folder / "__init__.py").is_file() and KEY not in (folder / "__init__.py").read_text()
    assert not (home("default") / "plugins").exists()


def test_a_value_is_in_no_log_line(keys, caplog, capsys):
    with caplog.at_level(logging.DEBUG):
        keys.set("EXA_API_KEY", KEY, ["default"])
        keys.set("EXA_API_KEY", KEY2, ["default"])
        keys.list()
        keys.remove("EXA_API_KEY", ["default"])
    printed = capsys.readouterr()
    assert "EXA_API_KEY" in caplog.text
    for secret in SECRETS:
        assert secret not in caplog.text + printed.out + printed.err


# ---- a key of your own, called anything --------------------------------------------------------

class Model:
    """Answers what a name means; remembers what it was sent."""

    def __init__(self):
        self.answer, self.asked = None, []

    async def __call__(self, instructions, text):
        self.asked.append((instructions, text))
        if isinstance(self.answer, BaseException):
            raise self.answer
        return self.answer


@pytest.fixture
def model():
    return Model()


@pytest.fixture
def named(home, backend, root, store, model):
    """Keys with Lekora's own store (for the names) and a model."""
    return Keys(profiles=lambda: ["default", "scout"], home_of=home, backend=backend,
                backups=root / "lekora-backups" / "keys", clock=Clock(), labels=store, ask=model)


@pytest.mark.parametrize("words,listed", [
    ("11 Labs", "ELEVENLABS_API_KEY"), ("eleven labs", "ELEVENLABS_API_KEY"), ("AIML", "AIMLAPI_API_KEY"),
    ("Aiml api key", "AIMLAPI_API_KEY"), ("open router", "OPENROUTER_API_KEY"), ("Exa", "EXA_API_KEY"),
    ("Git-Hub token", "GITHUB_TOKEN"), ("fish", "FISH_API_KEY"), ("glm api key", "GLM_API_KEY"),
    ("z.ai", "ZAI_API_KEY")])
async def test_a_listed_service_is_found_by_plain_rules(named, model, words, listed):
    got = await named.check(words)
    assert got["match"]["name"] == listed == got["name"] and got["title"] == got["match"]["label"]
    assert got["label"] == words and not model.asked


@pytest.mark.parametrize("words,name", [
    ("garage door", "GARAGE_DOOR_API_KEY"), ("  hostinger   api key ", "HOSTINGER_API_KEY"),
    ("hostingr", "HOSTINGR_API_KEY"), ("hostinger api key 2", "HOSTINGER_2_API_KEY"),
    ("Bob's Keys", "BOBS_KEYS_API_KEY"), ("home server token", "HOME_SERVER_TOKEN"), ("Acme API", "ACME_API_KEY"),
    ("2nd router", "MY_2ND_ROUTER_API_KEY"), ("gateway", "MY_GATEWAY_API_KEY"), ("api server", "MY_API_SERVER_API_KEY"),
    ("sudo password", "MY_SUDO_PASSWORD"), ("python anywhere", "MY_PYTHON_ANYWHERE_API_KEY"),
    ("Café Müller", "CAFE_MULLER_API_KEY"), ("LD preload", "MY_LD_PRELOAD_API_KEY"),
    ("a very long name that goes on and on and on for ever", "A_VERY_LONG_NAME_THAT_GOES_ON_AND_ON_AND_ON_FOR_EVER_API_KEY")])
async def test_any_words_become_a_name_without_the_model(named, model, words, name):
    model.answer = RuntimeError("no model")
    got = await named.check(words)
    assert got == {"label": " ".join(words.split()), "title": " ".join(words.split()), "name": name,
                   "group": "own"}
    assert named.set(name, KEY, ["default"], got["title"])["key"]["label"] == got["title"]


@pytest.mark.parametrize("words", ["🚪", "ガレージ", "?!", "x" * 31, "Ünïcode only: ß ø 東京"])
async def test_words_a_variable_cant_hold_still_get_a_legal_name(named, words):
    got = await named.check(words)
    assert re.fullmatch(r"[A-Z][A-Z0-9_]{2,63}", got["name"]) and got["title"] == got["label"] == words
    assert (await named.check(words))["name"] == got["name"]  # the same every time
    assert (await named.check(words + " 9"))["name"] != got["name"]
    assert named.set(got["name"], KEY, ["default"], words)["changed"] == ["default"]


async def test_the_model_tidies_a_name(named, model):
    model.answer = {"title": "Hostinger", "name": None}
    assert await named.check("hostingr api key") == {"label": "hostingr api key", "title": "Hostinger",
                                                    "name": "HOSTINGER_API_KEY", "group": "own"}
    instructions, text = model.asked[0]
    sent = json.loads(text)
    assert set(sent) == {"typed_name", "services"} and sent["typed_name"] == "hostingr api key"
    assert all(set(s) == {"name", "label"} for s in sent["services"])
    assert "ZAI_API_KEY" not in {s["name"] for s in sent["services"]}

    model.answer = {"title": "Vertex thing", "name": "OPENROUTER_API_KEY"}  # sure it's a listed one
    assert await named.check("the router one") == {
        "label": "the router one", "title": "OpenRouter", "name": "OPENROUTER_API_KEY", "group": "models",
        "match": {"name": "OPENROUTER_API_KEY", "label": "OpenRouter"}}
    model.answer = {"title": "OpenRouter", "name": None}  # a typo, put right: that name is listed
    assert (await named.check("opnrouter"))["match"]["name"] == "OPENROUTER_API_KEY"
    model.answer = {"title": "Gateway", "name": None}  # a tidy name can't open a door either
    assert (await named.check("gatway"))["name"] == "MY_GATEWAY_API_KEY"


@pytest.mark.parametrize("answer", [
    None, "Hostinger", [], {}, {"title": 7, "name": 7}, {"title": "", "name": ""}, {"title": "two\nlines"},
    {"title": "x" * 41}, {"title": "sk-not-a-real-key-0000"}, {"title": "$(rm -rf ~)"}, {"title": "..."},
    {"name": "API_SERVER_KEY"}, {"name": "PATH"}, {"name": "NOT_A_LISTED_KEY"}, {"name": "ZAI_API_KEY"},
    {"name": ["EXA_API_KEY"]}, RuntimeError("boom"), TimeoutError()])
async def test_a_poor_answer_leaves_the_words_alone(named, model, answer, caplog):
    model.answer = answer
    with caplog.at_level(logging.DEBUG):
        assert await named.check("my thing") == {"label": "my thing", "title": "my thing",
                                                "name": "MY_THING_API_KEY", "group": "own"}
    assert len(model.asked) == 1 and "my thing" not in caplog.text and "boom" not in caplog.text


async def test_a_slow_model_is_given_up_on(named, model, monkeypatch):
    async def never(instructions, text):
        await asyncio.sleep(60)
    named._ask = never
    monkeypatch.setattr(keys_module, "ASK_SECONDS", 0.05)
    assert (await named.check("my thing"))["title"] == "my thing"


LOOKS_LIKE_KEYS = [
    "sk-not-a-real-key-0000", "my sk-abcdef123456", "ghp_notarealtoken00", "AIzaNotARealKey000",
    "xoxb-0000-not-real", "eyJnot.a.real", "123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw",
    "Zq9xT2mK8pL4vB7nR1cD", "550e8400-e29b-41d4-a716-446655440000", "0123456789abcdef0123456789abcdef",
    "qWeRtYuIoPaSdFgHjK", "Zq9xT2mK8pL4vB7n"]


@pytest.mark.parametrize("words", LOOKS_LIKE_KEYS)
async def test_a_key_typed_as_a_name_goes_nowhere(named, model, words, caplog, store, db_path):
    assert looks_like_a_key(words)
    with caplog.at_level(logging.DEBUG):
        with pytest.raises(KeyProblem) as caught:
            await named.check(words)
        assert refused(named.set, "HOME_SERVER_TOKEN", KEY, ["default"], words) == "INVALID_REQUEST"
    assert words not in caught.value.reason and words not in caplog.text and not model.asked
    for path in db_path.parent.glob(db_path.name + "*"):
        assert words.encode() not in path.read_bytes()


@pytest.mark.parametrize("words", ["ElevenLabs", "not-a-real-key-0000", "HOME_SERVER_PASSWORD", "GarageDoorOpener2024",
                                   "Browserbase project 2", "MyGarageDoorOpener", "Internationalisation"])
def test_ordinary_names_arent_taken_for_keys(words):
    assert not looks_like_a_key(words)


@pytest.mark.parametrize("words", [None, 5, "", "   ", "a" * 61, "nul\x00byte", "zero\u200bwidth"])
async def test_a_name_that_cant_be_one(named, model, words):
    with pytest.raises(KeyProblem) as caught:
        await named.check(words)
    assert caught.value.code == "INVALID_REQUEST" and not model.asked


@pytest.mark.parametrize("words", [
    "abcdefgh1jklmnop", "Zq9xT2mK8pL4", "a1b2c3d4", "ab12-cd34-ef56", "my key Zq9xT2mK8pL4",
    "abcdefghijklmnop", "qrst-uvwx-yzab-cdef", "abcd efgh ijkl mnop", "tok 9fQe2LxW"])
async def test_words_that_might_be_a_key_never_reach_the_model(named, model, words):
    model.answer = {"title": "Hostinger"}
    got = await named.check(words)
    assert got["title"] == got["label"] == words and "match" not in got
    assert not model.asked
    assert named.set(got["name"], KEY, ["default"], words)["changed"] == ["default"]  # still usable


@pytest.mark.parametrize("words", ["hostingr", "Hostinger 2", "11 Labs DNS", "my work mail code", "GPT4 thing"])
async def test_ordinary_words_do_reach_it(named, model, words):
    await named.check(words)
    assert len(model.asked) == 1


def test_a_name_holding_the_key_is_refused(named, backend):
    assert refused(named.set, "HOME_SERVER_TOKEN", KEY, ["default"], f"mine {KEY}") == "INVALID_REQUEST"
    assert refused(named.set, "HOME_SERVER_PASSWORD", "correct horse battery", ["default"], "horse battery"
                   ) == "INVALID_REQUEST"
    assert not backend.calls


def test_the_name_is_kept_with_the_key_and_goes_with_it(named, store, home):
    got = named.set("HOSTINGER_API_KEY", KEY, ["default"], "  Hostinger ")
    assert got["key"]["label"] == "Hostinger"
    assert store.key_labels() == [{"profile_id": "default", "name": "HOSTINGER_API_KEY", "label": "Hostinger",
                                   "group": None}]
    row_ = store._db.execute("SELECT instance_id FROM key_labels").fetchone()
    assert row_["instance_id"] == store.instance_id
    assert row(named.list(), "HOSTINGER_API_KEY")["label"] == "Hostinger"

    # replaced, or given to another agent, without saying the name again
    assert named.set("HOSTINGER_API_KEY", KEY2, ["default", "scout"])["key"]["label"] == "Hostinger"
    assert [r["profile_id"] for r in store.key_labels()] == ["default", "scout"]
    assert named.set("HOSTINGER_API_KEY", KEY, ["scout"], "Hostinger DNS")["key"]["label"] == "Hostinger DNS"
    assert row(named.list(), "HOSTINGER_API_KEY")["label"] == "Hostinger DNS"

    got = named.remove("HOSTINGER_API_KEY", ["scout"])
    assert got["key"]["label"] == "Hostinger" and [r["profile_id"] for r in store.key_labels()] == ["default"]
    named.remove("HOSTINGER_API_KEY", ["default"])
    assert store.key_labels() == [] and row(named.list(), "HOSTINGER_API_KEY") is None
    put(home, "default", HOSTINGER_API_KEY=KEY)  # added by hand again: the old name is gone
    assert row(named.list(), "HOSTINGER_API_KEY")["label"] == "HOSTINGER_API_KEY"


def test_a_listed_key_keeps_its_own_name(named, store):
    got = named.set("EXA_API_KEY", KEY, ["default"], "my search thing")
    assert got["key"]["label"] == "Exa" and store.key_labels() == []


def test_a_deleted_agents_names_go(named, store):
    named.set("HOSTINGER_API_KEY", KEY, ["default", "scout"], "Hostinger")
    store.delete_profile_events("scout")
    assert [r["profile_id"] for r in store.key_labels()] == ["default"]


# ---- what kind of key, and copying one to other agents -----------------------------------------

@pytest.mark.parametrize("words,group", [("11 Labs", "voice"), ("AIML", "models"), ("Exa", "tools"),
                                         ("notion", "tools"), ("telegram bot", "own"), ("garage door", "own")])
async def test_the_check_says_what_kind_without_the_model(named, words, group):
    assert (await named.check(words))["group"] == group


@pytest.mark.parametrize("said,group", [("models", "models"), ("voice", "voice"), ("tools", "tools"),
                                        ("own", "own"), ("chat_apps", "own"), ("skills", "own"), (None, "own"),
                                        (7, "own"), (["tools"], "own")])
async def test_the_model_suggests_a_group(named, model, said, group):
    model.answer = {"title": "Hostinger", "name": None, "group": said}
    assert (await named.check("hostingr"))["group"] == group
    assert len(model.asked) == 1 and '"group"' in model.asked[0][0]


def test_a_chosen_group_lists_the_key_there_and_it_stays_yours(named, store, backend):
    got = named.set("HOSTINGER_API_KEY", KEY, ["default"], "Hostinger", "tools")
    assert got["key"]["group"] == "tools" and got["key"]["own"] is True and not got["key"]["one_agent"]
    listed = row(named.list(), "HOSTINGER_API_KEY")
    assert (listed["group"], listed["own"], listed["label"]) == ("tools", True, "Hostinger")
    assert "own" not in row(named.list(), "EXA_API_KEY")
    got = named.set("HOSTINGER_API_KEY", KEY2, ["default", "scout"])  # replaced without saying again
    assert got["key"]["group"] == "tools" and backend.commands == {"HOSTINGER_API_KEY"}
    assert named.set("HOSTINGER_API_KEY", KEY2, ["scout"], None, "own")["key"]["group"] == "own"
    assert row(named.list(), "HOSTINGER_API_KEY")["label"] == "Hostinger"
    got = named.remove("HOSTINGER_API_KEY", ["default", "scout"])
    assert got["key"]["own"] is True and store.key_labels() == []


@pytest.mark.parametrize("group", ["chat_apps", "skills", "", "nonsense", 7, ["tools"]])
def test_a_group_a_key_of_your_own_cant_have(named, backend, group):
    assert refused(named.set, "HOSTINGER_API_KEY", KEY, ["default"], "Hostinger", group) == "INVALID_REQUEST"
    assert not backend.calls


def test_a_listed_key_keeps_its_group(named, store):
    assert named.set("EXA_API_KEY", KEY, ["default"], None, "models")["key"]["group"] == "tools"
    assert store.key_labels() == []


@pytest.mark.parametrize("name", ["HOSTINGER_API_KEY", "EXA_API_KEY", "OPENROUTER_API_KEY", "FISH_API_KEY"])
def test_a_key_is_copied_to_other_agents(named, home, backend, root, name, caplog, capsys):
    put(home, "default", **{name: KEY})
    with caplog.at_level(logging.DEBUG):
        got = named.share(name, ["default", "scout"])
    assert got["changed"] == ["scout"] and got["failed"] == []
    assert read_env(home("scout") / ".env") == {name: KEY} and backend.calls == [("scout", name, True)]
    assert [e["profile_id"] for e in got["key"]["agents"]] == ["default", "scout"]
    assert (root / "lekora-backups" / "keys" / "scout" / "original").is_dir()
    assert not (root / "lekora-backups" / "keys" / "default").exists()
    printed = capsys.readouterr()
    assert KEY not in caplog.text + printed.out + printed.err + json.dumps(got)
    assert named.share(name, ["scout"])["changed"] == [] and len(backend.calls) == 1  # they have it


def test_a_copy_keeps_the_name_and_group(named, home):
    named.set("HOSTINGER_API_KEY", KEY, ["default"], "Hostinger", "tools")
    got = named.share("HOSTINGER_API_KEY", ["scout"])
    assert (got["key"]["label"], got["key"]["group"]) == ("Hostinger", "tools")


def test_nothing_is_copied_over_a_different_key(named, home, backend):
    put(home, "default", HOSTINGER_API_KEY=KEY)
    put(home, "scout", HOSTINGER_API_KEY=KEY2)
    with pytest.raises(KeyProblem) as caught:
        named.share("HOSTINGER_API_KEY", ["default", "scout"])
    assert caught.value.reason == "These agents use different keys" and not backend.calls
    assert read_env(home("scout") / ".env") == {"HOSTINGER_API_KEY": KEY2}


def test_what_cant_be_copied(named, home, backend):
    assert refused(named.share, "HOSTINGER_API_KEY", ["scout"]) == "NOT_FOUND"
    put(home, "default", TELEGRAM_BOT_TOKEN=KEY, NOTION_API_KEY=KEY, API_SERVER_KEY=KEY, HOSTINGER_API_KEY=KEY)
    assert refused(named.share, "TELEGRAM_BOT_TOKEN", ["scout"]) == "INVALID_REQUEST"
    assert refused(named.share, "NOTION_API_KEY", ["scout"]) == "INVALID_REQUEST"
    assert refused(named.share, "API_SERVER_KEY", ["scout"]) == "KEY_REFUSED"
    assert refused(named.share, "HOSTINGER_API_KEY", ["ghost"]) == "UNKNOWN_PROFILE"
    backend.manager = {"scout": {"HOSTINGER_API_KEY"}}
    assert refused(named.share, "HOSTINGER_API_KEY", ["scout"]) == "KEY_LOCKED"
    backend.manager, backend.outside = {}, {"scout": {"HOSTINGER_API_KEY"}}
    assert refused(named.share, "HOSTINGER_API_KEY", ["scout"]) == "KEY_LOCKED"
    assert not backend.calls


# ---- your own keys in terminal commands ---------------------------------------------------------

def test_commands_are_told_the_names_of_your_own_keys_only(named, home, backend):
    put(home, "default", EXA_API_KEY=KEY, HOSTINGER_API_KEY=KEY, API_SERVER_KEY=KEY, HOME_ADDRESS="x",
        SUDO_PASSWORD="x", HERMES_OWN_TOKEN=KEY)
    put(home, "scout", GARAGE_DOOR_API_KEY=KEY2, TELEGRAM_BOT_TOKEN=KEY, HOSTINGER_API_KEY_2=KEY)
    named.let_commands_use_own()
    assert backend.commands == {"HOSTINGER_API_KEY", "GARAGE_DOOR_API_KEY", "HOSTINGER_API_KEY_2"}
    assert not backend.calls  # nothing written


def test_an_agent_that_cant_be_read_doesnt_stop_the_others(named, home, backend, caplog):
    put(home, "scout", HOSTINGER_API_KEY=KEY)
    backend.unreadable = {"default"}
    with caplog.at_level(logging.DEBUG):
        named.let_commands_use_own()
    assert backend.commands == {"HOSTINGER_API_KEY"} and KEY not in caplog.text


def reads(backend, monkeypatch):
    seen = []
    env = backend.env

    def counted(home):
        seen.append(home)
        return env(home)
    monkeypatch.setattr(backend, "env", counted)
    return seen


def test_env_files_are_read_again_only_when_one_changes(named, home, backend, monkeypatch):
    put(home, "default", HOSTINGER_API_KEY=KEY)
    read = reads(backend, monkeypatch)
    named.let_commands_use_own()
    first = len(read)
    backend.commands.clear()  # Hermes' /new
    named.let_commands_use_own()
    assert len(read) == first and backend.commands == {"HOSTINGER_API_KEY"}
    put(home, "scout", GARAGE_DOOR_API_KEY=KEY2)  # added by hand
    named.let_commands_use_own()
    assert len(read) > first and backend.commands == {"HOSTINGER_API_KEY", "GARAGE_DOOR_API_KEY"}


def test_names_lekora_refuses_are_never_handed_to_commands(named, home, backend):
    put(home, "default", TERMINAL_SSH_KEY=KEY, LEKORA_PAIRING_TOKEN=KEY, GATEWAY_PROXY_KEY=KEY,
        WEBHOOK_SECRET=KEY, API_SERVER_KEY=KEY)
    named.let_commands_use_own()
    assert backend.commands == set()


async def test_the_every_second_look_goes_on_after_an_error_and_says_it_once(named, home, backend, caplog,
                                                                             monkeypatch):
    put(home, "default", HOSTINGER_API_KEY=KEY)
    turns = 0

    def every():
        nonlocal turns
        turns += 1
        if turns < 4:
            raise OSError(f"no {KEY}")
        return ["default", "scout"]
    monkeypatch.setattr(named, "_every_agent", every)
    with caplog.at_level(logging.DEBUG, logger="lekora"):
        task = asyncio.create_task(named.keep_commands(every=0.01))
        for _ in range(300):
            if turns > 5:
                break
            await asyncio.sleep(0.01)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
    assert backend.commands == {"HOSTINGER_API_KEY"} and KEY not in caplog.text
    assert caplog.text.count("couldn't let terminal commands") == 1


# ---- password managers' own tokens ---------------------------------------------------------------

MANAGER_TOKENS = ("BWS_ACCESS_TOKEN", "BW_SESSION_TOKEN", "OP_SERVICE_ACCOUNT_TOKEN", "OP_CONNECT_TOKEN")


@pytest.mark.parametrize("name", [*MANAGER_TOKENS, *(f"{n}_2" for n in MANAGER_TOKENS)])
def test_a_password_managers_token_is_never_a_key(named, home, backend, name):
    put(home, "default", **{name: KEY, "HOSTINGER_API_KEY": KEY})
    assert name not in [k["name"] for k in named.list()["keys"]]
    assert refused(named.set, name, KEY2, ["default"]) == "KEY_REFUSED"
    assert refused(named.share, name, ["scout"]) == "KEY_REFUSED"
    assert refused(named.remove, name, ["default"]) == "KEY_REFUSED"
    named.let_commands_use_own()
    assert backend.commands == {"HOSTINGER_API_KEY"} and not backend.calls


@pytest.mark.parametrize("section,manager,field", [("secrets", "bitwarden", "access_token_env"),
                                                   ("secrets", "onepassword", "service_account_token_env"),
                                                   ("vault", "onepassword", "service_account_token_env")])
def test_a_name_any_agents_settings_give_one_is_refused_too(named, home, backend, section, manager, field):
    put(home, "default", WORK_VAULT_TOKEN=KEY, HOSTINGER_API_KEY=KEY)
    named.let_commands_use_own()
    assert "WORK_VAULT_TOKEN" in backend.commands
    backend.commands.clear()  # Hermes' /new
    (home("scout") / "config.yaml").write_text(json.dumps({section: {manager: {field: "WORK_VAULT_TOKEN"}}}))
    named.let_commands_use_own()  # the settings changed: looked at again
    assert backend.commands == {"HOSTINGER_API_KEY"}
    assert "WORK_VAULT_TOKEN" not in [k["name"] for k in named.list()["keys"]]
    assert refused(named.share, "WORK_VAULT_TOKEN", ["scout"]) == "KEY_REFUSED"
    assert refused(named.set, "WORK_VAULT_TOKEN", KEY2, ["default"]) == "KEY_REFUSED"


def test_settings_that_stop_reading_still_keep_the_token_back(named, home, backend):
    put(home, "default", WORK_VAULT_TOKEN=KEY)
    path = home("scout") / "config.yaml"
    path.write_text(json.dumps({"secrets": {"bitwarden": {"access_token_env": "WORK_VAULT_TOKEN"}}}))
    named.let_commands_use_own()
    path.write_text("{ broken")
    named.let_commands_use_own()
    assert backend.commands == set() and refused(named.share, "WORK_VAULT_TOKEN", ["scout"]) == "KEY_REFUSED"


def test_an_agent_that_read_only_the_second_time_is_not_written_over(named, home, backend, monkeypatch):
    put(home, "default", HOSTINGER_API_KEY=KEY)
    put(home, "scout", HOSTINGER_API_KEY=KEY2)
    read, tries = backend.read, []

    def once(where, names):
        if Path(where).name == "scout" and not tries:
            tries.append(1)
            raise OSError("busy")
        return read(where, names)
    monkeypatch.setattr(backend, "read", once)
    with pytest.raises(KeyProblem) as caught:
        named.share("HOSTINGER_API_KEY", ["scout"])
    assert caught.value.code == "KEYS_FAILED" and tries and not backend.calls
    assert read_env(home("scout") / ".env") == {"HOSTINGER_API_KEY": KEY2}


# ---- over the phone's connection --------------------------------------------------------------

async def phone(gw, store):
    device_id, tok = store.register_device("iPhone")
    ws = await hello_rev(gw, store, device_id, tok, since_rev=store.current_rev())
    ack = await recv(ws)
    return ws, ack


async def ask(store, ws, type_, data):
    msg_id = str(uuid.uuid4())
    await ws.send(env(store, type_, data, msg_id=msg_id))
    return [m for m in await drain(ws) if m.get("id") == msg_id][0]


@pytest.fixture
def wired(home, backend, root):
    """Keys behind the test gateway's own agents."""
    def make(gw):
        ids = lambda: [p["profile_id"] for p in gw._profiles()]  # noqa: E731
        return Keys(profiles=ids, home_of=home, backend=backend, backups=root / "lekora-backups" / "keys")
    return make


async def test_the_phone_sets_and_removes(gw, store, wired, db_path, caplog, capsys):
    gw.keys = wired(gw)
    pid = gw._profiles()[0]["profile_id"]
    replies = []
    with caplog.at_level(logging.DEBUG):
        ws, ack = await phone(gw, store)
        other, _ = await phone(gw, store)
        await drain(ws), await drain(other)
        assert ack["data"]["keys"] is True
        got = await ask(store, ws, "keys.set", {"name": "EXA_API_KEY", "value": KEY, "agents": [pid]})
        replies.append(got)
        assert got["type"] == "keys.set.result" and got["data"]["changed"] == [pid] and "profile_id" not in got
        assert [m["type"] for m in await drain(other)] == ["keys.changed"]
        got = await ask(store, ws, "keys.list", {})
        replies.append(got)
        assert row(got["data"], "EXA_API_KEY")["agents"] == [{"profile_id": pid, "last4": "0000"}]
        assert await drain(other) == []  # looking changes nothing
        got = await ask(store, ws, "keys.set", {"name": "PATH", "value": KEY2, "agents": [pid]})
        replies.append(got)
        assert got["data"]["code"] == "KEY_REFUSED"
        got = await ask(store, ws, "keys.remove", {"name": "EXA_API_KEY", "agents": [pid]})
        replies.append(got)
        assert got["type"] == "keys.remove.result" and got["data"]["removed"] == [pid]
        assert [m["type"] for m in await drain(other)] == ["keys.changed"]
        got = await ask(store, ws, "keys.remove", {"name": "EXA_API_KEY", "agents": [pid]})
        assert got["data"]["code"] == "NOT_FOUND" and await drain(other) == []
    printed = capsys.readouterr()
    for secret in SECRETS:
        assert secret not in caplog.text + printed.out + printed.err + json.dumps(replies)
        for path in db_path.parent.glob(db_path.name + "*"):  # nothing of it in Lekora's own store
            assert secret.encode() not in path.read_bytes(), path


async def test_a_failure_says_nothing_secret_and_keeps_the_connection(gw, store, wired, caplog):
    gw.keys = wired(gw)

    def broken(*a):
        raise RuntimeError(f"something about {KEY}")
    gw.keys.set = broken
    with caplog.at_level(logging.DEBUG):
        ws, _ = await phone(gw, store)
        got = await ask(store, ws, "keys.set", {"name": "EXA_API_KEY", "value": KEY, "agents": ["default"]})
        assert got["data"]["code"] == "KEYS_FAILED" and KEY not in json.dumps(got)
        assert (await ask(store, ws, "keys.list", {}))["type"] == "keys.list.result"
    assert "RuntimeError" in caplog.text and KEY not in caplog.text


async def test_the_service_offers_it_when_hermes_has_one(tmp_path, backend, fake_hermes_root):
    class Bridge:
        async def deliver_to_agent(self, *a, **k):
            pass
    cfg = LekoraConfig(db_path=str(tmp_path / "lekora.db"), listen_host="127.0.0.1")
    model = Model()
    model.answer = {"title": "Hostinger"}
    (fake_hermes_root / ".env").write_text(f"GARAGE_DOOR_API_KEY={KEY}\n")
    svc = LekoraService(Bridge(), cfg, hermes_version="0.22.5", hermes_keys=backend, key_llm=model)
    await svc.start()
    try:
        async def told(names):
            for _ in range(200):
                if backend.commands >= names:
                    return True
                await asyncio.sleep(0.05)
            return False
        assert await told({"GARAGE_DOOR_API_KEY"})  # what was already there, soon after the start
        backend.commands.clear()
        assert await told({"GARAGE_DOOR_API_KEY"})  # and again: Hermes empties its list at every /new
        (fake_hermes_root / ".env").write_text("")
        assert (await svc.gateway.keys.check("hostingr"))["title"] == "Hostinger"
        svc.gateway.keys.set("HOSTINGER_API_KEY", KEY2, ["default"], "Hostinger")
        assert row(svc.gateway.keys.list(), "HOSTINGER_API_KEY")["label"] == "Hostinger"
        svc.gateway.keys.remove("HOSTINGER_API_KEY", ["default"])
        svc.gateway.keys.set("EXA_API_KEY", KEY, ["default"])
        assert read_env(fake_hermes_root / ".env") == {"EXA_API_KEY": KEY}
        assert (fake_hermes_root / "lekora-backups" / "keys" / "default" / "original" / "config.yaml").is_file()
    finally:
        await svc.stop()


async def test_the_phone_checks_a_name(gw, store, home, backend, root, model, caplog):
    ids = lambda: [p["profile_id"] for p in gw._profiles()]  # noqa: E731
    gw.keys = Keys(profiles=ids, home_of=home, backend=backend, backups=root / "lekora-backups" / "keys",
                   labels=store, ask=model)
    model.answer = {"title": "Hostinger", "name": None}
    pid = gw._profiles()[0]["profile_id"]
    with caplog.at_level(logging.DEBUG):
        ws, _ = await phone(gw, store)
        got = await ask(store, ws, "keys.check", {"label": "hostingr"})
        assert got["type"] == "keys.check.result" and "profile_id" not in got
        assert got["data"] == {"label": "hostingr", "title": "Hostinger", "name": "HOSTINGER_API_KEY",
                               "group": "own"}
        got = await ask(store, ws, "keys.set", {"name": got["data"]["name"], "value": KEY, "agents": [pid],
                                                "label": got["data"]["title"]})
        assert got["data"]["key"]["label"] == "Hostinger"
        listed = await ask(store, ws, "keys.list", {})
        assert row(listed["data"], "HOSTINGER_API_KEY")["label"] == "Hostinger"
        got = await ask(store, ws, "keys.share", {"name": "HOSTINGER_API_KEY", "agents": [pid]})
        assert got["type"] == "keys.share.result" and got["data"]["changed"] == [] and KEY not in json.dumps(got)
        got = await ask(store, ws, "keys.set", {"name": "HOSTINGER_API_KEY", "value": KEY, "agents": [pid],
                                                "group": "tools"})
        assert got["data"]["key"]["group"] == "tools" and got["data"]["key"]["own"] is True
        got = await ask(store, ws, "keys.check", {"label": "sk-not-a-real-key-9999"})
        assert got["data"]["code"] == "INVALID_REQUEST" and len(model.asked) == 1
    ours = "".join(r.getMessage() for r in caplog.records if r.name.startswith("lekora"))
    assert "sk-not-a-real" not in ours and "hostingr" not in ours


async def test_without_keys(gw, store):
    ws, ack = await phone(gw, store)
    assert "keys" not in ack["data"]
    got = await ask(store, ws, "keys.list", {})
    assert got["type"] == "error" and got["data"]["code"] == "KEYS_UNAVAILABLE"
    got = await ask(store, ws, "keys.check", {"label": "Hostinger"})
    assert got["type"] == "error" and got["data"]["code"] == "KEYS_UNAVAILABLE"
