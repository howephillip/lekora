"""Chats everywhere against the real Hermes (docs/continuity.md), in throwaway Hermes homes:
its session store read read-only, the admin setting read back by Hermes' own permission code,
and Hermes' own /resume access check for a chat from another app."""

import asyncio
import os
import time

import pytest

pytest.importorskip("hermes_state")
pytest.importorskip("gateway.slash_access")
# Hermes' launcher (imported lazily when Hermes writes a message) would otherwise prepare a whole runtime
# for each throwaway HERMES_HOME below and restart this process. Its own switch turns that off.
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from lekora.chat_sessions import ChatSessions  # noqa: E402
from lekora.continuity import ContinuitySetting  # noqa: E402
from lekora.hermes_chats import HermesRecords  # noqa: E402
from lekora.routing_config import RoutingConfig, hermes_read, hermes_write  # noqa: E402

CONFIG = """# my Hermes settings
model:
  default: some/model
platforms:
  lekora:
    enabled: true
    extra:
      allow_admin_from:
        - someone-else
  telegram:
    enabled: false
"""


@pytest.fixture(autouse=True)
def lekora_platform():
    """Lekora registered as Hermes' plugin platform, as Hermes does when it loads the plugin."""
    from gateway.platform_registry import PlatformEntry, platform_registry
    from lekora import hermes_adapter

    class Ctx:
        def __getattr__(self, name):
            return lambda *a, **k: None

        def register_platform(self, name, label, adapter_factory, check_fn, validate_config=None,
                              required_env=None, install_hint="", **kw):
            platform_registry.register(PlatformEntry(
                name=name, label=label, adapter_factory=adapter_factory, check_fn=check_fn,
                validate_config=validate_config, required_env=required_env or [], install_hint=install_hint,
                source="plugin", plugin_name="lekora", **kw))
    hermes_adapter.register(Ctx())


def seed(home):
    """Conversations as Hermes itself writes them."""
    from hermes_state import SessionDB
    db = SessionDB(db_path=home / "state.db")
    now = time.time()
    db.create_session("s_desk", source="desktop")
    db.set_session_title("s_desk", "Golf weekend") if hasattr(db, "set_session_title") else None
    db.append_message("s_desk", "user", "find tee times near the lake on saturday", timestamp=now - 300)
    db.append_message("s_desk", "assistant", "", tool_calls=[{"id": "c1", "type": "function", "function": {
        "name": "web_search", "arguments": "{\"q\": \"zebracorn golf\"}"}}], timestamp=now - 299)
    db.append_message("s_desk", "tool", "{\"results\": \"zebracorn\"}", tool_call_id="c1", timestamp=now - 298)
    db.append_message("s_desk", "assistant", "Three tee times before 10am at Lakeside.", timestamp=now - 290)
    db.create_session("s_cron", source="cron")
    db.append_message("s_cron", "assistant", "morning brief: lake weather is dry", timestamp=now - 200)
    db.create_session("s_lk", source="lekora")
    db.append_message("s_lk", "user", "hello from the phone", platform_message_id="AAAA-1", timestamp=now - 100)
    db.append_message("s_lk", "assistant", "Hi there.", timestamp=now - 99)
    db.close()


def records(home):
    return HermesRecords(lambda profile_id: home)


def test_reading_every_apps_chats_from_hermes_own_store(tmp_path, monkeypatch):
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    r = records(tmp_path)
    rows = r.list("default", include_automated=False, limit=10)
    by_id = {row["session_id"]: row for row in rows}
    assert set(by_id) == {"s_desk", "s_lk"}, "cron runs filtered out in Hermes' own query"
    desk = by_id["s_desk"]
    assert desk["source"] == "desktop" and desk["messages"] == 2, "user and agent words only (no tool steps)"
    assert desk["preview"] == "Three tee times before 10am at Lakeside." and desk["active"] is False
    assert [row["session_id"] for row in rows] == ["s_lk", "s_desk"], "newest first"
    assert "s_cron" in {row["session_id"] for row in r.list("default", include_automated=True, limit=10)}

    hits = r.search("default", "tee times", include_automated=False, limit=10)
    assert [h["session_id"] for h in hits] == ["s_desk"] and "tee times" in hits[0]["match"]
    assert r.search("default", "zebracorn", include_automated=False, limit=10) == [], "tool calls aren't anyone's words"
    assert r.search("default", "lake weather", include_automated=False, limit=10) == []
    assert [h["session_id"] for h in r.search("default", "lake weather", include_automated=True, limit=10)] == ["s_cron"]

    words = r.transcript("default", "s_desk")
    assert [(m["role"], m["text"]) for m in words] == [("user", "find tee times near the lake on saturday"),
                                                       ("assistant", "Three tee times before 10am at Lakeside.")]
    assert r.get("default", "s_desk")["source"] == "desktop" and r.get("default", "nope") is None

    tail = r.tail("default", "s_lk")
    later = r.after("default", "s_lk", 0)
    assert [m["gateway"] for m in later] == [True, False], "Lekora's message carries its platform id"
    assert tail == later[-1]["id"]
    r.close()


def test_the_store_is_only_read(tmp_path, monkeypatch):
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    before = (tmp_path / "state.db").read_bytes()
    r = records(tmp_path)
    r.list("default", include_automated=True, limit=50)
    r.search("default", "tee", include_automated=True, limit=5)
    r.transcript("default", "s_desk")
    r.close()
    assert (tmp_path / "state.db").read_bytes() == before


def _lekora_source(user="lekora-owner"):
    from gateway.config import Platform
    from gateway.session import SessionSource
    return SessionSource(platform=Platform("lekora"), chat_id="default", chat_name="default",
                         chat_type="dm", user_id=user)


def _allow(home, config=CONFIG):
    path = home / "config.yaml"
    if not path.exists():
        path.write_text(config)
    setting = ContinuitySetting(lambda: path, read=hermes_read, write=hermes_write,
                                backup=RoutingConfig(home / "lekora-backups" / "config").backup)
    assert setting.allowed() is False
    result = setting.allow()
    assert setting.allowed() is True
    return path, result


def test_the_admin_setting_is_read_back_by_hermes_as_admin(tmp_path, monkeypatch):
    from gateway.config import load_gateway_config
    from gateway.slash_access import policy_for_runner_source, policy_for_source
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    path, result = _allow(tmp_path)
    text = path.read_text()
    assert "# my Hermes settings" in text and "some/model" in text, "Hermes' writer keeps the rest"
    assert (tmp_path / "lekora-backups" / "config" / "default" / "config.yaml.original").read_text() == CONFIG
    config = load_gateway_config()
    policy = policy_for_source(config, _lekora_source())
    assert policy.enabled and policy.is_admin("lekora-owner") and policy.is_admin("someone-else")
    assert not policy.is_admin("stranger")
    assert policy_for_source(config, _lekora_source()).can_run("lekora-owner", "model"), "every command still runs"

    class Runner:
        pass
    runner = Runner()
    runner.config = config
    assert policy_for_runner_source(runner, _lekora_source()).is_admin("lekora-owner")
    assert "allow_admin_from" in result["changed"]


def test_hermes_resume_check_allows_a_desktop_chat_once_admin(tmp_path, monkeypatch):
    from hermes_state import AsyncSessionDB, SessionDB
    from gateway.config import load_gateway_config
    from gateway.slash_commands_session import GatewaySessionCommandsMixin
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    (tmp_path / "config.yaml").write_text("model:\n  default: some/model\n")  # no admin list: Hermes' default

    class Store:
        def lookup_by_session_id(self, session_id):
            return None

    class Runner(GatewaySessionCommandsMixin):
        """Just enough of Hermes' gateway runner for its own /resume access check."""

    def runner():
        r = Runner()
        r.config = load_gateway_config()
        r.session_store = Store()
        r._session_db = AsyncSessionDB(SessionDB(db_path=tmp_path / "state.db"))
        return r

    async def allowed(r, target):
        return await r._resume_target_allowed(_lekora_source(), target, allow_override=True)

    before = runner()
    assert asyncio.run(allowed(before, "s_desk")) is False, "Hermes refuses another app's chat by default"
    _allow(tmp_path)
    after = runner()
    assert asyncio.run(allowed(after, "s_desk")) is True, "/resume --all now allowed for lekora-owner"
    assert asyncio.run(after._resume_target_allowed(_lekora_source(), "s_desk", allow_override=False)) is False, \
        "plain /resume still guarded"


def test_refreshing_the_running_gateway_without_a_restart(tmp_path, monkeypatch):
    from gateway.config import Platform, load_gateway_config
    from gateway.slash_access import policy_for_runner_source
    from lekora.hermes_adapter import LekoraAdapter
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    (tmp_path / "config.yaml").write_text(CONFIG)

    class Runner:
        pass
    runner = Runner()
    runner.config = load_gateway_config()  # loaded at start, before the setting
    assert not policy_for_runner_source(runner, _lekora_source()).is_admin("lekora-owner")
    _allow(tmp_path)

    class Adapter:
        gateway_runner = runner
        config = None

        def _profile_home(self, profile_id):
            return tmp_path
    assert LekoraAdapter._refresh_continuity(Adapter()) is True
    assert policy_for_runner_source(runner, _lekora_source()).is_admin("lekora-owner")
    assert runner.config.platforms[Platform("lekora")].extra["allow_admin_from"] == ["someone-else", "lekora-owner"]


def test_chat_sessions_over_hermes_records(tmp_path, monkeypatch):
    """The plugin's lists and search over Hermes' real records (the wiring the adapter uses)."""
    from lekora.store import Store
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    store = Store(tmp_path / "lekora.db")
    chats = ChatSessions(store, lambda p, n: {}, lambda p: "s_lk", records=records(tmp_path),
                         profiles=lambda: [{"profile_id": "default"}])
    over = chats.overview()["agents"][0]
    assert over["latest"]["session_id"] == "s_lk" and over["latest"]["current"] is True
    assert [c["source_label"] for c in over["recent"]] == ["Desktop"]
    found = chats.search("tee times")["results"]
    assert [c["session_id"] for c in found] == ["s_desk"] and found[0]["match"]
    store.close()
