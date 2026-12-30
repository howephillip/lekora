"""Approval and question cards (spec: docs/prompts.md), and the login card (docs/vault.md).

Hermes pauses an agent to ask for permission (risky commands) or to ask a question
(the clarify tool). The Hermes adapter hands those requests here; each becomes a card,
saved in the chat as a message with role "approval" or "question" and a ``card`` object,
so it survives restarts and reaches every phone. An answer from a phone is passed to
Hermes through its own resolve functions (given as ``Resolvers``, so this module has no
Hermes imports to load and is tested with fakes), and the card is updated for every phone.

Cards that can no longer be answered are closed with a reason: Hermes timed out the
approval, retired the question, the turn ended, the user answered by typing, or Hermes
restarted (on startup, leftovers from a previous run are marked expired).
"""

from __future__ import annotations

import asyncio
import json
import logging
import uuid
from collections import OrderedDict
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Any, Awaitable, Callable, Optional

from .openrouter_catalog import can_chat

log = logging.getLogger(__name__)

APPROVAL_CHOICES = ("once", "session", "always", "deny")
APPROVAL_STATUS = {"once": "allowed_once", "session": "allowed_session",
                   "always": "allowed_always", "deny": "denied"}
# Confirmations of slash commands such as /new (Hermes' slash_confirm).
CONFIRM_CHOICES = ("once", "always", "cancel")
CONFIRM_STATUS = {"once": "confirmed_once", "always": "confirmed_always", "cancel": "cancelled"}
CONFIRM_TIMEOUT = 300  # Hermes drops a confirmation after this many seconds
CARD_MESSAGE_PREFIX = "card-"  # the message id Hermes gets back (and edits on timeout)
# The Model button (docs/model-picker.md): Hermes' /model sent under this id, no chat line.
MODEL_PICKER_PREFIX = "lekora-model-"
MODEL_PICKER_TIMEOUT = 30.0     # seconds to wait for Hermes to hand over its model list
MODEL_SWITCH_TIMEOUT = 25.0     # seconds to wait for Hermes to say whether it switched
# Without Hermes' own id for an approval: how long after its deadline Hermes may still be taking it off its list.
APPROVAL_GRACE = timedelta(seconds=30)
MAX_REASON = 280               # Hermes caps a denial reason at this length
MAX_ANSWER = 2000


class PromptError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def hermes_switched(text: str) -> bool:
    """Whether Hermes' reply to a switch says it was made ("Model switched to `…`"), rather than why it
    wasn't. In any language Hermes has: an agent may speak another one than the default agent."""
    first = str(text or "").strip().split("\n", 1)[0].strip()

    def says(words: str) -> bool:
        before, mark, after = words.strip().partition("{}")
        return bool(mark and (before or after) and first.startswith(before) and first.endswith(after))

    if not first or says("Model switched to `{}`"):
        return bool(first)
    try:
        from agent import i18n  # Hermes' own words, when running inside it
    except Exception:
        return False
    for language in (None, *_hermes_languages(i18n)):  # None: the one in use here
        try:
            if says(str(i18n.t("gateway.model.switched", lang=language, model="{}"))):
                return True
        except Exception:
            log.debug("Lekora: no %r words from Hermes", language, exc_info=True)
    return False


def _hermes_languages(i18n: Any) -> tuple[str, ...]:
    """Every language this Hermes can answer in, added ones included."""
    try:
        return tuple(i18n.supported_languages())
    except Exception:  # an older Hermes
        return tuple(getattr(i18n, "SUPPORTED_LANGUAGES", ()))


@dataclass
class Resolvers:
    """Hermes' own functions, injected (fakes in tests).

    approve(session_key, choice, reason, request_id) -> how many waiting approvals it resolved (0 = none):
        that one only, or without an id the oldest one waiting
    approval_request(session_key, command, description, smart_denied, taken) -> Hermes' id of the waiting
        approval with that text, leaving out the ids in ``taken`` (None = this Hermes has no ids)
    answer(clarify_id, text) -> False if Hermes no longer waits for that question
    approval_timeout() -> seconds Hermes waits for an answer, or None if unknown
    waiting(kind, session_key, clarify_id) -> whether Hermes still waits on such a request (``clarify_id``:
        Hermes' own id for it, whatever its kind)
        (None = can't tell; then the card is closed when its turn ends)
    """
    approve: Callable[[str, str, Optional[str], Optional[str]], int] = lambda session_key, choice, reason, request_id: 0
    approval_request: Callable[[str, str, str, bool, frozenset], Optional[str]] = (
        lambda session_key, command, description, smart_denied, taken: None)
    answer: Callable[[str, str], bool] = lambda clarify_id, text: False
    approval_timeout: Callable[[], Optional[int]] = lambda: None
    waiting: Callable[[str, str, Optional[str]], Optional[bool]] = lambda kind, session_key, clarify_id: None
    # model_warning(model, provider) -> a warning to confirm first (e.g. an expensive model), or None
    model_warning: Callable[[str, str], Optional[str]] = lambda model, provider: None
    # switched(reply) -> whether Hermes' reply to a model switch says it was made
    switched: Callable[[str], bool] = hermes_switched
    # confirm(session_key, confirm_id, choice) -> (ran, text to show): a slash-command confirmation
    confirm: Callable[[str, str, str], Awaitable[tuple[bool, Optional[str]]]] = None  # type: ignore[assignment]

    def __post_init__(self) -> None:
        if self.confirm is None:
            async def nothing(session_key: str, confirm_id: str, choice: str) -> tuple[bool, Optional[str]]:
                return False, None
            self.confirm = nothing


@dataclass
class _Asked:
    """Hermes' own question before a model switch (what it costs…), waiting for the user's tap."""
    model: str
    provider: str
    scope: str
    session_key: str
    confirm_id: str
    message: str


@dataclass
class _Switch:
    """Hermes' /model … --session/--global is on its way: what it says to it comes back here."""
    chat_id: str
    message_id: str
    future: "asyncio.Future[Any]"  # Hermes' reply (str), or its question: (session key, confirm id, message)


@dataclass
class _Live:
    """A card Hermes is waiting on in this run."""
    seq: Optional[int]
    chat_id: str
    kind: str                      # "approval" | "question" | "confirm" | "model" | "choice" | "login"
    session_key: str
    card: dict
    # Hermes' own id for it: a question's clarify id, a confirmation's confirm id, an approval's request id
    # (None when this Hermes has none: then answers only go to the oldest approval waiting).
    clarify_id: Optional[str] = None
    choices: list[str] = field(default_factory=list)  # a question's options, as Hermes has them
    # Pickers (/model, /reasoning, /fast): Hermes' own callback, run with the answer.
    # A login card: ``callback(card_id, data)`` takes the phone's answer (logins.py).
    callback: Optional[Callable[..., Awaitable[Any]]] = None
    # Opened with the Model button: never saved in the chat (``seq`` is None), only the
    # phone that asked has it (docs/model-picker.md).
    silent: bool = False
    asked: Optional[_Asked] = None  # a model tapped, and Hermes asked something first


@dataclass
class _Opening:
    """The Model button was tapped: Hermes' /model is on its way, its picker comes back here."""
    chat_id: str
    message_id: str
    future: "asyncio.Future[dict]"


def _iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _plain_title(title: str) -> str:
    """"⚠️ **Confirm /new**" -> "Confirm /new"."""
    return _one_line(str(title or "").replace("**", "").replace("⚠️", "").replace("⚠", "")) or "Confirm"


def _confirm_detail(message: str) -> str:
    """What the command will do, from Hermes' prompt: without its title line, its
    "Choose: …" list and its "Text fallback" line (the card has buttons for those)."""
    parts = [p.strip() for p in str(message or "").split("\n\n") if p.strip()]
    if parts and (parts[0].startswith(("⚠", "**")) and "confirm" in parts[0].lower()):
        parts = parts[1:]
    kept = []
    for part in parts:
        if part.lower().startswith(("choose:", "_text fallback", "text fallback")):
            break
        kept.append(part)
    return "\n\n".join(kept)


def _warning_text(title: str, message: str) -> str:
    """Hermes' question about a model, in full: without its title line and its "Text fallback" line."""
    parts = [p.strip() for p in str(message or "").split("\n\n") if p.strip()]
    if parts and _plain_title(parts[0]) == _plain_title(title):
        parts = parts[1:]
    parts = [p for p in parts if not p.lower().startswith(("_text fallback", "text fallback"))]
    return "\n\n".join(parts) or _plain_title(title)


def _one_line(text: str, limit: int = 120) -> str:
    line = " ".join(str(text or "").split())
    return line if len(line) <= limit else line[: limit - 1] + "…"


async def _no_command(chat_id: str, text: str) -> None:
    log.warning("Lekora: can't send %r: not connected to Hermes", text)


class Prompts:
    def __init__(self, gateway: Callable[[], Any], resolvers: Optional[Resolvers] = None,
                 clock: Callable[[], datetime] = lambda: datetime.now(timezone.utc)) -> None:
        self._gateway = gateway
        self.resolvers = resolvers or Resolvers()
        self._clock = clock
        self._live: dict[str, _Live] = {}
        self.last_warning: Optional[str] = None  # the warning behind a "needs_confirmation" answer
        # Set by the service: whether a model is in OpenRouter's full catalog.
        self.knows_openrouter_model: Callable[[str], bool] = lambda model: False
        self.knows_aimlapi_model: Callable[[str], bool] = lambda model: False
        # AIML API's tool-capable ids, without waiting for the network (empty: not loaded yet).
        self.aimlapi_model_ids: Callable[[], set] = set
        # Set by the service: hands a command to the agent's chat as if typed ("/model … --global").
        self.send_command: Callable[[str, str], Awaitable[Any]] = _no_command
        # Set by the service: the same, under a given message id (Hermes' replies to it come back
        # with that id, so the Model button's /model can be kept out of the chat).
        self.send_command_as: Callable[[str, str, str], Awaitable[Any]] = (
            lambda chat_id, text, message_id: self.send_command(chat_id, text))
        self.picker_timeout = MODEL_PICKER_TIMEOUT
        self.switch_timeout = MODEL_SWITCH_TIMEOUT
        self._opening: list[_Opening] = []
        self._switches: list[_Switch] = []
        # One answer to a model picker at a time per chat, in the order they came: Hermes' reply and
        # question then always belong to the switch that's waiting, and a second tap can't switch twice.
        self._switch_locks: dict[str, asyncio.Lock] = {}
        self._silent_ids: "OrderedDict[str, None]" = OrderedDict()  # recent Model-button /model ids
        # After a typed message, Hermes needs a moment to act on it before cards are rechecked.
        self.recheck_delay = 1.5
        self._tasks: set[asyncio.Task] = set()
        self._request_ids: set[str] = set()  # Hermes' ids of the approvals that have a card

    def _gw(self) -> Any:
        gw = self._gateway()
        if gw is None:
            raise RuntimeError("Lekora is not running")
        return gw

    # ---- Hermes asks -----------------------------------------------------------------

    async def ask_approval(self, chat_id: str, session_key: str, command: str, description: str,
                           choices: list[str], smart_denied: bool = False, request_id: Optional[str] = None,
                           about: str = "command") -> str:
        """Show an approval card; returns the message id to hand back to Hermes. ``request_id``: which of Hermes'
        waiting approvals it's about, when Hermes says (1.x)."""
        allowed = [c for c in choices if c in APPROVAL_CHOICES] or ["once", "deny"]
        card: dict[str, Any] = {
            "kind": "approval", "id": "c_" + uuid.uuid4().hex[:10], "status": "pending",
            "command": str(command or ""), "description": str(description or ""),
            "choices": allowed, "smart_denied": bool(smart_denied),
        }
        timeout = self._safe(self.resolvers.approval_timeout)
        if timeout:
            card["expires_at"] = _iso(self._clock() + timedelta(seconds=int(timeout)))
        asks = {"schedule": "Wants to schedule: ", "schedule_batch": "Wants to schedule: ",
                "schedule_edit": "Wants to change a schedule: "}.get(about, "Wants to run: ")
        text = asks + _one_line(command)
        # Which of Hermes' waiting approvals this card is about, so its answer can't go to another.
        request_id = request_id or self._safe(lambda: self.resolvers.approval_request(
            session_key, card["command"], card["description"], card["smart_denied"], frozenset(self._request_ids)))
        if request_id:
            self._request_ids.add(request_id)
        try:
            seq = await self._gw().publish_card(chat_id, "approval", text, card)
        except BaseException:
            self._request_ids.discard(request_id)
            raise
        self._live[card["id"]] = _Live(seq, chat_id, "approval", session_key, card, clarify_id=request_id)
        return CARD_MESSAGE_PREFIX + card["id"]

    async def ask_question(self, chat_id: str, session_key: str, question: str,
                           choices: Optional[list], clarify_id: str, multi_select: bool = False) -> str:
        options = [str(c) for c in (choices or []) if str(c).strip()]
        card: dict[str, Any] = {
            "kind": "question", "id": "c_" + uuid.uuid4().hex[:10], "status": "pending",
            "question": str(question or ""), "choices": options,
            "multi_select": bool(multi_select and options),
        }
        text = "Asks: " + _one_line(question)
        seq = await self._gw().publish_card(chat_id, "question", text, card)
        self._live[card["id"]] = _Live(seq, chat_id, "question", session_key, card,
                                       clarify_id=clarify_id, choices=options)
        return CARD_MESSAGE_PREFIX + card["id"]

    async def ask_confirm(self, chat_id: str, session_key: str, title: str, message: str,
                          confirm_id: str) -> str:
        """A slash command (e.g. /new) asking to be confirmed: Approve / Always / Cancel. Hermes'
        question about a model chosen in the picker is asked there instead, not as a card."""
        if "/" not in _plain_title(title):  # "Confirm /new" is about another command
            for switch in self._switches:
                if switch.chat_id == self._phone_key(chat_id) and not switch.future.done():
                    switch.future.set_result((str(session_key), str(confirm_id), _warning_text(title, message)))
                    return CARD_MESSAGE_PREFIX + switch.message_id
        card: dict[str, Any] = {
            "kind": "confirm", "id": "c_" + uuid.uuid4().hex[:10], "status": "pending",
            "title": _plain_title(title), "description": _confirm_detail(message),
            "choices": list(CONFIRM_CHOICES),
            "expires_at": _iso(self._clock() + timedelta(seconds=CONFIRM_TIMEOUT)),
        }
        seq = await self._gw().publish_card(chat_id, "confirm", card["title"], card)
        self._live[card["id"]] = _Live(seq, chat_id, "confirm", session_key, card, clarify_id=confirm_id)
        return CARD_MESSAGE_PREFIX + card["id"]

    async def ask_login(self, chat_id: str, session_key: str, website: str, agent: str, timeout: float,
                        respond: Callable[[str, dict], Awaitable[str]]) -> str:
        """An agent needs a login for ``website`` (logins.py). Returns the card's id. The card names the
        website and whose vault it goes into; what's typed is never part of it."""
        site = website.split("://", 1)[-1]
        card: dict[str, Any] = {
            "kind": "login", "id": "c_" + uuid.uuid4().hex[:10], "status": "pending",
            "site": site, "website": website, "agent": agent, "choices": ["not_now"],
            "expires_at": _iso(self._clock() + timedelta(seconds=int(timeout))),
        }
        seq = await self._gw().publish_card(chat_id, "login", "Needs your login for " + _one_line(site), card)
        self._live[card["id"]] = _Live(seq, chat_id, "login", session_key, card, callback=respond)
        return card["id"]

    async def close_login(self, card_id: str, status: str) -> None:
        live = self._live.get(card_id)
        if live is not None and live.kind == "login":
            await self._close(live, status)

    async def ask_model(self, chat_id: str, session_key: str, providers: list, current_model: str,
                        current_provider: str, on_selected: Callable[..., Awaitable[Any]]) -> str:
        """Hermes' model picker (/model): the providers and models it can switch to."""
        rows = []
        for p in providers or []:
            if not isinstance(p, dict) or not p.get("slug"):
                continue
            listed = [str(m) for m in (p.get("models") or [])]
            # OpenRouter's batch-only models can't chat (openrouter_catalog.can_chat).
            models = [m for m in listed if p["slug"] != "openrouter" or can_chat(m)]
            name = str(p.get("name") or p["slug"])
            if p["slug"] == "aimlapi":
                # Only models that can call tools, whichever add-on listed them.
                usable = self._safe(self.aimlapi_model_ids)
                if usable:
                    models = [m for m in listed if m in usable]
                name = "AIML API"
            row = {"slug": str(p["slug"]), "name": name, "models": models,
                   "is_current": bool(p.get("is_current")),
                   "total_models": int(p.get("total_models") or len(listed)) - (len(listed) - len(models))}
            labels = p.get("model_labels")
            if isinstance(labels, dict) and labels:
                row["model_labels"] = {str(k): str(v) for k, v in labels.items()}
            rows.append(row)
        card: dict[str, Any] = {
            "kind": "model", "id": "c_" + uuid.uuid4().hex[:10], "status": "pending",
            "current_model": str(current_model or ""), "current_provider": str(current_provider or ""),
            "providers": rows,
        }
        opening = self._take_opening(chat_id)
        if opening is not None:
            # The Model button: straight to the phone that asked, nothing in the chat.
            await self._supersede(chat_id, "model", silent=True)
            self._live[card["id"]] = _Live(None, chat_id, "model", session_key, card,
                                           callback=on_selected, silent=True)
            opening.future.set_result(card)
            return CARD_MESSAGE_PREFIX + card["id"]
        await self._supersede(chat_id, "model")
        text = "Choose a model" + (f" (now {current_model})" if current_model else "")
        seq = await self._gw().publish_card(chat_id, "model", text, card)
        self._live[card["id"]] = _Live(seq, chat_id, "model", session_key, card, callback=on_selected)
        return CARD_MESSAGE_PREFIX + card["id"]

    # ---- the Model button (docs/model-picker.md) ----------------------------------------

    async def open_model_picker(self, profile_id: str) -> dict:
        """Hermes' own /model, sent without a line in the chat; the picker Hermes answers with
        comes back here for the phone that asked (not saved, not sent to other phones).
        Raises PromptError("UNAVAILABLE", why) when Hermes doesn't open it (e.g. the agent is
        busy: Hermes' own words), or doesn't in time."""
        opening = _Opening(profile_id, MODEL_PICKER_PREFIX + uuid.uuid4().hex[:12],
                           asyncio.get_running_loop().create_future())
        self._opening.append(opening)
        self._silent_ids[opening.message_id] = None
        while len(self._silent_ids) > 64:
            self._silent_ids.popitem(last=False)
        try:
            try:
                await self.send_command_as(profile_id, "/model", opening.message_id)
            except Exception:
                log.exception("Lekora: could not send /model to Hermes")
                raise PromptError("UNAVAILABLE", "Couldn't reach Hermes. Try again in a moment.")
            try:
                return await asyncio.wait_for(asyncio.shield(opening.future), self.picker_timeout)
            except asyncio.TimeoutError:
                raise PromptError("UNAVAILABLE", "Hermes didn't open its model list. Try again in a moment.")
        finally:
            if opening in self._opening:
                self._opening.remove(opening)

    def _take_opening(self, chat_id: str) -> Optional[_Opening]:
        key = self._phone_key(chat_id)
        for opening in self._opening:
            if opening.chat_id == key and not opening.future.done():
                self._opening.remove(opening)
                return opening
        return None

    def silent_reply(self, reply_to: Optional[str], text: str) -> bool:
        """Hermes answered the Model button's /model with text instead of its picker (e.g. "the
        agent is running"), or answered the picker's /model with --session/--global: told to the phone
        that asked, never shown in the chat. True if taken."""
        if not reply_to or str(reply_to) not in self._silent_ids:
            return False
        for switch in self._switches:
            if switch.message_id == str(reply_to) and not switch.future.done():
                switch.future.set_result(str(text or "").strip())
        for opening in self._opening:
            if opening.message_id == str(reply_to) and not opening.future.done():
                opening.future.set_exception(PromptError("UNAVAILABLE", str(text or "").strip()
                                                         or "Hermes didn't open its model list."))
        return True

    async def ask_choice(self, chat_id: str, session_key: str, title: str, choices: list,
                         on_selected: Callable[..., Awaitable[Any]]) -> str:
        """Hermes' choice picker (/reasoning, /fast, …): a few options, the current one marked."""
        options = [{"value": str(c.get("value")), "label": str(c.get("label") or c.get("value")),
                    "is_current": bool(c.get("is_current"))}
                   for c in (choices or []) if isinstance(c, dict) and c.get("value") is not None]
        card: dict[str, Any] = {"kind": "choice", "id": "c_" + uuid.uuid4().hex[:10], "status": "pending",
                                "title": str(title or ""), "options": options}
        await self._supersede(chat_id, "choice")
        seq = await self._gw().publish_card(chat_id, "choice", _one_line(_plain_title(title)), card)
        self._live[card["id"]] = _Live(seq, chat_id, "choice", session_key, card, callback=on_selected)
        return CARD_MESSAGE_PREFIX + card["id"]

    async def _supersede(self, chat_id: str, kind: str, silent: bool = False) -> None:
        """A new picker of the same kind replaces an older one still open in that chat. A Model
        button's picker only replaces an earlier one of its own (a card in the chat stays)."""
        for live in list(self._live.values()):
            if live.chat_id == chat_id and live.kind == kind and live.silent == silent:
                await self._close(live, "closed")

    # ---- the phone answers -----------------------------------------------------------

    async def respond(self, profile_id: str, data: dict) -> tuple[str, str]:
        """Returns (card id, its status afterwards). Raises PromptError for bad requests."""
        live = next((c for i, c in self._live.items() if i == data.get("card_id")), None)
        if live is not None and live.seq is not None:
            saved = self._gw().store.get_event(live.seq)
            if saved is not None and saved.chat != self._phone_key(live.chat_id):
                # Its conversation was opened as another chat (docs/multiple-chats.md): an answer would reach
                # the chat it was asked in, which is on something else now.
                await self._close(live, "closed")
                live = None
        if live is not None and live.kind == "model" and self._phone_key(live.chat_id) == profile_id:
            async with self._switch_locks.setdefault(profile_id, asyncio.Lock()):
                return await self._respond(profile_id, data)
        return await self._respond(profile_id, data)

    async def _respond(self, profile_id: str, data: dict) -> tuple[str, str]:
        card_id = data.get("card_id")
        if not isinstance(card_id, str):
            raise PromptError("UNKNOWN_CARD", "No such card")
        live = self._live.get(card_id)
        if live is None or self._phone_key(live.chat_id) != profile_id:
            stored = self._stored_card(profile_id, card_id)
            if stored is None:
                raise PromptError("UNKNOWN_CARD", "No such card")
            return card_id, stored.get("status", "expired")  # answered, closed or from a past run
        if data.get("cancel") is True:
            # The picker was put away without choosing (the Model button's sheet): nothing in
            # Hermes waits on a picker, so it's simply closed.
            if live.kind not in ("model", "choice"):
                raise PromptError("INVALID_ANSWER", "Only pickers can be cancelled")
            await self._close(live, "closed")
            return card_id, "closed"
        if live.kind == "login":
            return card_id, await live.callback(card_id, data)
        if live.kind == "approval":
            return card_id, await self._answer_approval(live, data)
        if live.kind == "confirm":
            return card_id, await self._answer_confirm(live, data)
        if live.kind == "model":
            return card_id, await self._answer_model(live, data)
        if live.kind == "choice":
            return card_id, await self._answer_choice(live, data)
        return card_id, await self._answer_question(live, data)

    async def _answer_model(self, live: _Live, data: dict) -> str:
        model, provider = data.get("model"), data.get("provider")
        rows = {p["slug"]: p for p in live.card.get("providers", [])}
        offered = provider in rows and isinstance(model, str) and model in rows[provider]["models"]
        if not offered and provider == "openrouter" and provider in rows and isinstance(model, str):
            # OpenRouter: any tool-capable model from its full catalog, not just Hermes' picks. It may
            # have to be fetched again: off the event loop.
            offered = await asyncio.to_thread(self._safe, lambda: self.knows_openrouter_model(model))
        if not offered and provider == "aimlapi" and provider in rows and isinstance(model, str):
            # Likewise AIML API: Hermes lists only some of them.
            offered = await asyncio.to_thread(self._safe, lambda: self.knows_aimlapi_model(model))
        if not (isinstance(model, str) and model and offered):
            raise PromptError("INVALID_ANSWER", "That model isn't offered here")
        chosen = {"model": model, "provider": provider, "provider_name": rows[provider]["name"]}
        scope = data.get("scope")
        if scope in ("session", "global"):
            # An explicit choice: this chat only, or the agent's default (Hermes' own /model flags).
            return await self._switch(live, dict(chosen, scope=scope), bool(data.get("confirmed")))
        if not data.get("confirmed"):
            # Hermes may look up prices: off the event loop.
            warning = await asyncio.to_thread(self._safe, lambda: self.resolvers.model_warning(model, provider))
            if warning:
                self.last_warning = str(warning)
                return "needs_confirmation"
        try:
            reply = await live.callback(live.chat_id, model, provider) if live.callback else ""
        except Exception:
            log.exception("Lekora: Hermes' model picker failed")
            await self._close(live, "failed")
            return "failed"
        return await self._switched(live, chosen, reply)

    async def _switch(self, live: _Live, chosen: dict, confirmed: bool) -> str:
        """Hermes' own ``/model <id> --provider <slug> --session|--global``, and what Hermes says to it.

        When Hermes asks first (what the model costs, …), its question goes to the picker
        (``needs_confirmation``). Only the user's tap there answers it, and only for that model and
        scope: the switch then goes on where Hermes left it, so it's asked once. "Chosen" is said only
        when Hermes said it switched; if it takes too long to say anything, ``asked``."""
        asked, live.asked = live.asked, None
        if asked is not None:
            same = (asked.model, asked.provider, asked.scope) == (chosen["model"], chosen["provider"], chosen["scope"])
            if confirmed and same:
                try:
                    ran, text = await self.resolvers.confirm(asked.session_key, asked.confirm_id, "once")
                except Exception:
                    log.exception("Lekora: a Hermes confirmation failed")
                    ran, text = False, None
                if not ran:
                    raise PromptError("UNAVAILABLE", "Hermes is no longer waiting for this answer. "
                                                     "Choose the model again.")
                return await self._switched(live, chosen, text)
            await self._drop_question(asked)  # another model was chosen instead
        switch = _Switch(self._phone_key(live.chat_id), MODEL_PICKER_PREFIX + uuid.uuid4().hex[:12],
                         asyncio.get_running_loop().create_future())
        self._switches.append(switch)
        self._silent_ids[switch.message_id] = None
        command = f"/model {chosen['model']} --provider {chosen['provider']} --{chosen['scope']}"
        try:
            try:
                await self.send_command_as(live.chat_id, command, switch.message_id)
            except Exception:
                log.exception("Lekora: could not send /model to Hermes")
                raise PromptError("UNAVAILABLE", "Couldn't reach Hermes. Try again in a moment.")
            try:
                answer = await asyncio.wait_for(asyncio.shield(switch.future), self.switch_timeout)
            except asyncio.TimeoutError:
                await self._close(live, "closed")
                return "asked"
        finally:
            # From here on, anything more Hermes says to it shows in the chat, its question too.
            self._switches.remove(switch)
            self._silent_ids.pop(switch.message_id, None)
        if isinstance(answer, tuple):
            session_key, confirm_id, message = answer
            asked = _Asked(chosen["model"], chosen["provider"], chosen["scope"], session_key, confirm_id, message)
            if live.card["id"] not in self._live:  # a newer picker took its place meanwhile
                await self._drop_question(asked)
                return "closed"
            live.asked = asked
            self.last_warning = message
            return "needs_confirmation"
        return await self._switched(live, chosen, answer)

    async def _switched(self, live: _Live, chosen: dict, reply: Any) -> str:
        """Hermes answered: closes the picker and keeps Hermes' confirmation as a small line in the
        chat, or, when it didn't switch, tells the phone why (the picker stays open for another)."""
        text = reply.strip() if isinstance(reply, str) else ""
        # Off the event loop: a refusal is looked up in every language Hermes has, read from its files once.
        if not await asyncio.to_thread(self._safe, lambda: self.resolvers.switched(text)):
            raise PromptError("UNAVAILABLE", text or "Hermes didn't say it switched. The model may be unchanged.")
        silent = live.silent
        await self._close(live, "chosen", chosen=chosen)
        await self._gw().publish_message(live.chat_id, text, role="system")
        # The Model button's picker learns that Hermes confirmed it; before, "chosen" only meant "asked".
        return "switched" if silent else "chosen"

    async def _drop_question(self, asked: _Asked) -> None:
        """The user didn't go ahead: Hermes' question is answered "cancel", so nothing typed later
        ("yes") can answer it by accident."""
        try:
            await self.resolvers.confirm(asked.session_key, asked.confirm_id, "cancel")
        except Exception:
            log.exception("Lekora: could not cancel a Hermes confirmation")

    async def _answer_choice(self, live: _Live, data: dict) -> str:
        value = data.get("choice")
        option = next((o for o in live.card.get("options", []) if o["value"] == value), None)
        if option is None:
            raise PromptError("INVALID_ANSWER", "That option isn't offered here")
        return await self._run_picker(live, "chosen", (live.chat_id, value), answer=option["label"])

    async def _run_picker(self, live: _Live, status: str, args: tuple, **extra: Any) -> str:
        """Run Hermes' picker callback once; its reply is shown as a small line."""
        self._live.pop(live.card["id"], None)  # a second tap must not run it again
        try:
            reply = await live.callback(*args) if live.callback else None
        except Exception:
            log.exception("Lekora: a Hermes picker failed")
            await self._close(live, "failed")
            return "failed"
        await self._close(live, status, **extra)
        if isinstance(reply, str) and reply.strip():
            await self._gw().publish_message(live.chat_id, reply, role="system")
        return status

    async def confirm_waiting(self, chat_id: str, command: str) -> bool:
        """Answers "once" for Hermes' waiting confirmation of ``command`` in this chat: used only when
        Lekora sent the command itself for something the user already confirmed in the app (deleting
        the chat it's on starts a fresh one with /new). True when one was answered."""
        for live in list(self._live.values()):
            text = f"{live.card.get('title') or ''} {live.card.get('description') or ''}"
            if live.chat_id == chat_id and live.kind == "confirm" and command in text:
                await self._answer_confirm(live, {"choice": "once"})
                return True
        return False

    async def _answer_confirm(self, live: _Live, data: dict) -> str:
        choice = data.get("choice")
        if choice not in CONFIRM_CHOICES:
            raise PromptError("INVALID_ANSWER", "That choice isn't offered for this request")
        self._live.pop(live.card["id"], None)  # Hermes runs it once; a second tap must not
        try:
            ran, text = await self.resolvers.confirm(live.session_key, live.clarify_id or "", choice)
        except Exception:
            log.exception("Lekora: a Hermes confirmation failed")
            ran, text = False, None
        if not ran:
            await self._close(live, "expired")
            return "expired"
        await self._close(live, CONFIRM_STATUS[choice])
        if text and text.strip():
            await self._gw().publish_message(live.chat_id, text, role="system")  # e.g. "New session started"
        return CONFIRM_STATUS[choice]

    async def _answer_approval(self, live: _Live, data: dict) -> str:
        choice = data.get("choice")
        if choice not in live.card["choices"]:
            raise PromptError("INVALID_ANSWER", "That choice isn't offered for this request")
        reason = data.get("reason") if choice == "deny" else None
        reason = _one_line(reason, MAX_REASON) if isinstance(reason, str) and reason.strip() else None
        if live.clarify_id is None:
            self._check_in_order(live)
        resolved = self._safe(lambda: self.resolvers.approve(live.session_key, choice, reason, live.clarify_id)) or 0
        if not resolved:
            await self._close(live, "expired")
            return "expired"
        extra = {"reason": reason} if reason else {}
        await self._close(live, APPROVAL_STATUS[choice], **extra)
        return APPROVAL_STATUS[choice]

    def _check_in_order(self, live: _Live) -> None:
        """Without a request id Hermes gives an answer to the oldest approval waiting in the chat. So only
        that one's card may be answered, or a command the user didn't see would run."""
        def past(card: dict, grace: timedelta = timedelta(0)) -> bool:
            expires = card.get("expires_at")
            return bool(expires) and self._clock() >= datetime.fromisoformat(expires.replace("Z", "+00:00")) + grace

        if past(live.card):
            raise PromptError("UNAVAILABLE", "This request ran out of time, so nothing was sent to Hermes.")
        for other in self._live.values():
            if other is live:
                return
            if other.kind == "approval" and other.session_key == live.session_key \
                    and not past(other.card, APPROVAL_GRACE):
                raise PromptError("UNAVAILABLE", "An older request is still waiting in this chat. "
                                                 "Answer that one first. Nothing ran.")

    async def _answer_question(self, live: _Live, data: dict) -> str:
        answers, text = data.get("answers"), data.get("text")
        if isinstance(text, str) and text.strip():
            response = display = text.strip()[:MAX_ANSWER]
        elif isinstance(answers, list) and answers and all(a in live.choices for a in answers):
            if len(answers) > 1 and not live.card.get("multi_select"):
                raise PromptError("INVALID_ANSWER", "Choose one option")
            picked = list(dict.fromkeys(answers))  # no repeats, in the order tapped
            response = json.dumps(picked) if live.card.get("multi_select") else picked[0]
            display = ", ".join(picked)
        else:
            raise PromptError("INVALID_ANSWER", "Choose an option or type an answer")
        ok = self._safe(lambda: self.resolvers.answer(live.clarify_id or "", response))
        if not ok:
            await self._close(live, "expired")
            return "expired"
        await self._close(live, "answered", answer=display)
        return "answered"

    # ---- cards Hermes no longer waits on ---------------------------------------------

    async def approval_timed_out(self, card_id: str) -> bool:
        """Hermes edited the card after its timeout: nothing ran."""
        live = self._live.get(card_id)
        if live is None or live.kind != "approval":
            return False
        await self._close(live, "timed_out")
        return True

    async def question_retired(self, clarify_id: str) -> None:
        """Hermes ended a question without a button answer (timeout, reset, typed reply)."""
        for live in list(self._live.values()):
            if live.kind == "question" and live.clarify_id == clarify_id:
                await self._close(live, "closed")

    async def turn_ended(self, chat_id: str) -> None:
        """A turn in this chat is over: close the cards Hermes no longer waits on."""
        for live in list(self._live.values()):
            if live.chat_id == chat_id and not self._still_waiting(live):
                await self._close(live, "closed")

    async def user_message(self, chat_id: str, text: str) -> None:
        """A typed message: /approve or /deny may answer approvals, anything else questions.
        Hermes handles it a moment later; then the cards it answered are marked."""
        for live in list(self._live.values()):
            if live.chat_id == chat_id and live.asked is not None:
                # Its picker was left on Hermes' question; a typed "yes" is not an answer to it.
                asked, live.asked = live.asked, None
                await self._drop_question(asked)
        command = (text or "").strip().lower()
        typed_answer = command.startswith(("/approve", "/deny", "/always", "/cancel",
                                           "!approve", "!deny", "!always", "!cancel"))
        # Hermes also drops a waiting slash-command confirmation when any next message arrives.
        candidates = [live for live in self._live.values()
                      if live.chat_id == chat_id and live.kind in ("approval", "question", "confirm")
                      and (live.kind == "confirm" or (live.kind == "approval") == typed_answer)]
        if not candidates:
            return

        async def recheck() -> None:
            await asyncio.sleep(self.recheck_delay)
            for live in candidates:
                if live.card["id"] in self._live and not self._still_waiting(live):
                    await self._close(live, "answered_in_chat")

        task = asyncio.get_running_loop().create_task(recheck())
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    def _still_waiting(self, live: _Live) -> bool:
        if live.kind in ("model", "choice", "login"):
            return True  # Lekora holds these until answered, replaced or given up, not Hermes
        waiting = self._safe(lambda: self.resolvers.waiting(live.kind, live.session_key, live.clarify_id))
        return bool(waiting)  # unknown counts as not waiting

    async def expire_leftovers(self) -> int:
        """At startup: cards still pending from a previous run can't be answered any more."""
        gw = self._gw()
        count = 0
        for event in gw.store.pending_cards():
            card = dict(event.payload.get("card") or {}, status="expired")
            await gw.update_card(event.seq, card)
            count += 1
        return count

    # ---- helpers ---------------------------------------------------------------------

    async def _close(self, live: _Live, status: str, **extra: Any) -> None:
        self._live.pop(live.card["id"], None)
        if live.kind == "approval":
            self._request_ids.discard(live.clarify_id)
        asked, live.asked = live.asked, None
        if asked is not None:
            await self._drop_question(asked)
        live.card = dict(live.card, status=status, **extra)
        if live.seq is not None:  # a Model button's picker isn't in the chat
            await self._gw().update_card(live.seq, live.card)

    def _phone_key(self, chat_id: str) -> str:
        gw = self._gw()
        phone_key = getattr(gw, "phone_key", None) if gw is not None else None
        return phone_key(chat_id) if callable(phone_key) else chat_id

    def _stored_card(self, profile_id: str, card_id: str) -> Optional[dict]:
        for event in self._gw().store.events_for_chat(profile_id):  # this chat's only
            card = event.payload.get("card")
            if isinstance(card, dict) and card.get("id") == card_id:
                return card
        return None

    @staticmethod
    def _safe(fn: Callable[[], Any]) -> Any:
        try:
            return fn()
        except Exception:
            log.exception("Lekora: a Hermes prompt call failed")
            return None

    def pending_count(self) -> int:
        return len(self._live)
