"""Keys against Hermes' own key writer and its own per-turn credential scope (docs/keys.md). Runs only where
Hermes is installed, alone, in a throwaway Hermes home; every key here is made up and the network is shut."""

import importlib.util
import json
import logging
import os
import socket
import stat
from pathlib import Path

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("boots a Hermes gateway: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.run")
pytest.importorskip("hermes_cli.credential_lifecycle")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from agent.file_safety import get_read_block_error  # noqa: E402
from agent.secret_scope import get_secret, is_multiplex_active, set_multiplex_active  # noqa: E402
from gateway.run import GatewayRunner, _profile_runtime_scope  # noqa: E402
from gateway.slash_commands_session import _reset_process_scoped_tool_state  # noqa: E402
from hermes_cli.auth import resolve_api_key_provider_credentials  # noqa: E402
from hermes_cli.config import get_env_value, require_env_writable, validate_env_var_name_for_write  # noqa: E402
from hermes_cli.env_loader import load_hermes_dotenv  # noqa: E402
from ruamel.yaml import YAML  # noqa: E402
from tools.env_passthrough import clear_env_passthrough  # noqa: E402
from tools.environments.local import _make_run_env  # noqa: E402
from tui_gateway import launch_profile_policy  # noqa: E402

from lekora.hermes_keys import HermesKeys  # noqa: E402
from lekora.keys import Keys, KeyProblem  # noqa: E402

NAME = "DEEPSEEK_API_KEY"  # an ordinary model key: Hermes never calls out to check it
OLD, NEW, OTHER = "not-a-real-key-0000", "not-a-real-key-1111", "not-a-real-key-9999"
AGENTS = ["default", "scout"]


@pytest.fixture(autouse=True)
def no_network(monkeypatch):
    tried = []

    def refuse(*args, **kwargs):
        tried.append(args[1] if isinstance(args[0], socket.socket) else args[0])
        raise OSError("no network in this test")
    monkeypatch.setattr(socket.socket, "connect", refuse)
    monkeypatch.setattr(socket.socket, "connect_ex", refuse)
    monkeypatch.setattr(socket, "getaddrinfo", refuse)
    yield
    assert tried == []


class Hermes:
    def __init__(self, root):
        self.root = root

    def home(self, pid):
        return self.root if pid == "default" else self.root / "profiles" / pid

    def write(self, pid, env=None, config=None, auth=None):
        home = self.home(pid)
        home.mkdir(parents=True, exist_ok=True)
        if env is not None:
            (home / ".env").write_text("".join(f"{k}={v}\n" for k, v in env.items()))
        if config is not None:
            (home / "config.yaml").write_text(json.dumps(config, indent=2))  # JSON is YAML too
        if auth is not None:
            (home / "auth.json").write_text(json.dumps(auth))

    def env(self, pid):
        path = self.home(pid) / ".env"
        lines = path.read_text().splitlines() if path.exists() else []
        return dict(line.split("=", 1) for line in lines if "=" in line)

    def config(self, pid):
        return YAML(typ="safe").load((self.home(pid) / "config.yaml").read_text())

    def pool(self, pid):
        path = self.home(pid) / "auth.json"
        return json.loads(path.read_text()).get("credential_pool", {}) if path.exists() else {}

    def files(self, pid):
        """The agent's three files, as they are now."""
        return {n: (self.home(pid) / n).read_bytes() for n in (".env", "auth.json", "config.yaml")
                if (self.home(pid) / n).exists()}

    def boot(self):
        """What ``hermes gateway run`` does: load Default's ``.env`` into the process, then make the runner."""
        load_hermes_dotenv(hermes_home=self.root)
        return GatewayRunner()

    def reboot(self, environment):
        os.environ.clear()
        os.environ.update(environment)
        launch_profile_policy._snapshot = None
        set_multiplex_active(False)
        return self.boot()

    def turn(self, pid, name=NAME):
        """What a reply by this agent is given, the three ways Hermes reads a key."""
        with _profile_runtime_scope(self.home(pid)):
            seen = [get_secret(name), get_env_value(name)]
            if name == NAME:
                seen.append(resolve_api_key_provider_credentials("deepseek")["api_key"] or None)
        assert len(set(seen)) == 1, f"Hermes' own readers disagree: {len(set(seen))} answers"
        return seen[0]

    def keys(self):
        return Keys(profiles=lambda: AGENTS, home_of=self.home, backend=HermesKeys(),
                    backups=self.root / "lekora-backups" / "keys")


@pytest.fixture
def hermes(tmp_path, monkeypatch):
    clear_env_passthrough()
    before = dict(os.environ)
    was_multiplex = is_multiplex_active()
    root = tmp_path / "hermes"
    monkeypatch.setattr(launch_profile_policy, "_snapshot", None)
    os.environ["HERMES_HOME"] = str(root)
    os.environ.pop(NAME, None)
    made = Hermes(root)
    for pid in AGENTS:
        made.write(pid, env={}, config={"model": {"provider": "deepseek", "default": "deepseek-chat"}})
    yield made
    os.environ.clear()
    os.environ.update(before)
    set_multiplex_active(was_multiplex)


def row(result, name=NAME):
    return next(k for k in result["keys"] if k["name"] == name)


# ---- what Hermes lists ---------------------------------------------------------------------------

def test_every_listed_name_is_one_hermes_writes(hermes):
    catalog = hermes.keys()._catalog()
    assert len(catalog) > 60
    for name in catalog:
        validate_env_var_name_for_write(name)
        require_env_writable(name, "set")
    groups = {n: i.group for n, i in catalog.items()}
    assert groups[NAME] == groups["OPENROUTER_API_KEY"] == groups["OPENAI_API_KEY"] == "models"
    assert groups["TELEGRAM_BOT_TOKEN"] == "chat_apps" and groups["EXA_API_KEY"] == "tools"
    assert groups["ELEVENLABS_API_KEY"] == "voice" and groups["NOTION_API_KEY"] == "skills"
    for never in ("API_SERVER_KEY", "GATEWAY_PROXY_KEY", "SUDO_PASSWORD", "TERMINAL_SSH_KEY", "WEBHOOK_SECRET",
                  "OPENAI_BASE_URL", "OLLAMA_BASE_URL", "TELEGRAM_ALLOWED_USERS", "HERMES_HOME", "PATH"):
        assert never not in catalog


def test_looking_changes_nothing(hermes):
    hermes.write("default", env={NAME: OLD, "HOME_SERVER_TOKEN": OTHER})
    hermes.boot()
    before = {pid: hermes.files(pid) for pid in AGENTS}
    got = hermes.keys().list()
    assert got["unreadable"] == []
    assert row(got)["agents"] == [{"profile_id": "default", "last4": "0000"}]
    assert row(got, "HOME_SERVER_TOKEN")["group"] == "own"
    assert {pid: hermes.files(pid) for pid in AGENTS} == before
    assert not (hermes.root / "lekora-backups").exists()
    assert OLD not in json.dumps(got) and OTHER not in json.dumps(got)


# ---- one agent at a time ---------------------------------------------------------------------------

@pytest.mark.parametrize("mine,theirs", [("scout", "default"), ("default", "scout")])
def test_one_agents_change_leaves_the_others_alone(hermes, mine, theirs):
    for pid in AGENTS:
        hermes.write(pid, env={NAME: OLD}, auth={"version": 1, "providers": {}, "credential_pool": {}},
                     config={"model": {"provider": "deepseek", "api_key": OLD}})
    hermes.boot()
    before = hermes.files(theirs)
    process = os.environ.get(NAME)
    keys = hermes.keys()

    assert keys.set(NAME, NEW, [mine])["changed"] == [mine]
    assert hermes.files(theirs) == before
    assert hermes.env(mine)[NAME] == NEW and hermes.config(mine)["model"]["api_key"] == NEW
    assert keys.remove(NAME, [mine])["removed"] == [mine]
    assert hermes.files(theirs) == before
    assert NAME not in hermes.env(mine) and "api_key" not in hermes.config(mine)["model"]
    assert os.environ.get(NAME) == process  # the running process's own environment is left alone
    assert not (hermes.root / "lekora-backups" / "keys" / theirs).exists()


def test_a_save_doesnt_hand_one_agents_key_to_another(hermes):
    hermes.write("default", env={NAME: OTHER})
    hermes.boot()
    keys = hermes.keys()
    keys.set(NAME, OTHER, ["default"])  # Default's sign-in list now names the key
    keys.set(NAME, NEW, ["scout"])
    assert OTHER.encode() not in b"".join(hermes.files("scout").values())
    assert NEW.encode() not in b"".join(hermes.files("default").values())
    assert hermes.turn("scout") == NEW and hermes.turn("default") == OTHER


# ---- the other copies -----------------------------------------------------------------------------

def test_remove_also_clears_the_copies_in_config_and_the_sign_in_store(hermes):
    manual = {"id": "kept01", "label": "typed in", "auth_type": "api_key", "priority": 0, "source": "manual",
              "access_token": OTHER}
    hermes.write("scout", env={NAME: OLD}, auth={"version": 1, "providers": {},
                                                 "credential_pool": {"deepseek": [manual]}},
                 config={"model": {"provider": "deepseek", "api_key": OLD},
                         "auxiliary": {"vision": {"api_key": OLD}},
                         "providers": {"mine": {"api": "http://127.0.0.1:9", "api_key": OLD}},
                         "custom_providers": [{"name": "c", "base_url": "http://127.0.0.1:9", "api_key": OTHER}]})
    hermes.boot()
    keys = hermes.keys()

    got = keys.set(NAME, NEW, ["scout"])
    config = hermes.config("scout")
    assert [config["model"]["api_key"], config["auxiliary"]["vision"]["api_key"],
            config["providers"]["mine"]["api_key"]] == [NEW] * 3
    assert config["custom_providers"][0]["api_key"] == OTHER  # a different key is not touched
    assert any(e["source"] == f"env:{NAME}" for e in hermes.pool("scout")["deepseek"])
    assert got["key"]["agents"] == [
        {"profile_id": "scout", "last4": "1111", "signed_in": True}]

    assert keys.remove(NAME, ["scout"])["removed"] == ["scout"]
    config = hermes.config("scout")
    assert "api_key" not in config["model"] and "api_key" not in config["auxiliary"]["vision"]
    assert "api_key" not in config["providers"]["mine"] and config["custom_providers"][0]["api_key"] == OTHER
    assert [e["source"] for e in hermes.pool("scout")["deepseek"]] == ["manual"]
    for name, content in hermes.files("scout").items():
        assert OLD.encode() not in content and NEW.encode() not in content, name

    keys.set(NAME, NEW, ["scout"])  # adding it again lifts Hermes' "don't pick this up" mark
    assert f"env:{NAME}" in [e["source"] for e in hermes.pool("scout")["deepseek"]]


# ---- the backups ---------------------------------------------------------------------------------

def test_the_three_files_are_copied_first_and_only_the_owner_reads_them(hermes):
    hermes.write("scout", env={NAME: OLD}, config={"model": {"api_key": OLD}},
                 auth={"version": 1, "providers": {}, "credential_pool": {}})
    hermes.boot()
    before = hermes.files("scout")
    assert set(before) == {".env", "auth.json", "config.yaml"}
    keys = hermes.keys()
    real, seen = keys._backend.save, []
    folder = hermes.root / "lekora-backups" / "keys" / "scout"

    def save(home, name, value):
        seen.append({p.name: {f.name: f.read_bytes() for f in p.iterdir()} for p in folder.iterdir()})
        real(home, name, value)
    keys._backend.save = save
    keys.set(NAME, NEW, ["scout"])

    assert len(seen[0]) == 2 and all(copy == before for copy in seen[0].values())
    assert hermes.files("scout") != before
    for path in [folder.parent, folder, *folder.rglob("*")]:
        assert stat.S_IMODE(path.stat().st_mode) == (0o700 if path.is_dir() else 0o600), path
    # Hermes' own read block covers the .env copy (and only that one, as the spec says).
    assert get_read_block_error(str(folder / "original" / ".env"))


def test_no_copy_no_change(hermes):
    hermes.write("default", env={NAME: OLD})
    hermes.write("scout", env={NAME: OLD})
    hermes.boot()
    (hermes.root / "lekora-backups" / "keys").mkdir(parents=True)
    (hermes.root / "lekora-backups" / "keys" / "scout").write_text("in the way")
    before = {pid: hermes.files(pid) for pid in AGENTS}
    with pytest.raises(KeyProblem) as err:
        hermes.keys().set(NAME, NEW, AGENTS)
    assert err.value.code == "KEYS_FAILED" and NEW not in err.value.reason
    assert {pid: hermes.files(pid) for pid in AGENTS} == before


def test_odd_characters_arrive_as_typed_and_print_nothing(hermes, capsys):
    hermes.boot()
    keys = hermes.keys()
    for value in ("not a real password", "nr#1 not=real", "nr'q\"uote\\back", "nr $HOME `x` ;|&", '"nr-quoted"'):
        assert keys.set("HOME_SERVER_PASSWORD", value, ["scout"])["failed"] == []
        assert hermes.turn("scout", "HOME_SERVER_PASSWORD") == value
    out = capsys.readouterr()
    assert "not=real" not in out.out + out.err


# ---- what the running gateway reads (the table in docs/keys.md) -----------------------------------

def test_the_gateway_boots_serving_every_agent_from_one_process(hermes):
    hermes.boot()
    assert is_multiplex_active()


def test_default_after_a_replace_and_a_remove(hermes):
    hermes.write("default", env={NAME: OLD})
    clean = dict(os.environ)
    hermes.boot()
    keys = hermes.keys()
    assert hermes.turn("default") == OLD

    replaced = keys.set(NAME, NEW, ["default"])
    assert hermes.turn("default") == NEW  # the next reply already has it
    assert os.environ[NAME] == OLD  # though the process was started with the old one
    assert replaced["restart"] == []

    removed = keys.remove(NAME, ["default"])
    assert hermes.turn("default") == OLD  # the one Hermes started with is still used
    assert removed["restart"] == ["default"]
    assert removed["key"]["agents"] == [
        {"profile_id": "default", "from": "outside"}]  # and the row says it is still there

    hermes.reboot(clean)
    assert hermes.turn("default") is None and row(keys.list())["agents"] == []


# Hermes 1.x gives an agent's commands that agent's own keys by itself.
GIVES_OWN = importlib.util.find_spec("terminal_backends") is not None


def command_is_given(hermes, pid, name):
    """What a terminal command run by this agent finds in its environment."""
    with _profile_runtime_scope(hermes.home(pid)):
        return _make_run_env({}).get(name)


def test_your_own_keys_reach_each_agents_commands_with_no_restart_and_nothing_written(hermes):
    own = "HOSTINGER_API_KEY"
    os.environ.pop(own, None)
    hermes.boot()
    keys = hermes.keys()
    settings = {pid: (hermes.home(pid) / "config.yaml").read_bytes() for pid in AGENTS}
    assert command_is_given(hermes, "default", own) is None

    got = keys.set(own, OLD, ["default"])  # added since Hermes started
    assert got["restart"] == [] and command_is_given(hermes, "default", own) == OLD
    assert command_is_given(hermes, "scout", own) is None  # it doesn't have it: not Default's either

    assert keys.set(own, NEW, ["scout"])["restart"] == []
    assert command_is_given(hermes, "scout", own) == NEW
    assert command_is_given(hermes, "default", own) == OLD  # each its own value

    assert keys.set(own, OTHER, ["default"])["restart"] == []  # replaced
    assert command_is_given(hermes, "default", own) == OTHER

    keys.remove(own, ["scout"])
    assert command_is_given(hermes, "scout", own) is None
    assert {pid: (hermes.home(pid) / "config.yaml").read_bytes() for pid in AGENTS} == settings


def test_a_password_managers_token_named_in_settings_is_never_a_key(hermes):
    named_one = "WORK_VAULT_TOKEN"
    hermes.write("scout", env={named_one: OLD, "BWS_ACCESS_TOKEN": OTHER})
    hermes.boot()
    keys = hermes.keys()
    assert named_one in [k["name"] for k in keys.list()["keys"]]
    settings = hermes.config("scout")
    settings["secrets"] = {"bitwarden": {"access_token_env": named_one}}
    hermes.write("scout", config=settings)
    listed = [k["name"] for k in keys.list()["keys"]]
    assert named_one not in listed and "BWS_ACCESS_TOKEN" not in listed
    keys.let_commands_use_own()
    for name in (named_one, "BWS_ACCESS_TOKEN"):
        assert command_is_given(hermes, "scout", name) is None  # nothing but Lekora's list could hand it over
        with pytest.raises(KeyProblem):
            keys.share(name, ["default"])


def test_your_own_keys_are_back_after_a_new_chat(hermes, caplog):
    own, by_hand = "HOSTINGER_API_KEY", "GARAGE_DOOR_API_KEY"
    os.environ.pop(own, None)
    os.environ.pop(by_hand, None)
    hermes.boot()
    keys = hermes.keys()
    keys.set(own, OLD, ["default"])
    keys.set(own, NEW, ["scout"])
    _reset_process_scoped_tool_state()  # what /new and /reset (and Lekora's New Chat) do
    assert command_is_given(hermes, "default", own) == (OLD if GIVES_OWN else None)
    keys.let_commands_use_own()  # the next look, a second later
    assert command_is_given(hermes, "default", own) == OLD
    assert command_is_given(hermes, "scout", own) == NEW

    hermes.write("scout", env={own: NEW, by_hand: OTHER, "TERMINAL_SSH_KEY": OTHER, "OPENAI_API_KEY": OTHER})
    with caplog.at_level(logging.DEBUG):
        keys.let_commands_use_own()  # added by hand: no save from the app needed
        assert command_is_given(hermes, "scout", by_hand) == OTHER
        for name in ("TERMINAL_SSH_KEY", "OPENAI_API_KEY"):
            by_hermes = OTHER if GIVES_OWN and name == "TERMINAL_SSH_KEY" else None  # Hermes 1.x, by itself
            assert command_is_given(hermes, "scout", name) == by_hermes
        caplog.clear()
        for _ in range(3):
            keys.let_commands_use_own()
    assert not [r for r in caplog.records if r.name.endswith(".env_passthrough")]  # quiet every second


def test_your_own_keys_are_registered_when_lekora_starts(hermes):
    own = "HOSTINGER_API_KEY"
    os.environ.pop(own, None)
    hermes.write("scout", env={own: OLD, NAME: OTHER})
    hermes.boot()
    assert command_is_given(hermes, "scout", own) == (OLD if GIVES_OWN else None)  # Hermes by itself
    assert command_is_given(hermes, "default", own) is None  # another agent's: never
    hermes.keys().let_commands_use_own()
    assert command_is_given(hermes, "scout", own) == OLD
    assert command_is_given(hermes, "scout", NAME) is None  # a model key stays held back


def test_a_default_key_of_your_own_removed_stays_until_a_restart(hermes):
    own = "HOSTINGER_API_KEY"
    hermes.write("default", env={own: OLD})
    clean = dict(os.environ)
    hermes.boot()
    keys = hermes.keys()
    keys.let_commands_use_own()
    assert command_is_given(hermes, "default", own) == OLD
    assert keys.remove(own, ["default"])["restart"] == ["default"]
    assert command_is_given(hermes, "default", own) == OLD  # Hermes started with it: as the app says
    hermes.reboot(clean)
    assert command_is_given(hermes, "default", own) is None


def test_one_agents_key_is_copied_to_another(hermes):
    own = "HOSTINGER_API_KEY"
    os.environ.pop(own, None)
    hermes.write("default", env={own: OLD})
    hermes.boot()
    keys = hermes.keys()
    before = hermes.files("default")
    got = keys.share(own, ["scout"])
    assert got["changed"] == ["scout"] and got["restart"] == [] and OLD not in json.dumps(got)
    assert hermes.files("default") == before and hermes.env("scout")[own] == OLD
    assert hermes.turn("scout", own) == command_is_given(hermes, "scout", own) == OLD


def test_another_agent_after_a_replace_and_a_remove(hermes):
    hermes.write("default", env={NAME: OTHER})
    hermes.write("scout", env={NAME: OLD})
    hermes.boot()
    keys = hermes.keys()
    assert hermes.turn("scout") == OLD
    assert keys.set(NAME, NEW, ["scout"])["restart"] == [] and hermes.turn("scout") == NEW
    assert keys.remove(NAME, ["scout"])["restart"] == [] and hermes.turn("scout") is None  # not Default's
    assert hermes.turn("default") == OTHER


def test_a_key_added_since_hermes_started_needs_no_restart(hermes):
    hermes.boot()
    keys = hermes.keys()
    assert keys.set(NAME, NEW, ["default"])["restart"] == [] and hermes.turn("default") == NEW
    assert keys.remove(NAME, ["default"])["restart"] == [] and hermes.turn("default") is None


def test_a_removed_key_still_held_is_said_even_if_the_process_dropped_it(hermes):
    """``/reload`` and the like can clear the process's environment while replies still get the key."""
    hermes.write("default", env={NAME: OLD})
    hermes.boot()
    hermes.turn("default")
    os.environ.pop(NAME)
    removed = hermes.keys().remove(NAME, ["default"])
    assert hermes.turn("default") == OLD and removed["restart"] == ["default"]


def test_a_gateway_that_serves_one_agent_only_needs_no_restart(hermes):
    """Hermes falls back to this when it can't serve every agent from one process."""
    hermes.write("default", env={NAME: OLD})
    load_hermes_dotenv(hermes_home=hermes.root)
    set_multiplex_active(False)
    keys = hermes.keys()
    assert keys.set(NAME, NEW, ["default"])["restart"] == [] and hermes.turn("default") == NEW
    assert keys.remove(NAME, ["default"])["restart"] == [] and hermes.turn("default") is None


def scouts_files(hermes, name, broken):
    hermes.write("scout", env={NAME: OLD}, config={"model": {"api_key": OLD}},
                 auth={"version": 1, "providers": {}, "credential_pool": {}})
    (hermes.home("scout") / name).write_text(broken)


BROKEN_CONFIG = f"model:\n  api_key: {OLD}\n   oops: [ {OLD}\n"


def test_a_settings_file_with_an_error_means_no_change(hermes):
    """Hermes would skip the copy there, say it saved, and the old key would win once the file was fixed."""
    hermes.boot()
    keys = hermes.keys()
    scouts_files(hermes, "config.yaml", BROKEN_CONFIG)
    before = hermes.files("scout")
    for call in (lambda: keys.set(NAME, NEW, ["scout"]), lambda: keys.remove(NAME, ["scout"])):
        with pytest.raises(KeyProblem) as err:
            call()
        assert err.value.reason == "scout: Its settings file has an error. Check the list."
        assert hermes.files("scout") == before
    got = keys.set(NAME, NEW, AGENTS)
    assert got["changed"] == ["default"] and [f["profile_id"] for f in got["failed"]] == ["scout"]
    assert hermes.files("scout") == before


@pytest.mark.parametrize("name,broken", [("config.yaml", BROKEN_CONFIG),
                                         ("auth.json", f'{{"credential_pool": {{"deepseek": "{OLD}"')])
def test_no_key_reaches_a_reply_or_lekora_s_log_over_broken_files(hermes, name, broken, caplog, capsys):
    import logging
    hermes.write("default", env={NAME: OLD})
    hermes.boot()
    scouts_files(hermes, name, broken)
    said = []
    with caplog.at_level(logging.DEBUG):
        keys = hermes.keys()
        for call in (lambda: keys.set(NAME, NEW, ["scout"]), keys.list, lambda: keys.remove(NAME, ["scout"])):
            try:
                said.append(json.dumps(call()))
            except KeyProblem as exc:
                said.append(exc.reason)
    printed = capsys.readouterr()
    logs = "".join(p.read_text(errors="replace") for p in hermes.root.rglob("*.log"))
    everything = "".join(said) + printed.out + printed.err + logs
    ours = [r.getMessage() for r in caplog.records if r.name.startswith("lekora")]
    for secret in (OLD, NEW):
        assert secret not in everything + "".join(ours)
    assert NEW not in caplog.text
    # The one thing that quotes a key: Hermes' own warning about a settings file it can't parse, which it
    # prints on every reply by that agent too.
    assert {r.name for r in caplog.records if OLD in r.getMessage()} <= {"tools.terminal_scope", "terminal_backends.terminal_scope"}
