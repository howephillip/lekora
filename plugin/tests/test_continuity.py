"""Chats everywhere (docs/continuity.md, protocol §30), against a stand-in Hermes."""

import asyncio
import json

import pytest

from lekora.chat_sessions import ChatSessions
from lekora.continuity import ContinuitySetting, MemoryRecords, source_label
from lekora.routing_config import RoutingConfig
from tests.test_files import ask, fgw, file_store, phone  # noqa: F401  (fixtures)
from tests.test_gateway import PROFILES, recv
from tests.test_history import drain, hello_rev
from tests.test_voice_replies import until

T = 1_797_000_000.0  # a fixed "now" for the made-up conversations


def made_up() -> MemoryRecords:
    r = MemoryRecords()
    r.add("coder", "s_lekora", "lekora", "Tickets", [("user", "find concert tickets", T - 50, True),
                                                       ("assistant", "Two options under $80.", T - 40)])
    r.add("coder", "s_desk", "desktop", "Golf weekend", [("user", "tee times near the lake on Saturday", T - 300),
                                                         ("assistant", "Three tee times before 10am.", T - 290)])
    r.add("coder", "s_tui", "tui", "Fix the build", [("user", "why does the build fail", T - 900),
                                                     ("assistant", "A missing import in setup.py.", T - 880)])
    r.add("coder", "s_tg", "telegram", None, [("user", "remind me about the dentist", T - 5000),
                                               ("assistant", "Reminder set for Tuesday.", T - 4990)])
    for i in range(3):
        r.add("coder", f"s_cron{i}", "cron", f"Morning brief {i}", [("assistant", f"brief number {i}", T - 100 - i)])
    r.add("coder", "s_empty", "desktop", None, [], started_at=T - 20)
    r.add("assistant", "s_a1", "cli", "Plan the garden", [("user", "which vegetables grow in shade", T - 600),
                                                          ("assistant", "Lettuce, spinach and kale.", T - 590)])
    r.current_ids.update(coder="s_lekora", assistant=None)
    return r


class FakeHermes:
    """Hermes' /resume for the stand-in: switches the chat, or refuses (as an agent message)."""

    def __init__(self, records, store, refuse=False):
        self.records, self.store, self.refuse = records, store, refuse
        self.sent = []

    async def command(self, profile, text):
        self.sent.append((profile, text))
        parts = text.split()
        if parts[0] == "/resume":
            if self.refuse:
                self.store.append_event(profile, "chat.message", {
                    "role": "assistant", "text": f"⚠️ /resume blocked: '{parts[1]}' belongs to a different user or chat."})
            else:
                self.records.resume(profile, parts[1])
                self.store.append_event(profile, "chat.message", {
                    "role": "assistant", "text": "\u21bb Resumed session. Conversation restored.", "session": parts[1]})


def json_io():
    return (lambda path: json.loads(path.read_text()) if path.read_text().strip() else {},
            lambda path, data: path.write_text(json.dumps(data)))


def setting(tmp_path, config=None):
    path = tmp_path / "hermes-home" / "config.yaml"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(config if config is not None else {"model": "x", "platforms": {"lekora": {"enabled": True}}}))
    read, write = json_io()
    return ContinuitySetting(lambda: path, read=read, write=write,
                             backup=RoutingConfig(tmp_path / "hermes-home" / "lekora-backups" / "config").backup), path


def setup(fgw, store, tmp_path, records=None, refuse=False, config=None):  # noqa: F811
    records = records or made_up()
    hermes = FakeHermes(records, store, refuse)
    cont, path = setting(tmp_path, config)
    fgw.chats = ChatSessions(store, records.lekora_sessions, records.current, send_command=hermes.command,
                             records=records, profiles=lambda: PROFILES, continuity=cont)
    fgw.chats.resume_wait = 1.5
    store.session_tagger = fgw.chats.current
    return records, hermes, path


# ---- summaries, the automated filter, paging ----------------------------------------------

async def test_every_apps_chats_listed_newest_first_without_automated_runs(fgw, store, tmp_path):  # noqa: F811
    setup(fgw, store, tmp_path)
    store.append_event("coder", "chat.message", {"role": "user", "text": "find concert tickets", "session": "s_lekora"})
    got = fgw.chats.list("coder")
    ids = [c["session_id"] for c in got["chats"]]
    assert ids == ["s_lekora", "s_desk", "s_tui", "s_tg"], "newest first; cron runs and the empty chat left out"
    first = got["chats"][0]
    assert first["current"] is True and got["current"] == "s_lekora"
    assert first["instance_id"] == store.instance_id and first["profile_id"] == "coder", "rule 6"
    desk = got["chats"][1]
    assert desk["source"] == "desktop" and desk["source_label"] == "Desktop" and desk["automated"] is False
    assert desk["preview"] == "Three tee times before 10am.", "the last words, user or agent"
    assert desk["messages"] == 2 and desk["last_at"] == T - 290 and desk["active"] is False
    assert got["more"] is False

    everything = fgw.chats.list("coder", include_automated=True)
    crons = [c for c in everything["chats"] if c["source"] == "cron"]
    assert len(crons) == 3 and all(c["automated"] for c in crons)


async def test_paging_back_with_before(fgw, store, tmp_path):  # noqa: F811
    setup(fgw, store, tmp_path)
    page1 = fgw.chats.list("coder", limit=2)
    assert [c["session_id"] for c in page1["chats"]] == ["s_lekora", "s_desk"] and page1["more"] is True
    page2 = fgw.chats.list("coder", before=page1["chats"][-1]["last_at"], limit=2)
    assert [c["session_id"] for c in page2["chats"]] == ["s_tui", "s_tg"] and page2["more"] is False


def pages(chats, limit, query=""):
    """Every page, as the app asks for them: the next one from the last chat's time."""
    before, got = None, []
    while True:
        page = chats.list("coder", query, before=before, limit=limit)
        got.append([c["session_id"] for c in page["chats"]])
        if not page["more"]:
            return got
        before = page["chats"][-1]["last_at"]


async def test_chats_with_the_same_time_stay_on_one_page(fgw, store, tmp_path):  # noqa: F811
    records = MemoryRecords()
    for i in range(6):
        records.add("coder", f"s{i}", "desktop", f"Chat {i}", [("user", "hello", T - (10 if i in (1, 2, 3) else i * 10))])
    setup(fgw, store, tmp_path, records)
    assert pages(fgw.chats, 2) == [["s0", "s1", "s2", "s3"], ["s4", "s5"]], "none missed, none twice"
    assert pages(fgw.chats, 2, "hello") == [["s0", "s1", "s2", "s3"], ["s4", "s5"]], "searching too"


async def test_a_time_out_of_order_never_drops_a_chat(fgw, store, tmp_path):  # noqa: F811
    """Whatever time a chat comes with, paging follows the order Hermes lists them in."""
    records = MemoryRecords()
    for i in range(7):
        records.add("coder", f"s{i}", "desktop", f"Chat {i}", [("user", "hello", T - i * 10)])
    listed = records.list
    wrong = {"s2": T + 500, "s3": T + 900, "s5": T}

    def out_of_order(*args, **kwargs):
        return [{**row, "last_at": wrong.get(row["session_id"], row["last_at"])} for row in listed(*args, **kwargs)]
    records.list = out_of_order
    setup(fgw, store, tmp_path, records)
    for size in range(1, 8):
        assert sum(pages(fgw.chats, size), []) == [f"s{i}" for i in range(7)], f"pages of {size}"


def test_labels():
    assert [source_label(s) for s in ("lekora", "desktop", "hermes_app", "tui", "cli", "local", "telegram", "matrix")] == \
        ["Lekora", "Desktop", "Desktop", "Terminal", "Terminal", "Terminal", "Telegram", "Matrix"]


async def test_overview_and_list_over_the_socket(fgw, store, tmp_path):  # noqa: F811
    records, _, _ = setup(fgw, store, tmp_path)
    records.add("coder", "s_old2", "desktop", "Older", [("user", "an old question", T - 9000)])
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chats.overview", {}, profile=None)
    assert got["type"] == "chats.overview.result" and "profile_id" not in got
    agents = {a["profile_id"]: a for a in got["data"]["agents"]}
    assert set(agents) == {"assistant", "coder"}, "every agent the phone may see"
    assert agents["coder"]["latest"]["session_id"] == "s_lekora"
    assert [c["session_id"] for c in agents["coder"]["recent"]] == ["s_desk", "s_tui", "s_tg"], "up to three more"
    assert agents["assistant"]["latest"]["source_label"] == "Terminal" and agents["assistant"]["recent"] == []

    got = await ask(ws, store, "chats.overview", {"include_automated": True}, profile=None, msg_id="o2")
    coder = next(a for a in got["data"]["agents"] if a["profile_id"] == "coder")
    assert any(c["automated"] for c in [coder["latest"]] + coder["recent"])

    got = await ask(ws, store, "chats.list", {"limit": 1})
    assert got["data"]["more"] is True and len(got["data"]["chats"]) == 1
    got = await ask(ws, store, "chats.list", {}, msg_id="l-old")  # an app from before §30
    assert [c["session_id"] for c in got["data"]["chats"]][:2] == ["s_lekora", "s_desk"]
    await ws.close()


# ---- search ----------------------------------------------------------------------------------

async def test_search_across_agents_words_and_titles(fgw, store, tmp_path):  # noqa: F811
    setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chats.search", {"query": "tee times"}, profile=None)
    results = got["data"]["results"]
    assert [r["session_id"] for r in results] == ["s_desk"] and "tee times" in results[0]["match"]
    assert results[0]["profile_id"] == "coder" and results[0]["source_label"] == "Desktop"

    got = await ask(ws, store, "chats.search", {"query": "garden"}, profile=None, msg_id="s2")
    assert [(r["profile_id"], r["session_id"]) for r in got["data"]["results"]] == [("assistant", "s_a1")], "titles too"
    assert "match" not in got["data"]["results"][0], "only its title matches, which is already shown"
    got = await ask(ws, store, "chats.list", {"query": "garden"}, profile="assistant", msg_id="s2b")
    assert [c["session_id"] for c in got["data"]["chats"]] == ["s_a1"] and "match" not in got["data"]["chats"][0]

    got = await ask(ws, store, "chats.search", {"query": "brief"}, profile=None, msg_id="s3")
    assert got["data"]["results"] == [], "automated runs only when asked"
    got = await ask(ws, store, "chats.search", {"query": "brief", "include_automated": True}, profile=None, msg_id="s4")
    assert len(got["data"]["results"]) == 3

    got = await ask(ws, store, "chats.list", {"query": "dentist"}, msg_id="s5")
    assert [c["session_id"] for c in got["data"]["chats"]] == ["s_tg"] and "dentist" in got["data"]["chats"][0]["match"]
    await ws.close()


# ---- reading another app's chat ---------------------------------------------------------------

async def test_history_of_another_apps_chat(fgw, store, tmp_path):  # noqa: F811
    records, _, _ = setup(fgw, store, tmp_path)
    records.say("coder", "s_desk", "user", "", T - 280)                                  # nothing said (a tool step)
    records.say("coder", "s_desk", "user", "helper finished", T - 270, internal=True)    # Hermes' own note
    store.append_event("coder", "chat.message", {"role": "user", "text": "find concert tickets", "session": "s_lekora"})
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.history", {"session_id": "s_desk"})
    msgs = got["data"]["messages"]
    assert [(m["role"], m["text"]) for m in msgs] == [("user", "tee times near the lake on Saturday"),
                                                      ("assistant", "Three tee times before 10am.")]
    assert all(m["from_app"] == "Desktop" and m["session"] == "s_desk" and m["seq"] < 0 for m in msgs)
    # seq order is conversation order (the phone sorts by seq): oldest first (owner's sim check, 2026-12-23)
    assert [m["seq"] for m in msgs] == sorted(m["seq"] for m in msgs) and len({m["seq"] for m in msgs}) == len(msgs)
    assert msgs[0]["at"].endswith("Z")

    got = await ask(ws, store, "chat.history", {"session_id": "s_lekora"}, msg_id="h2")
    assert [m["text"] for m in got["data"]["messages"]] == ["find concert tickets"], "Lekora's own saved messages"
    assert "from_app" not in got["data"]["messages"][0] and got["data"]["messages"][0]["seq"] > 0

    got = await ask(ws, store, "chat.history", {"session_id": "s_a1"}, msg_id="h3")
    assert got["data"]["code"] == "UNKNOWN_CHAT", "another agent's chat isn't this one's"
    await ws.close()


# ---- continuing it here -----------------------------------------------------------------------

async def test_continue_needs_permission_then_resumes_with_all(fgw, store, tmp_path):  # noqa: F811
    records, hermes, path = setup(fgw, store, tmp_path)
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.resume", {"session_id": "s_desk"})
    assert got["data"]["code"] == "NEEDS_PERMISSION" and "Desktop" in got["data"]["reason"]
    assert hermes.sent == [], "nothing sent to Hermes without the owner's OK"

    got = await ask(ws, store, "continuity.allow", {}, profile=None, msg_id="allow")
    assert got["type"] == "continuity.allow.result" and got["data"]["allowed"] is True
    assert "backup" in got["data"]["changed"].lower() or "Backup" in got["data"]["changed"]

    got = await ask(ws, store, "chat.resume", {"session_id": "s_desk"}, msg_id="r2")
    assert got["type"] == "chat.resume.result" and got["data"]["session_id"] == "s_desk"
    assert hermes.sent == [("coder", "/resume s_desk --all")], "Hermes' own /resume, admin --all"
    assert records.current("coder") == "s_desk"

    got = await ask(ws, store, "chat.resume", {"session_id": "s_lekora"}, msg_id="r3")
    assert hermes.sent[-1] == ("coder", "/resume s_lekora"), "a Lekora chat: plain /resume, as before"
    await ws.close()


async def test_hermes_refusal_comes_back_with_its_words(fgw, store, tmp_path):  # noqa: F811
    setup(fgw, store, tmp_path, refuse=True,
          config={"platforms": {"lekora": {"extra": {"allow_admin_from": ["lekora-owner"],
                                                     "group_allow_admin_from": "lekora-owner"}}}})
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.resume", {"session_id": "s_tui"})
    while got["type"] == "chat.message":  # Hermes' answer lands in the chat too
        got = await recv(ws)
    assert got["data"]["code"] == "RESUME_REFUSED" and "/resume blocked" in got["data"]["reason"]
    await ws.close()


async def test_hermes_own_check_refuses_before_sending(fgw, store, tmp_path):  # noqa: F811
    records, hermes, _ = setup(fgw, store, tmp_path,
                               config={"platforms": {"lekora": {"extra": {"allow_admin_from": ["lekora-owner"],
                                                                          "group_allow_admin_from": ["lekora-owner"]}}}})

    async def check(profile, session):
        return "⚠️ /resume blocked: not yours."
    fgw.chats.resume_check = check
    ws = await phone(fgw, store)
    got = await ask(ws, store, "chat.resume", {"session_id": "s_tg"})
    assert got["data"]["code"] == "RESUME_REFUSED" and got["data"]["reason"] == "⚠️ /resume blocked: not yours."
    assert hermes.sent == []
    await ws.close()


# ---- the setting --------------------------------------------------------------------------------

async def test_allow_writes_only_the_admin_lists_with_a_backup(fgw, store, tmp_path):  # noqa: F811
    config = {"model": "x", "platforms": {"lekora": {"enabled": True, "extra": {"allow_admin_from": ["someone"]}},
                                          "telegram": {"enabled": False}}}
    _, _, path = setup(fgw, store, tmp_path, config=config)
    device, tok = store.register_device("iPhone")
    ws = await hello_rev(fgw, store, device, tok, since_rev=0)
    ack = (await drain(ws))[0]
    assert ack["type"] == "hello.ack" and ack["data"]["continuity_allowed"] is False

    got = await ask(ws, store, "continuity.allow", {}, profile=None)
    written = json.loads(path.read_text())
    assert written == {"model": "x", "platforms": {
        "lekora": {"enabled": True, "extra": {"allow_admin_from": ["someone", "lekora-owner"],
                                              "group_allow_admin_from": ["lekora-owner"]}},
        "telegram": {"enabled": False}}}, "only the two lists; nobody removed"
    folder = tmp_path / "hermes-home" / "lekora-backups" / "config" / "default"
    assert json.loads((folder / "config.yaml.original").read_text()) == config, "the original, kept forever"
    assert len(list(folder.glob("config.yaml.2*"))) == 1
    assert "allow_admin_from" in got["data"]["changed"]

    again = await ask(ws, store, "continuity.allow", {}, profile=None, msg_id="again")
    assert again["data"]["allowed"] is True and "Nothing needed changing" in again["data"]["changed"]
    assert len(list(folder.glob("config.yaml.2*"))) == 1, "no change, no new backup"
    await ws.close()

    ws = await hello_rev(fgw, store, device, tok, since_rev=0)
    assert (await drain(ws))[0]["data"]["continuity_allowed"] is True
    await ws.close()


def test_allow_tells_the_running_hermes(tmp_path):
    told = []
    cont, _ = setting(tmp_path)
    cont._refresh = lambda: told.append(True) or True
    assert "Restart" not in cont.allow()["changed"] and told == [True]
    cont2, _ = setting(tmp_path / "b")
    cont2._refresh = lambda: False
    assert "Restart Hermes" in cont2.allow()["changed"], "said plainly when the running Hermes couldn't be told"


async def test_a_continued_chat_keeps_what_was_said_before(fgw, store, tmp_path):  # noqa: F811
    """Owner, 2026-12-24: after Continue Here the chat showed only "Resumed session". Hermes makes a continued
    chat Lekora's, so only what Lekora had saved of it was sent."""
    from lekora.chat_sessions import _event_time
    records, _, _ = setup(fgw, store, tmp_path)
    mark = store.append_event("assistant", "chat.message", {"role": "user", "text": "clock"})
    now = _event_time(store.get_event(mark).created_at)      # the test store's own clock
    for n, message in enumerate(records.sessions["coder"]["s_desk"]["messages"]):
        message["at"] = now - 60 + n                         # said a minute ago
    fgw.chats.continuity.allow()
    fgw.chats.sync("coder")
    ws = await phone(fgw, store)
    await ask(ws, store, "chat.resume", {"session_id": "s_desk"})
    assert records.get("coder", "s_desk")["source"] == "lekora", "as Hermes does"

    async def shown(msg_id):
        got = await ask(ws, store, "chat.history", {"session_id": "s_desk"}, msg_id=msg_id)
        return sorted(got["data"]["messages"], key=lambda m: m["seq"])
    msgs = await shown("h1")
    before = ["tee times near the lake on Saturday", "Three tee times before 10am."]
    assert [m["text"] for m in msgs][:2] == before and "Resumed session" in msgs[2]["text"] and len(msgs) == 3
    assert [m.get("from_app") for m in msgs] == ["Desktop", "Desktop", None]
    assert fgw.chats.sync("coder") == [], "they come with the history, not as new messages"

    # Going on from the phone, then on the desktop: each once, in order.
    store.append_event("coder", "chat.message", {"role": "user", "text": "book the first", "session": "s_desk"})
    records.say("coder", "s_desk", "user", "book the first", now + 1, gateway=True)
    records.say("coder", "s_desk", "assistant", "Booked.", now + 2)
    store.append_event("coder", "chat.message", {"role": "assistant", "text": "Booked.", "session": "s_desk"})
    records.say("coder", "s_desk", "user", "and lunch?", now + 3)
    found = fgw.chats.sync("coder")
    assert [(p["text"], p["from_app"]) for p, _ in found] == [("and lunch?", "Desktop")]
    for payload, at in found:
        store.append_event("coder", "chat.message", payload)
    texts = [m["text"] for m in await shown("h2")]
    assert texts[:2] == before and texts[3:] == ["book the first", "Booked.", "and lunch?"]
    assert len(texts) == 6
    await ws.close()


async def test_a_chat_begun_in_lekora_gets_nothing_extra(fgw, store, tmp_path):  # noqa: F811
    records, _, _ = setup(fgw, store, tmp_path)
    store.append_event("coder", "chat.message", {"role": "user", "text": "find concert tickets", "session": "s_lekora"})
    events, others = fgw.chats.history("coder", fgw.chats.find("coder", "s_lekora"))
    assert [e.payload["text"] for e in events] == ["find concert tickets"] and others == []


# ---- a Lekora chat stays complete -----------------------------------------------------------------

async def test_words_said_right_after_continuing_are_not_lost(fgw, store, tmp_path):  # noqa: F811
    import time
    records, _, _ = setup(fgw, store, tmp_path)
    chats = fgw.chats
    chats.sync("coder")                                      # looking at the Lekora chat
    records.current_ids["coder"] = "s_desk"                  # Continue Here moved it to the desktop chat
    records.say("coder", "s_desk", "user", "one more thing from the desk", time.time() + 1)  # before the next look
    found = chats.sync("coder")
    assert [p["text"] for p, _ in found] == ["one more thing from the desk"], "not its old history; the new words"


async def test_other_apps_turns_join_the_lekora_chat_once(fgw, store, tmp_path):  # noqa: F811
    records, _, _ = setup(fgw, store, tmp_path)
    chats = fgw.chats
    assert chats.sync("coder") == [], "first look: start from here, nothing old is added"

    records.say("coder", "s_lekora", "user", "and parking?", T - 10, gateway=True)     # Lekora's own turn
    records.say("coder", "s_lekora", "assistant", "Lot B is free after 6.", T - 9)
    records.say("coder", "s_lekora", "user", "send me the seat map", T - 5)              # typed on the desktop
    records.say("coder", "s_lekora", "assistant", "", T - 4)                             # a tool step
    records.say("coder", "s_lekora", "assistant", "Here it is: section 104.", T - 3)
    records.say("coder", "s_lekora", "user", "helper done", T - 2, internal=True)        # Hermes' note
    records.say("coder", "s_lekora", "assistant", "The helper found cheaper seats.", T - 1)  # still the desktop turn

    found = chats.sync("coder")
    assert [(p["role"], p["text"]) for p, _ in found] == [
        ("user", "send me the seat map"), ("assistant", "Here it is: section 104."),
        ("assistant", "The helper found cheaper seats.")]
    assert all(p["from_app"] and p["session"] == "s_lekora" for p, _ in found)
    assert chats.sync("coder") == [], "each once"

    records.say("coder", "s_lekora", "user", "thanks", T, gateway=True)
    records.say("coder", "s_lekora", "assistant", "Any time.", T + 1)
    assert chats.sync("coder") == [], "Lekora's own turns are never doubled"


async def test_turns_taken_elsewhere_before_lekora_looked_are_caught_up(fgw, store, tmp_path):  # noqa: F811
    """Owner, 2026-12-23: Ted's desktop replies came before the plugin first looked at the chat, and never
    showed. A first look now reads the whole conversation; Lekora's own turns and what the chat already has
    are skipped; a Board ping handed to the agent as a message becomes a notice line."""
    records, _, _ = setup(fgw, store, tmp_path)
    chats = fgw.chats
    records.say("coder", "s_lekora", "user", "and parking?", T - 30, gateway=True)      # Lekora's own turn
    records.say("coder", "s_lekora", "assistant", "Lot B is free after 6.", T - 29)
    records.say("coder", "s_lekora", "user", "get the shit taken care of", T - 20)        # typed on the desktop
    records.say("coder", "s_lekora", "assistant", "On it. The kill switch is on.", T - 19)
    records.say("coder", "s_lekora", "user", "\u2714 [default] @ashlyn Kanban t_380be677 done \u2014 Save bars", T - 10)
    records.say("coder", "s_lekora", "assistant", "Price saving is running.", T - 9)
    # A version-1 sync point (started at the newest message): looked at again, once.
    store.set_app_setting("coder", "continuity.sync", {"session": "s_lekora", "after": 10 ** 9, "owner": "lekora"})
    found = chats.sync("coder")
    assert [(p["role"], p["text"][:12]) for p, _ in found] == [
        ("user", "get the shit"), ("assistant", "On it. The k"), ("system", "\u2714 [default] "),
        ("assistant", "Price saving")]
    assert found[2][0].get("notice") == "board" and "from_app" not in found[2][0]
    assert chats.sync("coder") == [], "each once"


async def test_messages_hermes_saves_again_when_it_shortens_a_chat_are_not_added(fgw, store, tmp_path):  # noqa: F811
    """Owner, 2026-12-26: voice messages sent in Lekora came back as text "in another app" once Hermes
    had shortened a long chat, which saves the recent messages again without Lekora's message id."""
    records, _, _ = setup(fgw, store, tmp_path)
    chats = fgw.chats
    chats.sync("coder")
    seen = [records.say("coder", "s_lekora", "user", '"how long until it is approved?"', T - 20, gateway=True),
            records.say("coder", "s_lekora", "assistant", "About a week.", T - 19)]
    assert chats.sync("coder") == []
    for message_id in seen:
        records.resave("coder", "s_lekora", message_id)
    assert chats.sync("coder") == [], "looked at the first time"
    # Shortened before Lekora looked at all (the phone was away): still Lekora's own.
    unseen = [records.say("coder", "s_lekora", "user", '"and the fee?"', T - 10, gateway=True),
              records.say("coder", "s_lekora", "assistant", "Twenty five dollars.", T - 9)]
    for message_id in unseen:
        records.resave("coder", "s_lekora", message_id)
    assert chats.sync("coder") == []
    records.say("coder", "s_lekora", "user", "typed on the desktop", T)
    assert [p["text"] for p, _ in chats.sync("coder")] == ["typed on the desktop"], "other apps still show"


async def test_sync_reaches_the_phone_and_survives_a_switch(fgw, store, tmp_path):  # noqa: F811
    records, _, _ = setup(fgw, store, tmp_path)
    fgw.chats.sync("coder")
    ws = await phone(fgw, store)
    task = asyncio.create_task(fgw.chats.watch(fgw.publish_from_app, active=fgw.phones_connected, every=0.05))
    try:
        records.say("coder", "s_lekora", "user", "from the terminal", T + 5)
        msg = (await until(ws, "chat.message"))[0]["data"]
        assert msg["text"] == "from the terminal" and msg["from_app"] and msg["session"] == "s_lekora"
        assert msg["seq"] > 0, "saved in the Lekora chat"
        # The chat moves to another conversation; the last turn on the old one still arrives.
        records.say("coder", "s_lekora", "assistant", "terminal reply", T + 6)
        records.current_ids["coder"] = "s_desk"
        msg = (await until(ws, "chat.message"))[0]["data"]
        assert msg["text"] == "terminal reply"
        records.say("coder", "s_desk", "user", "desk words", T + 7)
        msg = (await until(ws, "chat.message"))[0]["data"]
        assert msg["text"] == "desk words" and msg["session"] == "s_desk"
    finally:
        task.cancel()
    saved = [e.payload["text"] for e in store.events_for_profile("coder") if e.payload.get("from_app")]
    assert saved == ["from the terminal", "terminal reply", "desk words"]
    await ws.close()


@pytest.mark.parametrize("value", [None, "lekora-owner", ["a", "b"], "a, b"])
def test_allow_merges_any_shape(tmp_path, value):
    extra = {} if value is None else {"allow_admin_from": value}
    cont, path = setting(tmp_path, {"platforms": {"lekora": {"extra": extra}}})
    cont.allow()
    lists = json.loads(path.read_text())["platforms"]["lekora"]["extra"]
    assert "lekora-owner" in lists["allow_admin_from"] and lists["group_allow_admin_from"] == ["lekora-owner"]
    if value in (["a", "b"], "a, b"):
        assert lists["allow_admin_from"] == ["a", "b", "lekora-owner"]
    assert cont.allowed()
