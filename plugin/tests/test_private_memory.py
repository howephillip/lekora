"""Private chats read an agent's memory and write nothing (lekora/private_memory.py).

The first half uses a fake Hermes and always runs. The second runs the real memory plugins inside a
real Hermes against a local server that records every request; it needs:

- pytest run with a Python that has Hermes installed (`pip install -e <hermes source>`), plus
  `hindsight-client`, `hindsight-embed` and `supermemory`;
- LEKORA_MEMORY_PLUGINS: a folder holding copies of the plugins from their own repositories, named
  `<name>-<version>` (`hindsight-1.2.2`, `supermemory-2.0.0`, `mem0-1.3.0`, ...);
- LEKORA_SUPERMEMORY_1X: a folder holding the `supermemory` library 3.x (for the plugin's 1.0.1),
  installed with `pip install --target`.
"""

import hashlib
import json
import logging
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import threading
import time
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

from lekora import private_memory as pm

PLUGIN_ROOT = Path(__file__).resolve().parents[1]
SECRET = "zzpeonyring"
QUERY = f"what are her favourite flowers for the {SECRET} surprise"
FACT = "Her favourite flowers are peonies"


# -- fake Hermes -------------------------------------------------------------

class FakeHermes:
    def __init__(self, provider_name="", directory=None, provider=None, notes_text="", config_error=None):
        self.provider_name, self.directory, self.provider = provider_name, directory, provider
        self.notes_text, self.config_error = notes_text, config_error
        self.loaded = 0

    @contextmanager
    def scope(self, home):
        yield

    def config(self, home):
        if self.config_error:
            raise self.config_error
        return {"memory": {"provider": self.provider_name}} if self.provider_name else {}

    def notes(self, home, config):
        return self.notes_text

    def find_provider_dir(self, name):
        return self.directory

    def load_provider(self, name):
        self.loaded += 1
        return self.provider

    def profile_name(self):
        return "ted"


@pytest.fixture
def home(tmp_path):
    path = tmp_path / "profile"
    path.mkdir()
    return path


def fake_plugin(tmp_path, version="1.2.2", code="x = 1\n"):
    directory = tmp_path / "plugin"
    directory.mkdir(exist_ok=True)
    (directory / "plugin.yaml").write_text(f"name: hindsight\nversion: {version}\n")
    for name in ("__init__.py", "embedded.py", "settings.py"):
        (directory / name).write_text(code)
    return directory


@pytest.mark.parametrize("name", ["", "builtin", "none"])
def test_an_agent_with_only_its_notes_loses_nothing(home, name):
    hermes = FakeHermes(name, notes_text="likes peonies")
    assert pm.status(home, hermes=hermes) == ("", True, pm.status(home, hermes=hermes).lost)
    assert pm.notes(home, hermes=hermes) == "likes peonies"
    assert pm.recall(home, QUERY, hermes=hermes) == ""
    assert hermes.loaded == 0


@pytest.mark.parametrize("name", ["byterover", "something-new"])
def test_an_unchecked_plugin_is_never_loaded(home, tmp_path, name):
    hermes = FakeHermes(name, directory=fake_plugin(tmp_path))
    got = pm.status(home, hermes=hermes)
    assert (got.provider, got.readable) == (name, False)
    assert "memory notes" in got.lost and "won't recall" in got.lost
    assert pm.recall(home, QUERY, hermes=hermes) == ""
    assert hermes.loaded == 0


@pytest.mark.parametrize("name", ["honcho", "retaindb", "openviking", "holographic"])
def test_a_copy_that_differs_from_the_checked_one_is_never_loaded(home, tmp_path, name):
    hermes = FakeHermes(name, directory=fake_plugin(tmp_path, max(pm.CHECKED[name])))
    got = pm.status(home, hermes=hermes)
    assert (got.provider, got.readable) == (name, False) and "isn't one we've checked" in got.lost
    assert "memory notes" in got.lost and "won't recall" in got.lost
    assert pm.recall(home, QUERY, hermes=hermes) == ""
    assert hermes.loaded == 0


def test_byterover_says_why(home):
    assert "separate program" in pm.status(home, hermes=FakeHermes("byterover")).lost


@pytest.mark.parametrize("version,code", [("9.9.9", "x = 1\n"), ("1.2.2", "x = 2  # changed\n")])
def test_another_version_or_changed_code_is_never_loaded(home, tmp_path, version, code):
    hermes = FakeHermes("hindsight", directory=fake_plugin(tmp_path, version, code))
    got = pm.status(home, hermes=hermes)
    assert not got.readable and "isn't one we've checked" in got.lost
    assert pm.recall(home, QUERY, hermes=hermes) == ""
    assert hermes.loaded == 0


def test_code_loaded_from_somewhere_else_is_refused(home, tmp_path, monkeypatch):
    directory = fake_plugin(tmp_path)
    digest = hashlib.sha256(b"x = 1\n").hexdigest()
    monkeypatch.setitem(pm.CHECKED["hindsight"], "1.2.2", {"__init__.py": digest})
    hermes = FakeHermes("hindsight", directory=directory, provider=object())   # not from that folder
    got = pm.status(home, hermes=hermes)
    assert not got.readable and "stop it saving" in got.lost
    assert pm.recall(home, QUERY, hermes=hermes) == ""


def test_windows_line_ends_count_as_the_same_code(tmp_path):
    (tmp_path / "a.py").write_bytes(b"x = 1\r\n")
    (tmp_path / "b.py").write_bytes(b"x = 1\n")
    assert pm._fingerprint(tmp_path / "a.py") == pm._fingerprint(tmp_path / "b.py")


def test_a_failure_says_nothing_about_the_question(home, caplog):
    caplog.set_level(logging.DEBUG)
    hermes = FakeHermes(config_error=ValueError(f"bad input: {QUERY}"))
    assert pm.recall(home, QUERY, hermes=hermes) == ""
    assert pm.notes(home, hermes=hermes) == ""
    assert not pm.status(home, hermes=hermes).readable
    assert SECRET not in caplog.text and "ValueError" in caplog.text


def test_a_hung_plugin_gives_up(home):
    class Slow(FakeHermes):
        def config(self, home):
            time.sleep(1)
            return {}
    assert pm.recall(home, QUERY, hermes=Slow(), timeout=0.05) == ""
    assert not pm.status(home, hermes=Slow(), timeout=0.05).readable


def test_a_missing_profile_folder_is_not_created(tmp_path):
    gone = tmp_path / "gone"
    assert pm.recall(gone, QUERY, hermes=FakeHermes()) == "" and pm.notes(gone, hermes=FakeHermes()) == ""
    assert not gone.exists()


def test_writers_are_switched_off_on_one_instance_only():
    class Provider:
        def sync_turn(self):
            return "saved"
    one, other = Provider(), Provider()
    pm._switch_off(one, "sync_turn", "not_there")
    assert one.sync_turn() is None and other.sync_turn() == "saved"
    assert not hasattr(one, "not_there")


@pytest.mark.parametrize("call", [lambda r: r.post("/api/v1/sessions", {}), lambda r: r.post("/api/v1/search/search", {}),
                                  lambda r: r.get("/api/v1/sessions/x"), lambda r: r.delete("/api/v1/fs")])
def test_the_openviking_reader_can_only_look(call):
    class Client:
        _conn_snapshot, _user = (), "default"

        def get(self, *args):
            raise AssertionError("reached the server")

        post = delete = get
    with pytest.raises(AttributeError):
        call(pm._OpenVikingReader(Client()))


def test_a_database_opened_to_look_cannot_be_written(tmp_path):
    path = tmp_path / "a b#?.db"   # a folder name must not be read as part of the address
    with sqlite3.connect(path) as made:
        made.execute("CREATE TABLE facts (content TEXT)")
    made.close()
    before = _snapshot(tmp_path)
    connection = pm._read_only_database(path)
    with pytest.raises(sqlite3.OperationalError):
        connection.execute("INSERT INTO facts VALUES ('x')")
    connection.execute("PRAGMA query_only = OFF")   # even then the file itself is open to read only
    with pytest.raises(sqlite3.OperationalError):
        connection.execute("INSERT INTO facts VALUES ('x')")
    connection.close()
    assert _snapshot(tmp_path) == before


def test_a_narrowed_connection_has_only_the_search():
    class Client:
        def arecall(self):
            return "found"

        def aretain(self):
            return "saved"
    narrow = pm._Only(Client(), "arecall")
    assert narrow.arecall() == "found"
    with pytest.raises(AttributeError):
        narrow.aretain()


# -- real Hermes, real plugins ------------------------------------------------

PLUGINS = Path(os.environ["LEKORA_MEMORY_PLUGINS"]) if os.environ.get("LEKORA_MEMORY_PLUGINS") else None
HINDSIGHT = ["1.2.2", "1.2.3", "1.2.4", "2.0.0", "2.1.3"]


def plugin_source(name, version):
    if PLUGINS is None:
        pytest.skip("LEKORA_MEMORY_PLUGINS not set")
    pytest.importorskip("plugins.memory", reason="Hermes is not installed for this Python")
    folder = PLUGINS / f"{name}-{version}"
    if not (folder / "plugin.yaml").is_file():
        pytest.skip(f"no copy of {name} {version}")
    return folder


class Server:
    """Records every request. Answers searches with one fact; `fail` echoes the request in an error."""

    def __init__(self):
        self.requests: list[tuple[str, str, str]] = []
        self.keys: list[str] = []
        self.fail = False
        self.decay: object = False   # Mem0's "Memory Decay" project setting
        server = self

        class Handler(BaseHTTPRequestHandler):
            def _answer(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
                server.requests.append((self.command, self.path, body))
                server.keys.append(self.headers.get("Authorization") or "")
                code, kind = 200, "application/json"
                route = self.path.split("?")[0]
                if server.fail:
                    code, out = 422, json.dumps({"detail": [{"msg": "bad", "input": body}]})
                elif route == "/v1/memory/search":   # RetainDB
                    out = json.dumps({"results": [{"content": FACT}]})
                elif route.startswith("/v1/memory/profile/"):
                    out = json.dumps({"memories": [{"content": "She loves gardening"}]})
                elif route.startswith("/v3/workspaces/") and route.endswith("/card"):   # Honcho
                    out = json.dumps({"peer_card": ["She loves gardening"]})
                elif route.startswith("/v3/workspaces/") and route.endswith("/representation"):
                    out = json.dumps({"representation": FACT})
                elif route == "/api/v1/system/status":   # OpenViking
                    out = json.dumps({"status": "ok", "result": {"user": "default"}})
                elif route == "/api/v1/content/read":
                    out = json.dumps({"status": "ok", "result": "She loves gardening"})
                elif route == "/api/v1/fs/ls":
                    out = json.dumps({"status": "ok", "result": []})
                elif route == "/api/v1/search/find":
                    out = json.dumps({"status": "ok", "result": {"memories": [
                        {"uri": "viking://user/default/memories/flowers.md", "abstract": FACT, "score": 0.9,
                         "level": 1}]}})
                elif route == "/v1/ping/":   # Mem0 online
                    out = json.dumps({"status": "ok", "org_id": "org-1", "project_id": "proj-1"})
                elif route == "/api/v1/orgs/organizations/org-1/projects/proj-1/":
                    out = json.dumps({} if server.decay is None else {"decay": server.decay})
                elif route == "/v3/memories/search/":
                    out = json.dumps({"results": [{"id": "1", "memory": FACT}]})
                elif route == "/v4/profile":   # Supermemory 1.0.1
                    out = json.dumps({"profile": {"static": ["She loves gardening"], "dynamic": []},
                                      "searchResults": {"results": [{"memory": FACT, "similarity": 0.9}]}})
                elif self.path.endswith("/memories/recall"):
                    out = json.dumps({"results": [{"id": "1", "text": FACT, "type": "observation"}]})
                elif self.path.endswith("/memories"):
                    out = json.dumps({"success": True, "bank_id": "ted", "items_count": 1, "async": False})
                elif self.path == "/health":
                    out = json.dumps({"status": "healthy", "database": "connected"})
                elif self.path.endswith("/version"):
                    out = json.dumps({"api_version": "0.10.0"})
                elif "profile" in self.path:
                    out, kind = "- She loves gardening\n", "text/markdown"
                elif "search" in self.path:
                    out = json.dumps({"results": [{"id": "m1", "memory": FACT, "similarity": 0.9}], "total": 1,
                                      "timing": 1})
                else:
                    out = "{}"
                self.send_response(code)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(out.encode())))
                self.end_headers()
                self.wfile.write(out.encode())

            do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _answer

            def log_message(self, *args):
                pass

        self.http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.http.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        threading.Thread(target=self.http.serve_forever, daemon=True).start()


@pytest.fixture
def server():
    s = Server()
    yield s
    s.http.shutdown()
    s.http.server_close()


class World:
    """A throwaway computer: a home folder, Hermes in it, and one named agent."""

    def __init__(self, tmp_path):
        self.home = tmp_path / "home"
        self.root = self.home / ".hermes"
        self.profile = self.root / "profiles" / "ted"
        (self.profile / "memories").mkdir(parents=True)
        (self.root / "config.yaml").write_text("model: test\n")
        (self.profile / "memories" / "MEMORY.md").write_text("The anniversary is in June\n§\nShe is called Sam")
        (self.profile / "memories" / "USER.md").write_text("Prefers short answers")

    def use(self, name, version):
        shutil.copytree(plugin_source(name, version), self.profile / "plugins" / name,
                        ignore=shutil.ignore_patterns("tests", "__pycache__"))
        (self.profile / "config.yaml").write_text(f"memory:\n  provider: {name}\n")

    def write(self, relative, data, base=None):
        path = (base or self.profile) / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data if isinstance(data, str) else json.dumps(data))
        return path

    def snapshot(self):
        return _snapshot(self.home)

    def run(self, script, *args, env_more=None):
        env = {"PATH": os.environ.get("PATH", ""), "HOME": str(self.home), "HERMES_HOME": str(self.root),
               "PYTHONDONTWRITEBYTECODE": "1", "LANG": "en_US.UTF-8", **(env_more or {})}
        done = subprocess.run([sys.executable, "-c", script, str(PLUGIN_ROOT), str(self.profile), *args],
                              env=env, cwd=self.home.parent, capture_output=True, text=True, timeout=180)
        assert done.returncode == 0, done.stderr[-4000:]
        out = json.loads(done.stdout.split("@@", 1)[1])
        out["logs"] = done.stderr
        return out


def _snapshot(folder):
    seen = {}
    for path in sorted(folder.rglob("*")):
        if "__pycache__" in path.parts:
            continue
        key = str(path.relative_to(folder))
        if path.is_file():
            seen[key] = [hashlib.sha256(path.read_bytes()).hexdigest(), path.stat().st_mtime_ns]
        else:
            seen[key] = "folder"
    return seen


# Everything the gateway would already have loaded is imported before the "before" picture.
_PREAMBLE = """
import hashlib, json, logging, sys
from pathlib import Path
logging.basicConfig(level=logging.DEBUG, stream=sys.stderr)
sys.path.append(sys.argv[1])
import gateway.run, plugins.memory, tools.memory_tool
from lekora import private_memory as pm
profile = Path(sys.argv[2])
""" + "import os\n" + """
def snapshot():
    folder, seen = Path(os.environ["HOME"]), {}
    for path in sorted(folder.rglob("*")):
        if "__pycache__" in path.parts:
            continue
        key = str(path.relative_to(folder))
        seen[key] = ([hashlib.sha256(path.read_bytes()).hexdigest(), path.stat().st_mtime_ns]
                     if path.is_file() else "folder")
    return seen
"""

_READ = _PREAMBLE + """
pm._MEM0_ONLINE = os.environ.get("TEST_MEM0_ONLINE", pm._MEM0_ONLINE)
before = snapshot()
out = {"before": before, "status": pm.status(profile), "notes": pm.notes(profile),
       "recall": pm.recall(profile, sys.argv[3]), "after": snapshot()}
print("@@" + json.dumps(out))
"""


# An agent someone has chatted with already has the folders Hermes sets up on first use.
_USED_BEFORE = _PREAMBLE + """
with pm.Hermes().scope(profile):
    from hermes_cli.config import load_config
    load_config()
print("@@{}")
"""


def read(world, **env):
    """Status, notes and recall as a private chat does them, then the process ends (so anything left
    to be saved on the way out would be). Nothing on the computer may have changed."""
    world.run(_USED_BEFORE, env_more=env)
    out = world.run(_READ, QUERY, env_more=env)
    assert out["after"] == out["before"], "something was written"
    assert world.snapshot() == out["before"], "something was written as the process ended"
    assert all(SECRET.encode() not in p.read_bytes() for p in world.home.rglob("*") if p.is_file())
    assert SECRET not in out["logs"], "the question reached the log"
    assert "peonyring" not in out["logs"]
    return out


def assert_notes(out):
    assert "She is called Sam" in out["notes"] and "Prefers short answers" in out["notes"]


@pytest.fixture
def world(tmp_path):
    return World(tmp_path)


def use_hindsight(world, version, server, **config):
    world.use("hindsight", version)
    world.write("hindsight/config.json", {"mode": "cloud", "apiKey": "test-key", "api_url": server.url,
                                          "bank_id": "ted", **config})
    # Saves an earlier chat couldn't send: from 2.0.0, starting up the ordinary way sends and removes them.
    world.write("hindsight/unsent-retains/1-aaaa.json", [{
        "item": {"content": "left over"}, "bank_ids": ["ted"], "retain_async": False, "operation_ids": {"ted": "op-1"}}])


def recalls(server):
    return [(m, p) for m, p, _ in server.requests if m == "POST" and p.endswith("/memories/recall")]


@pytest.mark.parametrize("version", HINDSIGHT)
def test_hindsight_only_searches(world, server, version):
    use_hindsight(world, version, server, recall_additional_banks=["family"], retain_every_n_turns=3)
    out = read(world)
    assert out["status"][:2] == ["hindsight", True]
    assert FACT in out["recall"]
    assert_notes(out)
    assert len(server.requests) == len(recalls(server)) == 2, server.requests
    assert sorted(p.split("/banks/")[1].split("/")[0] for _, p in recalls(server)) == ["family", "ted"]
    assert all(SECRET in body for _, _, body in server.requests)


@pytest.mark.parametrize("version", ["1.2.2", "2.1.3"])
@pytest.mark.parametrize("config", [{"memory_mode": "tools"}, {"auto_recall": False},
                                    {"recall_prefetch_method": "reflect"}, {"thoughts": True}])
def test_hindsight_searches_whatever_its_settings(world, server, version, config):
    use_hindsight(world, version, server, **config)
    assert FACT in read(world)["recall"]
    assert len(server.requests) == len(recalls(server)) == 1, server.requests


@pytest.mark.parametrize("version", ["1.2.2", "2.1.3"])
def test_hindsight_errors_that_repeat_the_question_are_not_logged(world, server, version):
    use_hindsight(world, version, server, recall_additional_banks=["family"])
    server.fail = True
    out = read(world)
    assert out["recall"] == "" and server.requests
    assert_notes(out)


def test_hindsight_with_a_memory_per_chat_is_not_searched(world, server):
    use_hindsight(world, "1.2.2", server, bank_id_template="chat-{session}")
    out = read(world)
    assert out["status"][1] is False and "every chat" in out["status"][2]
    assert out["recall"] == "" and server.requests == []


def embedded(world, port):
    world.write("hindsight/config.json", {"mode": "local_embedded", "profile": "hermes", "bank_id": "ted",
                                          "llm_provider": "openai", "llmApiKey": "test-key"})
    world.write(".hindsight/profiles/hermes.env", f"HINDSIGHT_API_PORT={port}\n", base=world.home)


@pytest.mark.parametrize("version", ["1.2.2", "1.2.4", "2.1.3"])
def test_hindsight_local_server_that_is_running_is_searched(world, server, version):
    pytest.importorskip("hindsight_embed")
    world.use("hindsight", version)
    embedded(world, server.port)
    out = read(world)
    assert out["status"][1] is True and FACT in out["recall"]
    assert [p for m, p, _ in server.requests if m != "GET"] == [recalls(server)[0][1]]
    assert {p for m, p, _ in server.requests if m == "GET"} <= {"/health", "/version"}


@pytest.mark.parametrize("version", ["1.2.2", "2.1.3"])
def test_hindsight_local_server_that_is_stopped_is_not_started(world, version):
    pytest.importorskip("hindsight_embed")
    world.use("hindsight", version)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    embedded(world, port)
    out = read(world)
    assert out["status"][1] is False and "isn't running" in out["status"][2]
    assert out["recall"] == ""
    assert_notes(out)


_ORDINARY = _PREAMBLE + """
from hermes_constants import get_hermes_home
with pm.Hermes().scope(profile):
    provider = pm.Hermes().load_provider("hindsight")
    provider.initialize("ordinary", hermes_home=str(profile), platform="lekora", agent_context="primary")
    provider.sync_turn("remember this", "done")
    import time
    time.sleep(3)   # saves go out on a background thread
    provider.shutdown()
print("@@" + json.dumps({}))
"""


@pytest.mark.parametrize("version", ["1.2.2", "2.0.0"])
def test_the_same_setup_does_save_when_used_normally(world, server, version):
    """So the empty request lists above mean something."""
    use_hindsight(world, version, server)
    world.run(_ORDINARY)
    saves = [body for m, p, body in server.requests if m == "POST" and p.endswith("/memories")]
    assert any("remember this" in body for body in saves)
    # From 2.0.0, starting the ordinary way also sends the planted leftover: a private chat must not.
    assert any("left over" in body for body in saves) == (version == "2.0.0")


def use_supermemory(world, server):
    pytest.importorskip("supermemory")
    world.use("supermemory", "2.0.0")
    world.write(".env", "SUPERMEMORY_API_KEY=test-key\n")
    world.write("supermemory/config.json", {"base_url": server.url, "memory_scope": "shared"})


def test_supermemory_only_searches(world, server):
    use_supermemory(world, server)
    out = read(world)
    assert out["status"][:2] == ["supermemory", True]
    assert FACT in out["recall"] and "gardening" in out["recall"]
    assert_notes(out)
    paths = [p for _, p, _ in server.requests]
    assert paths and all("search" in p or "profile" in p for p in paths), server.requests


def test_supermemory_errors_are_not_logged(world, server):
    use_supermemory(world, server)
    server.fail = True
    assert read(world)["recall"] == ""


def test_supermemory_with_settings_still_to_convert_is_left_alone(world, server):
    pytest.importorskip("supermemory")
    world.use("supermemory", "2.0.0")
    world.write(".env", "SUPERMEMORY_API_KEY=test-key\n")
    world.write("supermemory.json", {"base_url": server.url})
    out = read(world)
    assert out["status"][1] is False and out["recall"] == "" and server.requests == []


def test_mem0_on_your_own_server_only_searches(world, server):
    world.use("mem0", "1.3.0")
    world.write("mem0.json", {"host": server.url, "api_key": "test-key"})
    out = read(world)
    assert out["status"][:2] == ["mem0", True] and FACT in out["recall"]
    assert_notes(out)
    assert [(m, p) for m, p, _ in server.requests] == [("POST", "/search")]


def test_mem0_errors_are_not_logged(world, server):
    world.use("mem0", "1.3.0")
    world.write("mem0.json", {"host": server.url, "api_key": "test-key"})
    server.fail = True
    assert read(world)["recall"] == ""


def test_mem0_run_inside_hermes_is_not_opened(world, server):
    world.use("mem0", "1.3.0")
    world.write("mem0.json", {"mode": "oss", "oss": {"vector_store": {"provider": "qdrant"}}})
    out = read(world)
    assert out["status"][1] is False and out["recall"] == "" and server.requests == []
    assert_notes(out)


def test_an_agent_with_only_notes_reads_them_for_real(world, server):
    pytest.importorskip("plugins.memory", reason="Hermes is not installed for this Python")
    (world.profile / "config.yaml").write_text("model: test\n")
    out = read(world)
    assert out["status"][:2] == ["", True] and out["recall"] == ""
    assert_notes(out)


def test_notes_switched_off_stay_out(world):
    pytest.importorskip("plugins.memory", reason="Hermes is not installed for this Python")
    (world.profile / "config.yaml").write_text("memory:\n  user_profile_enabled: false\n")
    out = read(world)
    assert "She is called Sam" in out["notes"] and "Prefers short answers" not in out["notes"]


# -- Mem0's online service --------------------------------------------------

def use_mem0_online(world):
    world.use("mem0", "1.3.0")
    world.write("mem0.json", {"mode": "platform", "api_key": "test-key"})


def test_mem0_online_is_only_searched(world, server):
    use_mem0_online(world)
    out = read(world, TEST_MEM0_ONLINE=server.url)
    assert out["status"][:2] == ["mem0", True], out["status"]
    assert FACT in out["recall"]
    assert_notes(out)
    # The decay setting is asked before every search.
    assert [(m, p.split("?")[0]) for m, p, _ in server.requests] == 2 * [
        ("GET", "/v1/ping/"), ("GET", "/api/v1/orgs/organizations/org-1/projects/proj-1/")
    ] + [("POST", "/v3/memories/search/")]
    assert json.loads(server.requests[-1][2])["filters"] == {"user_id": "lekora-owner"}


@pytest.mark.parametrize("decay,why", [(True, "Memory Decay"), (None, "couldn't be asked")])
def test_mem0_online_that_would_record_the_search_is_not_searched(world, server, decay, why):
    use_mem0_online(world)
    server.decay = decay
    out = read(world, TEST_MEM0_ONLINE=server.url)
    assert out["status"][1] is False and why in out["status"][2]
    assert out["recall"] == "" and not [r for r in server.requests if r[0] != "GET"]
    assert_notes(out)


def test_mem0_online_errors_are_not_logged(world, server):
    use_mem0_online(world)
    server.fail = True
    assert read(world, TEST_MEM0_ONLINE=server.url)["recall"] == ""


# -- Supermemory 1.0.1 (the version Hermes' catalog installs) ----------------

def old_supermemory(world, server):
    folder = os.environ.get("LEKORA_SUPERMEMORY_1X")
    if not folder:
        pytest.skip("LEKORA_SUPERMEMORY_1X not set")
    world.use("supermemory", "1.0.1")
    world.write(".env", "SUPERMEMORY_API_KEY=test-key\n")
    world.write("supermemory.json", {"base_url": server.url})
    return {"PYTHONPATH": folder}


def test_supermemory_1_0_1_only_searches(world, server):
    env = old_supermemory(world, server)
    out = read(world, **env)
    assert out["status"][:2] == ["supermemory", True], out["status"]
    assert "gardening" in out["recall"] and FACT in out["recall"]
    assert [(m, p) for m, p, _ in server.requests] == [("POST", "/v4/profile")]


def test_supermemory_1_0_1_errors_are_not_logged(world, server):
    env = old_supermemory(world, server)
    server.fail = True
    assert read(world, **env)["recall"] == ""


# -- RetainDB ----------------------------------------------------------------

def use_retaindb(world, server, version):
    world.use("retaindb", version)
    world.write(".env", f"RETAINDB_API_KEY=test-key\nRETAINDB_BASE_URL={server.url}\n")
    world.write("SOUL.md", "I am Ted")
    # A save an earlier chat couldn't send: starting the ordinary way sends it.
    with sqlite3.connect(world.profile / "retaindb_queue.db") as queue:
        queue.execute("CREATE TABLE pending (id INTEGER PRIMARY KEY AUTOINCREMENT, user_id TEXT, session_id TEXT, "
                      "messages_json TEXT, created_at TEXT, last_error TEXT)")
        queue.execute("INSERT INTO pending (user_id, session_id, messages_json, created_at) VALUES "
                      "('u', 's', '[{\"content\": \"left over\"}]', 'then')")
    queue.close()


RETAINDB = pytest.mark.parametrize("version", sorted(pm.CHECKED["retaindb"]))


@RETAINDB
def test_retaindb_only_searches(world, server, version):
    use_retaindb(world, server, version)
    out = read(world)
    assert out["status"][:2] == ["retaindb", True], out["status"]
    assert FACT in out["recall"] and "gardening" in out["recall"]
    assert_notes(out)
    assert [(m, p.split("?")[0]) for m, p, _ in server.requests] == [
        ("POST", "/v1/memory/search"), ("GET", "/v1/memory/profile/lekora-owner")]
    assert json.loads(server.requests[0][2])["project"] == "hermes-ted"


@RETAINDB
def test_retaindb_errors_are_not_logged(world, server, version):
    use_retaindb(world, server, version)
    server.fail = True
    out = read(world)
    assert out["recall"] == "" and server.requests
    assert_notes(out)


_ORDINARY_RETAINDB = _PREAMBLE + """
with pm.Hermes().scope(profile):
    provider = pm.Hermes().load_provider("retaindb")
    provider.initialize("ordinary", hermes_home=str(profile), platform="lekora", user_id="lekora-owner")
    import time
    time.sleep(3)
    provider.shutdown()
print("@@{}")
"""


@RETAINDB
def test_retaindb_started_normally_does_send(world, server, version):
    """So the short request list above means something."""
    use_retaindb(world, server, version)
    world.run(_ORDINARY_RETAINDB)
    bodies = " ".join(body for _, _, body in server.requests)
    assert "left over" in bodies and "I am Ted" in bodies


# -- Honcho ------------------------------------------------------------------

HONCHO = pytest.mark.parametrize("version", sorted(pm.CHECKED["honcho"]))


def use_honcho(world, server, version, **more):
    world.use("honcho", version)
    world.write("honcho.json", {"baseUrl": server.url + "/v3", "apiKey": "test-key", "workspace": "house",
                                "peerName": "sam", "enabled": True, **more})


@HONCHO
def test_honcho_only_reads_what_it_knows(world, server, version):
    use_honcho(world, server, version)
    out = read(world)
    assert out["status"][:2] == ["honcho", True], out["status"]
    assert FACT in out["recall"] and "gardening" in out["recall"]
    assert_notes(out)
    (card, about) = server.requests
    # Whose view a normal chat reads: the agent's view of the person, or (1.3) the person's own.
    if version == "1.0.0":
        peer, query, body = "hermes_ted", "?target=lekora-owner", {"target": "lekora-owner", "search_query": QUERY}
    else:
        peer, query, body = "lekora-owner", "", {"search_query": QUERY}
    assert card[:2] == ("GET", f"/v3/workspaces/house/peers/{peer}/card{query}"), card
    assert about[:2] == ("POST", f"/v3/workspaces/house/peers/{peer}/representation")
    assert json.loads(about[2]) == body
    assert set(server.keys) == {"Bearer test-key"}


@HONCHO
def test_honcho_pinned_to_one_name_reads_that_person(world, server, version):
    use_honcho(world, server, version, pinPeerName=True, observationMode="unified")
    read(world)
    path = server.requests[0][1]
    assert path.endswith("/card?target=sam") if version == "1.0.0" else path.endswith("/peers/sam/card")


@HONCHO
def test_honcho_with_a_lapsed_sign_in_is_left_alone(world, server, version):
    signed_in = {"apiKey": "hch-at-old", "workspace": "house", "oauth": {"refreshToken": "r", "expiresAt": 1}}
    use_honcho(world, server, version, hosts={"hermes_ted": signed_in, "hermes.ted": signed_in})
    out = read(world)
    assert out["status"][1] is False and "sign-in" in out["status"][2]
    assert out["recall"] == "" and server.requests == []


@HONCHO
def test_honcho_errors_are_not_logged(world, server, version):
    use_honcho(world, server, version)
    server.fail = True
    out = read(world)
    assert out["recall"] == "" and server.requests
    assert_notes(out)


# -- OpenViking --------------------------------------------------------------

OPENVIKING = pytest.mark.parametrize("version", sorted(pm.CHECKED["openviking"]))


def use_openviking(world, url, version, **env):
    world.use("openviking", version)
    (world.profile / "config.yaml").write_text(f"memory:\n  provider: openviking\n  openviking:\n    endpoint: {url}\n")
    world.write(".env", "OPENVIKING_API_KEY=test-key\n" + "".join(f"{k}={v}\n" for k, v in env.items()))


@OPENVIKING
@pytest.mark.parametrize("scope", ["shared", "peer"])
def test_openviking_only_looks(world, server, scope, version):
    use_openviking(world, server.url, version, OPENVIKING_RECALL_SCOPE=scope)
    out = read(world)
    assert out["status"][:2] == ["openviking", True], out["status"]
    assert FACT in out["recall"] and "gardening" in out["recall"]
    assert_notes(out)
    seen = {(m, p.split("?")[0]) for m, p, _ in server.requests}
    looks = {("GET", "/api/v1/system/status"), ("GET", "/api/v1/content/read"), ("POST", "/api/v1/search/find")}
    if version == "2.1.1":
        looks.add(("GET", "/api/v1/fs/ls"))
    assert seen == looks, seen
    search = [json.loads(body) for _, p, body in server.requests if p == "/api/v1/search/find"]
    assert len(search) == 1 and "session_id" not in search[0]
    assert ("target_uri" in search[0]) == (scope == "peer")


@OPENVIKING
def test_openviking_set_up_on_this_computer_is_read_from_its_files(world, server, version):
    use_openviking(world, "http://unused.invalid", version)
    (world.profile / "config.yaml").write_text("memory:\n  provider: openviking\n  openviking:\n    deployment: quick_local\n")
    saved = world.write("openviking/ovcli.conf", {"url": server.url, "api_key": "test-key", "root_api_key": "test-key"})
    saved.chmod(0o644)   # the plugin's own reading would reset this
    out = read(world)
    assert out["status"][1] is True and FACT in out["recall"], out["status"]
    assert saved.stat().st_mode & 0o777 == 0o644


@OPENVIKING
def test_openviking_local_server_that_is_stopped_is_not_started(world, version):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    use_openviking(world, f"http://127.0.0.1:{port}", version)
    out = read(world)
    assert out["status"][1] is False and "isn't running" in out["status"][2]
    assert out["recall"] == ""
    assert_notes(out)


@OPENVIKING
def test_openviking_errors_are_not_logged(world, server, version):
    use_openviking(world, server.url, version)
    server.fail = True
    out = read(world)
    assert out["recall"] == "" and server.requests
    assert_notes(out)


# -- Holographic -------------------------------------------------------------

_SAVE_FACT = _PREAMBLE + """
with pm.Hermes().scope(profile):
    provider = pm.Hermes().load_provider("holographic")
    provider.initialize("earlier", hermes_home=str(profile), platform="lekora", user_id="lekora-owner",
                        chat_id="ted", chat_type="dm", agent_context="primary")
    print(provider.handle_tool_call("fact_store", {"action": "add", "content": sys.argv[3]}), file=sys.stderr)
    if sys.argv[4] == "recall":
        assert "peonies" in provider.prefetch("what are her favourite flowers")
    provider.shutdown()
print("@@{}")
"""


HOLOGRAPHIC = pytest.mark.parametrize("version", sorted(pm.CHECKED["holographic"]))


def use_holographic(world, version, **config):
    world.use("holographic", version)
    if config:
        with (world.profile / "config.yaml").open("a") as file:
            file.write("plugins:\n  hermes-memory-store:\n" + "".join(f"    {k}: {v}\n" for k, v in config.items()))


def stored_counts(path):
    connection = sqlite3.connect(path)
    try:
        return [row[0] for row in connection.execute("SELECT retrieval_count FROM facts")]
    finally:
        connection.close()


@HOLOGRAPHIC
def test_holographic_is_searched_and_its_file_unchanged(world, server, version):
    use_holographic(world, version)
    world.run(_SAVE_FACT, FACT, "no")
    database = world.profile / "memory_store.db"
    assert stored_counts(database) == [0]
    out = read(world)
    assert out["status"][:2] == ["holographic", True], out["status"]
    assert FACT in out["recall"]
    assert_notes(out)
    assert stored_counts(database) == [0]


@HOLOGRAPHIC
def test_holographic_used_normally_does_count_the_recall(world, version):
    """So the unchanged file above means something."""
    use_holographic(world, version)
    world.run(_SAVE_FACT, FACT, "recall")
    assert stored_counts(world.profile / "memory_store.db") == [1]


_WHILE_IN_USE = _PREAMBLE + """
with pm.Hermes().scope(profile):
    live = pm.Hermes().load_provider("holographic")
    live.initialize("live", hermes_home=str(profile), platform="lekora", user_id="lekora-owner", agent_context="primary")
    live.handle_tool_call("fact_store", {"action": "add", "content": sys.argv[3]})
def files():
    return {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
            for p in profile.glob("memory_store.db*") if not p.name.endswith("-shm")}
before = files()
out = {"recall": pm.recall(profile, "what are her favourite flowers"), "before": before, "after": files()}
with pm.Hermes().scope(profile):
    out["live"] = live.handle_tool_call("fact_store", {"action": "add", "content": "The car is blue"})
    live.shutdown()
print("@@" + json.dumps(out))
"""


@HOLOGRAPHIC
def test_holographic_in_use_by_a_normal_chat_is_read_alongside_it(world, version):
    use_holographic(world, version)
    out = world.run(_WHILE_IN_USE, FACT)
    assert FACT in out["recall"]   # including what hasn't been folded into the main file yet
    assert out["after"] == out["before"]
    assert "error" not in out["live"]


@HOLOGRAPHIC
def test_holographic_kept_per_person_reads_that_persons(world, version):
    use_holographic(world, version, scope="user")
    world.run(_SAVE_FACT, FACT, "no")
    assert not (world.profile / "memory_store.db").exists()
    assert FACT in read(world)["recall"]


@HOLOGRAPHIC
def test_holographic_kept_per_chat_is_not_searched(world, version):
    use_holographic(world, version, scope="chat")
    out = read(world)
    assert out["status"][1] is False and "every chat" in out["status"][2] and out["recall"] == ""


@HOLOGRAPHIC
def test_holographic_with_nothing_saved_creates_nothing(world, version):
    use_holographic(world, version)
    out = read(world)
    assert out["status"][1] is True and out["recall"] == ""
    assert not list(world.profile.glob("memory_store.db*"))


@HOLOGRAPHIC
def test_holographic_from_before_its_last_update_is_not_touched(world, version):
    use_holographic(world, version)
    with sqlite3.connect(world.profile / "memory_store.db") as old:
        old.execute("CREATE TABLE facts (fact_id INTEGER PRIMARY KEY, content TEXT)")
    old.close()
    out = read(world)
    assert out["status"][1] is False and "needs updating" in out["status"][2] and out["recall"] == ""
