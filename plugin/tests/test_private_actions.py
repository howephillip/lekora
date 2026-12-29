"""The phone's requests about private calls (lekora/private_actions.py). The calling service is a fake in this
process: nothing here can ring a phone. The numbers are the fictional 555-01xx ones."""

from __future__ import annotations

import asyncio
import contextlib
import re
import sys
import threading
import types

import pytest

pytest.importorskip("cryptography")

from lekora import private_actions, private_calls, private_history, private_room, profiles  # noqa: E402
from lekora.private_actions import PREFIX, ActionError, PrivateActions, handle  # noqa: E402
from lekora.private_calls import CallProvider, CallState, Line  # noqa: E402
from lekora.private_history import PrivateHistory, PrivateHistoryError  # noqa: E402

NUMBER, OURS = "+15555550123", "+15555550100"
PIN, AGENT, CHAT = "482913", "harbor", "harbor.p-" + "a" * 32
PHONE = bytes(range(32))       # the phone's private key
KEY = "sk-very-secret-peony"


@pytest.fixture(autouse=True)
def quick_pin(monkeypatch):
    monkeypatch.setitem(private_history._SCRYPT, "n", 2 ** 10)


class Service(CallProvider):
    def __init__(self):
        self.settings, self.placed, self.hung_up, self.erased = None, [], [], []
        self.state = CallState(True, "answered", "human", 12, (("them", "Yes, we do."),))
        self.ringing = threading.Event()        # cleared: the call stays live until set
        self.ringing.set()

    def check(self):
        return Line(OURS, ("The phone company keeps the number.",))

    def place(self, number, brief, key):
        self.placed.append(number)
        return "call1"

    def read(self, call_id):
        return self.state if self.ringing.is_set() else CallState(False)

    def hang_up(self, call_id):
        self.hung_up.append(call_id)
        self.ringing.set()

    def erase(self, call_id):
        self.erased.append(call_id)
        return "erased"


class World:
    def __init__(self, tmp_path):
        self.history = PrivateHistory(tmp_path / "private", "inst-1")
        self.session = self.history.create(PIN, PHONE)
        self.service, self.pushed, self.later = Service(), [], []
        self.agent_keys = []                    # what the agents themselves have
        self.actions = self.new()

    def new(self):
        def make(settings):
            self.service.settings = dict(settings)
            return self.service
        return PrivateActions(self.history, emit=lambda *push: self.pushed.append(push), providers={"fish": make},
                              sleep=lambda seconds: None, spawn=self.later.append,
                              agent_secrets=lambda: list(self.agent_keys))

    async def ask(self, type_, actions=None, **data):
        return await handle(actions or self.actions, type_, self.session, data)

    async def setup(self, **over):
        data = {"profile_id": AGENT, "api_key": KEY, "agent_id": "voice_1", "phone_number_id": "num_1", **over}
        return await self.ask("private.call.setup.save", **data)

    async def card(self, chat=CHAT):
        def turn():
            with self.actions.calling(chat, AGENT):
                return private_calls.handle({"number": NUMBER, "purpose": "Ask whether they have peonies."})
        reply = turn()
        assert "Nothing has been dialled" in reply, reply
        await asyncio.sleep(0)
        return self.pushed[-1][1]["card"]

    async def finish(self):
        def run():
            while self.later:
                self.later.pop(0)()
        await asyncio.to_thread(run)
        await asyncio.sleep(0)

    def stores(self):
        return [c["chat_id"] for c in self.history.list_chats(self.session) if c["chat_id"].startswith(PREFIX)]

    def states(self):
        return [d["state"] for t, d, _ in self.pushed if t == "private.call.changed"]

    def disk(self):
        return b"".join(p.read_bytes() for p in self.history.directory.rglob("*") if p.is_file())


@pytest.fixture
def w(tmp_path):
    return World(tmp_path)


async def refused(awaitable):
    with pytest.raises(ActionError) as caught:
        await awaitable
    return caught.value.code


# ---- the calling line and its key ---------------------------------------------------------------------------

async def test_the_key_is_saved_sealed_and_never_sent_back(w):
    before = await w.ask("private.call.setup.get", profile_id=AGENT)
    assert not before["configured"] and not before["available"] and before["reason"]

    saved = await w.setup()
    assert saved["configured"] and saved["has_key"] and saved["available"] and saved["reason"] == ""
    assert (saved["agent_id"], saved["phone_number_id"], saved["own_account"]) == ("voice_1", "num_1", False)
    assert KEY not in repr(saved) and "api_key" not in saved
    assert KEY.encode() not in w.disk() and b"voice_1" not in w.disk()
    assert w.service.settings["api_key"] == KEY


async def test_after_a_restart_the_line_is_known_only_once_private_is_opened(w):
    await w.setup()
    again = w.new()
    assert not again.calls.status(AGENT)[0]
    await again.unlock(w.session)
    assert again.calls.status(AGENT) == (True, "")
    assert not again.calls.status("another-agent")[0]


async def test_a_setup_written_without_the_pin_is_ignored(w):
    await w.setup()
    theirs = {"instance_id": "inst-1", "profile_id": AGENT, "provider": "fish", "api_key": "sk-theirs",
              "agent_id": "theirs", "phone_number_id": "theirs", "own_account": True, "rev": 99}
    for slot in (0, 1):          # adding to the file needs no PIN
        w.history.append(f"{PREFIX}{slot}.{AGENT}", AGENT, "setup", {"setup": theirs, "signature": "0" * 64},
                         kind="action")
    again = w.new()
    seen = await w.ask("private.call.setup.get", again, profile_id=AGENT)
    assert seen["agent_id"] == "voice_1" and w.service.settings["api_key"] == KEY


async def test_changing_keeps_one_copy_and_a_blank_key_keeps_the_old_one(w):
    await w.setup()
    await w.setup(api_key="", agent_id="voice_2", own_account=True)
    await w.setup(api_key=None, agent_id="voice_3")
    seen = await w.ask("private.call.setup.get", w.new(), profile_id=AGENT)
    assert seen["agent_id"] == "voice_3" and w.service.settings["api_key"] == KEY
    stores = [c for c in w.history.list_chats(w.session) if c["chat_id"].startswith(PREFIX)]
    assert len(stores) == 1 and stores[0]["records"] == 1


async def test_a_setup_is_kept_under_an_id_that_says_nothing(w):
    await w.setup()
    first = w.stores()
    await w.setup(profile_id="meadow")
    await w.setup(agent_id="voice_2")
    ids = w.stores()
    assert len(ids) == 2 and not set(first) & set(ids)
    assert all(re.fullmatch(PREFIX + "[0-9a-f]{32}", i) for i in ids)
    again = w.new()
    assert (await w.ask("private.call.setup.get", again, profile_id=AGENT))["agent_id"] == "voice_2"
    assert (await w.ask("private.call.setup.get", again, profile_id="meadow"))["configured"]


async def test_an_agent_deleted_before_private_is_opened_loses_its_line_at_the_next_unlock(w):
    await w.setup()
    await w.setup(profile_id="meadow")
    again = w.new()
    await again.forget_profile(AGENT)                    # no PIN since the restart
    await again.unlock(w.session)
    assert not again.calls.status(AGENT)[0] and again.calls.status("meadow")[0]
    assert len(w.stores()) == 1
    await w.setup()                                      # a new agent of the same name can be set up
    assert (await w.ask("private.call.setup.get", w.new(), profile_id=AGENT))["configured"]


async def test_a_line_set_up_after_a_deletion_note_is_kept(w):
    await w.setup()
    again = w.new()
    await again.forget_profile(AGENT)
    saved = await w.ask("private.call.setup.save", again, profile_id=AGENT, api_key="sk-new", agent_id="voice_9",
                        phone_number_id="num_1")
    assert saved["agent_id"] == "voice_9" and len(w.stores()) == 1
    assert (await w.ask("private.call.setup.get", w.new(), profile_id=AGENT))["agent_id"] == "voice_9"


# ---- "my agents can't use this account" is checked ----------------------------------------------------------

async def test_a_key_an_agent_has_counts_as_shared_whatever_the_user_said(w):
    w.agent_keys = ["something-else", f" {KEY}\n"]
    saved = await w.setup(own_account=True)
    assert saved["own_account"] is False and w.service.settings["own_account"] is False
    assert KEY not in repr(saved) and KEY not in repr(w.pushed)
    w.agent_keys = []                                    # taken away from the agent: the user's word stands
    assert (await w.ask("private.call.setup.get", profile_id=AGENT))["own_account"] is True


async def test_an_agent_given_the_key_after_the_card_stops_the_call(w):
    w.service.check = lambda: Line(OURS, () if w.service.settings["own_account"] else ("Agents could find it.",))
    await w.setup(own_account=True)
    card = await w.card()
    assert card["stays"] == []
    w.agent_keys = [KEY]
    assert await refused(w.ask("private.card.approve", card_id=card["card_id"])) == "CALL_CHANGED"
    assert not w.service.placed
    assert (await w.card())["stays"] == ["Agents could find it."]


async def test_keys_that_cannot_be_read_count_as_shared_and_nothing_is_logged(w, caplog):
    def broken():
        raise OSError(f"unreadable: {KEY}")

    w.actions = PrivateActions(w.history, providers={"fish": lambda settings: w.service}, agent_secrets=broken)
    saved = await w.setup(own_account=True)
    assert saved["own_account"] is False and KEY not in caplog.text


async def test_the_agents_keys_are_read_outside_a_private_turns_seals(w):
    seen = []
    w.actions = PrivateActions(w.history, providers={"fish": lambda settings: w.service},
                               agent_secrets=lambda: seen.append(private_room.in_private()) or [])
    await w.setup(own_account=True)
    with private_room.private_context():
        assert w.actions.calls.status(AGENT)[0]
    assert seen and not any(seen)


def test_every_agents_secrets_are_read_through_hermes(tmp_path, monkeypatch):
    for name in ("harbor", "parked", ".deleted"):
        (tmp_path / "profiles" / name).mkdir(parents=True)
    scope = []

    @contextlib.contextmanager
    def runtime_scope(home, hydrate_secrets):
        assert hydrate_secrets
        scope.append({"ANY_NAME": f"key-of-{home.name}"})
        yield

    run, secret_scope = types.ModuleType("gateway.run"), types.ModuleType("agent.secret_scope")
    run._profile_runtime_scope = runtime_scope
    secret_scope.current_secret_scope = lambda: scope[-1]
    for name, module in (("gateway", types.ModuleType("gateway")), ("gateway.run", run),
                         ("agent", types.ModuleType("agent")), ("agent.secret_scope", secret_scope)):
        monkeypatch.setitem(sys.modules, name, module)
    monkeypatch.setattr(profiles, "hermes_root", lambda: tmp_path)
    monkeypatch.setenv("LEKORA_TEST_STARTED_WITH", "key-from-the-environment")

    found = private_actions._agent_secrets()
    assert {f"key-of-{tmp_path.name}", "key-of-harbor", "key-of-parked", "key-from-the-environment"} <= found
    assert "key-of-.deleted" not in found

    (tmp_path / "profiles" / "harbor" / ".env").mkdir()  # can't be read as a file
    with pytest.raises(OSError):
        private_actions._agent_secrets()


async def test_removing_erases_the_key(w):
    await w.setup()
    await w.ask("private.call.setup.remove", profile_id=AGENT)
    assert w.history.list_chats(w.session) == []
    assert not (await w.ask("private.call.setup.get", w.new(), profile_id=AGENT))["configured"]


async def test_starting_over_forgets_the_line(w):
    await w.setup()
    w.actions.forget()
    w.history.start_over()
    w.session = w.history.create(PIN, PHONE)
    assert not (await w.ask("private.call.setup.get", profile_id=AGENT))["configured"]


@pytest.mark.parametrize("over", [{"api_key": ""}, {"api_key": "two words"}, {"api_key": 5}, {"agent_id": "a/b"},
                                  {"phone_number_id": ""}, {"own_account": "yes"}, {"profile_id": ""}])
async def test_a_setup_that_is_not_complete_is_refused_and_not_saved(w, over):
    assert await refused(w.setup(**over)) == "INVALID_REQUEST"
    assert w.history.list_chats(w.session) == []


# ---- cards --------------------------------------------------------------------------------------------------

async def test_a_card_reaches_the_phone_and_nothing_is_dialled(w):
    await w.setup()
    card = await w.card()
    assert card["number"] == NUMBER and card["from_number"] == OURS and "peonies" in card["brief"]
    assert w.pushed == [("private.card", {"card": card}, AGENT)]
    listed = await w.ask("private.call.list", chat_id=CHAT)
    assert listed == {"chat_id": CHAT, "cards": [card], "calls": []}
    assert not w.service.placed


async def test_allow_places_it_once_and_the_result_is_in_the_chat(w):
    await w.setup()
    card = await w.card()
    assert await w.ask("private.card.approve", card_id=card["card_id"]) == {"card_id": card["card_id"],
                                                                            "state": "placed"}
    assert await refused(w.ask("private.card.approve", card_id=card["card_id"])) == "CALL_EXPIRED"
    await w.finish()
    assert w.service.placed == [NUMBER] and w.service.erased == ["call1"]
    assert w.states()[0] == "placed" and "done" in w.states()
    assert (await w.ask("private.call.list", chat_id=CHAT))["calls"] == []

    records = w.history.load(w.session, CHAT)
    said = [r for r in records if r["role"] != "helper"]        # what the gateway shows and reads
    assert [r["role"] for r in said] == ["assistant"] and "Yes, we do." in said[0]["content"]["text"]
    assert all(isinstance(r["content"], dict) for r in records)
    assert {r["kind"] for r in records if r["role"] == "helper"} == {"card", "action"}


async def test_deny_dials_nothing(w):
    await w.setup()
    card = await w.card()
    assert (await w.ask("private.card.decline", card_id=card["card_id"]))["state"] == "declined"
    assert await refused(w.ask("private.card.approve", card_id=card["card_id"])) == "CALL_EXPIRED"
    assert await refused(w.ask("private.card.decline", card_id=card["card_id"])) == "CALL_EXPIRED"
    assert not w.service.placed


def changes(w):
    return [(d["card_id"], d["state"]) for t, d, _ in w.pushed if t == "private.call.changed"]


@pytest.mark.parametrize("request_type", ["private.card.decline", "private.call.stop"])
async def test_a_card_turned_down_leaves_the_other_phones_too(w, request_type):
    await w.setup()
    card = await w.card()
    await w.ask(request_type, card_id=card["card_id"])
    await asyncio.sleep(0)
    assert changes(w) == [(card["card_id"], "declined")] and w.pushed[-1][2] == AGENT


async def test_a_corrected_card_takes_the_older_ones_place_on_every_phone(w):
    await w.setup()
    old, new = await w.card(), await w.card()
    assert changes(w) == [(old["card_id"], "replaced")]
    assert (await w.ask("private.call.list", chat_id=CHAT))["cards"] == [new]
    assert await refused(w.ask("private.card.approve", card_id=old["card_id"])) == "CALL_EXPIRED"
    assert not w.service.placed


async def test_a_locked_session_approves_nothing(w):
    await w.setup()
    card = await w.card()
    w.session.close()
    with pytest.raises(PrivateHistoryError) as locked:
        await w.ask("private.card.approve", card_id=card["card_id"])
    assert locked.value.code == "LOCKED" and not w.service.placed


async def test_a_live_call_is_listed_and_can_be_stopped(w):
    await w.setup()
    card = await w.card()
    await w.ask("private.card.approve", card_id=card["card_id"])
    w.service.ringing.clear()
    live = (await w.ask("private.call.list", chat_id=CHAT))["calls"]
    assert live == [{"card_id": card["card_id"], "chat_id": CHAT, "number": NUMBER}]
    assert await w.ask("private.call.stop", card_id=card["card_id"]) == {"card_id": card["card_id"],
                                                                        "stopped": True}
    assert w.service.hung_up == ["call1"]
    await w.finish()
    assert (await w.ask("private.call.list", chat_id=CHAT))["calls"] == []


async def test_a_call_cut_off_by_a_restart_is_collected_on_unlock_and_never_redialled(w):
    await w.setup()
    card = await w.card()
    await w.ask("private.card.approve", card_id=card["card_id"])
    w.later.clear()                             # Hermes restarted before anything was collected
    again = w.new()
    await again.unlock(w.session)
    await again._resuming
    await w.finish()
    assert w.service.placed == [NUMBER] and w.service.erased == ["call1"]


async def test_an_unknown_request_is_refused(w):
    assert await refused(w.ask("private.call.dial", number=NUMBER)) == "INVALID_REQUEST"
    assert not w.service.placed
