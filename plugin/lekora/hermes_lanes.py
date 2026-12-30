"""The Hermes side of several chats per agent: ``threads.SessionBinder`` (spec: docs/multiple-chats.md).

Each chat has its own Hermes ``chat_id``, so its own route. Putting a route on a conversation
(``switch_session``) isn't enough: Hermes' **session authority** keeps, per conversation, the app and
chat that used it last, until a restart (and at every start it mounts all desktop and terminal
conversations again). A message from any other chat is then refused and stays queued ("This
conversation is paused…"), which is what ``/resume`` runs into. So ``claim`` points the authority at
the chat before each of its messages.

One conversation is one chat's. When a chat takes it, another messaging app still on it (Telegram, …)
is taken off and starts a new conversation on its next message: left on it, its next message would be
refused and would block the chat's messages behind it.

These are Hermes internals (``gateway.session_authorities``, ``SessionStore``), proven on real Hermes in
``plugin/tests/test_hermes_lanes.py``; re-check them on upgrades. Nothing here writes Hermes config.
"""

from __future__ import annotations

import asyncio
import logging
import os
import uuid
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Callable, Optional

from .groups import CHAT_PREFIX as MEMBER_PREFIX
from .hermes_routes import check_routed
from .hermes_store import admissions, records_of
from .threads import LiveChatError, agent_of, from_session_key, is_group, source_fields

log = logging.getLogger(__name__)

PLATFORM = "lekora"
USER_ID = "lekora-owner"
_BUSY = "That chat is still working. Open it again when it's done."


def _agent_of(chat_key: str) -> str:
    """The agent a chat runs as: ``threads.agent_of``, and for a group member's own Hermes chat
    ``g.<group>.<agent>`` (docs/group-chats.md), which isn't a chat key, its member."""
    if chat_key.startswith(MEMBER_PREFIX):
        group_id, _, member = chat_key[len(MEMBER_PREFIX):].partition(".")
        if group_id and member:
            return member
    return agent_of(chat_key)


class HermesLanes:
    """``runner``: the running gateway (None before it's there). ``build_source``: the Lekora adapter's.
    ``profile_home``: an agent's Hermes home. ``user_name``: who the agents are talking to.

    The agent must already be routed (``ProfileRouter.sync``), or nothing is read, made or moved."""

    def __init__(self, runner: Callable[[], Any], build_source: Callable[..., Any],
                 profile_home: Callable[[str], Path], user_name: Callable[[], str]) -> None:
        self._runner = runner
        self._build_source = build_source
        self._profile_home = profile_home
        self._user_name = user_name

    # ---- a chat's Hermes source and route -------------------------------------------------

    def source(self, chat_key: str) -> Any:
        """Hermes' ``SessionSource`` for a chat, as its messages carry it. RuntimeError when Hermes isn't
        serving that agent (so nothing is ever filed under another one)."""
        source = self._build_source(**source_fields(chat_key), user_id=USER_ID, user_name=self._user_name())
        check_routed(source, _agent_of(chat_key))
        return source

    def session_key(self, chat_key: str) -> Optional[str]:
        """Hermes' routing key for a chat; None for a group or when it can't be told."""
        runner = self._runner()
        if runner is None or is_group(chat_key):
            return None
        try:
            source = runner._normalize_source_for_session_key(self.source(chat_key))
        except RuntimeError:
            return None
        return runner._session_key_for_source(source)

    def _entry(self, chat_key: str) -> Any:
        key = self.session_key(chat_key)
        store = getattr(self._runner(), "session_store", None)
        return store.lookup_by_session_key(key) if key and store is not None else None

    def _authority(self, profile_id: str) -> Any:
        """Hermes' session authority for this agent's home; None when it isn't served."""
        from gateway.session_authorities import authority_for_home
        runner = self._runner()
        return authority_for_home(runner, self._profile_home(profile_id)) if runner is not None else None

    @staticmethod
    def _chain(db: Any, session_id: str) -> tuple[str, set[str]]:
        """A conversation's newest id, and every id it has had across Hermes' compressions."""
        tip = db.get_compression_tip(session_id) or session_id
        return tip, {session_id, tip, *db.get_compression_lineage(tip)}

    def _routes_on(self, profile_id: str, ids: set[str]) -> list[Any]:
        """Every routing entry of this agent, of any app, that names one of these ids."""
        store = self._runner().session_store
        main = self.session_key(profile_id)
        if not main:
            return []
        namespace = main.split(":lekora:", 1)[0] + ":"  # agent:main: or agent:<name>:
        return [e for e in store.list_sessions() if e.session_id in ids and e.session_key.startswith(namespace)]

    @staticmethod
    def _platform_of(session_key: str) -> str:
        parts = session_key.split(":")  # agent:<namespace>:<platform>:…
        return parts[2] if len(parts) > 2 else ""

    # ---- SessionBinder ---------------------------------------------------------------------

    def current(self, chat_key: str) -> Optional[str]:
        entry = self._entry(chat_key)
        return entry.session_id if entry else None

    def holder(self, profile_id: str, session_id: str) -> Optional[str]:
        main = self.session_key(profile_id)
        authority = self._authority(profile_id)
        if not main or authority is None or not session_id:
            return None
        _, ids = self._chain(records_of(authority), session_id)
        for entry in self._routes_on(profile_id, ids):
            chat = from_session_key(entry.session_key, main)
            if chat:
                return chat
        return None

    async def start(self, chat_key: str) -> Optional[str]:
        if is_group(chat_key) or self.session_key(chat_key) is None:
            return None
        try:
            entry = await self._runner().async_session_store.get_or_create_session(self.source(chat_key))
        except Exception:
            log.warning("Lekora: Hermes couldn't start a conversation for %s", chat_key, exc_info=True)
            return None
        return entry.session_id

    def exists(self, chat_key: str, session_id: str) -> Optional[bool]:
        if self.session_key(chat_key) is None:
            return None
        authority = self._authority(_agent_of(chat_key))
        return None if authority is None else records_of(authority).get_session(session_id) is not None

    async def bind(self, chat_key: str, session_id: str) -> bool:
        """Put the chat on an existing conversation. A compressed conversation is followed to its newest id,
        which is what ``current`` then says: pass the conversation as it is now."""
        key = self.session_key(chat_key)
        if key is None or not session_id:
            return False
        profile_id = _agent_of(chat_key)
        authority = self._authority(profile_id)
        if authority is None or records_of(authority).get_session(session_id) is None:
            return False
        db, runner = records_of(authority), self._runner()
        store = runner.async_session_store
        tip, ids = self._chain(db, session_id)
        for entry in self._routes_on(profile_id, ids):
            if entry.session_key != key and self._platform_of(entry.session_key) == PLATFORM:
                log.info("Lekora: not opening %s in %s: the Lekora chat %s is on it", tip, chat_key, entry.session_key)
                return False
        if self._busy(authority, profile_id, tip, ids) or await asyncio.to_thread(self._elsewhere, db, tip):
            raise LiveChatError("CHAT_ACTIVE", _BUSY)

        before = self.current(chat_key)
        entry = await store.get_or_create_session(self.source(chat_key))
        if entry.session_id != tip:
            made = entry.session_id
            if await store.switch_session(key, tip, preserve_prompt_pin=False) is None:
                return False
            if before is None:
                # The empty conversation Hermes made to give the chat a route (only deleted if empty).
                await asyncio.to_thread(db.delete_session_if_empty, made)
            else:
                # A chat moved to another conversation: what Hermes' own /resume clears.
                runner._release_running_agent_state(key)
                runner._clear_conversation_scope(key, reason="resume")
                await store.set_model_override(key, None)
                runner._evict_cached_agent(key)
        return await self.claim(chat_key) and self.current(chat_key) == tip

    # ---- making Hermes accept the next message ----------------------------------------------

    async def claim(self, chat_key: str) -> bool:
        """Await right before handing Hermes a chat's message (the main chat too), so it isn't refused
        because another app or chat used the conversation last; also frees a chat already paused that way.
        True: Hermes will take it. False: a turn another app started is still running in it (the message
        would be paused behind it). Also True when the chat has no conversation yet."""
        entry = self._entry(chat_key)
        if entry is None:
            return True
        profile_id = _agent_of(chat_key)
        authority = self._authority(profile_id)
        if authority is None:
            return True
        from gateway.session_contract import SessionRef
        db, route = records_of(authority), entry.session_key
        tip, ids = self._chain(db, entry.session_id)
        owner = authority.logical_owner(tip)
        live = authority.sessions.get(owner)
        if self._turn_in(authority, owner):
            return live is None or live.route == route  # its own turn: Hermes queues or steers
        self._release_other_apps(profile_id, route, ids)
        if not entry.suspended:  # a /stop'ed chat gets a fresh conversation from Hermes itself
            row = db.get_session(tip)
            if row and row.get("end_reason") not in (None, "compression"):
                db.reopen_session(tip)  # another app closed it; Hermes would drop the chat onto a new one
        source = self._runner()._normalize_source_for_session_key(self.source(chat_key))
        ref = SessionRef(authority.profile_id, owner)
        if live is None:
            try:
                authority._publish_route(source, owner, route)  # also lets the desktop app read it
            except Exception:
                log.debug("Lekora: couldn't mount %s yet", owner, exc_info=True)  # the message mounts it
                return True
        else:
            if hasattr(live, "superseded"):
                live.source, live.route = source, route
                live.superseded = live.history_mount = False
            else:  # Hermes 1.x moves it itself, and what was on this chat's route off it
                authority.name_lane(route, owner, source)
        await self._drop_undeliverable(authority, ref, route)
        if admissions(db, owner):
            authority._schedule(ref)  # a queue Hermes had paused runs again
        return True

    def taken(self, chat_key: str) -> bool:
        """Hermes has the chat's last message in its own order: it waits or runs there."""
        entry, authority = self._entry(chat_key), self._authority(_agent_of(chat_key))
        if entry is None or authority is None:
            return False
        owner = authority.logical_owner(entry.session_id)
        return self._turn_in(authority, owner) or bool(admissions(records_of(authority), owner))

    def _release_other_apps(self, profile_id: str, route: str, ids: set[str]) -> None:
        """Take other messaging apps off this conversation (their route only; nothing is deleted).
        Desktop and terminal routes stay: those apps open conversations by id."""
        others = [e.session_key for e in self._routes_on(profile_id, ids)
                  if e.session_key != route and self._platform_of(e.session_key) not in (PLATFORM, "local")]
        if not others:
            return
        runner = self._runner()
        store = runner.session_store
        with store._lock:
            store._ensure_loaded_locked()
            for other in others:
                store._entries.pop(other, None)
            store._save()
        for other in others:  # its cached agent still holds the conversation and would write back into it
            runner._clear_conversation_scope(other, reason="resume")
            runner._evict_cached_agent(other)
        log.info("Lekora: the conversation is on the phone now; %s starts a new one there", ", ".join(others))

    @staticmethod
    async def _drop_undeliverable(authority: Any, ref: Any, route: str) -> None:
        """A message another app queued on this conversation can never run now (Hermes refuses it) and
        would hold up every message behind it: cancel it, as Hermes' own queue cancel does."""
        for row in admissions(records_of(authority), ref.session_id):
            sent_to = ((row.get("payload") or {}).get("native_text_v1") or {}).get("route")
            if row["status"] == "queued" and sent_to and sent_to != route:
                log.warning("Lekora: dropping a message %s queued on a conversation that moved to %s", sent_to, route)
                try:
                    await authority._commit_cancel(ref, row["admission_id"], SimpleNamespace(status="queued"))
                except Exception:
                    log.warning("Lekora: couldn't drop it", exc_info=True)

    # ---- is it working? ---------------------------------------------------------------------

    @staticmethod
    def _turn_in(authority: Any, owner: str) -> bool:
        live = authority.sessions.get(owner)
        if live is not None and live.task is not None and not live.task.done():
            return True
        return owner in authority.executing or any(
            row["status"] == "started" for row in admissions(records_of(authority), owner))

    def _busy(self, authority: Any, profile_id: str, tip: str, ids: set[str]) -> bool:
        """A turn is running in this conversation in this gateway, on any app's route."""
        if self._turn_in(authority, authority.logical_owner(tip)):
            return True
        runner = self._runner()
        return any(runner._is_session_running(e.session_key) for e in self._routes_on(profile_id, ids))

    @staticmethod
    def _elsewhere(db: Any, tip: str) -> bool:
        """Another Hermes process (a terminal) holds the conversation's turn lease. Blocks."""
        holder = f"pid={os.getpid()}:turn=lekora-{uuid.uuid4().hex[:8]}"
        if not db.try_acquire_session_turn_lease(tip, holder, ttl_seconds=5.0):
            return True
        db.release_session_turn_lease(tip, holder)
        return False
