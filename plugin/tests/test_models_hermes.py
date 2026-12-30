"""Choosing a model against the real Hermes (docs/model-picker.md): its own /model handler, its own
question about an expensive model and its own words, in a throwaway Hermes home. Only the switch itself
(which would look for a provider's key) is replaced."""

import asyncio
import os
from datetime import datetime, timezone
from types import SimpleNamespace

import pytest

pytest.importorskip("gateway.slash_commands_model")
pytest.importorskip("tools.slash_confirm")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from agent.i18n import t  # noqa: E402
from gateway.platforms.event import MessageEvent  # noqa: E402
from gateway.run_busy import __dict__ as busy_module  # noqa: E402
from gateway.slash_commands_model import GatewayModelCommandsMixin  # noqa: E402
from hermes_cli.model_selection_guards import SelectionWarning  # noqa: E402

from lekora.hermes_adapter import _hermes_resolvers  # noqa: E402
from lekora.prompts import PromptError, Prompts, hermes_switched  # noqa: E402

BusyMixin = next(c for c in busy_module.values() if isinstance(c, type) and "_request_slash_confirm" in vars(c))
PROVIDERS = [{"slug": "openrouter", "name": "OpenRouter", "models": ["x/pro", "x/mini"]}]


class Phone:
    """The gateway side Prompts writes to."""

    def __init__(self):
        self.lines, self.cards, self.chats = [], [], []
        self.store = SimpleNamespace(
            events_for_chat=lambda chat: [SimpleNamespace(payload={"card": c})
                                          for c, asked_in in zip(self.cards, self.chats) if asked_in == chat],
            get_event=lambda seq: SimpleNamespace(chat=self.chats[seq - 1]))

    def phone_key(self, chat_id):
        return chat_id

    async def publish_message(self, chat_id, text, role):
        self.lines.append(text)

    async def publish_card(self, chat_id, role, text, card):
        self.cards.append(card)
        self.chats.append(chat_id)
        return len(self.cards)

    async def update_card(self, seq, card):
        pass


class Hermes(GatewayModelCommandsMixin, BusyMixin):
    config = None

    def __init__(self, prompts):
        self.prompts, self.switched, self.fails = prompts, [], None
        self._session_model_overrides = {}

    async def send_slash_confirm(self, chat_id, title, message, session_key, confirm_id, metadata=None):
        await self.prompts.ask_confirm(chat_id, session_key, title, message, confirm_id)
        return SimpleNamespace(success=True)

    def _normalize_source_for_session_key(self, source):
        return source

    def _session_key_for_source(self, source):
        return "sess"

    def _delivery_adapter_for(self, source):
        return self

    def _cached_agent_for(self, key):
        return None

    def _serving_channel_config(self, source, **kw):  # Hermes 1.x
        return None

    def _typed_command_prefix_for(self, platform):
        return "/"

    def _thread_metadata_for_source(self, source, anchor):
        return {}

    def _reply_anchor_for_event(self, event):
        return event.message_id

    async def _perform_model_switch(self, ctx, raw_input, provider, source):
        if self.fails:
            return None, t("gateway.model.error_prefix", error=self.fails)
        return SimpleNamespace(new_model=raw_input, target_provider=provider, base_url="", api_key="", model_info=None), None

    async def _commit_model_switch_locked(self, result, ctx, *, source, picker):
        self.switched.append((result.new_model, ctx.persist_global))
        return t("gateway.model.switched", model=result.new_model) + "\n" + t("gateway.model.session_only_hint")

    async def deliver(self, chat_id, text, message_id):
        event = MessageEvent(text=text, source=SimpleNamespace(platform=None, chat_id=chat_id, user_name=None, user_id=None), message_id=message_id)
        reply = await self._handle_model_command(event)
        if reply:
            assert self.prompts.silent_reply(message_id, reply)


@pytest.fixture
def world(tmp_path, monkeypatch):
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    from hermes_cli import model_selection_guards
    monkeypatch.setattr(model_selection_guards, "combined_selection_warning", lambda model, **kw: SelectionWarning(
        kind="cost", title="Expensive Model Warning", model=model, provider="openrouter",
        message=f"!!! EXPENSIVE MODEL WARNING !!!\n\n{model} costs a lot.") if model == "x/pro" else None)
    phone = Phone()
    prompts = Prompts(lambda: phone, _hermes_resolvers(), clock=lambda: datetime.now(timezone.utc))
    hermes = Hermes(prompts)
    prompts.send_command_as = hermes.deliver
    return SimpleNamespace(phone=phone, prompts=prompts, hermes=hermes)


async def choose(world, card_id, model, **more):
    return (await world.prompts.respond("bruce", {"card_id": card_id, "model": model, "provider": "openrouter",
                                                  "scope": "session", **more}))[1]


async def card(world):
    message_id = await world.prompts.ask_model("bruce", "sess", PROVIDERS, "x/mini", "openrouter", None)
    return message_id[len("card-"):]


async def test_an_expensive_model_is_asked_about_once_by_hermes_itself(world):
    from tools import slash_confirm
    card_id = await card(world)
    assert await choose(world, card_id, "x/pro") == "needs_confirmation"
    assert world.prompts.last_warning == "!!! EXPENSIVE MODEL WARNING !!!\n\nx/pro costs a lot."
    assert world.hermes.switched == [] and len(world.phone.cards) == 1, "nothing switched, no second card"
    assert slash_confirm.get_pending("sess")["command"] == "model"
    assert await choose(world, card_id, "x/pro", confirmed=True) == "chosen"
    assert world.hermes.switched == [("x/pro", False)] and slash_confirm.get_pending("sess") is None
    assert world.phone.lines[0].startswith("Model switched to `x/pro`")


async def test_put_away_answers_no(world):
    from tools import slash_confirm
    card_id = await card(world)
    await choose(world, card_id, "x/pro")
    await world.prompts.respond("bruce", {"card_id": card_id, "cancel": True})
    assert slash_confirm.get_pending("sess") is None and world.hermes.switched == []


async def test_a_refusal_in_hermes_words(world):
    world.hermes.fails = "no key for this provider"
    with pytest.raises(PromptError) as err:
        await choose(world, await card(world), "x/mini")
    assert "no key for this provider" in err.value.reason


def test_hermes_words_in_every_language():
    """An agent may speak another language than the default one: its confirmation counts, its refusals don't."""
    from agent import i18n
    languages = getattr(i18n, "SUPPORTED_LANGUAGES", None) or ["en"]
    for lang in languages:
        try:
            said = t("gateway.model.switched", lang=lang, model="x/pro")
        except TypeError:
            pytest.skip("this Hermes takes no language here")
        assert hermes_switched(said + "\nProvider: OpenRouter"), lang
        assert not hermes_switched(t("gateway.model.error_prefix", lang=lang, error="x")), lang
        assert not hermes_switched(t("gateway.model.err_switch_failed", lang=lang, model="x/pro", error="e", current="y")), lang
        assert not hermes_switched(t("gateway.model.switch_cancelled", lang=lang, model="y")), lang


def test_switched_and_not():
    assert hermes_switched(t("gateway.model.switched", model="x/pro"))
    assert not hermes_switched(t("gateway.model.error_prefix", error="x"))
    assert not hermes_switched(t("gateway.model.err_switch_failed", model="x/pro", error="e", current="y"))
    assert not hermes_switched(t("gateway.model.switch_cancelled", model="y"))
