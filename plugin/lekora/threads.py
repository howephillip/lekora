"""Several live chats per agent (spec: docs/multiple-chats.md; protocol.md §37). Nothing here imports Hermes.

A **chat key** names one chat everywhere in the plugin, and it is the chat's Hermes ``chat_id``:

- ``<profile>``: the agent's existing ("main") chat, as before;
- ``<profile>.c-<uid>``: every other chat of that agent;
- ``group:<id>``: a group (groups have no extra chats; their members' Hermes chats ``g.<id>.<profile>``
  are not chat keys).

A parameter called ``chat_key`` takes any of these; ``profile_id`` / ``agent`` takes an agent only. The key is
split only at the edges: the wire (``profile_id`` + ``chat_id``), the store (the same two columns, ``chat_id``
"" for the main chat) and Hermes (``source_fields``). Never use a ``thread_id``, and never put ":" in a key.

``ChatRegistry`` keeps which Hermes conversation each chat is on, holds the rule that one conversation is never
on two chats (Hermes answers only one of them), and reopens a past chat through ``SessionBinder``, which the
Hermes side implements.
"""

from __future__ import annotations

import asyncio
import bisect
import logging
import re
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any, Callable, Iterable, Optional, Protocol

log = logging.getLogger(__name__)

CHAT_MARK = ".c-"
GROUP_PREFIX = "group:"
MAIN_CHATS_EACH = 20          # extra chats per agent listed in hello.ack and replayed
_UID = re.compile(r"[0-9a-f]{8,32}")
_PROFILE = re.compile(r"[^.:]+")          # Hermes profile ids have neither
_TAGGED_META = "chats.tagged."
_ALL_SESSIONS = 100_000


# ---- chat keys --------------------------------------------------------------------------

def is_group(key: str) -> bool:
    return key.startswith(GROUP_PREFIX)


def parse(key: str) -> tuple[str, str]:
    """``(agent, uid)``; uid "" for a main chat (and for a group, whose "agent" is the group key)."""
    head, mark, uid = key.rpartition(CHAT_MARK)
    if mark and _UID.fullmatch(uid) and _PROFILE.fullmatch(head):
        return head, uid
    return key, ""


def agent_of(key: str) -> str:
    return parse(key)[0]


def is_extra(key: str) -> bool:
    """A chat beside the agent's main one."""
    return bool(parse(key)[1])


def chat_key(profile_id: str, uid: str = "") -> str:
    """ValueError when the pair can't make a key."""
    if not uid:
        return profile_id
    if not _UID.fullmatch(uid) or not _PROFILE.fullmatch(profile_id):
        raise ValueError("not a chat id")
    return f"{profile_id}{CHAT_MARK}{uid}"


def new_chat_key(profile_id: str) -> str:
    return chat_key(profile_id, uuid.uuid4().hex)


def columns(key: str) -> tuple[str, str]:
    """The store's ``(profile_id, chat_id)``: chat_id "" for a main chat or a group."""
    agent, uid = parse(key)
    return (agent, key) if uid else (key, "")


def from_columns(profile_id: str, chat_id: str) -> str:
    return chat_id or profile_id


def from_wire(profile_id: str, chat_id: Any = None) -> str:
    """The key for an envelope's ``profile_id`` and ``chat_id`` (absent, "" or the profile id: the main
    chat). ValueError when ``chat_id`` isn't one of that agent's (never for a group)."""
    if chat_id in (None, "", profile_id):
        return profile_id
    if not isinstance(chat_id, str) or is_group(profile_id) or parse(chat_id) == (chat_id, "") \
            or agent_of(chat_id) != profile_id:
        raise ValueError("not one of this agent's chats")
    return chat_id


def wire(key: str) -> dict[str, str]:
    """The envelope fields for a key: ``profile_id``, and ``chat_id`` only for an extra chat."""
    agent, uid = parse(key)
    return {"profile_id": agent, "chat_id": key} if uid else {"profile_id": agent}


def source_fields(key: str) -> dict[str, str]:
    """Hermes' ``build_source`` arguments that say which chat this is (add user_id, user_name). No
    ``parent_chat_id`` on the main chat; the agent's profile route matches the parent of the others."""
    agent, uid = parse(key)
    fields = {"chat_id": key, "chat_name": agent, "chat_type": "dm"}
    if uid:
        fields["parent_chat_id"] = agent
    return fields


def from_session_key(session_key: Any, main_session_key: Optional[str]) -> Optional[str]:
    """Which of an agent's chats a Hermes session key belongs to, given the key of its main chat
    (``agent:<name>:lekora:dm:<profile>``); None when it's none of them."""
    if not isinstance(session_key, str) or not main_session_key:
        return None
    agent = main_session_key.rpartition(":")[2]
    if session_key == main_session_key:
        return agent
    if not session_key.startswith(main_session_key + CHAT_MARK):
        return None
    key = session_key.rpartition(":")[2]
    return key if agent_of(key) == agent and is_extra(key) else None


# ---- which conversation each chat is on --------------------------------------------------

class LiveChatError(Exception):
    """``code``: CHAT_ACTIVE, RESUME_REFUSED or UNAVAILABLE."""

    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


@dataclass(frozen=True)
class LiveChat:
    key: str
    session_id: Optional[str] = None          # as last seen; Hermes may have moved on (``ChatRegistry.session``)
    pending_project_id: Optional[str] = None  # started in this project, not yet put in it
    last_at: float = 0.0                      # Unix seconds of its newest saved message

    @property
    def profile_id(self) -> str:
        return agent_of(self.key)


@dataclass(frozen=True)
class OpenedChat:
    key: str
    created: bool                              # a new chat was made for it
    moved: list = field(default_factory=list)  # store Events now in this chat, to send again


class SessionBinder(Protocol):
    """The Hermes side (implemented with the adapter; recipe: docs/designs/next/chats-proof.md)."""

    def current(self, chat_key: str) -> Optional[str]:
        """The conversation Hermes' route for this chat is on, in memory; None without a route. Fast."""

    def holder(self, profile_id: str, session_id: str) -> Optional[str]:
        """The Lekora chat key Hermes routes to this conversation (``lookup_by_session_id``), or None."""

    async def start(self, chat_key: str) -> Optional[str]:
        """``get_or_create_session``: the chat's conversation, made if it has none. None: couldn't."""

    async def bind(self, chat_key: str, session_id: str) -> bool:
        """Put the chat on this existing conversation: the route made if needed, ``switch_session``
        (``preserve_prompt_pin=False``), then the session authority rebind. Never ``/resume``. True only once
        ``current(chat_key)`` is ``session_id`` and the next message will be accepted; False when there's no such
        conversation or it didn't switch. Raises ``LiveChatError("CHAT_ACTIVE", …)`` while a turn runs in it.
        Whether the user may open it at all is the caller's check."""

    def exists(self, chat_key: str, session_id: str) -> Optional[bool]:
        """Is the conversation still there? False only on Hermes' word that it has none such; None: can't tell."""


class ChatRegistry:
    """One per plugin (``gateway.threads``). ``list_sessions(profile_id, limit)``: today's reader of the MAIN
    chat's conversations (``{"sessions": [{id, started_at}], …}``; no "sessions" key or an error: can't tell).
    Without a ``binder`` nothing is ever started or moved."""

    def __init__(self, store: Any, binder: Optional[SessionBinder] = None,
                 list_sessions: Optional[Callable[[str, int], dict]] = None) -> None:
        self.store = store
        self.binder = binder
        self.list_sessions = list_sessions
        self._locks: dict[str, asyncio.Lock] = {}
        # Chats a failed bind may have left with a route on a new, empty conversation.
        self._unbound: set[str] = set()

    def _lock(self, profile_id: str) -> asyncio.Lock:
        return self._locks.setdefault(profile_id, asyncio.Lock())

    # ---- reading --------------------------------------------------------------------

    def get(self, key: str) -> Optional[LiveChat]:
        row = self.store.get_chat(key)
        return _chat(row) if row else None

    def list(self, profile_id: Optional[str] = None, limit: Optional[int] = None) -> list[LiveChat]:
        """Saved chats, the one used last first. A main chat is listed once it has something saved."""
        return [_chat(r) for r in self.store.list_chats(profile_id, limit)]

    def is_known(self, key: str) -> bool:
        """A main chat always is; another once it was made (a ``chat.send``, or an old chat opened)."""
        return not is_extra(key) or self.store.get_chat(key) is not None

    def session(self, key: str) -> Optional[str]:
        """The conversation the chat is on: Hermes' word, else the one remembered."""
        now = self._current(key)
        if now:
            return now
        row = self.store.get_chat(key)
        return row["session_id"] if row else None

    def _current(self, key: str) -> Optional[str]:
        if self.binder is None:
            return None
        try:
            return self.binder.current(key)
        except Exception:
            log.debug("Lekora: couldn't read which conversation %s is on", key, exc_info=True)
            return None

    def holder(self, profile_id: str, session_ids: Iterable[str], excluding: Optional[str] = None) -> Optional[str]:
        """The chat on any of these ids (give a conversation every id it has had), or None. Where Hermes has a
        route for a chat, its word counts over what's remembered."""
        wanted = [i for i in session_ids if i]
        for key in dict.fromkeys([profile_id, *(r["key"] for r in self.store.list_chats(profile_id))]):
            if key != excluding and wanted and self.session(key) in wanted:
                return key
        ask = getattr(self.binder, "holder", None)
        for session_id in wanted if ask else ():
            try:
                key = ask(profile_id, session_id)
            except Exception:
                log.debug("Lekora: couldn't ask Hermes who has %s", session_id, exc_info=True)
                key = None
            if key and key != excluding and agent_of(key) == profile_id:
                return key
        return None

    # ---- remembering ------------------------------------------------------------------

    def remember(self, key: str, session_id: str) -> Optional[str]:
        """The chat is on this conversation (call after a turn or a /new). Returns the other chat already on
        it, and then nothing is saved: the caller must not leave two chats there. (Saving a message records it
        too: ``Store.append_event``.)"""
        if is_group(key) or not session_id:
            return None
        other = self.holder(agent_of(key), [session_id], excluding=key)
        if other is None:
            self.store.put_chat(key, session_id=session_id)
        return other

    def take_project(self, key: str) -> Optional[str]:
        """The project a new chat was started in, once."""
        row = self.store.get_chat(key)
        project_id = row["pending_project_id"] if row else None
        if project_id:
            self.store.put_chat(key, pending_project_id=None)
        return project_id

    def forget_session(self, profile_id: str, session_ids: Iterable[str]) -> list[str]:
        """A conversation was deleted (call after its messages were removed). An extra chat left with nothing
        is removed (returned: tell the phones); another just isn't on it any more."""
        gone = {i for i in session_ids if i}
        removed = []
        for row in self.store.list_chats(profile_id):
            if row["session_id"] not in gone:
                continue
            key = row["key"]
            if is_extra(key) and not self.store.chat_has_messages(key):
                self.store.delete_chat(key)
                removed.append(key)
            else:
                self.store.put_chat(key, session_id=None)
        return removed

    # ---- the one-time migration ---------------------------------------------------------

    def tag(self, profile_id: str) -> bool:
        """Once per agent: tag every saved message that names no conversation with the one running when it was
        saved. Must happen before any chat is moved, so ``start`` and ``open`` call it. True: done. Blocks."""
        meta = _TAGGED_META + profile_id
        if self.store.get_meta(meta):
            return True
        if not self.store.has_untagged(profile_id):
            self.store.set_meta(meta, "1")
            return True
        if self.list_sessions is None:
            return False
        try:
            got = self.list_sessions(profile_id, _ALL_SESSIONS)
            rows = got["sessions"]
            starts = sorted((float(r.get("started_at") or 0), str(r["id"])) for r in rows if r.get("id"))
        except Exception:
            log.warning("Lekora: couldn't list %s's conversations to tag its messages; trying again later",
                        profile_id, exc_info=True)
            return False
        times = [start for start, _ in starts]

        def session_at(created_at: Optional[str]) -> Optional[str]:
            try:
                at = datetime.fromisoformat(str(created_at).replace("Z", "+00:00"))
            except ValueError:
                return None
            index = bisect.bisect_right(times, at.replace(tzinfo=at.tzinfo or timezone.utc).timestamp()) - 1
            return starts[index][1] if index >= 0 else None

        count = self.store.tag_untagged(profile_id, session_at)
        self.store.set_meta(meta, "1")
        if count:
            log.info("Lekora: tagged %d of %s's saved messages with their chat", count, profile_id)
        return True

    def tag_all(self, profile_ids: Iterable[str]) -> None:
        """At start. Blocks."""
        for profile_id in profile_ids:
            self.tag(profile_id)

    # ---- before a message, and reopening -------------------------------------------------

    async def ready(self, key: str, project_id: Optional[str] = None) -> Optional[str]:
        """Call before saving and delivering a message of a chat. A new extra chat is made (``project_id``:
        started in that project) and gets its Hermes conversation, so the message is tagged with it. A chat whose
        route Hermes has dropped is put back on its conversation. Returns the conversation, or None (a group, a
        main chat not started yet, or Hermes can't be asked).

        Raises ``LiveChatError`` ("try again") when the chat's conversation is still there but couldn't be put
        back: don't deliver the message then, or Hermes starts a new conversation in its place."""
        if is_group(key):
            return None
        profile_id = agent_of(key)
        async with self._lock(profile_id):
            row = self.store.get_chat(key)
            if row is None and is_extra(key):
                await asyncio.to_thread(self.tag, profile_id)
                self.store.put_chat(key, pending_project_id=project_id,
                                    last_at=self.store.now().timestamp())
                row = self.store.get_chat(key)
            saved = row["session_id"] if row else None
            if self.binder is None:
                return saved
            current = self._current(key)
            if saved and (current is None or (key in self._unbound and current != saved)):
                if self.holder(profile_id, [saved], excluding=key) is None:
                    current = await self._put_back(key, saved)
                else:
                    self.store.put_chat(key, session_id=None)  # another chat has it now
            self._unbound.discard(key)
            if current is None and is_extra(key):
                current = await self.binder.start(key)
            if current:
                self.remember(key, current)
            return current

    async def _put_back(self, key: str, saved: str) -> Optional[str]:
        """Put the chat on its saved conversation again. Returns where it is then (None: the conversation is
        gone and there's no route). Raises ``LiveChatError`` while it's still there but couldn't be taken."""
        busy = False
        try:
            if await self.binder.bind(key, saved):
                return self._current(key) or saved
        except Exception as exc:
            busy = isinstance(exc, LiveChatError) and exc.code == "CHAT_ACTIVE"
            log.warning("Lekora: couldn't put %s back on its conversation", key, exc_info=True)
        try:
            gone = self.binder.exists(key, saved) is False
        except Exception:
            log.warning("Lekora: couldn't tell whether %s's conversation is still there", key, exc_info=True)
            gone = False
        if gone:
            return self._current(key)
        self._unbound.add(key)
        if busy:
            raise LiveChatError("CHAT_ACTIVE", "That chat is still working. Try again in a moment.")
        raise LiveChatError("UNAVAILABLE", "Lekora couldn't get back into that chat. Try again in a moment.")

    async def open(self, profile_id: str, session_id: str, aliases: Iterable[str] = ()) -> OpenedChat:
        """A past conversation as a live chat: the chat already on it, else a new one bound to it. Its saved
        messages move there and count as read. ``session_id``: the conversation now; ``aliases``: every id it
        has had. The caller has checked that the user may open it."""
        ids = [i for i in dict.fromkeys([session_id, *aliases]) if i]
        async with self._lock(profile_id):
            if not await asyncio.to_thread(self.tag, profile_id):
                raise LiveChatError("UNAVAILABLE", "Lekora can't open past chats yet. Try again in a moment.")
            key = self.holder(profile_id, ids)
            created = key is None
            if created:
                if self.binder is None:
                    raise LiveChatError("UNAVAILABLE", "Opening past chats isn't available on this Hermes instance")
                key = new_chat_key(profile_id)
                if not await self.binder.bind(key, session_id) or self._current(key) != session_id:
                    raise LiveChatError("RESUME_REFUSED", "Hermes didn't reopen that chat. Try again in a moment.")
            self.store.put_chat(key, session_id=self._current(key) or session_id)
            moved = self.store.move_session(key, ids)
            self.store.mark_read(key, self.store.current_seq())
            return OpenedChat(key, created, moved)


def _chat(row: dict) -> LiveChat:
    return LiveChat(row["key"], row["session_id"], row["pending_project_id"], row["last_at"])
