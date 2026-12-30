"""Two approvals waiting in Hermes' own queue (docs/prompts.md): each card's answer reaches the command shown
on it. Runs only where Hermes is installed, in a throwaway Hermes home; nothing is run."""

import asyncio
import inspect
import os
import threading
from datetime import datetime, timezone
from types import SimpleNamespace

import pytest

# Importing gateway.run fixes the Hermes home for the whole process and reads its .env: only in a process of
# its own, started with a throwaway HERMES_HOME (docs/HANDOFF.md).
if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("needs a process of its own (LEKORA_TEST_ALONE=1 and a throwaway HERMES_HOME)", allow_module_level=True)
try:
    from approval.gateway_wait import _await_gateway_decision
except ImportError:  # before Hermes 1.0
    _await_gateway_decision = pytest.importorskip("tools.approval_gateway_wait")._await_gateway_decision
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from gateway import run_turn_runner  # noqa: E402
from gateway.platforms import base_exec_approval  # noqa: E402
from gateway.platforms.base_exec_approval import ea_default_reason_text  # noqa: E402
from gateway.run import _redact_approval_command  # noqa: E402
from tools import approval  # noqa: E402

from lekora.hermes_adapter import LekoraAdapter, _approvals_have_ids, _hermes_resolvers  # noqa: E402
from lekora.prompts import Prompts  # noqa: E402

SESSION = "lekora-test-session"
NAMES_ITS_REQUEST = hasattr(base_exec_approval, "with_approval_kind")  # Hermes 1.x


class Phone:
    """The gateway side Prompts writes to."""

    def __init__(self):
        self.cards, self.chats, self.texts = [], [], []
        self.store = SimpleNamespace(
            events_for_chat=lambda chat: [SimpleNamespace(payload={"card": c})
                                          for c, asked_in in zip(self.cards, self.chats) if asked_in == chat],
            get_event=lambda seq: SimpleNamespace(chat=self.chats[seq]))

    async def publish_card(self, chat_id, role, text, card):
        self.cards.append(card)
        self.texts.append(text)
        self.chats.append(chat_id)
        return len(self.cards) - 1

    async def update_card(self, seq, card):
        self.cards[seq] = card

    def card(self, command):
        return next(c for c in self.cards if c["command"] == command)


@pytest.fixture
def world(tmp_path, monkeypatch):
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    phone = Phone()
    prompts = Prompts(lambda: phone, _hermes_resolvers(), clock=lambda: datetime.now(timezone.utc))
    adapter = LekoraAdapter.__new__(LekoraAdapter)  # only its approval hook, without a running Lekora
    adapter._service = SimpleNamespace(prompts=prompts)
    decided, threads = {}, []

    async def ask(command, description="recursive delete", kind=None):
        """An agent's thread asks as Hermes does, and blocks until it's answered."""
        loop, shown = asyncio.get_running_loop(), asyncio.Event()

        def notify(data):  # what TurnRunner._render_approval_sync hands the adapter
            words, more = _redact_approval_command(data["command"]), {}
            if NAMES_ITS_REQUEST:
                more = {"request_id": data.get("request_id")}
                words = data["description"] if kind else words
            sending = adapter.send_exec_approval(
                chat_id="bruce", command=words, session_key=SESSION, **more,
                description=data.get("description") or ea_default_reason_text(), smart_denied=data.get("smart_denied", False))
            if kind:
                sending = base_exec_approval.with_approval_kind(kind, sending)
            sent = asyncio.run_coroutine_threadsafe(sending, loop).result(10)
            assert sent.success, sent.error
            loop.call_soon_threadsafe(shown.set)

        def wait():
            decided[command] = _await_gateway_decision(SESSION, notify, {
                "command": command, "description": description, "pattern_key": command, "pattern_keys": [command]})

        thread = threading.Thread(target=wait, daemon=True)
        thread.start()
        threads.append(thread)
        await asyncio.wait_for(shown.wait(), 10)

    async def respond(command, choice):
        return (await prompts.respond("bruce", {"card_id": phone.card(command)["id"], "choice": choice}))[1]

    async def decision(command):
        for _ in range(100):
            if command in decided:
                return decided[command]["choice"]
            await asyncio.sleep(0.05)
        raise AssertionError(f"{command} is still waiting")

    yield SimpleNamespace(ask=ask, respond=respond, decision=decision, decided=decided, phone=phone)
    approval.resolve_gateway_approval(SESSION, "deny", resolve_all=True)
    for thread in threads:
        thread.join(5)


def test_hermes_still_has_what_lekora_uses():
    assert _approvals_have_ids()
    asks = inspect.getsource(run_turn_runner)
    assert "_redact_approval_command(approval_data.get(\"command\", \"\"))" in asks, "how the card's command is made"
    assert "approval_data.get(\"description\") or ea_default_reason_text()" in asks \
        or "_redact_approval_command(approval_data.get(\"description\")) or ea_default_reason_text()" in asks  # 1.x


async def test_the_newer_one_allowed_first_then_the_older_denied(world):
    await world.ask("rm -rf ./a")
    await world.ask("rm -rf ./b")
    assert await world.respond("rm -rf ./b", "once") == "allowed_once"
    assert await world.decision("rm -rf ./b") == "once"
    assert "rm -rf ./a" not in world.decided and world.phone.card("rm -rf ./a")["status"] == "pending"
    assert await world.respond("rm -rf ./a", "deny") == "denied"
    assert await world.decision("rm -rf ./a") == "deny"


async def test_a_card_whose_words_hermes_changed_still_finds_its_request(world):
    """Hermes 1.x adds why it asks, and shows a schedule's own words instead of a command: it says which one it is."""
    if not NAMES_ITS_REQUEST:
        pytest.skip("this Hermes doesn't say which request a card is about")
    await world.ask("rm -rf ./a")
    await world.ask("<cronjob_manage> daily", description="Every day at 9: tidy up", kind="schedule")
    card = world.phone.cards[-1]
    assert card["command"] == "Every day at 9: tidy up" and world.phone.texts[-1].startswith("Wants to schedule: ")
    assert await world.respond(card["command"], "once") == "allowed_once"  # the older one still waits
    assert await world.decision("<cronjob_manage> daily") == "once" and "rm -rf ./a" not in world.decided


async def test_one_that_is_gone_never_answers_the_other(world):
    await world.ask("rm -rf ./a")
    await world.ask("rm -rf ./b")
    first = approval.list_gateway_approvals(SESSION)[0]["request_id"]
    assert approval.withdraw_gateway_approval(SESSION, first, "test")
    assert await world.respond("rm -rf ./a", "once") == "expired"
    assert "rm -rf ./b" not in world.decided
    assert await world.respond("rm -rf ./b", "once") == "allowed_once"
    assert await world.decision("rm -rf ./b") == "once"


async def test_a_command_with_a_secret_and_no_reason_still_finds_its_request(world):
    command = "curl -H 'Authorization: Bearer sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789' https://example.com"
    await world.ask("rm -rf ./a")
    await world.ask(command, description="")
    shown = world.phone.cards[-1]
    assert "abcdefghijklmnopqrstuvwxyz" not in shown["command"], "the card never shows the secret"
    assert await world.respond(shown["command"], "once") == "allowed_once"
    assert await world.decision(command) == "once" and "rm -rf ./a" not in world.decided
