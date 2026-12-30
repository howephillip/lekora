"""Each agent's conversations from every app, read from Hermes' own records (docs/continuity.md).

Read-only, through Hermes' own session database code: ``hermes_state.SessionDB`` opened with
``read_only=True`` (a ``mode=ro`` connection: no schema work, no write lock, never a write) on each
agent's ``state.db`` (Default: ``<Hermes>/state.db``; others: ``<Hermes>/profiles/<id>/state.db``).
Listing is Hermes' ``list_sessions_rich`` (what its own pickers use: compression chains shown as one
conversation at its live tip, sub-agent runs and archived rows left out), filtered by source in SQL;
search is Hermes' ``search_messages`` (its full-text index). A few small reads go through the same
read-only connection (counts, the last words, the newest message id). Hermes internals: re-check
on Hermes upgrades (tests/test_continuity_hermes.py runs against the real thing).

``active`` (a turn is running right now): Hermes stamps ``sessions.last_activity_at`` with a label
(``last_activity_description``) while a turn runs and clears the label when it ends. A conversation
counts as active only while it has a label and the stamp is under three minutes old (a crashed run
leaves a stale label; the age check keeps it from showing as active forever). Hermes doesn't record
whether a conversation is merely open in another app, so that isn't reported.

Deleting (owner, 2026-12-23) is one of two writes: Hermes' own ``SessionDB.delete_session(id,
exclude_active_write_guards=True, include_compression_chain=True)``, as its dashboard deletes a
conversation (the whole compression chain, its delegate runs, its transcript files under
``<home>/sessions``), never while a turn holds the conversation's lease. Inside the gateway it runs on
the gateway's own SessionDB for that agent (``writer``); otherwise on a normally opened one.

Renaming (owner, 2026-12-24) is the other: Hermes' own ``SessionDB.set_session_title`` (what its
``/title`` command and its API server's session PATCH call: a ``user`` title, so Hermes' automatic
titles never overwrite it), after Hermes' own ``sanitize_title``. Hermes' rules hold: invisible and
control characters dropped, spaces collapsed, at most ``MAX_TITLE_LENGTH`` (100) characters, unique
within the agent (its ``ValueError`` comes back as is). Same writer as deleting.
"""

from __future__ import annotations

import contextlib
import json
import logging
import sqlite3
import threading
import time
from pathlib import Path
from typing import Any, Callable, Optional

from .continuity import AUTOMATED_SOURCES, cost_of, one_line, rank_key, snippet
from .threads import from_session_key

log = logging.getLogger(__name__)

ACTIVE_SECONDS = 180
RANK_SECONDS = 30       # the "messages"/"cost" order is kept this long, so paging on through it stays steady
RANK_MAX = 50_000       # conversations looked at for those sorts
_RETRIES = 3
_SAID = ("role IN ('user','assistant') AND display_kind IS NULL AND COALESCE(content, '') != ''"
         " AND (active = 1 OR compacted = 1)")


def _through_gateway(m: dict) -> bool:
    """Came in through a messaging platform (Lekora's own message id, for Lekora)."""
    meta = m.get("display_metadata") if isinstance(m.get("display_metadata"), dict) else {}
    return bool(m.get("platform_message_id")) or "gateway_input_owner" in meta


def _first_copies(db: Any, session_id: str, ids: list[int]) -> dict[int, tuple[int, bool]]:
    """Hermes saves messages again, under new ids and without the platform's message id, when it shortens
    a long chat. For each of ``ids`` that is such a copy: (the id it was first saved under, whether it
    came in through a messaging platform). A copy keeps its role, time and ``message_uid``."""
    found: dict[int, tuple[int, bool]] = {}
    for start in range(0, len(ids), 500):
        chunk = ids[start:start + 500]
        marks = ",".join("?" for _ in chunk)
        # The conversation and, when Hermes moved a shortened chat to a new one, the ones before it.
        query = ("WITH RECURSIVE line(id) AS (SELECT ? UNION SELECT s.parent_session_id FROM sessions s"
                 " JOIN line ON s.id = line.id WHERE s.parent_session_id IS NOT NULL)"
                 " SELECT m.id, o.id, o.platform_message_id, o.display_metadata FROM messages m"
                 " JOIN messages o ON o.session_id IN (SELECT id FROM line) AND o.timestamp = m.timestamp"
                 " AND o.role = m.role AND o.id < m.id{same} WHERE m.id IN (" + marks + ")")
        params = [session_id, *chunk]
        try:
            rows = db._read_all(query.format(
                same=" AND (m.message_uid IS NULL OR o.message_uid IS NULL OR o.message_uid = m.message_uid)"), params)
        except sqlite3.OperationalError as exc:
            if "no such column" not in str(exc).lower():
                raise
            rows = db._read_all(query.format(same=""), params)  # an older Hermes: role and time
        except AttributeError:  # no such read here: copies can't be told apart
            return {}
        for copy_id, first_id, platform_id, meta in rows:
            first, gateway = found.get(int(copy_id), (int(first_id), False))
            through = bool(platform_id) or '"gateway_input_owner"' in str(meta or "")
            found[int(copy_id)] = (min(first, int(first_id)), gateway or through)
    return found


def _mark_copies(db: Any, session_id: str, rows: list[dict]) -> list[dict]:
    """Rows that are copies say so (``first``) and keep where the original came from (``gateway``)."""
    copies = _first_copies(db, session_id, [int(row["id"]) for row in rows])
    for row in rows:
        first, gateway = copies.get(int(row["id"]), (None, False))
        row["first"] = first
        row["gateway"] = row["gateway"] or gateway
    return rows


def text_of(content: Any) -> str:
    """The words in a Hermes message's content (plain text, or a list of parts)."""
    if content is None:
        return ""
    if isinstance(content, str):
        stripped = content.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            try:
                return text_of(json.loads(stripped))
            except ValueError:
                return content
        return content
    if isinstance(content, dict):
        return str(content.get("text") or content.get("content") or "")
    if isinstance(content, (list, tuple)):
        parts = []
        for part in content:
            if isinstance(part, str):
                parts.append(part)
            elif isinstance(part, dict) and part.get("type", "text") in ("text", "input_text", "output_text"):
                parts.append(str(part.get("text") or ""))
        return "\n".join(p for p in parts if p)
    return str(content)


def last_time(row: dict, newest: Optional[float]) -> Optional[float]:
    """When a conversation was last used, as Hermes orders its lists (``last_active``: its last message or
    sign of life). Not when it was closed: that can be days later, and a time that doesn't follow the order
    drops chats between two pages. ``ended_at`` counts only for one without any message."""
    def first(*stamps: Any) -> Optional[float]:
        return next((float(s) for s in stamps if isinstance(s, (int, float)) and s > 0), None)
    beat = first(row.get("last_activity_at"))
    newest = first(newest)
    if beat is None and newest is None:
        return first(row.get("ended_at"), row.get("last_active"), row.get("started_at"))
    return first(row.get("last_active")) or max(s for s in (beat, newest) if s is not None)


def working(row: dict, now: float) -> bool:
    """Whether a turn is running in a conversation, from what Hermes last said it was doing."""
    label = str(row.get("last_activity_description") or "").strip()
    beat = row.get("last_activity_at")
    return bool(label) and isinstance(beat, (int, float)) and now - float(beat) < ACTIVE_SECONDS


class HermesRecords:
    """``continuity.Records`` over Hermes' SessionDB (read-only)."""

    def __init__(self, home_of: Callable[[str], Path],
                 lekora_key: Callable[[str], Optional[str]] = lambda profile_id: None,
                 clock: Callable[[], float] = time.time,
                 writer: Optional[Callable[[str], Any]] = None,
                 deleted: Optional[Callable[[str, str], Any]] = None) -> None:
        self._home_of = home_of
        self._lekora_key = lekora_key   # Hermes' session key of this agent's main Lekora chat (``_mine``)
        self._clock = clock
        # Deleting: the running gateway's own SessionDB for an agent (None: open one), and what the
        # gateway does after Hermes deleted a conversation (drop its routes, as Hermes' API does).
        self._writer = writer
        self._deleted = deleted
        self._ranked: dict[tuple, tuple[float, list[dict]]] = {}
        self._dbs: dict[str, tuple[Path, Any]] = {}
        self._keys: dict[str, tuple[float, Optional[str]]] = {}
        self._lock = threading.Lock()

    # ---- the database -------------------------------------------------------------------

    def _db(self, profile_id: str) -> Any:
        path = Path(self._home_of(profile_id)) / "state.db"
        with self._lock:
            cached = self._dbs.get(profile_id)
            if cached and cached[0] == path:
                return cached[1]
        if not path.is_file():
            return None
        from .hermes_store import open_records
        db = open_records(path.parent)
        with self._lock:
            self._dbs[profile_id] = (path, db)
        return db

    def _drop(self, profile_id: str) -> None:
        with self._lock:
            cached = self._dbs.pop(profile_id, None)
        if cached:
            try:
                cached[1].close()
            except Exception:
                pass

    def close(self) -> None:
        for profile_id in list(self._dbs):
            self._drop(profile_id)

    def _read(self, profile_id: str, work: Callable[[Any], Any], empty: Any) -> Any:
        """``work(db)``, retried while Hermes is busy writing (WAL checkpoint, a lock); reopened once if the
        database was replaced underneath (Hermes repairs or restores it)."""
        for attempt in range(_RETRIES):
            db = self._db(profile_id)
            if db is None:
                return empty
            try:
                return work(db)
            except sqlite3.OperationalError as exc:
                text = str(exc).lower()
                if attempt + 1 < _RETRIES and ("locked" in text or "busy" in text or "disk i/o" in text):
                    time.sleep(0.2 * (attempt + 1))
                    continue
                self._drop(profile_id)
                if attempt + 1 < _RETRIES:
                    continue
                raise
            except Exception:
                self._drop(profile_id)
                if attempt + 1 < _RETRIES:
                    continue
                raise
        return empty

    # ---- rows ---------------------------------------------------------------------------

    def _mine(self, profile_id: str, row: dict) -> bool:
        """This agent's: its own profile's, and for Lekora chats only its own ones (the main chat and the
        others, docs/multiple-chats.md; not a group's)."""
        owner = row.get("profile_name")
        if owner and owner != profile_id:
            return False
        if row.get("source") == "lekora":
            at, key = self._keys.get(profile_id, (0.0, None))
            if time.monotonic() - at > 60:
                key = self._lekora_key(profile_id)
                self._keys[profile_id] = (time.monotonic(), key)
            if key and row.get("session_key") and from_session_key(row.get("session_key"), key) is None:
                return False
        return True

    def _stats(self, db: Any, session_id: str) -> tuple[int, Optional[str], Optional[float]]:
        """(user and agent messages, the last words, the newest message time)."""
        try:
            count, newest = db._read_one(
                f"SELECT SUM(CASE WHEN {_SAID} THEN 1 ELSE 0 END), MAX(timestamp) FROM messages"
                " WHERE session_id = ? AND (active = 1 OR compacted = 1)", (session_id,)) or (0, None)
            last = db._read_one(f"SELECT content FROM messages WHERE session_id = ? AND {_SAID}"
                                " ORDER BY id DESC LIMIT 1", (session_id,))
            words = text_of(db._decode_content(last[0])) if last else None
            return int(count or 0), (one_line(words) or None) if words else None, newest
        except AttributeError:  # an older SessionDB without these helpers: its public reads
            said = [m for m in db.get_messages(session_id)
                    if m.get("role") in ("user", "assistant") and not m.get("display_kind") and text_of(m.get("content"))]
            newest = max((m.get("timestamp") or 0 for m in said), default=None)
            return len(said), (one_line(text_of(said[-1]["content"])) if said else None), newest

    def _summary(self, db: Any, row: dict, now: float) -> dict:
        sid = row["id"]
        count, last_words, newest = self._stats(db, sid)
        last_at = last_time(row, newest)
        active = working(row, now)
        return {"session_id": sid, "source": row.get("source") or "",
                # Where it began: Hermes changes `source` when a chat is continued in another app
                # ("" for a Lekora chat when Hermes doesn't say).
                "origin": row.get("created_source") or (row.get("source") if row.get("source") != "lekora" else "") or "",
                "title": row.get("title"),
                "preview": last_words, "started_at": row.get("started_at"), "last_at": last_at,
                "messages": count, "active": active, "cost": cost_of(row)}

    # ---- Records ------------------------------------------------------------------------

    def list(self, profile_id: str, *, include_automated: bool, limit: int, offset: int = 0,
             title_query: Optional[str] = None) -> list[dict]:
        def work(db: Any) -> list[dict]:
            rows = db.list_sessions_rich(
                exclude_sources=None if include_automated else list(AUTOMATED_SOURCES),
                limit=limit, offset=offset, order_by_last_active=True,
                search_query=title_query or None)
            now = self._clock()
            # Rows that aren't this agent's stay in the page (marked) so paging by offset stays right.
            return [self._summary(db, row, now) if self._mine(profile_id, row) else {"session_id": row["id"], "skip": True}
                    for row in rows]
        return self._read(profile_id, work, [])

    def get(self, profile_id: str, session_id: str) -> Optional[dict]:
        def work(db: Any) -> Optional[dict]:
            row = db.get_session(session_id)
            if not row or not self._mine(profile_id, row):
                return None
            return self._summary(db, row, self._clock())
        return self._read(profile_id, work, None)

    def search(self, profile_id: str, query: str, *, include_automated: bool, limit: int) -> list[dict]:
        words = [w.lower() for w in query.split() if w.strip()]

        def work(db: Any) -> list[dict]:
            hits = db.search_messages(
                query, exclude_sources=None if include_automated else list(AUTOMATED_SOURCES),
                role_filter=["user", "assistant"], limit=max(limit * 3, 30),
                fields=("id", "session_id", "role", "timestamp", "source"))
            if not hits:
                return []
            ids = [int(h["id"]) for h in hits]
            marks = ",".join("?" for _ in ids)
            try:
                rows = {r[0]: (r[1], r[2]) for r in db._read_all(
                    f"SELECT id, content, display_kind FROM messages WHERE id IN ({marks})", ids)}
            except AttributeError:  # no such read here: Hermes' public one, a conversation at a time
                rows = {m["id"]: (m.get("content"), m.get("display_kind"))
                        for sid in dict.fromkeys(h["session_id"] for h in hits)
                        for m in db.get_messages(sid, include_compacted=True)}
            found: dict[str, str] = {}
            for hit in hits:
                content, kind = rows.get(int(hit["id"]), (None, None))
                if kind:
                    continue  # Hermes' own notes
                text = text_of(db._decode_content(content))
                if not text or not all(w in text.lower() for w in words):
                    continue  # matched only in tool calls, not in anyone's words
                sid = hit["session_id"]
                try:
                    sid = db.get_compression_tip(sid) or sid  # listed under its live tip, like Hermes' pickers
                except Exception:
                    pass
                if sid not in found:
                    found[sid] = snippet(text, query) or one_line(text, 120)
                if len(found) >= limit:
                    break
            return [{"session_id": sid, "match": match} for sid, match in found.items()]
        return self._read(profile_id, work, [])

    def transcript(self, profile_id: str, session_id: str) -> list[dict]:
        def work(db: Any) -> list[dict]:
            try:
                messages = db.get_messages(session_id, include_compacted=True, include_ancestors=True)
            except (TypeError, ValueError):
                messages = db.get_messages(session_id)
            out = []
            for m in messages:
                if m.get("role") not in ("user", "assistant") or m.get("display_kind") or m.get("_compressed_summary"):
                    continue
                text = text_of(m.get("content")).strip()
                if text:
                    out.append({"id": m["id"], "role": m["role"], "text": text, "at": m.get("timestamp"),
                                "gateway": _through_gateway(m)})
            return _mark_copies(db, session_id, out)
        return self._read(profile_id, work, [])

    def tail(self, profile_id: str, session_id: str) -> int:
        def work(db: Any) -> int:
            try:
                row = db._read_one("SELECT MAX(id) FROM messages WHERE session_id = ?", (session_id,))
            except AttributeError:  # no such read here: Hermes' public one
                row = (max((m["id"] for m in db.get_messages(session_id)), default=0),)
            return int(row[0] or 0) if row else 0
        return self._read(profile_id, work, 0)

    def after(self, profile_id: str, session_id: str, after_id: int) -> list[dict]:
        def work(db: Any) -> list[dict]:
            out = []
            for m in db.get_messages(session_id, after_id=int(after_id)):
                if m.get("role") not in ("user", "assistant"):
                    continue
                out.append({"id": m["id"], "role": m["role"], "text": text_of(m.get("content")).strip(),
                            "at": m.get("timestamp"),
                            "gateway": _through_gateway(m),
                            "internal": bool(m.get("display_kind")) or bool(m.get("_compressed_summary"))})
            return _mark_copies(db, session_id, out)
        return self._read(profile_id, work, [])

    def lineage(self, profile_id: str, session_id: str) -> list[str]:
        """The conversation's ids across Hermes' compressions, oldest first, the live one last
        (``[session_id]`` when it was never moved to a new one). Hermes' own walk: a /new, a branch, a
        reset or a helper's run is another conversation, never a continuation."""
        def work(db: Any) -> list[str]:
            try:
                ahead = list(db.get_compression_chain(session_id)) or [session_id]
                whole = list(db.get_compression_lineage(ahead[-1]))
            except AttributeError:  # an older SessionDB: the live id only
                return list(dict.fromkeys([session_id, db.get_compression_tip(session_id) or session_id]))
            back = whole[:whole.index(session_id)] if session_id in whole else []
            return list(dict.fromkeys(back + ahead))
        return self._read(profile_id, work, [session_id])

    def states(self, profile_id: str, ids: list[str]) -> Optional[dict[str, dict]]:
        """``{id: {compressed, active}}`` for those of ``ids`` Hermes still has, in one query; an id that
        isn't there is gone. None when Hermes' records can't be read."""
        def work(db: Any) -> dict[str, dict]:
            try:
                rows: list = []
                for start in range(0, len(ids), 500):
                    some = ids[start:start + 500]
                    rows += [dict(r) for r in db._read_all(
                        "SELECT id, end_reason, last_activity_description, last_activity_at FROM sessions"
                        f" WHERE id IN ({','.join('?' for _ in some)})", tuple(some))]
            except AttributeError:  # an older SessionDB without this helper: its public read
                rows = [row for row in (db.get_session(i) for i in ids) if row]
            now = self._clock()
            return {r["id"]: {"compressed": r.get("end_reason") == "compression", "active": working(r, now)}
                    for r in rows}
        return self._read(profile_id, work, None)

    # ---- other orders (most messages, highest cost) ----------------------------------------

    def _counts(self, db: Any, ids: list[str]) -> dict[str, int]:
        """User and agent messages of each conversation, in a few grouped reads."""
        counts: dict[str, int] = {}
        try:
            for start in range(0, len(ids), 500):
                chunk = ids[start:start + 500]
                marks = ",".join("?" for _ in chunk)
                for sid, n in db._read_all(
                        f"SELECT session_id, SUM(CASE WHEN {_SAID} THEN 1 ELSE 0 END) FROM messages"
                        f" WHERE session_id IN ({marks}) GROUP BY session_id", chunk):
                    counts[sid] = int(n or 0)
        except AttributeError:  # an older SessionDB: one by one
            counts = {sid: self._stats(db, sid)[0] for sid in ids}
        return counts

    def ranked(self, profile_id: str, *, include_automated: bool, sort: str, limit: int,
               offset: int = 0) -> tuple[list[dict], bool]:
        key = (profile_id, bool(include_automated), sort)

        def order(db: Any) -> list[dict]:
            rows: list[dict] = []
            exclude = None if include_automated else list(AUTOMATED_SOURCES)
            size = 1000
            while len(rows) < RANK_MAX:
                try:
                    page = db.list_sessions_rich(exclude_sources=exclude, limit=size, offset=len(rows),
                                                 order_by_last_active=True, compact_rows=True)
                except TypeError:  # an older SessionDB without compact rows
                    page = db.list_sessions_rich(exclude_sources=exclude, limit=size, offset=len(rows),
                                                 order_by_last_active=True)
                rows += page
                if len(page) < size:
                    break
            mine = [r for r in rows if self._mine(profile_id, r)]
            counts = self._counts(db, [r["id"] for r in mine])
            ranked = []
            for position, row in enumerate(mine):
                n = counts.get(row["id"], 0)
                if n:
                    # Listed newest first, so a smaller position is newer (the tie-break).
                    ranked.append({"row": row, "messages": n, "cost": cost_of(row), "position": position})
            ranked.sort(key=lambda r: (-rank_key(r, sort), r["position"]))
            return ranked

        cached = self._ranked.get(key)
        if offset > 0 and cached and time.monotonic() - cached[0] < RANK_SECONDS:
            ranked = cached[1]
        else:
            ranked = self._read(profile_id, order, [])
            self._ranked[key] = (time.monotonic(), ranked)
        page = ranked[offset:offset + limit]

        def summaries(db: Any) -> list[dict]:
            now = self._clock()
            return [self._summary(db, r["row"], now) for r in page]
        return self._read(profile_id, summaries, []), len(ranked) > offset + limit

    # ---- deleting (Hermes' own delete) ----------------------------------------------------

    @contextlib.contextmanager
    def _writing(self, profile_id: str):
        """A SessionDB that may write this agent's records: the running gateway's own one (``writer``),
        else Hermes' shared store for the file, as its dashboard opens it. None: no records there."""
        home = Path(self._home_of(profile_id))
        owned = None
        if self._writer is not None:
            try:
                owned = self._writer(profile_id)
            except Exception:
                log.debug("Lekora: the gateway's own session store for %s isn't reachable", profile_id, exc_info=True)
        if owned is None and not (home / "state.db").is_file():
            yield None
            return
        release: Callable[[Any], Any] = lambda db: None
        if owned is not None:
            db = owned
        else:
            try:  # Hermes' shared store for that file (one writer per process), as its dashboard opens it
                from .hermes_store import modern, open_records
                if modern():  # the storage interface shares it by itself; ``hermes_state_registry`` goes in 1.3
                    raise ImportError
                from hermes_state_registry import acquire, release_or_close
                db, release = acquire(home / "state.db"), release_or_close
            except ImportError:
                db = open_records(home, read_only=False)
                release = lambda opened: opened.close()  # noqa: E731
        try:
            yield db
        finally:
            try:
                release(db)
            except Exception:
                pass

    def delete(self, profile_id: str, session_id: str) -> str:
        home = Path(self._home_of(profile_id))
        with self._writing(profile_id) as db:
            if db is None:
                return "missing"
            result = hermes_delete(db, session_id, home / "sessions")
        self._ranked.clear()
        if result == "deleted" and self._deleted is not None:
            try:
                self._deleted(profile_id, session_id)
            except Exception:
                log.warning("Lekora: tidying up after deleting %s didn't finish", session_id, exc_info=True)
        return result

    # ---- renaming (Hermes' own title setter) ------------------------------------------------

    def rename(self, profile_id: str, session_id: str, title: str) -> tuple[str, Optional[str], Optional[str]]:
        with self._writing(profile_id) as db:
            if db is None:
                return "missing", None, None
            result = hermes_rename(db, session_id, title)
        self._ranked.clear()
        return result


def hermes_rename(db: Any, session_id: str, title: str) -> tuple[str, Optional[str], Optional[str]]:
    """Hermes' own rename, as its ``/title`` command does it: its ``sanitize_title`` (raises ValueError
    past its length limit), then ``set_session_title`` (a ``user`` title; raises ValueError when another
    conversation has that name). ``(result, new title, old title)``."""
    if db.get_session(session_id) is None:
        return "missing", None, None
    old = db.get_session_title(session_id)
    cleaned = db.sanitize_title(title)
    if not cleaned:
        return "empty", None, old  # Hermes would clear the title: Lekora never asks for that
    if not db.set_session_title(session_id, cleaned):
        # The row is there (checked above): another write changed it at the same moment.
        return ("missing", None, old) if db.get_session(session_id) is None else ("busy", None, old)
    return "renamed", db.get_session_title(session_id) or cleaned, old


def hermes_delete(db: Any, session_id: str, sessions_dir: Optional[Path]) -> str:
    """Hermes' own delete, as its dashboard calls it: "deleted", "active" (a turn holds the
    conversation: Hermes refused) or "missing"."""
    from .hermes_store import write_guard_error
    try:
        try:
            deleted = db.delete_session(session_id, sessions_dir=sessions_dir, exclude_active_write_guards=True,
                                        include_compression_chain=True)
        except TypeError:  # an older Hermes without whole-chain deletes
            deleted = db.delete_session(session_id, sessions_dir=sessions_dir, exclude_active_write_guards=True)
    except write_guard_error():
        return "active"
    if deleted:
        return "deleted"
    # The whole-chain delete skips (rather than raises for) a conversation a turn holds: still there = refused.
    return "active" if db.get_session(session_id) is not None else "missing"
