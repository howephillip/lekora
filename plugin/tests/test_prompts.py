"""Approval and question cards (docs/prompts.md)."""

import asyncio
import json
from datetime import datetime, timedelta, timezone

import pytest

from lekora.prompts import PromptError, Prompts, Resolvers, hermes_switched
from tests.test_gateway import PROFILES, env, gw, hello, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain, hello_rev


class FakeHermes:
    """Stands in for Hermes' approval and clarify functions."""

    def __init__(self):
        self.approvals = []      # (session_key, choice, reason)
        self.queue = None        # a newer Hermes: its waiting approvals, [request id, command], oldest first
        self.ran = {}            # command -> the choice it got (with a queue)
        self.answers = []        # (clarify_id, text)
        self.pending_approvals = 1
        self.pending_questions = {"q1"}
        self.waiting_now = None  # what `waiting` reports; None = can't tell

    def resolvers(self):
        def approve(session_key, choice, reason, request_id):
            self.approvals.append((session_key, choice, reason))
            if self.queue is not None:
                hit = next((e for e in self.queue if request_id in (None, e[0])), None)
                if hit is None:
                    return 0
                self.queue.remove(hit)
                self.ran[hit[1]] = choice
                return 1
            if self.pending_approvals <= 0:
                return 0
            self.pending_approvals -= 1
            return 1

        def answer(clarify_id, text):
            self.answers.append((clarify_id, text))
            if clarify_id in self.pending_questions:
                self.pending_questions.discard(clarify_id)
                return True
            return False

        def approval_request(session_key, command, description, smart_denied, taken):
            return next((i for i, c in self.queue or [] if c == command and i and i not in taken), None)

        return Resolvers(approve=approve, answer=answer, approval_timeout=lambda: 300, approval_request=approval_request,
                         waiting=lambda kind, session_key, clarify_id: self.waiting_now)


NOW = datetime(2026, 11, 8, 23, 10, tzinfo=timezone.utc)


@pytest.fixture
def hermes():
    return FakeHermes()


@pytest.fixture
def prompts(gw, hermes):
    p = Prompts(lambda: gw, hermes.resolvers(), clock=lambda: NOW)
    p.recheck_delay = 0
    gw.prompts = p
    return p


async def phone(gw, store, name="iPhone"):
    device_id, tok = store.register_device(name)
    ws = await hello_rev(gw, store, device_id, tok, since_rev=store.current_rev())
    await recv(ws)  # hello.ack
    return ws


def respond(store, card_id, msg_id="r1", profile="assistant", **data):
    return env(store, "prompt.respond", dict(card_id=card_id, **data), profile_id=profile, msg_id=msg_id)


async def ask_approval(prompts, choices=("once", "session", "always", "deny"), smart_denied=False):
    message_id = await prompts.ask_approval("assistant", "sess-1", "rm -rf ./build", "recursive delete",
                                            list(choices), smart_denied=smart_denied)
    return message_id[len("card-"):]


# ---- approvals -------------------------------------------------------------------

async def test_approval_card_reaches_every_phone(gw, store, prompts):
    a, b = await phone(gw, store, "a"), await phone(gw, store, "b")
    card_id = await ask_approval(prompts)
    for ws in (a, b):
        msg = await recv(ws)
        assert msg["type"] == "chat.message" and msg["data"]["role"] == "approval"
        assert msg["data"]["text"] == "Wants to run: rm -rf ./build"
        card = msg["data"]["card"]
        assert card == {"kind": "approval", "id": card_id, "status": "pending", "command": "rm -rf ./build",
                        "description": "recursive delete", "choices": ["once", "session", "always", "deny"],
                        "smart_denied": False, "expires_at": "2026-11-08T23:15:00Z"}
    await a.close(); await b.close()


@pytest.mark.parametrize("choice,status", [("once", "allowed_once"), ("session", "allowed_session"),
                                           ("always", "allowed_always")])
async def test_allow_choices_go_to_hermes(gw, store, prompts, hermes, choice, status):
    ws = await phone(gw, store)
    card_id = await ask_approval(prompts)
    await recv(ws)
    await ws.send(respond(store, card_id, choice=choice))
    got = await drain(ws)
    ack = next(m for m in got if m["type"] == "prompt.respond.ack")
    assert ack["id"] == "r1" and ack["data"] == {"card_id": card_id, "status": status}
    update = next(m for m in got if m["type"] == "chat.message")
    assert update["data"]["card"]["status"] == status
    assert hermes.approvals == [("sess-1", choice, None)]
    await ws.close()


async def test_deny_with_reason(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    card_id = await ask_approval(prompts)
    await recv(ws)
    await ws.send(respond(store, card_id, choice="deny", reason="  not on the build machine  "))
    got = await drain(ws)
    assert hermes.approvals == [("sess-1", "deny", "not on the build machine")]
    card = next(m for m in got if m["type"] == "chat.message")["data"]["card"]
    assert card["status"] == "denied" and card["reason"] == "not on the build machine"
    await ws.close()


async def test_only_offered_choices_are_accepted(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    card_id = await ask_approval(prompts, choices=["once", "deny"], smart_denied=True)
    first = await recv(ws)
    assert first["data"]["card"]["choices"] == ["once", "deny"] and first["data"]["card"]["smart_denied"]
    await ws.send(respond(store, card_id, choice="always"))
    err = await recv(ws)
    assert err["type"] == "error" and err["data"]["code"] == "INVALID_ANSWER"
    assert hermes.approvals == []
    await ws.close()


async def test_hermes_no_longer_waiting_marks_it_expired(gw, store, prompts, hermes):
    hermes.pending_approvals = 0
    ws = await phone(gw, store)
    card_id = await ask_approval(prompts)
    await recv(ws)
    await ws.send(respond(store, card_id, choice="once"))
    got = await drain(ws)
    assert next(m for m in got if m["type"] == "prompt.respond.ack")["data"]["status"] == "expired"
    await ws.close()


async def test_second_answer_gets_the_current_state(gw, store, prompts, hermes):
    a, b = await phone(gw, store, "a"), await phone(gw, store, "b")
    card_id = await ask_approval(prompts)
    await recv(a); await recv(b)
    await a.send(respond(store, card_id, choice="once"))
    await drain(a)
    assert (await recv(b))["data"]["card"]["status"] == "allowed_once"   # the other phone updates
    await b.send(respond(store, card_id, choice="deny", msg_id="r2"))
    ack = await recv(b)
    assert ack["type"] == "prompt.respond.ack" and ack["data"]["status"] == "allowed_once"
    assert len(hermes.approvals) == 1, "answered once only"
    await a.close(); await b.close()


async def test_unknown_card(gw, store, prompts):
    ws = await phone(gw, store)
    await ws.send(respond(store, "c_nope", choice="once"))
    assert (await recv(ws))["data"]["code"] == "UNKNOWN_CARD"
    await ws.close()


async def test_timeout_edit_closes_the_card(gw, store, prompts):
    ws = await phone(gw, store)
    card_id = await ask_approval(prompts)
    await recv(ws)
    assert await prompts.approval_timed_out(card_id)
    assert (await recv(ws))["data"]["card"]["status"] == "timed_out"
    assert not await prompts.approval_timed_out(card_id)
    await ws.close()


async def test_typed_approve_closes_approvals_once_hermes_acted(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    card_id = await ask_approval(prompts)
    await recv(ws)
    hermes.waiting_now = False   # Hermes resolved it from the typed /approve
    await ws.send(env(store, "chat.send", {"text": "/approve"}, profile_id="assistant"))
    got = await drain(ws, timeout=0.5)
    cards = [m["data"]["card"] for m in got if m["type"] == "chat.message" and "card" in m["data"]]
    assert cards and cards[-1]["status"] == "answered_in_chat" and cards[-1]["id"] == card_id
    await ws.close()


async def test_card_stays_while_hermes_still_waits(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    await ask_approval(prompts)
    await recv(ws)
    hermes.waiting_now = True
    await prompts.turn_ended("assistant")   # e.g. a queued message's turn, not this one
    await ws.send(env(store, "chat.send", {"text": "/approve"}, profile_id="assistant"))
    got = await drain(ws, timeout=0.3)
    assert not [m for m in got if "card" in m.get("data", {})]
    assert prompts.pending_count() == 1
    await ws.close()


# ---- two approvals waiting in one chat ---------------------------------------------

async def ask_two(prompts, hermes, ids=("r-a", "r-b"), commands=("rm -rf ./a", "rm -rf ./b")):
    hermes.queue = [list(e) for e in zip(ids, commands)]
    return [(await prompts.ask_approval("assistant", "sess-1", c, "recursive delete", ["once", "always", "deny"]))[5:]
            for c in commands]


async def answer(prompts, card_id, choice, **data):
    return (await prompts.respond("assistant", dict(card_id=card_id, choice=choice, **data)))[1]


async def test_the_newer_approval_answered_first_runs_only_its_own_command(gw, prompts, hermes):
    a, b = await ask_two(prompts, hermes)
    assert await answer(prompts, b, "once") == "allowed_once"
    assert hermes.ran == {"rm -rf ./b": "once"} and hermes.queue == [["r-a", "rm -rf ./a"]]
    assert prompts._stored_card("assistant", a)["status"] == "pending", "the other still waits"
    assert await answer(prompts, a, "deny") == "denied"
    assert hermes.ran == {"rm -rf ./b": "once", "rm -rf ./a": "deny"}


async def test_deny_one_and_allow_the_other(gw, prompts, hermes):
    a, b = await ask_two(prompts, hermes)
    assert await answer(prompts, b, "deny", reason="no") == "denied"
    assert await answer(prompts, a, "once") == "allowed_once"
    assert hermes.ran == {"rm -rf ./a": "once", "rm -rf ./b": "deny"}


async def test_an_approval_that_ran_out_never_answers_the_other(gw, prompts, hermes):
    a, b = await ask_two(prompts, hermes)
    del hermes.queue[0]  # Hermes stopped waiting for the first
    assert await answer(prompts, a, "once") == "expired"
    assert hermes.ran == {} and prompts._stored_card("assistant", a)["status"] == "expired"
    assert await answer(prompts, b, "once") == "allowed_once"
    assert hermes.ran == {"rm -rf ./b": "once"}


async def test_the_same_command_twice_is_two_requests(gw, prompts, hermes):
    a, b = await ask_two(prompts, hermes, commands=("make clean", "make clean"))
    assert await answer(prompts, b, "deny") == "denied"
    assert hermes.queue == [["r-a", "make clean"]]
    assert await answer(prompts, a, "once") == "allowed_once" and hermes.queue == []


async def test_a_typed_approve_closes_only_the_one_it_answered(gw, prompts, hermes):
    a, b = await ask_two(prompts, hermes)
    prompts.resolvers.waiting = lambda kind, session_key, request_id: any(e[0] == request_id for e in hermes.queue)
    del hermes.queue[0]  # the typed /approve took the oldest
    await prompts.user_message("assistant", "/approve")
    await asyncio.gather(*prompts._tasks)
    assert [prompts._stored_card("assistant", c)["status"] for c in (a, b)] == ["answered_in_chat", "pending"]


async def test_without_ids_only_the_oldest_can_be_answered(gw, prompts, hermes):
    a, b = await ask_two(prompts, hermes, ids=(None, None))
    with pytest.raises(PromptError, match="An older request is still waiting"):
        await answer(prompts, b, "once")
    assert hermes.ran == {} and prompts._stored_card("assistant", b)["status"] == "pending"
    assert await answer(prompts, a, "deny") == "denied"
    assert await answer(prompts, b, "once") == "allowed_once"
    assert hermes.ran == {"rm -rf ./a": "deny", "rm -rf ./b": "once"}


async def test_without_ids_one_that_ran_out_is_refused_and_does_not_block_for_long(gw, prompts, hermes):
    now = [NOW]
    prompts._clock = lambda: now[0]
    a = (await ask_two(prompts, hermes, ids=(None,), commands=("rm -rf ./a",)))[0]
    now[0] += timedelta(seconds=200)
    b = (await ask_two(prompts, hermes, ids=(None,), commands=("rm -rf ./b",)))[0]
    now[0] += timedelta(seconds=101)  # a is past its five minutes; Hermes may still be dropping it
    with pytest.raises(PromptError, match="ran out of time"):
        await answer(prompts, a, "once")
    with pytest.raises(PromptError, match="An older request"):
        await answer(prompts, b, "once")
    now[0] += timedelta(seconds=30)
    assert await answer(prompts, b, "once") == "allowed_once" and hermes.ran == {"rm -rf ./b": "once"}


# ---- questions -------------------------------------------------------------------

async def ask_question(prompts, choices=("Ramen512", "Kemuri"), multi=False, clarify_id="q1"):
    message_id = await prompts.ask_question("assistant", "sess-1", "Which venue?", list(choices) if choices else None,
                                            clarify_id, multi_select=multi)
    return message_id[len("card-"):]


async def test_question_card_and_choice_answer(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    card_id = await ask_question(prompts)
    msg = await recv(ws)
    assert msg["data"]["role"] == "question" and msg["data"]["text"] == "Asks: Which venue?"
    assert msg["data"]["card"]["choices"] == ["Ramen512", "Kemuri"] and not msg["data"]["card"]["multi_select"]
    await ws.send(respond(store, card_id, answers=["Kemuri"]))
    got = await drain(ws)
    assert hermes.answers == [("q1", "Kemuri")]
    card = next(m for m in got if m["type"] == "chat.message")["data"]["card"]
    assert card["status"] == "answered" and card["answer"] == "Kemuri"
    await ws.close()


async def test_multi_select_and_typed_answers(gw, store, prompts, hermes):
    hermes.pending_questions = {"q1", "q2"}
    ws = await phone(gw, store)
    multi = await ask_question(prompts, choices=["Mon", "Tue", "Wed"], multi=True, clarify_id="q1")
    other = await ask_question(prompts, clarify_id="q2")
    await drain(ws)
    await ws.send(respond(store, multi, answers=["Tue", "Mon"]))
    await drain(ws)
    await ws.send(respond(store, other, msg_id="r2", text="Somewhere quiet"))
    await drain(ws)
    assert hermes.answers == [("q1", json.dumps(["Tue", "Mon"])), ("q2", "Somewhere quiet")]
    await ws.close()


async def test_single_choice_question_rejects_two_answers_and_unknown_options(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    card_id = await ask_question(prompts)
    await recv(ws)
    for data in ({"answers": ["Ramen512", "Kemuri"]}, {"answers": ["Elsewhere"]}, {"text": "  "}):
        await ws.send(respond(store, card_id, **data))
        assert (await recv(ws))["data"]["code"] == "INVALID_ANSWER"
    assert hermes.answers == []
    await ws.close()


async def test_retired_question_closes(gw, store, prompts):
    ws = await phone(gw, store)
    await ask_question(prompts)
    await recv(ws)
    await prompts.question_retired("q1")
    assert (await recv(ws))["data"]["card"]["status"] == "closed"
    await ws.close()


async def test_turn_end_closes_whatever_hermes_stopped_waiting_on(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    await ask_question(prompts)
    await ask_approval(prompts)
    await drain(ws)
    hermes.waiting_now = False
    await prompts.turn_ended("assistant")
    statuses = [m["data"]["card"]["status"] for m in await drain(ws)]
    assert statuses == ["closed", "closed"]
    await ws.close()


# ---- restarts and history --------------------------------------------------------

async def test_cards_from_a_previous_run_expire_on_startup(gw, store, prompts):
    await ask_approval(prompts)
    await ask_question(prompts)
    fresh = Prompts(lambda: gw)   # Hermes restarted: nothing is waiting any more
    assert await fresh.expire_leftovers() == 2
    assert store.pending_cards() == []
    device_id, tok = store.register_device()
    ws = await hello_rev(gw, store, device_id, tok, since_rev=0)
    await recv(ws)
    assert [m["data"]["card"]["status"] for m in await drain(ws)] == ["expired", "expired"]
    await ws.close()


async def test_card_from_a_past_run_answered_gets_its_status(gw, store, prompts):
    card_id = await ask_approval(prompts)
    fresh = Prompts(lambda: gw)
    await fresh.expire_leftovers()
    gw.prompts = fresh
    ws = await phone(gw, store)
    await ws.send(respond(store, card_id, choice="once"))
    ack = await recv(ws)
    assert ack["type"] == "prompt.respond.ack" and ack["data"]["status"] == "expired"
    await ws.close()


async def test_service_wires_prompts_and_expires_leftovers(tmp_path):
    from lekora.plugin import LekoraConfig, LekoraService

    class Bridge:
        async def deliver_to_agent(self, profile_id, text, message_id):
            pass

    cfg = LekoraConfig(db_path=str(tmp_path / "lekora.db"), listen_host="127.0.0.1",
                       profiles=[{"profile_id": "assistant", "name": "A", "avatar": "x"}])
    svc = LekoraService(Bridge(), cfg, check_version=False)
    await svc.start()
    await svc.prompts.ask_approval("assistant", "s", "ls", "why", ["once", "deny"])
    await svc.stop()
    svc2 = LekoraService(Bridge(), cfg, check_version=False)
    await svc2.start()
    try:
        assert svc2.gateway.prompts is svc2.prompts
        assert svc2.store.pending_cards() == []
    finally:
        await svc2.stop()


# ---- slash-command confirmations (/new) ------------------------------------------------

HERMES_NEW_PROMPT = ("⚠️ **Confirm /new**\n\nThis starts a fresh session and discards the current conversation history."
                     "\n\nChoose:\n• **Approve Once** — proceed this time only\n• **Always Approve** — proceed and "
                     "silence this prompt permanently\n• **Cancel** — keep current conversation\n\n"
                     "_Text fallback: reply `/approve`, `/always`, or `/cancel`._")


@pytest.fixture
def confirmer():
    calls = []

    async def confirm(session_key, confirm_id, choice):
        calls.append((session_key, confirm_id, choice))
        if confirm_id == "gone":
            return False, None
        return True, ("✨ New session started." if choice != "cancel" else "Cancelled /new.")
    return calls, confirm


async def ask_confirm(prompts, confirm_id="7"):
    message_id = await prompts.ask_confirm("assistant", "sess-1", "⚠️ **Confirm /new**", HERMES_NEW_PROMPT, confirm_id)
    return message_id[len("card-"):]


async def test_confirmation_card_shows_only_what_it_does(gw, store, prompts):
    ws = await phone(gw, store)
    card_id = await ask_confirm(prompts)
    msg = await recv(ws)
    assert msg["data"]["role"] == "confirm" and msg["data"]["text"] == "Confirm /new"
    card = msg["data"]["card"]
    assert card["id"] == card_id and card["title"] == "Confirm /new"
    assert card["description"] == "This starts a fresh session and discards the current conversation history."
    assert card["choices"] == ["once", "always", "cancel"] and card["expires_at"] == "2026-11-08T23:15:00Z"
    await ws.close()


@pytest.mark.parametrize("choice,status,follow_up", [("once", "confirmed_once", "✨ New session started."),
                                                     ("cancel", "cancelled", "Cancelled /new.")])
async def test_confirmation_runs_through_hermes(gw, store, prompts, confirmer, choice, status, follow_up):
    calls, confirm = confirmer
    prompts.resolvers.confirm = confirm
    ws = await phone(gw, store)
    card_id = await ask_confirm(prompts)
    await recv(ws)
    await ws.send(respond(store, card_id, choice=choice))
    got = await drain(ws)
    assert calls == [("sess-1", "7", choice)]
    assert next(m for m in got if m["type"] == "prompt.respond.ack")["data"]["status"] == status
    messages = [m["data"] for m in got if m["type"] == "chat.message"]
    assert messages[0]["card"]["status"] == status
    assert {"role": "system", "text": follow_up}.items() <= messages[1].items()   # Hermes' result as a small line
    await ws.send(respond(store, card_id, choice="once", msg_id="r2"))   # a second tap does nothing
    assert (await recv(ws))["data"]["status"] == status and len(calls) == 1
    await ws.close()


async def test_lekoras_own_new_is_confirmed_once_for_a_delete(gw, store, prompts, confirmer):
    """Deleting the chat Lekora is on sends /new itself; the user confirmed the delete, so Hermes'
    "confirm /new?" card is answered once (only a waiting /new card in that chat)."""
    calls, confirm = confirmer
    prompts.resolvers.confirm = confirm
    assert await prompts.confirm_waiting("assistant", "/new") is False, "nothing waiting"
    await ask_confirm(prompts)
    assert await prompts.confirm_waiting("coder", "/new") is False, "another chat's card is left alone"
    assert await prompts.confirm_waiting("assistant", "/undo") is False, "another command's card is left alone"
    assert await prompts.confirm_waiting("assistant", "/new") is True
    assert calls == [("sess-1", "7", "once")]
    assert await prompts.confirm_waiting("assistant", "/new") is False, "answered once"


async def test_confirmation_hermes_dropped_is_expired(gw, store, prompts, confirmer):
    calls, confirm = confirmer
    prompts.resolvers.confirm = confirm
    ws = await phone(gw, store)
    card_id = await ask_confirm(prompts, confirm_id="gone")
    await recv(ws)
    await ws.send(respond(store, card_id, choice="once"))
    ack = next(m for m in await drain(ws) if m["type"] == "prompt.respond.ack")
    assert ack["data"]["status"] == "expired"
    await ws.close()


async def test_any_typed_message_rechecks_a_confirmation(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    await ask_confirm(prompts)
    await recv(ws)
    hermes.waiting_now = False   # Hermes dropped it when the next message arrived
    await ws.send(env(store, "chat.send", {"text": "never mind"}, profile_id="assistant"))
    cards = [m["data"]["card"] for m in await drain(ws, timeout=0.5) if "card" in m.get("data", {})]
    assert cards and cards[-1]["status"] == "answered_in_chat"
    await ws.close()


# ---- pickers: /model and choices (/reasoning, /fast) ------------------------------------

PROVIDERS = [
    {"slug": "anthropic", "name": "Anthropic", "models": ["claude-opus-5-5", "claude-sonnet-5-5"],
     "is_current": True, "total_models": 2, "source": "built-in"},
    {"slug": "openrouter", "name": "OpenRouter", "models": ["x/fast-1"], "is_current": False,
     "total_models": 120, "model_labels": {"x/fast-1": "Free"}},
]


async def ask_model(prompts, picked):
    async def on_selected(chat_id, model, provider):
        picked.append((chat_id, model, provider))
        return f"Model switched to `{model}`\nProvider: {provider}"
    message_id = await prompts.ask_model("assistant", "sess-1", PROVIDERS, "claude-opus-5-5", "anthropic", on_selected)
    return message_id[len("card-"):]


async def test_model_picker_card_and_switch(gw, store, prompts):
    picked = []
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, picked)
    msg = await recv(ws)
    card = msg["data"]["card"]
    assert msg["data"]["role"] == "model" and msg["data"]["text"] == "Choose a model (now claude-opus-5-5)"
    assert card["current_model"] == "claude-opus-5-5" and card["current_provider"] == "anthropic"
    assert card["providers"][1] == {"slug": "openrouter", "name": "OpenRouter", "models": ["x/fast-1"],
                                    "is_current": False, "total_models": 120, "model_labels": {"x/fast-1": "Free"}}
    await ws.send(respond(store, card_id, model="claude-sonnet-5-5", provider="anthropic"))
    got = await drain(ws)
    assert picked == [("assistant", "claude-sonnet-5-5", "anthropic")]
    assert next(m for m in got if m["type"] == "prompt.respond.ack")["data"]["status"] == "chosen"
    updates = [m["data"] for m in got if m["type"] == "chat.message"]
    assert updates[0]["card"]["status"] == "chosen"
    assert updates[0]["card"]["chosen"] == {"model": "claude-sonnet-5-5", "provider": "anthropic", "provider_name": "Anthropic"}
    assert updates[1]["role"] == "system" and updates[1]["text"].startswith("Model switched to")
    await ws.close()


async def test_expensive_model_asks_first(gw, store, prompts):
    picked = []
    prompts.resolvers.model_warning = lambda model, provider: "This model costs $75 per million output tokens."
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, picked)
    await recv(ws)
    await ws.send(respond(store, card_id, model="claude-opus-5-5", provider="anthropic"))
    ack = await recv(ws)
    assert ack["data"] == {"card_id": card_id, "status": "needs_confirmation",
                           "message": "This model costs $75 per million output tokens."}
    assert picked == []
    await ws.send(respond(store, card_id, msg_id="r2", model="claude-opus-5-5", provider="anthropic", confirmed=True))
    await drain(ws)
    assert picked == [("assistant", "claude-opus-5-5", "anthropic")]
    await ws.close()


async def test_model_not_offered_is_rejected(gw, store, prompts):
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, [])
    await recv(ws)
    await ws.send(respond(store, card_id, model="claude-opus-5-5", provider="openrouter"))
    assert (await recv(ws))["data"]["code"] == "INVALID_ANSWER"
    await ws.close()


async def test_new_picker_replaces_the_old_one_and_typing_leaves_it(gw, store, prompts, hermes):
    ws = await phone(gw, store)
    first = await ask_model(prompts, [])
    await recv(ws)
    hermes.waiting_now = False
    await prompts.turn_ended("assistant")                       # pickers aren't Hermes turns
    await ws.send(env(store, "chat.send", {"text": "hello"}, profile_id="assistant"))
    assert not [m for m in await drain(ws, timeout=0.3) if "card" in m.get("data", {})]
    second = await ask_model(prompts, [])
    got = [m["data"]["card"] for m in await drain(ws) if "card" in m.get("data", {})]
    assert [(c["id"], c["status"]) for c in got] == [(first, "closed"), (second, "pending")]
    await ws.close()


async def test_choice_picker(gw, store, prompts):
    chosen = []

    async def on_choice(chat_id, value):
        chosen.append(value)
        return f"Reasoning set to {value} (this session)"
    ws = await phone(gw, store)
    message_id = await prompts.ask_choice("assistant", "sess-1", "**Reasoning**: medium (session)",
                                          [{"value": "low", "label": "Low", "is_current": False},
                                           {"value": "medium", "label": "Medium", "is_current": True}], on_choice)
    card_id = message_id[len("card-"):]
    msg = await recv(ws)
    assert msg["data"]["role"] == "choice" and msg["data"]["card"]["options"][1]["is_current"]
    assert msg["data"]["card"]["title"] == "**Reasoning**: medium (session)"
    await ws.send(respond(store, card_id, choice="high"))
    assert (await recv(ws))["data"]["code"] == "INVALID_ANSWER"
    await ws.send(respond(store, card_id, msg_id="r2", choice="low"))
    got = await drain(ws)
    assert chosen == ["low"]
    card = next(m for m in got if m["type"] == "chat.message")["data"]["card"]
    assert card["status"] == "chosen" and card["answer"] == "Low"
    assert any(m["data"].get("text") == "Reasoning set to low (this session)" for m in got if m["type"] == "chat.message")
    await ws.close()


async def test_failing_picker_callback(gw, store, prompts):
    async def broken(*args):
        raise RuntimeError("provider down")
    ws = await phone(gw, store)
    message_id = await prompts.ask_choice("assistant", "s", "Fast mode", [{"value": "on", "label": "On"}], broken)
    await recv(ws)
    await ws.send(respond(store, message_id[len("card-"):], choice="on"))
    ack = next(m for m in await drain(ws) if m["type"] == "prompt.respond.ack")
    assert ack["data"]["status"] == "failed"
    await ws.close()



WARNING = ("⚠️ **Expensive Model Warning**\n\n!!! EXPENSIVE MODEL WARNING !!!\n\nx/fast-1 costs $75.\n\n"
           "Confirm only if you intend to use this model.\n\n"
           "_Text fallback: reply `/approve` to switch or `/cancel` to keep the current model._")


class HermesModelCommand:
    """Stands in for Hermes handling "/model … --session/--global": it switches, refuses in words, asks
    first (``asks``), or says nothing for now."""

    def __init__(self, prompts, answer="Model switched to `{}`\nProvider: X", asks=None):
        self.prompts, self.answer, self.asks = prompts, answer, asks
        self.sent, self.confirmed, self.switched = [], [], []
        self.waiting = None
        prompts.send_command_as = self.send
        prompts.resolvers.confirm = self.confirm

    async def send(self, chat_id, text, message_id):
        self.sent.append((chat_id, text))
        self.message_id = message_id
        model = text.split()[1]
        if self.asks:
            self.waiting = (f"c{len(self.sent)}", model)
            await self.prompts.ask_confirm(chat_id, "sess-1", "Expensive Model Warning", self.asks, self.waiting[0])
        elif self.answer is not None:
            if self.answer.startswith("Model switched"):
                self.switched.append(model)
            assert self.prompts.silent_reply(message_id, self.answer.format(model)), "not shown in the chat"

    async def confirm(self, session_key, confirm_id, choice):
        self.confirmed.append((confirm_id, choice))
        if self.waiting is None or self.waiting[0] != confirm_id:
            return False, None
        model, self.waiting = self.waiting[1], None
        if choice == "cancel":
            return True, "Model switch cancelled"
        self.switched.append(model)
        return True, f"Model switched to `{model}`\nProvider: X"


def ack_of(messages):
    return next(m for m in messages if m["type"] == "prompt.respond.ack")["data"]


async def test_model_for_this_chat_or_as_the_default_uses_hermes_own_flags(gw, store, prompts):
    hermes = HermesModelCommand(prompts)
    picked = []
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, picked)
    await recv(ws)
    await ws.send(respond(store, card_id, model="claude-sonnet-5-5", provider="anthropic", scope="global"))
    got = await drain(ws)
    assert ack_of(got) == {"card_id": card_id, "status": "chosen", "switched": True}, "Hermes confirmed it"
    messages = [m["data"] for m in got if m["type"] == "chat.message"]
    assert messages[0]["card"]["chosen"]["scope"] == "global"
    assert messages[1]["role"] == "system" and messages[1]["text"].startswith("Model switched to")
    assert hermes.sent == [("assistant", "/model claude-sonnet-5-5 --provider anthropic --global")]
    assert picked == [], "not through the picker callback"
    second = await ask_model(prompts, picked)
    await drain(ws)
    await ws.send(respond(store, second, msg_id="r2", model="x/fast-1", provider="openrouter", scope="session"))
    await drain(ws)
    assert hermes.sent[-1] == ("assistant", "/model x/fast-1 --provider openrouter --session")
    await ws.close()


async def test_hermes_question_about_a_model_is_asked_once_in_the_picker(gw, store, prompts):
    hermes = HermesModelCommand(prompts, asks=WARNING)
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, [])
    await recv(ws)
    pick = {"model": "x/fast-1", "provider": "openrouter", "scope": "session"}
    await ws.send(respond(store, card_id, **pick))
    got = await drain(ws)
    assert ack_of(got) == {"card_id": card_id, "status": "needs_confirmation",
                           "message": "!!! EXPENSIVE MODEL WARNING !!!\n\nx/fast-1 costs $75.\n\n"
                                      "Confirm only if you intend to use this model."}
    assert not [m for m in got if m["type"] == "chat.message"], "no second question in the chat"
    assert hermes.confirmed == [] and hermes.switched == [], "nothing without the user's tap"
    await ws.send(respond(store, card_id, msg_id="r2", confirmed=True, **pick))
    got = await drain(ws)
    assert ack_of(got)["status"] == "chosen"
    assert hermes.confirmed == [("c1", "once")] and hermes.switched == ["x/fast-1"]
    assert len(hermes.sent) == 1, "the switch goes on where Hermes left it"
    await ws.close()


async def test_a_yes_is_only_for_the_model_hermes_asked_about(gw, store, prompts):
    hermes = HermesModelCommand(prompts, asks=WARNING)
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, [])
    await recv(ws)
    # "Confirmed" without a question from Hermes is no answer: Hermes asks.
    await ws.send(respond(store, card_id, model="x/fast-1", provider="openrouter", scope="session", confirmed=True))
    assert ack_of(await drain(ws))["status"] == "needs_confirmation"
    # Another scope, or another model: the first question is answered no, and Hermes asks again.
    await ws.send(respond(store, card_id, msg_id="r2", model="x/fast-1", provider="openrouter", scope="global", confirmed=True))
    assert ack_of(await drain(ws))["status"] == "needs_confirmation"
    assert hermes.confirmed == [("c1", "cancel")] and hermes.switched == []
    # Put away: answered no, so a typed "yes" can't switch it later.
    await ws.send(respond(store, card_id, msg_id="r3", cancel=True))
    await drain(ws)
    assert hermes.confirmed[-1] == ("c2", "cancel") and hermes.switched == []
    await ws.close()


async def test_typing_drops_the_question_about_a_model(gw, store, prompts):
    hermes = HermesModelCommand(prompts, asks=WARNING)
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, [])
    await recv(ws)
    pick = {"model": "x/fast-1", "provider": "openrouter", "scope": "session"}
    await ws.send(respond(store, card_id, **pick))
    await drain(ws)
    await ws.send(env(store, "chat.send", {"text": "yes"}, profile_id="assistant"))
    await drain(ws)
    assert hermes.confirmed == [("c1", "cancel")]
    await ws.send(respond(store, card_id, msg_id="r2", confirmed=True, **pick))
    assert ack_of(await drain(ws))["status"] == "needs_confirmation", "asked again"
    assert hermes.switched == []
    await ws.close()


async def test_a_switch_hermes_refuses_says_why_and_can_be_tried_again(gw, store, prompts):
    hermes = HermesModelCommand(prompts, answer="Error: no key for this provider")
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, [])
    await recv(ws)
    pick = {"model": "x/fast-1", "provider": "openrouter", "scope": "session"}
    await ws.send(respond(store, card_id, **pick))
    got = await drain(ws)
    assert [m["type"] for m in got] == ["error"] and got[0]["data"]["reason"] == "Error: no key for this provider"
    hermes.answer = "Model switched to `{}`"
    await ws.send(respond(store, card_id, msg_id="r2", **pick))
    assert ack_of(await drain(ws))["status"] == "chosen"
    await ws.close()


async def test_a_switch_hermes_is_slow_to_confirm_is_only_asked(gw, store, prompts):
    hermes = HermesModelCommand(prompts, answer=None)
    prompts.switch_timeout = 0.05
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, [])
    await recv(ws)
    await ws.send(respond(store, card_id, model="x/fast-1", provider="openrouter", scope="session"))
    assert ack_of(await drain(ws))["status"] == "asked"
    assert not prompts.silent_reply(hermes.message_id, "Model switched to `x/fast-1`"), "its late reply shows in the chat"
    late = await prompts.ask_confirm("assistant", "sess-1", "Expensive Model Warning", WARNING, "9")
    assert any(m["data"].get("card", {}).get("id") == late[len("card-"):] for m in await drain(ws)), "and a late question"
    await ws.close()


async def test_other_requests_are_answered_while_a_switch_waits(gw, store, prompts, hermes):
    """The phone's messages and approvals aren't held up by a slow switch; a second tap waits its turn."""
    sent = []

    async def send(chat_id, text, message_id):
        sent.append((text, message_id))
    prompts.send_command_as = send
    ws = await phone(gw, store)
    approval = await ask_approval(prompts)
    card_id = await ask_model(prompts, [])
    await drain(ws)
    pick = {"model": "x/fast-1", "provider": "openrouter", "scope": "session"}
    await ws.send(respond(store, card_id, msg_id="slow", **pick))
    await ws.send(respond(store, card_id, msg_id="again", **pick))
    await ws.send(env(store, "commands.list", {}, profile_id="assistant", msg_id="other"))
    await ws.send(respond(store, approval, msg_id="ok", choice="once"))
    got = await drain(ws, timeout=0.5)
    answered = [m["id"] for m in got if m["type"] in ("commands.list.result", "prompt.respond.ack", "error")]
    assert answered == ["other", "ok"], "at once, with Hermes still silent about the switch"
    assert len(sent) == 1, "the second tap waits"
    assert prompts.silent_reply(sent[0][1], "Model switched to `x/fast-1`")
    got = await drain(ws, timeout=0.5)
    acks = [(m["id"], m["data"]["status"]) for m in got if m["type"] == "prompt.respond.ack"]
    assert acks == [("slow", "chosen"), ("again", "chosen")], "in order; the second only hears how it is"
    assert len(sent) == 1, "switched once"
    await ws.close()


async def test_cancel_and_a_newer_picker_during_a_switch(gw, store, prompts):
    sent = []

    async def send(chat_id, text, message_id):
        sent.append(message_id)
    answers = []

    async def confirm(session_key, confirm_id, choice):
        answers.append((confirm_id, choice))
        return True, "Model switch cancelled"
    prompts.send_command_as, prompts.resolvers.confirm = send, confirm
    ws = await phone(gw, store)
    pick = {"model": "x/fast-1", "provider": "openrouter", "scope": "session"}
    # Put away while Hermes is still at it: its question is then answered no.
    first = await ask_model(prompts, [])
    await drain(ws)
    await ws.send(respond(store, first, msg_id="a", **pick))
    await ws.send(respond(store, first, msg_id="b", cancel=True))
    await drain(ws, timeout=0.3)
    await prompts.ask_confirm("assistant", "sess-1", "Expensive Model Warning", WARNING, "1")
    got = await drain(ws, timeout=0.5)
    acks = [(m["id"], m["data"]["status"]) for m in got if m["type"] == "prompt.respond.ack"]
    assert acks == [("a", "needs_confirmation"), ("b", "closed")] and answers == [("1", "cancel")]
    # A newer picker replaced it: the same.
    second = await ask_model(prompts, [])
    await drain(ws)
    await ws.send(respond(store, second, msg_id="c", **pick))
    await drain(ws, timeout=0.3)
    await ask_model(prompts, [])
    await prompts.ask_confirm("assistant", "sess-1", "Expensive Model Warning", WARNING, "2")
    got = await drain(ws, timeout=0.5)
    assert ack_of(got)["status"] == "closed" and answers[-1] == ("2", "cancel")
    await ws.close()


async def test_other_confirmations_stay_cards_while_switching(gw, store, prompts):
    prompts.switch_timeout = 0.3
    sent = asyncio.Event()

    async def send(chat_id, text, message_id):
        sent.set()
    prompts.send_command_as = send
    ws = await phone(gw, store)
    card_id = await ask_model(prompts, [])
    await recv(ws)
    await ws.send(respond(store, card_id, model="x/fast-1", provider="openrouter", scope="session"))
    await sent.wait()
    await prompts.ask_confirm("assistant", "sess-1", "⚠️ **Confirm /new**", "⚠️ **Confirm /new**\n\nStarts over.", "3")
    got = await drain(ws, timeout=0.8)
    assert any(m["data"].get("card", {}).get("kind") == "confirm" for m in got)
    assert ack_of(got)["status"] == "asked"
    await ws.close()


def test_only_hermes_own_words_mean_switched():
    assert hermes_switched("Model switched to `x/fast-1`\nProvider: OpenRouter")
    for text in ("", "Error: nope", "Model switch to x failed (boom); staying on y.",
                 "Agent is running — wait or /stop first, then switch models."):
        assert not hermes_switched(text)


async def test_batch_only_models_are_not_offered(gw, store, prompts):
    providers = [{"slug": "openrouter", "name": "OpenRouter", "models": ["x/fast-1", "x/fast-1:batch"], "total_models": 10},
                 {"slug": "mine", "name": "Mine", "models": ["local:batch"]}]
    ws = await phone(gw, store)
    await prompts.ask_model("assistant", "s", providers, "x/fast-1", "openrouter", None)
    rows = (await recv(ws))["data"]["card"]["providers"]
    assert rows[0]["models"] == ["x/fast-1"] and rows[0]["total_models"] == 9
    assert rows[1]["models"] == ["local:batch"], "only OpenRouter's ending"
    await ws.close()


# ---- the Model button: straight to the picker, nothing in the chat (docs/model-picker.md) ----

def model_button(prompts, picked, reply_text=None):
    """Stands in for Hermes receiving the Model button's /model: it opens its picker (or, when the
    agent is busy, answers with text, replying to that message's id)."""
    sent = []

    async def send_command_as(chat_id, text, message_id):
        sent.append((chat_id, text, message_id))
        if reply_text is not None:
            assert prompts.silent_reply(message_id, reply_text)
            return
        await ask_model(prompts, picked)
    prompts.send_command_as = send_command_as
    return sent


async def test_model_button_opens_the_picker_with_nothing_in_the_chat(gw, store, prompts):
    picked = []
    sent = model_button(prompts, picked)
    a, b = await phone(gw, store, "a"), await phone(gw, store, "b")
    rev = store.current_rev()
    await a.send(env(store, "model.picker", {}, profile_id="assistant", msg_id="m1"))
    result = await recv(a)
    assert result["type"] == "model.picker.result" and result["id"] == "m1"
    card = result["data"]["card"]
    assert card["kind"] == "model" and card["status"] == "pending" and card["current_model"] == "claude-opus-5-5"
    assert [(c, t) for c, t, _ in sent] == [("assistant", "/model")]
    assert sent[0][2].startswith("lekora-model-")
    assert store.current_rev() == rev, "no /model line and no card saved"
    assert await drain(b, timeout=0.3) == [], "other phones see nothing"
    # Choosing still goes through Hermes' own callback; only its confirmation reaches the chat.
    await a.send(respond(store, card["id"], model="claude-sonnet-5-5", provider="anthropic"))
    got = await drain(a)
    assert next(m for m in got if m["type"] == "prompt.respond.ack")["data"]["status"] == "switched"
    assert picked == [("assistant", "claude-sonnet-5-5", "anthropic")]
    lines = [m["data"] for m in got if m["type"] == "chat.message"]
    assert len(lines) == 1 and lines[0]["role"] == "system" and "card" not in lines[0]
    # After a reconnect (or on a new phone) the chat has only that line.
    events = store.fetch_events_since(0)
    assert [e.payload["role"] for e in events] == ["system"]
    await a.close()
    await b.close()


async def test_model_button_picker_for_this_chat_or_as_default(gw, store, prompts):
    model_button(prompts, [])
    ws = await phone(gw, store)
    await ws.send(env(store, "model.picker", {}, profile_id="assistant", msg_id="m1"))
    card = (await recv(ws))["data"]["card"]
    hermes = HermesModelCommand(prompts)
    await ws.send(respond(store, card["id"], model="x/fast-1", provider="openrouter", scope="global"))
    got = await drain(ws)
    assert ack_of(got)["status"] == "switched", "Hermes confirmed it"
    lines = [m["data"] for m in got if m["type"] == "chat.message"]
    assert len(lines) == 1 and lines[0]["role"] == "system" and "card" not in lines[0]
    assert hermes.sent == [("assistant", "/model x/fast-1 --provider openrouter --global")]
    await ws.close()


async def test_model_button_cancelled_leaves_nothing(gw, store, prompts):
    model_button(prompts, [])
    ws = await phone(gw, store)
    rev = store.current_rev()
    await ws.send(env(store, "model.picker", {}, profile_id="assistant", msg_id="m1"))
    card = (await recv(ws))["data"]["card"]
    assert prompts.pending_count() == 1
    await ws.send(respond(store, card["id"], cancel=True))
    ack = await recv(ws)
    assert ack["data"] == {"card_id": card["id"], "status": "closed"}
    assert prompts.pending_count() == 0 and store.current_rev() == rev
    await ws.send(respond(store, card["id"], msg_id="r2", model="claude-sonnet-5-5", provider="anthropic"))
    assert (await recv(ws))["data"]["code"] == "UNKNOWN_CARD"
    await ws.close()


async def test_model_button_when_hermes_answers_in_words(gw, store, prompts):
    model_button(prompts, [], reply_text="Agent is running — wait or /stop first, then switch models.")
    ws = await phone(gw, store)
    rev = store.current_rev()
    await ws.send(env(store, "model.picker", {}, profile_id="assistant", msg_id="m1"))
    err = await recv(ws)
    assert err["type"] == "error" and err["id"] == "m1" and err["data"]["code"] == "UNAVAILABLE"
    assert err["data"]["reason"].startswith("Agent is running")
    assert store.current_rev() == rev
    assert not prompts.silent_reply("lekora-other", "hello"), "other replies go to the chat as usual"
    await ws.close()


async def test_model_button_when_hermes_never_answers(gw, store, prompts):
    async def nothing(chat_id, text, message_id):
        pass
    prompts.send_command_as = nothing
    prompts.picker_timeout = 0.1
    ws = await phone(gw, store)
    await ws.send(env(store, "model.picker", {}, profile_id="assistant", msg_id="m1"))
    err = await recv(ws)
    assert err["data"]["code"] == "UNAVAILABLE" and "didn't open" in err["data"]["reason"]
    await ws.send(env(store, "model.picker", {}, profile_id="nobody", msg_id="m2"))
    assert (await recv(ws))["data"]["code"] == "UNKNOWN_PROFILE"
    await ws.close()


async def test_model_button_and_typed_model_cards_dont_replace_each_other(gw, store, prompts):
    model_button(prompts, [])
    ws = await phone(gw, store)
    typed = await ask_model(prompts, [])
    await recv(ws)
    await ws.send(env(store, "model.picker", {}, profile_id="assistant", msg_id="m1"))
    first = (await recv(ws))["data"]["card"]["id"]
    assert not [m for m in await drain(ws, timeout=0.3) if m["type"] == "chat.message"], "the typed card stays open"
    await ws.send(env(store, "model.picker", {}, profile_id="assistant", msg_id="m2"))
    second = (await recv(ws))["data"]["card"]["id"]
    assert second != first and prompts.pending_count() == 2   # the typed one and the newest button one
    await ws.send(respond(store, first, cancel=True))
    assert (await recv(ws))["type"] == "error"                 # replaced: no longer known
    await ws.send(respond(store, typed, msg_id="r2", cancel=True))
    got = await drain(ws)
    assert next(m for m in got if m["type"] == "prompt.respond.ack")["data"]["status"] == "closed"
    await ws.close()


async def test_only_pickers_can_be_cancelled(gw, store, prompts):
    ws = await phone(gw, store)
    card_id = await ask_approval(prompts)
    await recv(ws)
    await ws.send(respond(store, card_id, cancel=True))
    assert (await recv(ws))["data"]["code"] == "INVALID_ANSWER"
    await ws.close()
