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
    from hermes_records import SessionDB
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
    from hermes_records import SessionDB, modern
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
        db = SessionDB(db_path=tmp_path / "state.db")
        if modern():
            r.persistence = db._store
        else:
            from hermes_state import AsyncSessionDB
            r._session_db = AsyncSessionDB(db)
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


def test_a_continued_chat_keeps_its_history_over_hermes_records(tmp_path, monkeypatch):
    """Continue Here (owner, 2026-12-24): Hermes' own switch makes the conversation Lekora's."""
    from hermes_records import SessionDB
    from lekora.store import Store
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    store = Store(tmp_path / "lekora.db")
    chats = ChatSessions(store, lambda p, n: {}, lambda p: "s_desk", records=records(tmp_path),
                         profiles=lambda: [{"profile_id": "default"}])
    db = SessionDB(db_path=tmp_path / "state.db")
    db.record_gateway_session_peer("s_desk", source="lekora", user_id="lekora-owner", session_key="k", chat_id="default",
                                   chat_type="dm", include_compression_ancestors=True)
    db.close()
    store.append_event("default", "chat.message", {"role": "assistant", "text": "Resumed session", "session": "s_desk"})
    chat = chats.find("default", "s_desk")
    assert chat["source"] == "lekora", "Hermes relabelled it"
    events, others = chats.history("default", chat)
    assert [e.payload["text"] for e in events] == ["Resumed session"]
    assert [(m["text"], m["from_app"]) for m in others] == [
        ("find tee times near the lake on saturday", "Desktop"), ("Three tee times before 10am at Lakeside.", "Desktop")]
    store.append_event("default", "chat.message", {"role": "user", "text": "hello from the phone", "session": "s_lk"})
    assert chats.history("default", chats.find("default", "s_lk"))[1] == [], "a chat begun in Lekora: nothing extra"
    store.close()


def test_messages_saved_again_by_hermes_own_shortening_stay_lekoras(tmp_path, monkeypatch):
    """Owner, 2026-12-26: Hermes' own in-place compaction saves the recent messages again, without the
    platform's message id. They're still Lekora's, and known by the message they repeat."""
    from hermes_records import SessionDB
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    db = SessionDB(db_path=tmp_path / "state.db")
    before = db.get_messages("s_lk")
    tail = max(m["id"] for m in before)
    # What the compressor hands back: the same messages, with their time and identity, no platform id.
    carried = [{k: m[k] for k in ("role", "content", "timestamp", "message_uid") if m.get(k) is not None}
               for m in before]
    db.archive_and_compact("s_lk", [{"role": "user", "content": "[summary of earlier turns]",
                                     "_compressed_summary": True}, *carried], tail_count=len(carried))
    db.close()
    rows = records(tmp_path).after("default", "s_lk", tail)
    copies = [r for r in rows if not r["internal"]]
    assert [r["text"] for r in copies] == ["hello from the phone", "Hi there."]
    assert [r["first"] for r in copies] == [m["id"] for m in before]
    assert copies[0]["gateway"] is True
    shown = records(tmp_path).transcript("default", "s_lk")
    assert [r["gateway"] for r in shown if r["text"] == "hello from the phone"] == [True]


# ---- deleting a chat and the other orders (owner, 2026-12-23) -------------------------------------

def test_hermes_own_delete_removes_a_chat_and_refuses_one_with_a_turn_running(tmp_path, monkeypatch):
    """Hermes' own delete (the dashboard's: whole chain, delegate runs, transcript files) through the
    plugin's records; a conversation an active turn lease holds is refused and survives."""
    import sqlite3

    from hermes_records import SessionDB
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    tidied = []
    r = HermesRecords(lambda profile_id: tmp_path, deleted=lambda p, s: tidied.append((p, s)))
    assert r.transcript("default", "s_desk"), "there to begin with"

    assert r.delete("default", "s_desk") == "deleted"
    assert r.get("default", "s_desk") is None and r.transcript("default", "s_desk") == []
    with sqlite3.connect(tmp_path / "state.db") as raw:
        assert raw.execute("SELECT COUNT(*) FROM messages WHERE session_id = 's_desk'").fetchone()[0] == 0
        assert raw.execute("SELECT COUNT(*) FROM sessions WHERE id = 's_desk'").fetchone()[0] == 0
    assert tidied == [("default", "s_desk")], "the gateway drops its routes for it"
    assert r.delete("default", "s_desk") == "missing"

    db = SessionDB(db_path=tmp_path / "state.db")
    holder = f"pid={os.getpid()}:turn=lekora-test"
    assert db.try_acquire_session_turn_lease("s_lk", holder, ttl_seconds=300.0) is True
    try:
        assert r.delete("default", "s_lk") == "active", "Hermes refuses while a turn holds it"
        assert r.get("default", "s_lk") is not None and r.transcript("default", "s_lk")
    finally:
        db.release_session_turn_lease("s_lk", holder)
    assert r.delete("default", "s_lk") == "deleted"
    db.close()
    r.close()


def test_most_messages_and_highest_cost_over_hermes_records(tmp_path, monkeypatch):
    import sqlite3
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    with sqlite3.connect(tmp_path / "state.db") as raw:  # what Hermes' own token accounting stores
        raw.execute("UPDATE sessions SET estimated_cost_usd = 0.42 WHERE id = 's_lk'")
        raw.execute("UPDATE sessions SET estimated_cost_usd = 0.1, actual_cost_usd = 0.2 WHERE id = 's_desk'")
    r = records(tmp_path)
    rows, more = r.ranked("default", include_automated=False, sort="messages", limit=10)
    assert [(x["session_id"], x["messages"]) for x in rows] == [("s_lk", 2), ("s_desk", 2)] and more is False, \
        "same count: the newer first"
    rows, _ = r.ranked("default", include_automated=False, sort="cost", limit=10)
    assert [(x["session_id"], x["cost"]) for x in rows] == [("s_lk", 0.42), ("s_desk", 0.2)], \
        "the provider's own figure when there is one"
    rows, more = r.ranked("default", include_automated=False, sort="cost", limit=1, offset=1)
    assert [x["session_id"] for x in rows] == ["s_desk"] and more is False
    assert r.get("default", "s_lk")["cost"] == 0.42
    r.close()


def test_a_chat_closed_later_is_not_missed_between_two_pages(tmp_path, monkeypatch):
    """Hermes lists by the last message; a chat closed long after its last one used to be dropped at a page's end."""
    import sqlite3
    from hermes_records import SessionDB
    from lekora.store import Store
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    now = time.time()
    db = SessionDB(db_path=tmp_path / "state.db")
    for i in range(12):
        db.create_session(f"s{i:02}", source="desktop")
        db.append_message(f"s{i:02}", "user", f"message {i}", timestamp=now - 10_000 - i * 100)
    db.close()
    with sqlite3.connect(tmp_path / "state.db") as raw:
        raw.execute("UPDATE sessions SET started_at = ?", (now - 90_000,))
        for sid in ("s04", "s05", "s09"):  # around the end of a page of five
            raw.execute("UPDATE sessions SET ended_at = ?, end_reason = 'user_exit' WHERE id = ?", (now, sid))
    store = Store(tmp_path / "lekora.db")
    chats = ChatSessions(store, lambda p, n: {}, lambda p: None, records=records(tmp_path),
                         profiles=lambda: [{"profile_id": "default"}])
    for size in (1, 4, 5, 6):
        got, before = [], None
        while True:
            page = chats.list("default", before=before, limit=size)
            got += page["chats"]
            if not page["more"]:
                break
            before = page["chats"][-1]["last_at"]
        assert [c["session_id"] for c in got] == [f"s{i:02}" for i in range(12)], f"pages of {size}"
    assert got[5]["last_at"] == pytest.approx(now - 10_500, abs=1), "its last message, not when it was closed"
    assert records(tmp_path).get("default", "s05")["last_at"] == pytest.approx(now - 10_500, abs=1), "alone too"
    store.close()


# ---- renaming a chat (owner, 2026-12-24) ----------------------------------------------------------

def test_hermes_own_rename_with_its_rules(tmp_path, monkeypatch):
    """Hermes' own title setter (its /title's) through the plugin: a user title the desktop app and
    every list show, never overwritten by Hermes' automatic titles; its length and uniqueness rules
    turned into plain sentences; a name of only invisible characters refused, nothing cleared."""
    from hermes_records import SessionDB
    from lekora.chat_sessions import ChatError
    from lekora.store import Store
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    r = records(tmp_path)
    store = Store(tmp_path / "lekora.db")
    chats = ChatSessions(store, lambda p, n: {}, lambda p: "s_lk", records=r,
                         profiles=lambda: [{"profile_id": "default"}])

    async def rename(sid, title):
        return await chats.rename("default", chats.find("default", sid), title)

    got = asyncio.run(rename("s_lk", "  Phone\u200b   hello\n"))
    assert got == {"session_id": "s_lk", "title": "Phone hello"}, "cleaned by Hermes' own sanitize_title"
    db = SessionDB(db_path=tmp_path / "state.db")
    assert db.get_session_title("s_lk") == "Phone hello"
    assert db.get_session_title_source("s_lk") == "user", "as /title writes it"
    db.set_auto_title("s_lk", "Some generated title", source="llm")
    assert db.get_session_title("s_lk") == "Phone hello", "Hermes' auto-titler never overwrites it"
    db.close()
    assert r.get("default", "s_lk")["title"] == "Phone hello"
    assert chats.find("default", "s_lk")["title"] == "Phone hello"

    with pytest.raises(ChatError) as refused:
        asyncio.run(rename("s_desk", "Phone hello"))
    assert refused.value.code == "INVALID_TITLE"
    assert refused.value.reason == "Another chat is already called “Phone hello”. Pick a different name."
    with pytest.raises(ChatError) as refused:
        asyncio.run(rename("s_desk", "y" * 101))
    assert refused.value.reason == "That name is too long (101 characters). Keep it to 100 characters or fewer."
    with pytest.raises(ChatError) as refused:
        asyncio.run(rename("s_desk", "\u200b\u200d"))
    assert refused.value.reason == "Give the chat a name."
    assert r.get("default", "s_desk")["title"] == "Golf weekend", "every refusal left it alone"

    assert r.rename("default", "nope", "x")[0] == "missing"
    store.close()
    r.close()


def test_rename_goes_through_the_gateways_own_session_store(tmp_path, monkeypatch):
    """Inside the running Hermes the rename uses the gateway's own SessionDB for the agent (one writer)."""
    from hermes_records import SessionDB
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    owner = SessionDB(db_path=tmp_path / "state.db")
    asked = []
    r = HermesRecords(lambda profile_id: tmp_path, writer=lambda p: asked.append(p) or owner)
    assert r.rename("default", "s_desk", "Lake golf") == ("renamed", "Lake golf", "Golf weekend")
    assert asked == ["default"] and owner.get_session_title("s_desk") == "Lake golf"
    assert r.get("default", "s_desk")["title"] == "Lake golf", "the read-only side sees it"
    owner.close()
    r.close()


def test_an_agents_other_chats_and_one_opened_from_another_app(tmp_path, monkeypatch):
    """Several chats per agent (docs/multiple-chats.md): each chat's conversations are the agent's own, a
    group's aren't, and a desktop one that Hermes' switch_session moved to a chat still says where it began."""
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    seed(tmp_path)
    from hermes_records import SessionDB
    main = "agent:main:lekora:dm:default"
    other, group = f"{main}.c-{'a' * 32}", "agent:main:lekora:dm:g.x.default"
    db = SessionDB(db_path=tmp_path / "state.db")
    for sid, key in (("s_other", other), ("s_group", group)):
        db.create_session(sid, source="lekora")
        db.record_gateway_session_peer(sid, source="lekora", session_key=key)
        db.append_message(sid, "user", "hello there", platform_message_id=sid)
    # What switch_session records when a past conversation becomes a chat (chat.open).
    db.record_gateway_session_peer("s_desk", source="lekora", session_key=f"{main}.c-{'b' * 32}")
    db.close()
    r = HermesRecords(lambda profile_id: tmp_path, lekora_key=lambda profile_id: main)
    mine = {row["session_id"] for row in r.list("default", include_automated=False, limit=10) if not row.get("skip")}
    assert mine == {"s_desk", "s_lk", "s_other"}
    assert r.get("default", "s_group") is None
    desk = r.get("default", "s_desk")
    assert desk["source"] == "lekora" and desk["origin"] == "desktop"
    r.close()
