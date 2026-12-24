"""Deleting a chat and sorting All Chats (docs/continuity.md, protocol §30), against a stand-in Hermes."""

import json

import pytest

from lekora.chat_sessions import ChatSessions
from tests.test_continuity import T, FakeHermes, made_up, setting
from tests.test_files import ask, fgw, file_store, phone  # noqa: F401  (fixtures)
from tests.test_gateway import PROFILES, recv


class NewChatHermes(FakeHermes):
    """The stand-in, plus Hermes' /new: the Lekora chat moves to a fresh conversation."""

    async def command(self, profile, text):
        await super().command(profile, text)
        if text == "/new":
            fresh = f"s_new{len(self.sent)}"
            self.records.add(profile, fresh, "lekora", None, [], started_at=T)
            self.records.current_ids[profile] = fresh


def setup(fgw, store, tmp_path, records=None):  # noqa: F811
    records = records or made_up()
    hermes = NewChatHermes(records, store)
    cont, _ = setting(tmp_path)
    backups = tmp_path / "hermes-home" / "lekora-backups" / "chats"
    fgw.chats = ChatSessions(store, records.lekora_sessions, records.current, send_command=hermes.command,
                             records=records, profiles=lambda: PROFILES, continuity=cont, backups=backups)
    fgw.chats.resume_wait = 1.5
    store.session_tagger = fgw.chats.current
    return records, hermes, backups


# ---- deleting ---------------------------------------------------------------------------------

async def test_delete_keeps_a_copy_removes_it_everywhere_and_tells_other_phones(fgw, store, tmp_path):  # noqa: F811
    records, hermes, backups = setup(fgw, store, tmp_path)
    # Lekora saved a message of the desktop chat (after Continue Here, say), and one of another chat.
    store.append_event("coder", "chat.message", {"role": "user", "text": "and on sunday?", "session": "s_desk"})
    store.append_event("coder", "chat.message", {"role": "user", "text": "find concert tickets", "session": "s_lekora"})
    ws = await phone(fgw, store)
    other = await phone(fgw, store)

    got = await ask(ws, store, "chat.delete", {"session_id": "s_desk"})
    assert got["type"] == "chat.delete.result" and got["data"] == {"session_id": "s_desk"}
    assert got["profile_id"] == "coder"
    assert "s_desk" not in records.sessions["coder"], "Hermes' own delete ran"
    assert hermes.sent == [], "not the Lekora chat's conversation: no /new"

    told = await recv(other)
    assert told["type"] == "chat.deleted" and told["data"] == {"session_id": "s_desk"}
    assert told["profile_id"] == "coder" and told["instance_id"] == store.instance_id, "rule 6"

    copies = list((backups / "coder").glob("s_desk-*.json"))
    assert len(copies) == 1, "a copy, so a mistaken delete can be recovered by hand"
    copy = json.loads(copies[0].read_text())
    assert [(m["role"], m["text"]) for m in copy["hermes_messages"]] == [
        ("user", "tee times near the lake on Saturday"), ("assistant", "Three tee times before 10am.")]
    assert [m["payload"]["text"] for m in copy["lekora_messages"]] == ["and on sunday?"]
    assert copy["profile_id"] == "coder" and copy["instance_id"] == store.instance_id

    texts = [e.payload.get("text") for e in store.events_for_profile("coder")]
    assert "and on sunday?" not in texts and "find concert tickets" in texts, "only that chat's Lekora messages go"

    listed = await ask(ws, store, "chats.list", {}, msg_id="after")
    assert "s_desk" not in [c["session_id"] for c in listed["data"]["chats"]]
    overview = await ask(ws, store, "chats.overview", {}, profile=None, msg_id="ov")
    coder = next(a for a in overview["data"]["agents"] if a["profile_id"] == "coder")
    assert "s_desk" not in [c["session_id"] for c in [coder["latest"]] + coder["recent"]]
    await ws.close()
    await other.close()


async def test_deleting_the_lekora_chats_conversation_starts_a_fresh_one_first(fgw, store, tmp_path):  # noqa: F811
    records, hermes, backups = setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.delete", {"session_id": "s_lekora"})
    while got["type"] == "chat.message":
        got = await recv(ws)
    assert got["type"] == "chat.delete.result"
    assert hermes.sent == [("coder", "/new")], "Hermes' own /new, as New Chat does"
    assert records.current("coder") not in (None, "s_lekora") and "s_lekora" not in records.sessions["coder"]
    assert list((backups / "coder").glob("s_lekora-*.json"))
    await ws.close()


async def test_a_chat_with_a_turn_running_is_refused(fgw, store, tmp_path):  # noqa: F811
    records, hermes, backups = setup(fgw, store, tmp_path)
    records.sessions["coder"]["s_tui"]["active"] = True
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.delete", {"session_id": "s_tui"})
    assert got["type"] == "error" and got["data"]["code"] == "CHAT_ACTIVE"
    assert got["data"]["reason"] == "Coder is still replying in this chat. Try again when it's done."
    assert "s_tui" in records.sessions["coder"]
    assert not list(backups.glob("**/*.json")), "nothing deleted, no copy left behind"
    await ws.close()


async def test_hermes_refusing_at_delete_time_is_chat_active(fgw, store, tmp_path):  # noqa: F811
    records, _, backups = setup(fgw, store, tmp_path)
    real = records.delete
    records.delete = lambda profile, sid: "active"  # a turn started between the list and the delete
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.delete", {"session_id": "s_tg"})
    assert got["data"]["code"] == "CHAT_ACTIVE"
    assert not list(backups.glob("**/*.json"))
    records.delete = real
    await ws.close()


async def test_another_agents_or_unknown_chat_is_unknown(fgw, store, tmp_path):  # noqa: F811
    records, _, _ = setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.delete", {"session_id": "s_a1"})
    assert got["data"]["code"] == "UNKNOWN_CHAT", "the assistant's chat, asked as coder"
    got = await ask(ws, store, "chat.delete", {"session_id": "nope"}, msg_id="d2")
    assert got["data"]["code"] == "UNKNOWN_CHAT"
    assert "s_a1" in records.sessions["assistant"]
    await ws.close()


# ---- sorting ----------------------------------------------------------------------------------

def sorted_records():
    r = made_up()
    r.sessions["coder"]["s_tg"]["cost"] = 0.42
    r.sessions["coder"]["s_tui"]["cost"] = 1.5
    r.sessions["coder"]["s_desk"]["cost"] = 0.0
    for i in range(3):
        r.say("coder", "s_tg", "user", f"one more thing {i}", T - 4980 + i)
    return r


async def test_sort_by_messages_and_cost_with_offset_paging(fgw, store, tmp_path):  # noqa: F811
    setup(fgw, store, tmp_path, records=sorted_records())
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chats.list", {"sort": "messages"})
    chats = got["data"]["chats"]
    assert [c["session_id"] for c in chats][:1] == ["s_tg"] and chats[0]["messages"] == 5
    assert "s_empty" not in [c["session_id"] for c in chats] and got["data"]["more"] is False

    got = await ask(ws, store, "chats.list", {"sort": "cost"}, msg_id="c1")
    chats = got["data"]["chats"]
    assert [c["session_id"] for c in chats][:2] == ["s_tui", "s_tg"]
    assert chats[0]["cost"] == 1.5 and chats[1]["cost"] == 0.42, "Hermes' figure, in USD"

    page1 = await ask(ws, store, "chats.list", {"sort": "cost", "limit": 2}, msg_id="p1")
    assert [c["session_id"] for c in page1["data"]["chats"]] == ["s_tui", "s_tg"] and page1["data"]["more"] is True
    page2 = await ask(ws, store, "chats.list", {"sort": "cost", "limit": 2, "offset": 2}, msg_id="p2")
    assert [c["session_id"] for c in page2["data"]["chats"]] == ["s_lekora", "s_desk"]
    assert page2["data"]["more"] is False

    recent = await ask(ws, store, "chats.list", {"sort": "recent"}, msg_id="r")
    assert [c["session_id"] for c in recent["data"]["chats"]] == ["s_lekora", "s_desk", "s_tui", "s_tg"]
    unknown = await ask(ws, store, "chats.list", {"sort": "loudest"}, msg_id="u")
    assert unknown["data"]["chats"] == recent["data"]["chats"], "an unknown sort is newest first"

    automated = await ask(ws, store, "chats.list", {"sort": "messages", "include_automated": True}, msg_id="a")
    assert any(c["automated"] for c in automated["data"]["chats"]), "include_automated still works"
    await ws.close()


async def test_cost_is_left_out_when_hermes_has_none(fgw, store, tmp_path):  # noqa: F811
    setup(fgw, store, tmp_path, records=sorted_records())
    chats = {c["session_id"]: c for c in fgw.chats.list("coder")["chats"]}
    assert chats["s_tui"]["cost"] == 1.5 and "cost" not in chats["s_lekora"]


async def test_hermes_asking_to_confirm_new_is_answered_for_the_delete(fgw, store, tmp_path):  # noqa: F811
    records, hermes, _ = setup(fgw, store, tmp_path)
    waiting = []

    async def asks_first(profile, text):  # Hermes' default: /new waits for a confirmation
        hermes.sent.append((profile, text))
        waiting.append(profile)

    async def confirm(profile):
        if profile in waiting:
            waiting.remove(profile)
            await NewChatHermes.command(hermes, profile, "/new")
            return True
        return False
    fgw.chats.send_command = asks_first
    fgw.chats.confirm_new = confirm
    await fgw.chats.delete("coder", fgw.chats.find("coder", "s_lekora"))
    assert "s_lekora" not in records.sessions["coder"] and records.current("coder") != "s_lekora"


async def test_new_never_happening_deletes_nothing(fgw, store, tmp_path):  # noqa: F811
    from lekora.chat_sessions import ChatError
    records, hermes, backups = setup(fgw, store, tmp_path)

    async def ignored(profile, text):
        hermes.sent.append((profile, text))
    fgw.chats.send_command = ignored
    fgw.chats.resume_wait = 0.3
    with pytest.raises(ChatError) as refused:
        await fgw.chats.delete("coder", fgw.chats.find("coder", "s_lekora"))
    assert refused.value.code == "NEW_CHAT_PENDING"
    assert "s_lekora" in records.sessions["coder"] and not list(backups.glob("**/*.json"))
