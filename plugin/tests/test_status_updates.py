"""Status Updates: Hermes' notices tagged by group, and each chat's Minimal / All setting
(docs/status-updates.md). Samples are real texts from an owner's chats (Dec 2026)."""

import pytest

from lekora import notices, status_updates
from lekora.groups import Groups
from lekora.streaming import LiveReplies
from tests.test_gateway import PROFILES, env, gw, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain, hello_rev

BOARD, MEMORY, BUSY, LIFECYCLE, BACKGROUND, PROGRESS, IMPORTANT = (
    notices.BOARD, notices.MEMORY, notices.BUSY, notices.LIFECYCLE, notices.BACKGROUND, notices.PROGRESS,
    notices.IMPORTANT)

KANBAN_DONE = ("✔ [default] @ashlyn Kanban t_bc26c19f done — Audit howeitsdone.com — confirm site is current and "
               "healthy\nRead-only audit of howeitsdone.com is done. The site is up to date.")
KANBAN_TRIAGE = ("🛑 [default] @ashlyn Kanban t_b9ae9bfe routed to TRIAGE — needs a human decision (blocked 2x for "
                 "the same cause): Blocked on three decisions: (1) clear the cache")


@pytest.mark.parametrize("text,group", [
    # The task board (the Delegated card shows the same): hidden when Minimal
    (KANBAN_DONE, BOARD),
    ("✔ [default] @carl Kanban t_2eff9010 done — Research: own Tailscale exit node on the ProDesk", BOARD),
    ("⏸ [default] @ashlyn Kanban t_16bb5427 blocked: Cannot confirm a restore point. Jetpack Backup is active", BOARD),
    ("👀 [default] @ashlyn Kanban t_31974aaf ready for review — Cover letter fails on the portal\nRésumé fixed.", BOARD),
    ("🛑 [default] Kanban t_6fbcc9b2 review requested changes/BLOCK: Changes required before re-review: (1) PIN",
     BOARD),
    ("✖ [default] @ashlyn Kanban t_6108628d — its worker stopped unexpectedly; it will be retried automatically.",
     BOARD),
    ("🛑 [default] @diane Kanban t_6fbcc9b2 routed to TRIAGE — for orchestration attention (blocked 2x)", BOARD),
    ("⏱ Kanban t_1 ran past its 30-minute limit and was stopped; it will be retried automatically.", BOARD),
    ("🔄 [default] @bruce Kanban t_4e492862 → running", BOARD),
    # ... except what needs the user
    (KANBAN_TRIAGE, IMPORTANT),
    ("⛔ [default] @brenda Kanban t_453ab8bc is now blocked: it failed 3 times in a row (last: auth). Fix the "
     "cause, then `hermes kanban unblock t_453ab8bc`.", IMPORTANT),
    # Memory add-ons
    ("👁️ Hindsight — recalled 166 memories", MEMORY),
    # Busy
    ("⚡ Interrupting current task (2 min elapsed, iteration 13/90, running: terminal). I'll respond to your "
     "message shortly.", BUSY),
    ("↪ Redirected current run (iteration 8/90, running: browser_exec). I'll adjust using your correction.", BUSY),
    ("⏳ Compressing context (iteration 1/90) — your message is queued for when it finishes (use /stop to cancel "
     "everything).", BUSY),
    ("⚠️ Iteration budget exhausted (90/90) — asking model to summarise", BUSY),
    # Background tasks
    ("✅ Background task finished — `sleep 25; cat > /home/phillip/.hermes/cache/scratch/tw3.py` (10s)", BACKGROUND),
    ("🔄 Background task started: \"Summarize HN\"\nTask ID: bg_1\nYou can keep chatting", BACKGROUND),
    # Hermes itself
    ("⚠️ Hermes is restarting — your current task will be interrupted. Send any message after the restart and "
     "I'll try to resume where you left off.", LIFECYCLE),
    ("♻️ Gateway online — Hermes is back and ready.", LIFECYCLE),
    ("♻ Gateway restarted successfully. Your session continues.", LIFECYCLE),
    ("♻ Restarting gateway. If you aren't notified within 60 seconds, restart from the console with `hermes "
     "gateway restart`.", LIFECYCLE),
    ("🔄 **MCP Servers Reloaded**\n\n♻️ Reconnected: alltrails, cloudflare\n\n🔧 358 tool(s) available", LIFECYCLE),
    # Stray tool activity
    ("📄 Reading https://www.hostinger.com/coupons", PROGRESS),
    ("💻 Running for t in openscad freecad FreeCADCmd ...", PROGRESS),
    ("💻 Running uname -m + 8 commands\n💻 Running sudo -n apt-get update -qq + 3 commands\n"
     "📚 Reading skill lekora-tools", PROGRESS),
    ("🧠 Updating memory ~memory: \"omacron units are sy\"\n🧠 Updating memory +memory: \"Lekora chat files\"",
     PROGRESS),
    ("📚 Reading skill email-inbox-triage\n💻 Running date + 2 commands\n🐍 Running code import json\n"
     "👁 Looking at the image test\n🐍 Running code from hermes_tools import terminal imp... (×4)", PROGRESS),
    ("⚙ tool_call: \"Tool Search\"\n📋 kanban_list... (×2)\n📋 kanban_show... (×2)", PROGRESS),
    # Failures: always shown
    ("⚠️ Cron 'gmail-job-digest-to-portal-jobs' failed: Script exited with code 1 stderr: ERROR: Gmail-to-Jobs "
     "intake aborted (RefreshError).", IMPORTANT),
    ("❌ Background task failed — exit 1", IMPORTANT),
    ("❌ MCP reload failed: connection refused", IMPORTANT),
    ("⚠️ I seem to be stuck (no activity for 10 min). If nothing happens in the next 5 min I'll give up.", IMPORTANT),
    ("⏳ Another turn is still running on this session. To protect the transcript, this message was not "
     "processed.", IMPORTANT),
])
def test_hermes_notices_by_group(text, group):
    found = notices.describe(text)
    assert found is not None and found[1] == group


@pytest.mark.parametrize("text", [
    "Carl's on it — researching Cedar Park ramen now.",
    "✨ Session reset! Starting fresh.",               # the answer to the user's own /new
    "♻️ Recovered reply — the gateway restarted during delivery, so this may be a duplicate:\n\nHere's the plan.",
    "🔍 Searching now, back soon",
    "📖 Reading the docs now, back soon",
    "📖 Reading Phillip's notes now.",
    "💻 Running late - back in five",
    "✅ Done — the site is up to date.",
    "Sure — I'll check whether Kanban t_123 done — later",
    "I recalled 3 memories from our trip — want them?",
])
def test_agent_words_are_never_notices(text):
    assert notices.describe(text) is None


def test_only_important_shows_when_minimal():
    assert notices.HIDDEN_WHEN_MINIMAL == {BOARD, MEMORY, BUSY, LIFECYCLE, BACKGROUND, PROGRESS}


# ---- as Hermes sends them ------------------------------------------------------------

class Recording:
    def __init__(self):
        self.sent = []

    async def publish_message(self, profile_id, text, role="assistant", draft_id=None, notice=None):
        self.sent.append((role, notice))
        return len(self.sent)


async def test_board_pings_become_system_notices():
    gw = Recording()
    live = LiveReplies(lambda: gw)
    await live.send("assistant", KANBAN_DONE, expect_edits=False)
    await live.send("assistant", KANBAN_TRIAGE, expect_edits=False)
    await live.send("assistant", "📄 Reading https://www.callawaygolfpreowned.com/", expect_edits=False)
    await live.send("assistant", "All done — here's the summary.", expect_edits=False)
    assert gw.sent == [("system", BOARD), ("system", IMPORTANT), ("system", PROGRESS), ("assistant", None)]


class VoiceStub:
    """Voice mode on: records which messages would be spoken."""

    def __init__(self):
        self.begun = []

    async def begin(self, profile_id, key):
        self.begun.append(key)
        return "tts"

    async def reply_text(self, *args, **kwargs):
        pass


async def test_a_board_ping_is_never_spoken_or_a_reply(gw, store):  # noqa: F811
    gw.voice_replies = VoiceStub()
    heard = []
    gw.reply_listeners["assistant"] = [lambda text, final: heard.append(text)]
    live = LiveReplies(lambda: gw)
    seq = int(await live.send("assistant", KANBAN_DONE, expect_edits=False))
    saved = store.get_event(seq).payload
    assert saved["role"] == "system" and saved["notice"] == BOARD and "voicing" not in saved
    assert gw.voice_replies.begun == [] and heard == []
    await live.send("assistant", "Here's what I found.", expect_edits=False)
    assert len(gw.voice_replies.begun) == 1 and heard == ["Here's what I found."]


# ---- older saved messages ------------------------------------------------------------

def test_saved_notices_are_tagged_once(store):
    ping = store.append_event("assistant", "chat.message", {"role": "assistant", "text": KANBAN_DONE})
    recall = store.append_event("assistant", "chat.message", {"role": "system", "text": "👁️ Hindsight — recalled 3 memories"})
    said = store.append_event("assistant", "chat.message", {"role": "assistant", "text": "Ramen at 7?"})
    mine = store.append_event("assistant", "chat.message", {"role": "user", "text": "⏸ Kanban t_1 blocked: me"})
    command = store.append_event("assistant", "chat.message", {"role": "system", "text": "✨ Session reset!"})
    card = store.append_event("assistant", "chat.message", {"role": "assistant", "text": KANBAN_DONE,
                                                            "card": {"id": "c1"}})
    before = store.current_rev()
    assert status_updates.tag_saved(store) == 2
    p = store.get_event(ping)
    assert p.payload["role"] == "system" and p.payload["notice"] == BOARD and p.payload["was_role"] == "assistant"
    assert p.payload["text"] == KANBAN_DONE and p.rev > before, "phones holding it get it again"
    r = store.get_event(recall)
    assert r.payload["notice"] == MEMORY and "was_role" not in r.payload
    for seq in (said, mine, command, card):
        assert "notice" not in store.get_event(seq).payload
    assert {e.seq for e in store.messages_changed_since(before, 100)} == {ping, recall}
    assert status_updates.tag_saved(store) == 0, "only once"


# ---- the setting ---------------------------------------------------------------------

def test_setting_defaults_to_minimal_and_is_kept_per_chat(store):
    assert status_updates.get(store, "coder") == "minimal"
    status_updates.set_value(store, "coder", "all")
    assert status_updates.get(store, "coder") == "all" and status_updates.get(store, "assistant") == "minimal"
    with pytest.raises(status_updates.StatusUpdatesError):
        status_updates.set_value(store, "coder", "loud")
    store.delete_profile_events("coder")
    assert status_updates.get(store, "coder") == "minimal", "a deleted agent's setting goes with it"


async def phone(gw, store):  # noqa: F811
    device_id, tok = store.register_device("iPhone")
    ws = await hello_rev(gw, store, device_id, tok, since_rev=store.current_rev())
    return ws, await recv(ws)


async def test_over_the_connection(gw, store):  # noqa: F811
    groups = Groups(store, lambda: PROFILES, deliver=None, changed=gw.publish_groups_changed, user_name=lambda: "Sam")
    gw.groups = groups
    group = await groups.create("Trip", ["assistant", "coder"])
    key = groups.key(group["group_id"])
    ws, ack = await phone(gw, store)
    other, _ = await phone(gw, store)
    assert ack["data"]["status_updates"] == {"assistant": "minimal", "coder": "minimal", key: "minimal"}

    await ws.send(env(store, "status_updates.set", {"value": "all"}, profile_id="coder", msg_id="s1"))
    got = await recv(ws)
    assert got["type"] == "status_updates.set.result" and got["id"] == "s1" and got["data"] == {"value": "all"}
    changed = await recv(other)
    assert changed["type"] == "status_updates.changed" and changed["profile_id"] == "coder"
    await ws.send(env(store, "status_updates.set", {"value": "all"}, profile_id=key, msg_id="s2"))
    assert (await recv(ws))["data"] == {"value": "all"}
    await ws.send(env(store, "status_updates.set", {"value": "some"}, profile_id="coder", msg_id="s3"))
    assert (await recv(ws))["data"]["code"] == "INVALID_SETTING"
    await ws.send(env(store, "status_updates.set", {"value": "all"}, profile_id="nobody", msg_id="s4"))
    assert (await recv(ws))["data"]["code"] == "UNKNOWN_PROFILE"
    await drain(other)

    # A new phone gets every chat's setting; notices carry their group.
    third, ack = await phone(gw, store)
    assert ack["data"]["status_updates"] == {"assistant": "minimal", "coder": "all", key: "all"}
    await gw.publish_message("coder", KANBAN_DONE, role="system", notice=BOARD)
    message = await recv(third)
    assert message["data"]["role"] == "system" and message["data"]["notice"] == BOARD
    for w in (ws, other, third):
        await w.close()
