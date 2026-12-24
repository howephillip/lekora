"""Renaming a chat (docs/continuity.md, protocol §30), against a stand-in Hermes."""

import logging

import pytest

from lekora.chat_sessions import ChatError, ChatSessions, rename_refusal
from tests.test_continuity import FakeHermes, made_up, setting
from tests.test_files import ask, fgw, file_store, phone  # noqa: F401  (fixtures)
from tests.test_gateway import PROFILES, recv


def setup(fgw, store, tmp_path, records=None):  # noqa: F811
    records = records or made_up()
    hermes = FakeHermes(records, store)
    cont, _ = setting(tmp_path)
    fgw.chats = ChatSessions(store, records.lekora_sessions, records.current, send_command=hermes.command,
                             records=records, profiles=lambda: PROFILES, continuity=cont)
    store.session_tagger = fgw.chats.current
    return records, hermes


async def test_rename_writes_hermes_title_and_tells_every_phone(fgw, store, tmp_path, caplog):  # noqa: F811
    records, hermes = setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    other = await phone(fgw, store)
    caplog.set_level(logging.INFO, logger="lekora.chat_sessions")

    got = await ask(ws, store, "chat.rename", {"session_id": "s_desk", "title": "  Golf   trip\n"})
    assert got["type"] == "chat.rename.result"
    assert got["data"] == {"session_id": "s_desk", "title": "Golf trip"}, "the name as Hermes keeps it"
    assert got["profile_id"] == "coder"
    assert records.sessions["coder"]["s_desk"]["title"] == "Golf trip", "Hermes' own record changed"
    assert hermes.sent == [], "no command typed into the chat"
    assert "'Golf weekend'" in caplog.text and "'Golf trip'" in caplog.text, "the old name is in the log"

    for each in (ws, other):  # every phone, this one too (its other screens)
        told = await recv(each)
        assert told["type"] == "chat.renamed"
        assert told["data"] == {"session_id": "s_desk", "title": "Golf trip"}
        assert told["profile_id"] == "coder" and told["instance_id"] == store.instance_id, "rule 6"

    listed = await ask(ws, store, "chats.list", {}, msg_id="after")
    desk = next(c for c in listed["data"]["chats"] if c["session_id"] == "s_desk")
    assert desk["title"] == "Golf trip"
    overview = await ask(ws, store, "chats.overview", {}, profile=None, msg_id="ov")
    coder = next(a for a in overview["data"]["agents"] if a["profile_id"] == "coder")
    assert "Golf trip" in [c.get("title") for c in [coder["latest"]] + coder["recent"]], "Home's cache dropped"
    await ws.close()
    await other.close()


async def test_any_app_and_the_lekora_chat_itself(fgw, store, tmp_path):  # noqa: F811
    records, _ = setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    for i, sid in enumerate(("s_lekora", "s_tg", "s_tui")):  # the chat Lekora is on, Telegram (untitled), Terminal
        got = await ask(ws, store, "chat.rename", {"session_id": sid, "title": f"Named {i}"}, msg_id=f"r{i}")
        assert got["data"]["title"] == f"Named {i}"
        assert (await recv(ws))["type"] == "chat.renamed"
        assert records.sessions["coder"][sid]["title"] == f"Named {i}"
    assert records.current("coder") == "s_lekora", "the chat Lekora is on stays on it"
    got = await ask(ws, store, "chat.rename", {"session_id": "s_a1", "title": "Garden"}, profile="assistant")
    assert got["data"] == {"session_id": "s_a1", "title": "Garden"}, "every agent is equal"
    await ws.close()


async def test_empty_names_are_refused_plainly(fgw, store, tmp_path):  # noqa: F811
    records, _ = setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    for i, title in enumerate(("", "   \n ", None)):
        got = await ask(ws, store, "chat.rename", {"session_id": "s_desk", "title": title}, msg_id=f"e{i}")
        assert got["type"] == "error" and got["data"]["code"] == "INVALID_TITLE"
        assert got["data"]["reason"] == "Give the chat a name."
    assert records.sessions["coder"]["s_desk"]["title"] == "Golf weekend"
    await ws.close()


async def test_hermes_rules_come_back_as_plain_sentences(fgw, store, tmp_path):  # noqa: F811
    records, _ = setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.rename", {"session_id": "s_desk", "title": "x" * 101})
    assert got["data"]["code"] == "INVALID_TITLE"
    assert got["data"]["reason"] == "That name is too long (101 characters). Keep it to 100 characters or fewer."
    got = await ask(ws, store, "chat.rename", {"session_id": "s_desk", "title": "Fix the build"}, msg_id="dup")
    assert got["data"]["code"] == "INVALID_TITLE"
    assert got["data"]["reason"] == "Another chat is already called “Fix the build”. Pick a different name."
    assert records.sessions["coder"]["s_desk"]["title"] == "Golf weekend", "nothing changed"
    await ws.close()


async def test_another_agents_or_unknown_chat_is_unknown(fgw, store, tmp_path):  # noqa: F811
    records, _ = setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.rename", {"session_id": "s_a1", "title": "Mine now"})
    assert got["data"]["code"] == "UNKNOWN_CHAT", "the assistant's chat, asked as coder"
    got = await ask(ws, store, "chat.rename", {"session_id": "nope", "title": "x"}, msg_id="r2")
    assert got["data"]["code"] == "UNKNOWN_CHAT"
    assert records.sessions["assistant"]["s_a1"]["title"] == "Plan the garden"
    await ws.close()


async def test_gone_between_the_list_and_the_rename(fgw, store, tmp_path):  # noqa: F811
    records, _ = setup(fgw, store, tmp_path)
    chat = fgw.chats.find("coder", "s_desk")
    del records.sessions["coder"]["s_desk"]
    with pytest.raises(ChatError) as refused:
        await fgw.chats.rename("coder", chat, "Golf trip")
    assert refused.value.code == "UNKNOWN_CHAT"


async def test_hermes_busy_and_no_records(fgw, store, tmp_path):  # noqa: F811
    records, _ = setup(fgw, store, tmp_path)
    chat = fgw.chats.find("coder", "s_desk")
    records.rename = lambda profile, sid, title: ("busy", None, "Golf weekend")
    with pytest.raises(ChatError) as refused:
        await fgw.chats.rename("coder", chat, "Golf trip")
    assert refused.value.code == "CHAT_BUSY" and "Try again" in refused.value.reason
    fgw.chats.records = None
    with pytest.raises(ChatError) as refused:
        await fgw.chats.rename("coder", chat, "Golf trip")
    assert refused.value.code == "UNAVAILABLE"


def test_refusal_words():
    assert rename_refusal("This is the bot's canonical Bot Chat — its name is its identity, ...").startswith(
        "This is the agent's own Bot Chat")
    assert rename_refusal("something new.") == "Hermes didn't rename that chat: something new."
