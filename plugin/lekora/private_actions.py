"""The phone's requests about private calls: ``private.call.*`` and ``private.card.*`` (docs/private-calls.md).

Wiring (private_gateway.py / plugin.py):

    private_calls.add_to_room()                          # once, at start-up: the agent may then propose calls
    actions = PrivateActions(history, emit=gateway.private._push)   # history: the one PrivateHistory

- A request of type ``private.call.*`` or ``private.card.*``, on an unlocked connection:
  ``result = await handle(actions, type_, session, data)`` and answer ``<type_>.result`` with it. It raises
  ``ActionError`` (send ``code`` and ``reason``) or ``PrivateHistoryError`` (as for any private request).
- After every PIN set, unlock, change or reset: ``await actions.unlock(session)``. Until the first one after a
  restart no calling line is known, so calls say they can't be made.
- Around ``room.reply``: ``with actions.calling(chat_id, profile_id):``.
- Before deleting a private chat: ``actions.forget(chat_id)``; erasing everything: ``actions.forget()``; an
  agent deleted: ``await actions.forget_profile(profile_id)``.
- ``emit(type_, data, profile_id)`` pushes to unlocked phones only; it is always called on the event loop.

**The calling key** is typed on the phone and kept only in the sealed private history, so it can only be read
after the PIN, is held in memory after that, and is never sent back to a phone or written anywhere else.
Records there aren't signed by the store, and anyone who can write its file could add one that sends private
calls to their own calling account. So each setup carries a signature made with a key that takes the PIN. Each
is kept under a random id: a guessable one would show, without the PIN, which agent has calling set up.

**Own account** is what the user says, unless an agent turns out to have the very same key, read the way Hermes
reads that agent's secrets. Then, or if that can't be checked, the line counts as shared. A different key from
the same account can't be told apart.

Nothing here logs.
"""

from __future__ import annotations

import asyncio
import contextlib
import contextvars
import hashlib
import hmac
import json
import os
import re
import uuid
from typing import Any, Callable, Iterable, Optional

from . import private_calls, profiles
from .private_calls import CallError, PrivateCalls
from .private_history import PrivateHistory, PrivateHistoryError, PrivateSession

PREFIX = "~calls."          # where setups are kept, before a random id: not chats, so nothing lists them
_ID = re.compile(r"[A-Za-z0-9_-]{1,128}")
_CODES = {"CANT": "CALL_CANT", "NUMBER": "CALL_NUMBER", "PURPOSE": "CALL_PURPOSE", "LIMIT": "CALL_LIMIT",
          "EXPIRED": "CALL_EXPIRED", "CHANGED": "CALL_CHANGED", "NOT_PLACED": "CALL_NOT_PLACED",
          "UNSURE": "CALL_UNSURE"}
PROVIDER = "fish"


class ActionError(Exception):
    """``code``: INVALID_REQUEST or CALL_* (docs/private-calls.md). ``reason`` is plain words to show."""

    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def _invalid(reason: str = "That request isn't complete.") -> ActionError:
    return ActionError("INVALID_REQUEST", reason)


def _from_call(error: CallError) -> ActionError:
    return ActionError(_CODES.get(error.code, "CALL_UNAVAILABLE"), error.reason)


def _signing_key(session: PrivateSession) -> bytes:
    private = session._private
    if private is None:
        raise PrivateHistoryError("LOCKED", "Enter the private PIN again.")
    return hmac.new(session._crypto.raw_private(private), b"lekora-private/calls", hashlib.sha256).digest()


def _signature(key: bytes, setup: dict) -> str:
    return hmac.new(key, json.dumps(setup, sort_keys=True).encode("ascii"), hashlib.sha256).hexdigest()


def _readable(read: Callable, *args: Any) -> list:
    try:
        return read(*args)
    except PrivateHistoryError as exc:
        if exc.code != "DAMAGED":
            raise
        return exc.readable or []


def _agent_secrets() -> set[str]:
    """Every secret any agent on this computer can use, as Hermes reads them. Raises if they can't all be read.
    Held only long enough to compare."""
    from agent.secret_scope import current_secret_scope
    from gateway.run import _profile_runtime_scope

    root = profiles.hermes_root()
    # Every folder, served or not: a parked agent can still be run, key and all.
    homes = [root, *(p for p in sorted((root / "profiles").glob("*")) if p.is_dir() and not p.name.startswith("."))]
    found = set(os.environ.values())                # what an agent's commands may be handed
    for home in homes:
        with contextlib.suppress(FileNotFoundError):
            (home / ".env").open("rb").close()      # Hermes' reader calls an unreadable file empty
        with _profile_runtime_scope(home, hydrate_secrets=True):
            found.update(current_secret_scope().values())
    return found


class _ChatShapes:
    """What PrivateCalls writes, in the shapes a private chat is read in (private_gateway.py): words are
    ``{"text"}``, and its own cards and notes are "helper" records, which are kept but neither shown as messages
    nor sent to the model."""

    def __init__(self, history: PrivateHistory) -> None:
        self._history = history

    def append(self, chat_id: str, profile_id: str, role: str, content: Any, *, kind: str = "message") -> dict:
        if role == "call":
            role = "helper"
        elif isinstance(content, str):
            content = {"text": content}
        return self._history.append(chat_id, profile_id, role, content, kind=kind)

    def load(self, session: PrivateSession, chat_id: str) -> list:
        return self._history.load(session, chat_id)

    def list_chats(self, session: PrivateSession) -> list:
        return [c for c in self._history.list_chats(session) if not c["chat_id"].startswith("~")]


class PrivateActions:
    """One per plugin. ``agent_secrets``: what the agents' keys are (tests). ``calls_options``: passed to
    PrivateCalls (tests: providers, clock, sleep, spawn)."""

    def __init__(self, history: PrivateHistory, *, emit: Optional[Callable[[str, dict, str], Any]] = None,
                 agent_secrets: Callable[[], Iterable[str]] = _agent_secrets, **calls_options: Any) -> None:
        self._history, self._emit, self._secrets = history, emit, agent_secrets
        self._setups: dict[str, dict] = {}          # by agent, in memory only
        self._key: Optional[bytes] = None           # whose setups those are
        self._stores: dict[str, str] = {}           # by agent: the id its setup is kept under
        self._lock: Optional[asyncio.Lock] = None
        self._loop: Optional[asyncio.AbstractEventLoop] = None
        self._resuming: Optional[asyncio.Future] = None
        self._over: set[str] = set()                # calls that have ended, maybe still being tidied up
        self.calls = PrivateCalls(_ChatShapes(history), self._line_settings, on_change=self._changed, **calls_options)

    # ---- what the gateway calls --------------------------------------------------------------------

    async def unlock(self, session: PrivateSession) -> None:
        """A phone opened Private. Reads the calling lines the first time, and collects calls left over."""
        async with self._loading():
            await self._load(session)
        self._resume(session)

    @contextlib.contextmanager
    def calling(self, chat_id: str, profile_id: str):
        """Around the room's reply: that turn's agent may propose calls for this chat."""
        self._remember_loop()
        card = lambda card: self._push("private.card", {"card": card}, profile_id)  # noqa: E731
        with private_calls.calling(self.calls, chat_id, profile_id, on_card=card):
            yield

    def now(self, chat_id: str) -> dict:
        """What this chat has waiting for the user or under way, for the lists; {} when nothing."""
        out: dict = {}
        if cards := self.calls.pending(chat_id):
            out.update(waiting=len(cards), waiting_until=max(c["expires_at"] for c in cards))
        if self._live(chat_id):
            out["calling"] = True
        return out

    def _live(self, chat_id: str) -> list[dict]:
        with self.calls._lock:          # the calls being followed: PrivateCalls has no listing of its own
            return [{"card_id": j.card["card_id"], "chat_id": chat_id, "number": j.card["number"]}
                    for j in self.calls._jobs.values() if j.card["chat_id"] == chat_id
                    and not (j.forgotten or j.saved) and j.card["card_id"] not in self._over]

    def forget(self, chat_id: Optional[str] = None) -> None:
        """A chat is being deleted, or (None) everything private."""
        self.calls.forget(chat_id)
        if chat_id is None:
            self._setups.clear()
            self._stores.clear()
            self._key = None

    async def forget_profile(self, profile_id: str) -> None:
        """An agent is gone: so is its calling line, key and all. Needs no PIN; if Private hasn't been opened
        since a restart, the sealed copy is erased when it next is, and never used."""
        async with self._loading():
            self._setups.pop(profile_id, None)
            await asyncio.to_thread(self._erase_setup, profile_id, self._stores.pop(profile_id, None))

    # ---- inside ------------------------------------------------------------------------------------

    def _loading(self) -> asyncio.Lock:
        self._remember_loop()
        if self._lock is None:
            self._lock = asyncio.Lock()
        return self._lock

    def _remember_loop(self) -> None:
        with contextlib.suppress(RuntimeError):
            self._loop = asyncio.get_running_loop()

    async def _load(self, session: PrivateSession) -> bool:
        """True if the setups were read now. Call with the lock held."""
        key = _signing_key(session)
        if key == self._key:
            return False
        setups, stores = await asyncio.to_thread(self._read, session, key)
        self._setups.clear()
        self._setups.update(setups)
        self._stores, self._key = stores, key
        return True

    def _resume(self, session: PrivateSession) -> None:
        def resume() -> None:
            with contextlib.suppress(Exception):    # locked again meanwhile: the next unlock tries again
                self.calls.resume(session)
        self._resuming = asyncio.get_running_loop().run_in_executor(None, resume)

    def _read(self, session: PrivateSession, key: bytes) -> tuple[dict, dict]:
        """Each agent's newest setup with a good signature. Older copies, and those of agents deleted since, are
        erased."""
        found: list[tuple] = []                     # (rev, seq, id, setup)
        deleted: dict[str, int] = {}                # agent -> seq of the last note that it was deleted
        notes = []
        for chat in _readable(self._history.list_chats, session):
            ident = chat["chat_id"]
            if not ident.startswith(PREFIX):
                continue
            for record in _readable(self._history.load, session, ident):
                content = record.get("content")
                if isinstance(content, dict) and isinstance(content.get("deleted"), str):
                    deleted[content["deleted"]] = max(record["seq"], deleted.get(content["deleted"], 0))
                    notes.append(ident)
                    continue
                try:
                    setup, signed = content["setup"], content["signature"]
                    good = (hmac.compare_digest(_signature(key, setup), signed)
                            and setup["instance_id"] == self._history.instance_id)
                except (KeyError, TypeError, ValueError):
                    good = False
                if good:
                    found.append((setup["rev"], record["seq"], ident, setup))
        setups: dict[str, dict] = {}
        stores: dict[str, str] = {}
        stale = []
        for _rev, seq, ident, setup in sorted(found, key=lambda f: f[:2], reverse=True):
            profile = setup["profile_id"]
            if profile in setups or seq < deleted.get(profile, 0):
                stale.append(ident)
            else:
                setups[profile], stores[profile] = setup, ident
        for ident in stale + notes:                 # setups first: a crash must not keep a key and lose the note
            self._history.delete_chat(ident)
        return setups, stores

    def _store(self, setup: dict, key: bytes, old: Optional[str]) -> str:
        """The new copy first, then the old one goes: a crash leaves at least one."""
        ident = PREFIX + uuid.uuid4().hex
        self._history.append(ident, setup["profile_id"], "setup",
                             {"setup": setup, "signature": _signature(key, setup)}, kind="action")
        if old is not None:
            self._history.delete_chat(old)
        return ident

    def _erase_setup(self, profile_id: str, ident: Optional[str]) -> None:
        if ident is not None:
            self._history.delete_chat(ident)
        elif self._key is None and self._history.is_set():
            # Not read since the restart, so which record is its is unknown: leave a note for the next unlock.
            self._history.append(PREFIX + uuid.uuid4().hex, profile_id, "setup", {"deleted": profile_id},
                                 kind="action")

    def _is_shared(self, api_key: str) -> bool:
        """True if an agent has this key, or that can't be checked. In an empty context: a private turn's
        seals and profile must not change what is read."""
        try:
            secrets = contextvars.Context().run(self._secrets)
            return any(str(value).strip() == api_key for value in secrets)
        except Exception:                           # its words could quote a key
            return True

    def _line_settings(self, profile_id: str) -> Optional[dict]:
        """What PrivateCalls dials with: looked up each time, as an agent may be given the key later."""
        setup = self._setups.get(profile_id)
        if setup is None or not setup["own_account"]:
            return setup
        return {**setup, "own_account": not self._is_shared(setup["api_key"])}

    def _changed(self, change: dict) -> None:
        """From a calling thread."""
        if change.get("state") != "placed":
            self._over.add(change.get("card_id"))
        profile = str(change.get("chat_id", "")).rpartition(".p-")[0]
        self._push("private.call.changed", change, profile)

    def _push(self, type_: str, data: dict, profile_id: str) -> None:
        loop = self._loop
        if self._emit is None or loop is None:
            return
        with contextlib.suppress(RuntimeError):     # the plugin is stopping
            loop.call_soon_threadsafe(self._emit, type_, data, profile_id)

    # ---- requests ----------------------------------------------------------------------------------

    @staticmethod
    def _text(data: dict, name: str) -> str:
        value = data.get(name)
        if not isinstance(value, str) or not value or len(value) > 200:
            raise _invalid()
        return value

    async def _view(self, profile_id: str) -> dict:
        """An agent's calling line as a phone may see it: never the key."""
        setup = await asyncio.to_thread(self._line_settings, profile_id)
        out = {"profile_id": profile_id, "configured": setup is not None, "has_key": setup is not None,
               "agent_id": "", "phone_number_id": "", "own_account": False, "available": False, "reason": ""}
        if setup is not None:
            out.update({k: setup[k] for k in ("agent_id", "phone_number_id", "own_account")})
        out["available"], out["reason"] = await asyncio.to_thread(self.calls.status, profile_id)
        return out

    async def _setup_get(self, session: PrivateSession, data: dict) -> dict:
        return await self._view(self._text(data, "profile_id"))

    async def _setup_save(self, session: PrivateSession, data: dict) -> dict:
        profile = self._text(data, "profile_id")
        agent_id, number_id = data.get("agent_id"), data.get("phone_number_id")
        key_text, own = data.get("api_key"), data.get("own_account", False)
        async with self._loading():
            await self._load(session)
            old = self._setups.get(profile)
            if (key_text is None or key_text == "") and old is not None:
                key_text = old["api_key"]                  # left alone
            if not isinstance(key_text, str) or not isinstance(agent_id, str) or not isinstance(number_id, str) \
                    or not isinstance(own, bool):
                raise _invalid("Enter the key, the voice agent id and the phone number id.")
            key_text, agent_id, number_id = key_text.strip(), agent_id.strip(), number_id.strip()
            if not key_text or len(key_text) > 500 or any(c.isspace() for c in key_text):
                raise _invalid("That key doesn't look right. Paste it again.")
            if not _ID.fullmatch(agent_id) or not _ID.fullmatch(number_id):
                raise _invalid("The voice agent id and phone number id are letters, numbers, - and _.")
            setup = {"instance_id": self._history.instance_id, "profile_id": profile, "provider": PROVIDER,
                     "api_key": key_text, "agent_id": agent_id, "phone_number_id": number_id, "own_account": own,
                     "rev": (old["rev"] + 1) if old else 1}
            ident = await asyncio.to_thread(self._store, setup, self._key, self._stores.get(profile))
            self._setups[profile], self._stores[profile] = setup, ident
        return await self._view(profile)

    async def _setup_remove(self, session: PrivateSession, data: dict) -> dict:
        profile = self._text(data, "profile_id")
        await self.forget_profile(profile)
        return {"profile_id": profile}

    async def _list(self, session: PrivateSession, data: dict) -> dict:
        chat_id = self._text(data, "chat_id")
        return {"chat_id": chat_id, "cards": self.calls.pending(chat_id), "calls": self._live(chat_id)}

    async def _approve(self, session: PrivateSession, data: dict) -> dict:
        card_id = self._text(data, "card_id")
        return await asyncio.to_thread(self.calls.approve, session, card_id)

    async def _decline(self, session: PrivateSession, data: dict) -> dict:
        card_id = self._text(data, "card_id")
        if not self.calls.cancel(card_id):
            raise ActionError("CALL_EXPIRED", "That call card has already gone.")
        return {"card_id": card_id, "state": "declined"}

    async def _stop(self, session: PrivateSession, data: dict) -> dict:
        card_id = self._text(data, "card_id")
        return {"card_id": card_id, "stopped": await asyncio.to_thread(self.calls.stop, card_id)}

    _REQUESTS = {
        "private.call.setup.get": _setup_get, "private.call.setup.save": _setup_save,
        "private.call.setup.remove": _setup_remove, "private.call.list": _list, "private.call.stop": _stop,
        "private.card.approve": _approve, "private.card.decline": _decline,
    }


async def handle(actions: PrivateActions, type_: str, session: PrivateSession, data: dict) -> dict:
    """One ``private.call.*`` or ``private.card.*`` request from an unlocked phone: the result's data."""
    request = PrivateActions._REQUESTS.get(type_)
    if request is None:
        raise _invalid("Lekora doesn't know that request.")
    if session._private is None:
        raise PrivateHistoryError("LOCKED", "Enter the private PIN again.")
    async with actions._loading():
        loaded = await actions._load(session)
    if loaded:
        actions._resume(session)
    try:
        return await request(actions, session, data if isinstance(data, dict) else {})
    except CallError as error:
        raise _from_call(error) from None
