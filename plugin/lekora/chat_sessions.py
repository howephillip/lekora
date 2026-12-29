"""Past chats (spec: docs/chats.md): each agent's conversations as Hermes keeps them.

Hermes starts a new conversation ("session") on /new, New Chat, or its own idle/daily reset,
and keeps every one with a title, a start and an end. Lekora groups the chat by them: every
message saved from now on carries the Hermes conversation it belongs to (``session``); earlier
ones are placed by time (the conversation running when they were saved). The phone shows the
current conversation and folds the rest away; an old one can be read, or continued with Hermes'
own ``/resume <id>``. Nothing is written to Hermes.

Several chats per agent (docs/multiple-chats.md): with a ``registry`` each agent has any number of live
chats. A parameter here that means a chat takes its chat key (the agent's own id is its main chat);
Hermes' records are always read by agent. Opening a past conversation (``open``) gives it a chat of its
own, or goes to the chat already on it, and moves no other chat.

Chats everywhere (docs/continuity.md, protocol §30): with ``records`` (each agent's Hermes session
records, read-only) the lists, search and reading cover every app's conversations, a conversation
from another app can be continued with Hermes' ``/resume <id> --all`` once the owner allowed it,
and turns taken in another app on a Lekora chat's current conversation are added to that chat.

Deleting a chat (owner, 2026-12-23): any agent's conversation from any app, with Hermes' own delete
(the dashboard's). A copy of its words (Hermes' records and Lekora's own saved messages) is written
to ``<Hermes>/lekora-backups/chats/<agent>/<id>-<UTC time>.json`` first, so a mistaken delete can be
recovered by hand. The conversation a Lekora chat is on gets a fresh one first (Hermes' own /new).

Renaming a chat (owner, 2026-12-24): any agent's conversation from any app, with Hermes' own title
setter (its /title's), so the desktop app and every other app show the new name. Hermes' own rules
hold (cleaned, at most 100 characters, unique); its refusals come back as plain sentences. No copy is
needed for a title; the old one is written to the log.
"""

from __future__ import annotations

import asyncio
import bisect
import json
import logging
import os
import re
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from typing import Any, Awaitable, Callable, Optional

from . import notices
from pathlib import Path

from .continuity import SORTS, is_automated, one_line, snippet, source_label
from .threads import MAIN_CHATS_EACH, ChatRegistry, OpenedChat, agent_of, is_extra, is_group

log = logging.getLogger(__name__)

LIST_LIMIT = 200
CACHE_SECONDS = 30
PAGE_DEFAULT, PAGE_MAX = 50, 200     # chats.list
SEARCH_DEFAULT = 30                  # chats.search
OVERVIEW_RECENT = 3                  # chats.overview: the latest, then up to three more
OVERVIEW_CACHE_SECONDS = 5
RESUME_WAIT_SECONDS = 10.0
SYNC_KEY = "continuity.sync"         # per agent: {session, after, owner} (the Lekora chat's sync point)
# 2: a first look starts from the conversation's beginning (1 started from its newest message, so turns
# taken in another app before Lekora first looked were never shown; owner, 2026-12-23: Ted's desktop replies).
SYNC_VERSION = 2
OTHER_APP = "Another app"            # Hermes doesn't record which app took a turn in a shared conversation
OPEN_ELSEWHERE = "That chat is already open. Find it in All Chats."
# For an app that keeps one chat per agent: it has no way to get to another chat.
OPEN_ELSEWHERE_OLD_APP = "That chat is already open on its own. Update the Lekora app to get to it."


# Hermes message ids stay far below this, so foreign seqs are negative and ordered.
FOREIGN_SEQ_BASE = 10 ** 12


class ChatError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def _ts(value: Any) -> Optional[float]:
    try:
        return float(value) if value is not None else None
    except (TypeError, ValueError):
        return None


def rename_refusal(words: str) -> str:
    """Hermes' refusal of a title (its ValueError words), as a plain sentence."""
    too_long = re.search(r"too long \((\d+) chars?, max (\d+)\)", words)
    if too_long:
        return (f"That name is too long ({too_long.group(1)} characters). "
                f"Keep it to {too_long.group(2)} characters or fewer.")
    taken = re.search(r"Title '(.*)' is already in use", words, re.S)
    if taken:
        return f"Another chat is already called “{taken.group(1)}”. Pick a different name."
    if "Bot Chat" in words:
        return ("This is the agent's own Bot Chat: Hermes finds it by that name, so it can't be renamed. "
                "Nothing was changed.")
    return f"Hermes didn't rename that chat: {words.rstrip('.')}."


def _iso(at: Any) -> Optional[str]:
    t = _ts(at)
    return datetime.fromtimestamp(t, timezone.utc).isoformat().replace("+00:00", "Z") if t else None


def _event_time(created_at: Optional[str]) -> Optional[float]:
    if not created_at:
        return None
    try:
        return datetime.fromisoformat(created_at.replace("Z", "+00:00")).replace(tzinfo=timezone.utc).timestamp()
    except ValueError:
        return None


class ChatSessions:
    def __init__(self, store: Any,
                 list_sessions: Callable[[str, int], dict],
                 current_session: Callable[[str], Optional[str]],
                 send_command: Optional[Callable[[str, str], Awaitable[Any]]] = None,
                 records: Optional[Any] = None, profiles: Optional[Callable[[], list]] = None,
                 continuity: Optional[Any] = None,
                 resume_check: Optional[Callable[[str, str], Awaitable[Optional[str]]]] = None,
                 backups: Optional[Path] = None,
                 confirm_new: Optional[Callable[[str], Awaitable[bool]]] = None,
                 registry: Optional[ChatRegistry] = None) -> None:
        self.store = store
        self.registry = registry  # several chats per agent (None: one each)
        # Deleting: where the copy of a deleted chat goes (<Hermes>/lekora-backups/chats), and the answer
        # to Hermes' "confirm /new?" card when Lekora starts the fresh chat itself (the user confirmed
        # the delete already).
        self.backups = Path(backups) if backups is not None else None
        self.confirm_new = confirm_new
        # Chats everywhere (docs/continuity.md): every agent's Hermes records (continuity.Records),
        # the agents the phone may see, the owner's "continue other apps' chats" setting, and Hermes'
        # own /resume access check (its refusal words, or None when allowed).
        self.records = records
        self._profiles = profiles or (lambda: [])
        self.continuity = continuity
        self.resume_check = resume_check
        self.resume_wait = RESUME_WAIT_SECONDS
        self._overview_cache: dict[tuple, tuple[float, list]] = {}
        self._polled: dict[str, float] = {}  # when each agent's Lekora chat was last checked (sync)
        self._list = list_sessions          # (chat key, limit) -> {current, sessions: [Hermes rows]} (blocking)
        self._current = current_session    # chat key -> the Hermes conversation now (fast, in memory)
        self.send_command = send_command   # (chat key, text): a command handed to Hermes like a typed one
        self._cache: dict[str, tuple[float, dict]] = {}

    # ---- which conversation ----------------------------------------------------------

    def current(self, profile_id: str) -> Optional[str]:
        try:
            return self._current(profile_id)
        except Exception:
            log.debug("Lekora: couldn't read the current Hermes conversation", exc_info=True)
            return None

    def _keys(self, profile_id: str) -> list[str]:
        """The agent's main chat, then its other chats used last (as many as phones are told of)."""
        if self.registry is None:
            return [profile_id]
        others = [c.key for c in self.registry.list(profile_id, MAIN_CHATS_EACH + 1) if is_extra(c.key)]
        return [profile_id, *others[:MAIN_CHATS_EACH]]

    def _live(self, profile_id: str) -> dict[str, str]:
        """{conversation: chat key} of the agent's chats beside the main one."""
        found: dict[str, str] = {}
        if self.registry is not None:
            for chat in self.registry.list(profile_id):
                session = self.registry.session(chat.key) if is_extra(chat.key) else None
                if session:
                    found.setdefault(session, chat.key)
        return found

    def _lineage(self, profile_id: str, session_id: str) -> list[str]:
        """Every id the conversation has had (Hermes' compressions), oldest first, the live one last."""
        if self.records is None or not hasattr(self.records, "lineage"):
            return [session_id]
        try:
            ids = self.records.lineage(profile_id, session_id)
        except Exception:
            log.warning("Lekora: couldn't follow %s's chat %s", profile_id, session_id, exc_info=True)
            ids = []
        return ids if ids and session_id in ids else [session_id]

    def _forget_cached(self, profile_id: str) -> None:
        """Something changed which conversations there are: read them again."""
        for key in [k for k in list(self._cache) if agent_of(k) == profile_id]:
            self._cache.pop(key, None)
        self._overview_cache.clear()

    def _sessions(self, profile_id: str, fresh: bool = False) -> dict:
        cached = self._cache.get(profile_id)
        if not fresh and cached and time.monotonic() - cached[0] < CACHE_SECONDS:
            return cached[1]
        try:
            got = self._list(profile_id, LIST_LIMIT) or {}
        except Exception:
            log.warning("Lekora: couldn't list %s's Hermes conversations", profile_id, exc_info=True)
            got = cached[1] if cached else {}
        self._cache[profile_id] = (time.monotonic(), got)
        return got

    def session_of(self, profile_id: str, payload: dict, created_at: Optional[str]) -> Optional[str]:
        """The conversation a saved message belongs to: its own tag, else by time."""
        tagged = payload.get("session")
        if isinstance(tagged, str) and tagged:
            return tagged
        sessions = self._sessions(profile_id).get("sessions") or []
        at = _event_time(created_at)
        if at is None or not sessions:
            return None
        starts = sorted((_ts(s.get("started_at")) or 0, s.get("id")) for s in sessions)
        index = bisect.bisect_right([start for start, _ in starts], at) - 1
        return starts[index][1] if index >= 0 else None

    # ---- for the phone -----------------------------------------------------------------

    def list(self, profile_id: str, query: str = "", include_automated: bool = False,
             before: Optional[float] = None, limit: Optional[int] = None,
             sort: Optional[str] = None, offset: Optional[int] = None) -> dict:
        """Every conversation, newest first; with ``query``, only those whose title or messages contain
        it (with ``match``). With Hermes' records: every app's (§30), paged with ``before``/``limit``;
        ``sort`` "messages" or "cost" orders them by most messages or highest cost instead, paged with
        ``offset``."""
        profile_id = agent_of(profile_id)
        if self.records is None:
            return {**self._list_lekora(profile_id, query), "more": False}
        sort = sort if sort in SORTS else "recent"
        if sort != "recent" and not " ".join(str(query or "").split()):
            return self._list_ranked(profile_id, include_automated, sort, offset, limit)
        return self._list_everywhere(profile_id, query, include_automated, before, limit)

    def _list_ranked(self, profile_id: str, include_automated: bool, sort: str,
                     offset: Optional[int], limit: Optional[int]) -> dict:
        try:
            limit = min(max(int(limit or PAGE_DEFAULT), 1), PAGE_MAX)
        except (TypeError, ValueError):
            limit = PAGE_DEFAULT
        try:
            offset = max(int(offset or 0), 0)
        except (TypeError, ValueError):
            offset = 0
        current = self.current(profile_id)
        rows, more = self.records.ranked(profile_id, include_automated=include_automated, sort=sort,
                                         limit=limit, offset=offset)
        live = self._live(profile_id)
        return {"current": current, "chats": [self._chat(profile_id, row, current, live) for row in rows], "more": more}

    def _list_lekora(self, profile_id: str, query: str = "") -> dict:
        """Past Chats from Lekora's own chats only (docs/chats.md), when Hermes' records can't be read."""
        query = " ".join(str(query or "").split()).lower()[:100]
        got = self._sessions(profile_id, fresh=True)
        current = self.current(profile_id) or got.get("current")
        rows = list(got.get("sessions") or [])
        others = self._keys(profile_id)[1:]
        if others:
            for key in others:
                rows += self._sessions(key).get("sessions") or []
            rows = sorted({r.get("id"): r for r in rows}.values(), reverse=True,
                          key=lambda r: _ts(r.get("last_active")) or _ts(r.get("started_at")) or 0)
        live = self._live(profile_id)
        counts: dict[str, int] = {}
        snippets: dict[str, str] = {}
        for event in self.store.events_for_profile(profile_id):
            if event.event_type != "chat.message" or event.payload.get("role") == "system":
                continue  # Hermes' own notices ("New session started") aren't the conversation
            session = self.session_of(event.chat, event.payload, event.created_at)
            if session:
                counts[session] = counts.get(session, 0) + 1
                if query and session not in snippets:
                    text = " ".join(str(event.payload.get("text") or event.payload.get("transcript") or "").split())
                    at = text.lower().find(query)
                    if at >= 0:
                        snippets[session] = ("…" if at > 40 else "") + text[max(at - 40, 0):at + len(query) + 60]
        chats = []
        for row in rows:
            sid = row.get("id")
            if not sid:
                continue
            if counts.get(sid, 0) == 0 and sid != current:
                continue  # an empty chat (e.g. New Chat pressed twice): nothing to look back at
            title_hit = query and query in " ".join(str(row.get(k) or "") for k in ("title", "preview")).lower()
            if query and not title_hit and sid not in snippets:
                continue
            chats.append({
                "session_id": sid,
                "title": (row.get("title") or "").strip() or None,
                "preview": (row.get("preview") or "").strip().strip('"')[:120] or None,
                "started_at": _ts(row.get("started_at")),
                "last_at": _ts(row.get("last_active")) or _ts(row.get("ended_at")) or _ts(row.get("started_at")),
                "messages": counts.get(sid, 0),
                "current": sid == current,
                **({"match": snippets[sid]} if sid in snippets else {}),
                **({"chat_id": live[sid]} if sid in live and sid != current else {}),
            })
        return {"current": current, "chats": chats}

    def _saved_snippets(self, profile_id: str, query: str) -> dict:
        """Lekora-saved messages of this agent's chats that contain ``query``: {session: snippet}."""
        found: dict[str, str] = {}
        for event in self.store.events_for_profile(profile_id):
            if event.event_type != "chat.message" or event.payload.get("role") == "system":
                continue
            text = str(event.payload.get("text") or event.payload.get("transcript") or "")
            if query.lower() not in text.lower():
                continue
            session = self.session_of(event.chat, event.payload, event.created_at)
            if session and session not in found:
                found[session] = snippet(text, query) or one_line(text, 120)
        return found

    # ---- chats everywhere (docs/continuity.md) ------------------------------------------

    def _chat(self, profile_id: str, row: dict, current: Optional[str], live: Optional[dict] = None) -> dict:
        """A chat summary (§30). ``live``: ``_live``'s answer (§37: ``chat_id``, the chat on it)."""
        source = str(row.get("source") or "")
        return {
            "instance_id": self.store.instance_id, "profile_id": profile_id,
            "session_id": row["session_id"],
            "title": (row.get("title") or "").strip() or None,
            "preview": one_line(row.get("preview")) or None,
            "source": source, "source_label": source_label(source), "automated": is_automated(source),
            "started_at": _ts(row.get("started_at")),
            "last_at": _ts(row.get("last_at")) or _ts(row.get("started_at")),
            "messages": int(row.get("messages") or 0),
            "current": row["session_id"] == current,
            "active": bool(row.get("active")),
            **({"cost": round(float(row["cost"]), 6)} if row.get("cost") is not None else {}),
            **({"chat_id": live[row["session_id"]]}
               if live and row["session_id"] in live and row["session_id"] != current else {}),
        }

    def _page(self, profile_id: str, include_automated: bool, before: Optional[float], want: int,
              current: Optional[str]) -> tuple[list[dict], bool]:
        """The next ``want`` conversations older than ``before`` (empty ones left out), and whether there are more.

        The phone asks for the next page with the last chat's ``last_at``, so nothing may be missed or sent
        twice across pages: times only go down in the order Hermes lists them (one that doesn't fit takes
        the time above it), and chats with the same time as the page's last one stay on that page (so a
        page can be a little longer than ``want``)."""
        got: list[dict] = []
        seen: set[str] = set()
        above: Optional[float] = None
        size = min(PAGE_MAX, max(want * 2, 10))
        offset = 0
        while True:
            rows = self.records.list(profile_id, include_automated=include_automated, limit=size, offset=offset)
            for row in rows:
                if row.get("skip"):
                    continue  # not this agent's (e.g. another agent's Lekora chat in the same records)
                if int(row.get("messages") or 0) == 0 and row.get("session_id") != current:
                    continue  # nothing to look back at (e.g. New Chat pressed twice, a run that never started)
                if row["session_id"] in seen:
                    continue  # moved down between two reads
                seen.add(row["session_id"])
                last = _ts(row.get("last_at")) or _ts(row.get("started_at")) or 0
                above = last if above is None else min(last, above)
                if before is not None and above >= before:
                    continue
                if len(got) >= want and above < got[-1]["last_at"]:
                    return got, True
                got.append({**row, "last_at": above})
            if len(rows) < size or offset > 50_000:
                return got, False
            offset += size

    def _matching(self, profile_id: str, query: str, include_automated: bool) -> list[tuple[dict, str]]:
        """Conversations whose title or words contain ``query``, each with the matching words, newest first
        (no words when only the title matches: the title is already shown)."""
        matches: dict[str, str] = {}
        rows: dict[str, dict] = {}
        try:
            for hit in self.records.search(profile_id, query, include_automated=include_automated, limit=100):
                matches.setdefault(hit["session_id"], hit.get("match") or "")
        except Exception:
            log.warning("Lekora: Hermes' message search failed for %s", profile_id, exc_info=True)
        for row in self.records.list(profile_id, include_automated=include_automated, limit=100, title_query=query):
            if row.get("skip"):
                continue
            rows[row["session_id"]] = row
        for sid, text in self._saved_snippets(profile_id, query).items():
            matches.setdefault(sid, text)
        for sid in rows:
            matches.setdefault(sid, "")
        found = []
        for sid, match in matches.items():
            row = rows.get(sid) or self.records.get(profile_id, sid)
            if row is None or (not include_automated and is_automated(row.get("source"))):
                continue
            found.append((row, match))
        found.sort(key=lambda pair: _ts(pair[0].get("last_at")) or 0, reverse=True)
        return found

    def _list_everywhere(self, profile_id: str, query: str, include_automated: bool,
                         before: Optional[float], limit: Optional[int]) -> dict:
        try:
            limit = min(max(int(limit or PAGE_DEFAULT), 1), PAGE_MAX)
        except (TypeError, ValueError):
            limit = PAGE_DEFAULT
        before = _ts(before)
        query = " ".join(str(query or "").split())[:100]
        current = self.current(profile_id)
        if query:
            found = [(row, match) for row, match in self._matching(profile_id, query, include_automated)
                     if before is None or (_ts(row.get("last_at")) or 0) < before]
            end = limit
            while 0 < end < len(found) and found[end][0].get("last_at") == found[end - 1][0].get("last_at"):
                end += 1  # chats with the same time stay on one page (see _page)
            live = self._live(profile_id)
            chats = [{**self._chat(profile_id, row, current, live), **({"match": match} if match else {})}
                     for row, match in found[:end]]
            return {"current": current, "chats": chats, "more": len(found) > end}
        rows, more = self._page(profile_id, include_automated, before, limit, current)
        live = self._live(profile_id)
        return {"current": current, "chats": [self._chat(profile_id, row, current, live) for row in rows], "more": more}

    def _agents(self) -> list[str]:
        try:
            return [p["profile_id"] if isinstance(p, dict) else str(p) for p in self._profiles()]
        except Exception:
            return []

    def _each_agent(self, work: Callable[[str], Any]) -> list[tuple[str, Any]]:
        """``work`` for every agent at once (each agent has its own Hermes records)."""
        agents = self._agents()
        if not agents:
            return []

        def safe(pid: str) -> Any:
            try:
                return work(pid)
            except Exception:
                log.warning("Lekora: couldn't read %s's conversations", pid, exc_info=True)
                return None
        with ThreadPoolExecutor(max_workers=min(8, len(agents))) as pool:
            return list(zip(agents, pool.map(safe, agents)))

    def overview(self, include_automated: bool = False) -> dict:
        """Each agent's latest conversation from any app and up to three more (§30 chats.overview)."""
        if self.records is None:
            return {"agents": []}

        def one(pid: str) -> dict:
            key = (pid, bool(include_automated))
            current = self.current(pid)
            cached = self._overview_cache.get(key)
            if cached and time.monotonic() - cached[0] < OVERVIEW_CACHE_SECONDS:
                rows = cached[1]
            else:
                rows, _ = self._page(pid, include_automated, None, 1 + OVERVIEW_RECENT, current)
                rows = rows[:1 + OVERVIEW_RECENT]
                self._overview_cache[key] = (time.monotonic(), rows)
            live = self._live(pid)
            chats = [self._chat(pid, row, current, live) for row in rows]
            entry: dict[str, Any] = {"profile_id": pid, "recent": chats[1:]}
            if chats:
                entry["latest"] = chats[0]
            return entry
        return {"agents": [got if got is not None else {"profile_id": pid, "recent": []}
                           for pid, got in self._each_agent(one)]}

    def search(self, query: str, include_automated: bool = False, limit: Optional[int] = None) -> dict:
        """Every agent's conversations whose title or words contain ``query`` (§30 chats.search)."""
        query = " ".join(str(query or "").split())[:100]
        try:
            limit = min(max(int(limit or SEARCH_DEFAULT), 1), PAGE_MAX)
        except (TypeError, ValueError):
            limit = SEARCH_DEFAULT
        if self.records is None or not query:
            return {"results": []}

        def one(pid: str) -> list:
            current, live = self.current(pid), self._live(pid)
            return [{**self._chat(pid, row, current, live), **({"match": match} if match else {})}
                    for row, match in self._matching(pid, query, include_automated)[:limit]]
        results = [chat for _, got in self._each_agent(one) for chat in (got or [])]
        results.sort(key=lambda c: c.get("last_at") or 0, reverse=True)
        return {"results": results[:limit]}

    def find(self, profile_id: str, session_id: str) -> Optional[dict]:
        """One of this agent's conversations (a chat summary), or None when it isn't this agent's."""
        if not session_id:
            return None
        profile_id = agent_of(profile_id)
        if self.records is not None:
            try:
                row = self.records.get(profile_id, session_id)
            except Exception:
                log.warning("Lekora: couldn't read %s's conversation %s", profile_id, session_id, exc_info=True)
                row = None
            if row is not None:
                return self._chat(profile_id, row, self.current(profile_id), self._live(profile_id))
        for chat in self._list_lekora(profile_id)["chats"]:
            if chat["session_id"] == session_id:
                return {**chat, "source": "lekora", "source_label": "Lekora", "automated": False,
                        "instance_id": self.store.instance_id, "profile_id": profile_id, "active": False}
        return None

    def history(self, profile_id: str, chat: dict, limit: int = 500) -> tuple[list, list]:
        """``(saved events, other messages)`` of a conversation: Lekora's own saved messages for a Lekora
        chat, plus what was said in another app before it was continued here (Hermes makes a continued chat
        Lekora's, so its source no longer tells); for another app's (or a Lekora chat Lekora has nothing
        saved of), its user and agent words from Hermes' records. Those come as chat.message data with
        ``from_app`` (read-only, tool chatter left out)."""
        profile_id = agent_of(profile_id)
        session_id = chat["session_id"]
        events: list = []
        label = chat.get("source_label") or source_label(chat.get("source"))
        if chat.get("source") == "lekora":
            events = self.messages(profile_id, session_id, limit)
            if self.records is None:
                return events, []
            if events:
                words = self._said_before_lekora(profile_id, session_id)
                if not words:
                    return events, []
                label = self._started_in(profile_id, session_id) or OTHER_APP
        if self.records is None:
            return [], []
        if not events:
            words = self.records.transcript(profile_id, session_id)
            if chat.get("source") == "lekora":  # opened here, nothing said here yet: where it began
                label = self._started_in(profile_id, session_id) or label
        words = words[-limit:]
        # Not saved in Lekora: a negative seq keeps each one distinct on the phone and below every
        # saved message, and still rises with Hermes' message id so they keep their order.
        return events, [{"seq": int(m["id"]) - FOREIGN_SEQ_BASE, "rev": 0, "role": m["role"], "text": m["text"],
                     **({"at": _iso(m.get("at"))} if _iso(m.get("at")) else {}),
                     "session": session_id, "from_app": label} for m in words]

    def _started_in(self, profile_id: str, session_id: str) -> Optional[str]:
        """The app a conversation began in ("Desktop"), or None when that's Lekora or not known."""
        try:
            row = self.records.get(agent_of(profile_id), session_id) or {}
        except Exception:
            return None
        origin = row.get("origin") or row.get("source")
        return source_label(origin) if origin and origin != "lekora" else None

    def _said_before_lekora(self, profile_id: str, session_id: str) -> list[dict]:
        """What was said in another app before this conversation came to Lekora: Hermes' words from before
        the first message sent through Lekora and before anything Lekora saved of it, less any already
        in the chat (an earlier sync). Nothing for a conversation that began in Lekora."""
        agent = agent_of(profile_id)
        try:
            if (self.records.get(agent, session_id) or {}).get("origin") == "lekora":
                return []
        except Exception:
            log.debug("Lekora: couldn't tell where %s began", session_id, exc_info=True)
        saved = self.messages(profile_id, session_id, 1_000_000)
        known = {int(e.payload["hermes_id"]) for e in saved if e.payload.get("hermes_id") is not None}
        own = [t for t in (_event_time(e.created_at) for e in saved if e.payload.get("hermes_id") is None) if t]
        first = min(own, default=None)
        out = []
        for m in self.records.transcript(agent, session_id):
            if m.get("gateway") or (first is not None and (_ts(m.get("at")) or 0) >= first):
                break
            if int(m["id"]) not in known and m.get("first") not in known:
                out.append(m)
        return out

    def messages(self, profile_id: str, session_id: str, limit: int = 500) -> list:
        """A past conversation's messages in Lekora (newest `limit`)."""
        events = [e for e in self.store.events_for_profile(profile_id)
                  if e.event_type == "chat.message" and self.session_of(e.chat, e.payload, e.created_at) == session_id]
        return events[-limit:]

    def _need_permission(self, chat: dict) -> None:
        """A conversation from another app: the owner's OK, once."""
        if self.continuity is None or not self.continuity.allowed():
            label = chat.get("source_label") or source_label(chat.get("source"))
            raise ChatError("NEEDS_PERMISSION",
                            f"This chat started in {label}. To continue it here, Lekora needs your OK once: "
                            "it adds itself to Hermes' admin list in the Default agent's settings (backed up first), "
                            "so Hermes lets it continue chats from your other apps.")

    async def _check_access(self, profile_id: str, session_id: str) -> None:
        """Hermes' own /resume access rule; its refusal comes back as ``RESUME_REFUSED``."""
        if self.resume_check is not None:
            refusal = await self.resume_check(profile_id, session_id)
            if refusal:
                raise ChatError("RESUME_REFUSED", refusal)

    async def resume(self, profile_id: str, session_id: str, chat: Optional[dict] = None,
                     multi_chat: bool = False) -> None:
        """Continue an earlier conversation in one chat (``profile_id``: its key): Hermes' own /resume, as if
        typed. A conversation from another app needs the owner's OK first (``NEEDS_PERMISSION``), then Hermes'
        ``/resume <id> --all``; Hermes' own refusal comes back as ``RESUME_REFUSED`` with its words. One that
        another chat is on is refused: two chats on one conversation and Hermes answers only one. ``multi_chat``:
        the asking app keeps several chats, so it can be sent to that one; else it's told to update."""
        if self.send_command is None:
            raise RuntimeError("Hermes can't be asked from here")
        agent = agent_of(profile_id)
        if self.registry is not None:
            ids = await asyncio.to_thread(self._lineage, agent, session_id)
            if self.registry.holder(agent, ids, excluding=profile_id):
                raise ChatError("RESUME_REFUSED", OPEN_ELSEWHERE if multi_chat else OPEN_ELSEWHERE_OLD_APP)
        if chat is None or chat.get("source", "lekora") == "lekora":
            await self.send_command(profile_id, f"/resume {session_id}")
            self._cache.pop(profile_id, None)
            if self.current(profile_id) == session_id:
                self._remember(profile_id, session_id)
            return
        self._need_permission(chat)
        before = self.current(profile_id)
        if before == session_id:
            return
        await self._check_access(profile_id, session_id)
        mark = self.store.current_seq()
        await self.send_command(profile_id, f"/resume {session_id} --all")
        self._cache.pop(profile_id, None)
        self._overview_cache.clear()
        deadline = time.monotonic() + self.resume_wait
        answered_at: Optional[float] = None
        while time.monotonic() < deadline:
            now = self.current(profile_id)
            if now and now != before:
                self._remember(profile_id, now)
                return  # Hermes switched this chat (to it, or to its newest continuation)
            if answered_at is None and self._hermes_answer(profile_id, mark) is not None:
                answered_at = time.monotonic()
            if answered_at is not None and time.monotonic() - answered_at > 1.0:
                break  # Hermes answered without switching: refused
            await asyncio.sleep(0.1)
        words = self._hermes_answer(profile_id, mark)
        raise ChatError("RESUME_REFUSED", words or "Hermes didn't switch to that chat. Try again in a moment.")

    def _remember(self, chat_key: str, session_id: str) -> None:
        if self.registry is not None:
            self.registry.remember(chat_key, session_id)

    # ---- several chats per agent (docs/multiple-chats.md) -------------------------------

    async def open(self, profile_id: str, session_id: str) -> OpenedChat:
        """A past conversation as a live chat (``chat.open``; Continue Here): the chat already on it, else a
        new one bound to it. No other chat moves and nothing is closed; Hermes' /resume isn't used.
        Errors (``ChatError`` or ``LiveChatError``): ``UNKNOWN_CHAT``, ``NEEDS_PERMISSION``, ``CHAT_ACTIVE``,
        ``RESUME_REFUSED``, ``UNAVAILABLE``."""
        if self.registry is None:
            raise ChatError("UNAVAILABLE", "Opening past chats isn't available on this Hermes instance")
        agent = agent_of(profile_id)
        chat = await asyncio.to_thread(self.find, agent, session_id)
        if chat is None:
            raise ChatError("UNKNOWN_CHAT", "That chat isn't one of this agent's")
        ids = await asyncio.to_thread(self._lineage, agent, session_id)
        if self.registry.holder(agent, ids) is None:  # it has to be moved: may it be?
            if chat.get("active"):
                raise ChatError("CHAT_ACTIVE", "A reply is still being written in this chat. Try again when it's done.")
            if chat.get("source", "lekora") != "lekora":
                self._need_permission(chat)
                await self._check_access(agent, session_id)
        opened = await self.registry.open(agent, ids[-1], ids)
        if opened.created:  # just opened: among the chats used last, however old its words are
            self.store.put_chat(opened.key, last_at=self.store.now().timestamp())
        self._forget_cached(agent)
        return opened

    def describe(self, keys: list[str]) -> dict[str, dict]:
        """What each live chat is (``hello.ack.chats``, ``chat.updated``):
        ``{key: {session_id?, title?, preview?, project_id?}}``. Blocks."""
        return {key: self._describe(key) for key in keys}

    def _describe(self, key: str) -> dict:
        if is_group(key):
            return {}
        agent = agent_of(key)
        out: dict[str, str] = {}
        try:
            live = self.registry.get(key) if self.registry is not None else None
            session = self.registry.session(key) if self.registry is not None else self.current(key)
            project_id = None
            if session:
                out["session_id"] = session
                row = self._row_of(key, session)
                title = str(row.get("title") or "").strip()
                preview = one_line(str(row.get("preview") or "").strip().strip('"'))
                if title:
                    out["title"] = title
                if preview:
                    out["preview"] = preview
                project_id = self._project_of(agent, session)
            if project_id is None and live is not None and live.pending_project_id \
                    and self.store.get_project(live.pending_project_id):
                project_id = live.pending_project_id  # started there, not put in it yet
            if project_id:
                out["project_id"] = project_id
        except Exception:
            log.warning("Lekora: couldn't describe the chat %s", key, exc_info=True)
        return out

    def _row_of(self, key: str, session_id: str) -> dict:
        """Hermes' title and preview of the conversation a chat is on; {} when it has no record yet."""
        if self.records is not None:
            return self.records.get(agent_of(key), session_id) or {}
        return next((r for r in self._sessions(key).get("sessions") or [] if r.get("id") == session_id), {})

    def _project_of(self, profile_id: str, session_id: str) -> Optional[str]:
        rows = self.store.project_chats(profile_id)
        ids = [session_id]
        for attempt in range(2):
            for row in rows:
                if set(ids).intersection([row["session_id"], *row["earlier"]]):
                    return row["project_id"]
            if not rows or attempt:
                break
            ids = self._lineage(profile_id, session_id)  # compressed since the project was last read
        return None

    # ---- deleting a chat (owner, 2026-12-23) --------------------------------------------

    def saved_of(self, profile_id: str, session_id: str) -> list:
        """Lekora's own saved messages of a conversation (those tagged with it)."""
        return [e for e in self.store.events_for_profile(profile_id) if e.payload.get("session") == session_id]

    def _backup(self, profile_id: str, chat: dict) -> Optional[Path]:
        """A copy of the conversation before it's deleted: Hermes' user and agent messages and
        Lekora's own saved messages of it, as JSON. Returns the file."""
        if self.backups is None:
            return None
        session_id = chat["session_id"]
        words = self.records.transcript(profile_id, session_id) if self.records is not None else []
        saved = self.saved_of(profile_id, session_id)
        now = datetime.now(timezone.utc)
        copy = {
            "kind": "lekora.deleted_chat", "deleted_at": now.isoformat().replace("+00:00", "Z"),
            "instance_id": self.store.instance_id, "profile_id": profile_id, "session_id": session_id,
            "chat": chat,
            "hermes_messages": [{"id": m.get("id"), "role": m.get("role"), "text": m.get("text"),
                                 "at": _iso(m.get("at"))} for m in words],
            "lekora_messages": [{"seq": e.seq, "type": e.event_type, "created_at": e.created_at,
                                 "payload": e.payload} for e in saved],
        }
        folder = self.backups / re.sub(r"[^\w.-]", "_", profile_id)
        folder.mkdir(parents=True, exist_ok=True)
        name = re.sub(r"[^\w.-]", "_", session_id)[:120] + "-" + now.strftime("%Y%m%dT%H%M%S%fZ") + ".json"
        path = folder / name
        tmp = path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(copy, ensure_ascii=False, indent=1, default=str), encoding="utf-8")
        os.replace(tmp, path)
        return path

    async def delete(self, profile_id: str, chat: dict, name: Optional[str] = None) -> dict:
        """Deletes a conversation everywhere with Hermes' own delete, after saving a copy. The one this
        agent's Lekora chat is on gets a fresh conversation first (Hermes' own /new). Errors:
        ``CHAT_ACTIVE`` (a turn is running in it), ``NEW_CHAT_PENDING``, ``UNAVAILABLE``. A conversation
        another chat is on needs no /new: ``removed`` lists the chats that went with it."""
        profile_id = agent_of(profile_id)
        session_id = chat["session_id"]
        if self.records is None or not hasattr(self.records, "delete"):
            raise ChatError("UNAVAILABLE", "Deleting chats isn't available on this Hermes instance")
        busy = f"{name or profile_id} is still replying in this chat. Try again when it's done."
        if chat.get("active"):
            raise ChatError("CHAT_ACTIVE", busy)
        if self.current(profile_id) == session_id:
            # The Lekora chat is on it: a fresh conversation first, as New Chat does.
            if self.send_command is None:
                raise ChatError("UNAVAILABLE", "Hermes can't be asked from here")
            await self.send_command(profile_id, "/new")
            deadline = time.monotonic() + self.resume_wait
            confirmed = False
            while time.monotonic() < deadline and self.current(profile_id) == session_id:
                if not confirmed and self.confirm_new is not None:
                    # Hermes asks to confirm /new unless told not to: the delete was confirmed already.
                    confirmed = bool(await self.confirm_new(profile_id))
                await asyncio.sleep(0.1)
            if self.current(profile_id) == session_id:
                raise ChatError("NEW_CHAT_PENDING",
                                "Hermes didn't start a fresh chat yet (it may be asking you to confirm in the chat). "
                                "Nothing was deleted; try again once it has.")
        backup = await asyncio.to_thread(self._backup, profile_id, chat)
        ids = await asyncio.to_thread(self._lineage, profile_id, session_id)  # gone once it's deleted
        if self.registry is not None:
            other = self.registry.holder(profile_id, ids, excluding=profile_id)
            if other:  # as Hermes has it now, so it's found below
                self.store.put_chat(other, session_id=session_id)
        result = await asyncio.to_thread(self.records.delete, profile_id, session_id)
        if result == "active":
            if backup is not None:
                backup.unlink(missing_ok=True)  # nothing was deleted: no copy needed
            raise ChatError("CHAT_ACTIVE", busy)
        removed = self.store.delete_session_events(profile_id, session_id)
        gone = self.registry.forget_session(profile_id, ids) if self.registry is not None else []
        self._forget_cached(profile_id)
        log.info("Lekora: deleted %s's chat %s (Hermes: %s; %d Lekora messages; copy at %s)",
                 profile_id, session_id, result, removed, backup)
        return {"session_id": session_id, "backup": str(backup) if backup else None, "removed": gone}

    # ---- renaming a chat (owner, 2026-12-24) --------------------------------------------

    async def rename(self, profile_id: str, chat: dict, title: str) -> dict:
        """Renames a conversation everywhere with Hermes' own title setter: ``{session_id, title}`` (the
        name as Hermes stored it). Errors: ``INVALID_TITLE`` (empty, too long, already used: plain words),
        ``UNKNOWN_CHAT``, ``CHAT_BUSY``, ``UNAVAILABLE``."""
        profile_id = agent_of(profile_id)
        session_id = chat["session_id"]
        if self.records is None or not hasattr(self.records, "rename"):
            raise ChatError("UNAVAILABLE", "Renaming chats isn't available on this Hermes instance")
        title = str(title or "")
        if not " ".join(title.split()):
            raise ChatError("INVALID_TITLE", "Give the chat a name.")
        try:
            result, new, old = await asyncio.to_thread(self.records.rename, profile_id, session_id, title)
        except ValueError as exc:
            raise ChatError("INVALID_TITLE", rename_refusal(str(exc)))
        if result == "empty":
            raise ChatError("INVALID_TITLE", "Give the chat a name.")
        if result == "missing":
            raise ChatError("UNKNOWN_CHAT", "That chat isn't in Hermes any more.")
        if result != "renamed":
            raise ChatError("CHAT_BUSY", "Hermes was changing that chat at the same moment. Try again.")
        self._forget_cached(profile_id)
        log.info("Lekora: renamed %s's chat %s from %r to %r", profile_id, session_id, old, new)
        return {"session_id": session_id, "title": new}

    def _hermes_answer(self, profile_id: str, after_seq: int) -> Optional[str]:
        """Hermes' newest reply in this agent's chat since ``after_seq`` (its answer to a command)."""
        for event in self.store.messages_after(profile_id, after_seq, 50)[::-1]:
            if event.event_type == "chat.message" and event.payload.get("role") != "user":
                text = str(event.payload.get("text") or "").strip()
                if text:
                    return text
        return None

    # ---- a Lekora chat stays complete (turns taken in another app) -----------------------

    def sync(self, profile_id: str) -> list[tuple[dict, Optional[str]]]:
        """New user and agent messages another app added to the conversation this chat (its key) is on:
        ``[(chat.message payload, created_at)]``, each once. Lekora's own turns are left out: Hermes keeps
        the platform message id of every message that came in through a messaging platform (Lekora's own
        message id, for Lekora), and the agent's words after such a message are the reply Lekora already
        showed. A message typed in the desktop or terminal app has none, so it and the agent's reply to it
        are added. Where the chat stood is saved in Lekora's store, so nothing is added twice. When Hermes
        shortens a long chat it saves recent messages again without that id; those copies are known by the
        message they repeat, and left out."""
        if self.records is None:
            return []
        session = self.current(profile_id)
        if not session:
            return []
        state = self.store.get_app_setting(profile_id, SYNC_KEY)
        state = dict(state) if isinstance(state, dict) else {}
        started, polled = time.time(), self._polled.get(profile_id)
        self._polled[profile_id] = started
        out: list[tuple[dict, Optional[str]]] = []
        switched = bool(state.get("session")) and state["session"] != session
        seen = 0  # the newest message already looked at, in the conversation before this one
        if switched:
            # The conversation it was on until now: its last new turns, unless another chat has it now.
            if self.registry is None or not self.registry.holder(
                    agent_of(profile_id), [state["session"]], excluding=profile_id):
                out += self._take(profile_id, state)
            seen = int(state.get("after") or 0)
            state = {}
        elif state and state.get("v") != SYNC_VERSION:
            state = {}  # looked at with the old rule: look again from the beginning, once
        if not state:
            # First look at this conversation: from its beginning. Lekora's own turns are left out by
            # _take, and anything already in the chat is skipped, so nothing is doubled. Right after the
            # chat moved to it (Continue Here, /resume), what was said before Lekora had it comes with
            # chat.history, so only what was said since the last look is new.
            after = 0
            if switched or is_extra(profile_id):  # an opened chat: its past comes with chat.history too
                older = [int(r["id"]) for r in self._said_before_lekora(profile_id, session)
                         if polled is None or (_ts(r.get("at")) or 0) <= polled]
                after = max(older, default=0)
            state = {"session": session, "after": after, "owner": "lekora", "v": SYNC_VERSION}
            out += self._take(profile_id, state, seen)
            self.store.set_app_setting(profile_id, SYNC_KEY, state)
            return out
        if int(self.records.tail(agent_of(profile_id), session) or 0) > int(state.get("after") or 0):
            out += self._take(profile_id, state)
            self.store.set_app_setting(profile_id, SYNC_KEY, state)
        return out

    def _take(self, profile_id: str, state: dict, seen: int = 0) -> list[tuple[dict, Optional[str]]]:
        session, after = state["session"], int(state.get("after") or 0)
        seen = max(seen, after)
        owner = state.get("owner") or "lekora"
        out = []
        rows = self.records.after(agent_of(profile_id), session, after)
        # Already in the chat (an earlier sync, or a reply Hermes also delivered to Lekora): skipped.
        shown_ids, shown_texts = set(), set()
        if rows:
            for event in self.store.events_for_profile(profile_id):
                p = event.payload
                if p.get("session") == session:
                    if p.get("hermes_id") is not None:
                        shown_ids.add(int(p["hermes_id"]))
                    if p.get("text"):
                        shown_texts.add((p.get("role"), str(p["text"]).strip()))
        for row in rows:
            after = max(after, int(row["id"]))
            if row.get("internal"):
                continue  # Hermes' own notes (finished helpers, queued prompts): not a turn
            if row["role"] == "user":
                owner = "lekora" if row.get("gateway") else "app"
            if row.get("first") is not None and int(row["first"]) <= seen:
                continue  # Hermes saved it again while shortening the chat: looked at the first time
            text = str(row.get("text") or "").strip()
            if owner != "app" or not text or row["role"] not in ("user", "assistant"):
                continue
            if int(row["id"]) in shown_ids or (row["role"], text) in shown_texts or text.startswith("[PRIOR CONTEXT"):
                continue
            payload = {"role": row["role"], "text": text, "session": session, "from_app": OTHER_APP,
                       "hermes_id": int(row["id"])}
            found = notices.describe(text) if row["role"] == "user" else None
            if found is not None:
                # Hermes' own notice handed to the agent as a message (a Board ping): a notice line, not you.
                payload.update(role="system", notice=found[1])
                payload.pop("from_app")
            out.append((payload, _iso(row.get("at"))))
        if out:
            # Hermes doesn't say which app took a turn. A conversation that started in another app (a desktop
            # chat continued here) is most likely still going on there; else "Another app".
            origin = self._started_in(profile_id, session)
            if origin:
                for payload, _ in out:
                    if "from_app" in payload:
                        payload["from_app"] = origin
        state.update(after=after, owner=owner)
        return out

    async def watch(self, publish: Callable[[str, dict, Optional[str]], Awaitable[Any]],
                    active: Callable[[], bool] = lambda: True, every: float = 3.0) -> None:
        """Every few seconds while a phone is connected: other apps' turns in each agent's Lekora chats
        (``publish`` takes the chat's key)."""
        while True:
            try:
                if self.records is not None and active():
                    for pid in self._agents():
                        for key in self._keys(pid):
                            found = await asyncio.to_thread(self.sync, key)
                            for payload, created_at in found:
                                await publish(key, payload, created_at)
            except Exception:
                log.debug("Lekora: checking other apps' turns failed", exc_info=True)
            await asyncio.sleep(every)
