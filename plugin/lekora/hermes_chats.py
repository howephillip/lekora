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
"""

from __future__ import annotations

import json
import logging
import sqlite3
import threading
import time
from pathlib import Path
from typing import Any, Callable, Optional

from .continuity import AUTOMATED_SOURCES, one_line, snippet

log = logging.getLogger(__name__)

ACTIVE_SECONDS = 180
_RETRIES = 3
_SAID = ("role IN ('user','assistant') AND display_kind IS NULL AND COALESCE(content, '') != ''"
         " AND (active = 1 OR compacted = 1)")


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


class HermesRecords:
    """``continuity.Records`` over Hermes' SessionDB (read-only)."""

    def __init__(self, home_of: Callable[[str], Path],
                 lekora_key: Callable[[str], Optional[str]] = lambda profile_id: None,
                 clock: Callable[[], float] = time.time) -> None:
        self._home_of = home_of
        self._lekora_key = lekora_key   # this agent's Lekora chat key: other agents' Lekora chats aren't its own
        self._clock = clock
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
        from hermes_state import SessionDB
        db = SessionDB(db_path=path, read_only=True)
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
        """This agent's: its own profile's, and for Lekora chats only its own Lekora chat (not a group's)."""
        owner = row.get("profile_name")
        if owner and owner != profile_id:
            return False
        if row.get("source") == "lekora":
            at, key = self._keys.get(profile_id, (0.0, None))
            if time.monotonic() - at > 60:
                key = self._lekora_key(profile_id)
                self._keys[profile_id] = (time.monotonic(), key)
            if key and row.get("session_key") and row.get("session_key") != key:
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
        stamps = [row.get("last_active"), row.get("last_activity_at"), row.get("ended_at"), newest, row.get("started_at")]
        last_at = max((float(s) for s in stamps if isinstance(s, (int, float))), default=None)
        label = str(row.get("last_activity_description") or "").strip()
        beat = row.get("last_activity_at")
        active = bool(label) and isinstance(beat, (int, float)) and now - float(beat) < ACTIVE_SECONDS
        return {"session_id": sid, "source": row.get("source") or "", "title": row.get("title"),
                "preview": last_words, "started_at": row.get("started_at"), "last_at": last_at,
                "messages": count, "active": active}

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
            rows = {r[0]: (r[1], r[2]) for r in db._read_all(
                f"SELECT id, content, display_kind FROM messages WHERE id IN ({marks})", ids)}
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
                    out.append({"id": m["id"], "role": m["role"], "text": text, "at": m.get("timestamp")})
            return out
        return self._read(profile_id, work, [])

    def tail(self, profile_id: str, session_id: str) -> int:
        def work(db: Any) -> int:
            row = db._read_one("SELECT MAX(id) FROM messages WHERE session_id = ?", (session_id,))
            return int(row[0] or 0) if row else 0
        return self._read(profile_id, work, 0)

    def after(self, profile_id: str, session_id: str, after_id: int) -> list[dict]:
        def work(db: Any) -> list[dict]:
            out = []
            for m in db.get_messages(session_id, after_id=int(after_id)):
                if m.get("role") not in ("user", "assistant"):
                    continue
                meta = m.get("display_metadata") if isinstance(m.get("display_metadata"), dict) else {}
                out.append({"id": m["id"], "role": m["role"], "text": text_of(m.get("content")).strip(),
                            "at": m.get("timestamp"),
                            # Came in through a messaging platform (Lekora's own message id, for Lekora).
                            "gateway": bool(m.get("platform_message_id")) or "gateway_input_owner" in meta,
                            "internal": bool(m.get("display_kind")) or bool(m.get("_compressed_summary"))})
            return out
        return self._read(profile_id, work, [])
