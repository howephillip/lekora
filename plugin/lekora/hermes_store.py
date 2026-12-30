"""Hermes' conversation records, the same way on every Hermes Lekora runs on.

Up to 0.x they are ``hermes_state.SessionDB``. From 1.0 they are a storage interface
(``persistence_assembly``); ``hermes_state`` is only a stand-in there, without most of what Lekora
reads, and goes in 1.3. ``Records`` gives that interface the few ``SessionDB`` names Lekora uses, so the
rest of Lekora has one way of asking. On an older Hermes its own ``SessionDB`` is handed back as it is.

Lekora's counting reads are its own SQL. The interface has no such read, so ``Records`` runs them on the
connection behind it (``_sql``, private to Hermes); where that isn't there, ``AttributeError``, and every
caller then uses Hermes' public reads (slower, same answers). Hermes internals: re-check on upgrades.
"""

from __future__ import annotations

import json
import time
from contextlib import ExitStack
from pathlib import Path
from typing import Any, Optional


def modern() -> bool:
    """This Hermes keeps its records behind the storage interface (1.0 and later)."""
    try:
        import persistence_assembly  # noqa: F401
    except ImportError:
        return False
    return True


class Records:
    """An open Hermes store handle (``persistence_assembly.Persistence``) by ``SessionDB``'s names."""

    def __init__(self, store: Any, release: Any = None) -> None:
        self._store = store
        self._release = release

    def close(self) -> None:
        release, self._release = self._release, None
        if release is not None:
            release()

    # ---- conversations ---------------------------------------------------------------------

    def get_session(self, session_id: str) -> Optional[dict]:
        record = self._store.sessions.get(session_id)
        return None if record is None else record.as_session_row()

    def list_sessions_rich(self, source: Optional[str] = None, exclude_sources: Optional[list] = None,
                           limit: int = 20, offset: int = 0, order_by_last_active: bool = False,
                           search_query: Optional[str] = None, compact_rows: bool = False,
                           session_key: Optional[str] = None) -> list[dict]:
        from persistence.conversation.sessions import SessionOrder, SessionQuery, SessionWindow
        query = SessionQuery(sources=(source,) if source else None, exclude_sources=tuple(exclude_sources or ()),
                             order=SessionOrder.LAST_ACTIVE if order_by_last_active else SessionOrder.STARTED_AT,
                             search_text=search_query, session_key=session_key)
        return [entry.as_list_row() for entry in self._store.sessions.list_sessions(
            query, SessionWindow(limit=limit, offset=max(offset, 0)), compact_rows=compact_rows)]

    def reopen_session(self, session_id: str) -> None:
        self._store.sessions.reopen(session_id)

    def get_session_title(self, session_id: str) -> Optional[str]:
        return self._store.sessions.get_title(session_id)

    def set_session_title(self, session_id: str, title: str) -> bool:
        return self._store.sessions.set_title(session_id, title)

    @staticmethod
    def sanitize_title(title: Optional[str]) -> Optional[str]:
        from persistence.conversation.sessions import sanitize_title
        return sanitize_title(title)

    def delete_session(self, session_id: str, sessions_dir: Optional[Path] = None,
                       exclude_active_write_guards: bool = False, include_compression_chain: bool = False) -> bool:
        from session_retention import after_sessions_removed
        removed = self._store.sessions.delete(session_id, refuse_guarded=exclude_active_write_guards,
                                              include_compression_chain=include_compression_chain,
                                              media_root=_media_root())
        after_sessions_removed(self._store, self._store.scope.profile_dir, removed, reason="delete",
                               primary=session_id, sessions_dir=sessions_dir)
        return bool(removed)

    def delete_session_if_empty(self, session_id: str) -> bool:
        return bool(self._store.sessions.delete_if_empty(session_id, media_root=_media_root()))

    def get_compression_tip(self, session_id: str) -> str:
        return self._store.lineage.tip(session_id)

    def get_compression_lineage(self, session_id: str) -> list[str]:
        return list(self._store.lineage.lineage(session_id))

    def get_compression_chain(self, session_id: str) -> list[str]:
        return list(self._store.lineage.chain(session_id))

    # ---- messages --------------------------------------------------------------------------

    def get_messages(self, session_id: str, include_compacted: bool = False, include_ancestors: bool = False,
                     after_id: Optional[int] = None) -> list[dict]:
        from persistence.conversation.messages import TranscriptRead, TranscriptView
        read = TranscriptRead(view=TranscriptView.DISPLAY if include_compacted else TranscriptView.ACTIVE,
                              after_id=after_id, include_lineage=include_ancestors)
        return [row.as_wire_row() for row in self._store.messages.read_transcript(session_id, read)]

    def search_messages(self, query: str, exclude_sources: Optional[list] = None, role_filter: Optional[list] = None,
                        limit: int = 20, fields: tuple = ("id", "session_id")) -> list[dict]:
        hits = self._store.search.search_messages(query, exclude_sources=exclude_sources, role_filter=role_filter,
                                                  limit=limit, fields=fields)
        return [{name: hit.message_id if name == "id" else getattr(hit, name) for name in fields} for hit in hits]

    # ---- a conversation's turn lease and queue -----------------------------------------------

    def try_acquire_session_turn_lease(self, session_id: str, holder: str, ttl_seconds: float = 300.0) -> bool:
        return self._store.coordination.try_acquire_turn_lease(session_id=session_id, holder=holder,
                                                               ttl_seconds=ttl_seconds)

    def release_session_turn_lease(self, session_id: str, holder: str) -> None:
        self._store.coordination.release_turn_lease(session_id=session_id, holder=holder)

    def admissions(self, session_id: str) -> list[dict]:
        return [{"admission_id": row.admission_id, "status": str(getattr(row.status, "value", row.status)),
                 "payload": row.payload} for row in self._store.admissions.list(session_id=session_id)]

    # ---- usage ---------------------------------------------------------------------------------

    def usage(self, since: float) -> dict:
        """``hermes_analytics.read_usage`` from Hermes' public reads: the same, but without what ran in the
        background per day (they don't say which calls those were)."""
        def cost(row: dict) -> float:
            return row.get("actual_cost_usd") or row.get("estimated_cost_usd") or 0

        def tokens(row: dict) -> int:
            return sum(row.get(k) or 0 for k in ("input_tokens", "output_tokens", "cache_read_tokens",
                                                 "cache_write_tokens"))
        main: dict[tuple, dict] = {}
        for row in self._store.usage_analytics.insight_sessions(started_since=since):
            day = time.strftime("%Y-%m-%d", time.localtime(row["started_at"]))
            at = main.setdefault((day, row["source"]), {"day": day, "source": row["source"], "sessions": 0,
                                                        "cost_usd": 0, "tokens": 0})
            at["sessions"] += 1
            at["cost_usd"] += cost(row)
            at["tokens"] += tokens(row)
        models: dict[tuple, dict] = {}
        for row in self._store.usage_analytics.insight_model_usage(started_since=since):
            key = (row["model"], row["billing_provider"])
            at = models.setdefault(key, {"model": key[0], "provider": key[1], "cost_usd": 0, "tokens": 0})
            at["cost_usd"] += cost(row)
            at["tokens"] += tokens(row)
        return {"main": list(main.values()), "background": [], "models": list(models.values())}

    # ---- Lekora's own reads --------------------------------------------------------------------

    def _sql(self) -> Any:
        return self._store._bound_store().holder()

    def _read_all(self, sql: str, params: Any = ()) -> list:
        return self._sql()._read_all(sql, params)

    def _read_one(self, sql: str, params: Any = ()) -> Any:
        return self._sql()._read_one(sql, params)

    @staticmethod
    def _decode_content(content: Any) -> Any:
        return decode_content(content)


def decode_content(content: Any) -> Any:
    """A stored message's content: Hermes marks a list of parts with a prefix before its JSON."""
    if isinstance(content, str) and content.startswith(_JSON_PREFIX):
        try:
            return json.loads(content[len(_JSON_PREFIX):])
        except ValueError:
            return content
    return content


_JSON_PREFIX = "\x00json:"


def _media_root() -> str:
    from gateway.session_ingress_media import native_inputs_root
    return str(native_inputs_root())


def open_records(home: Path, read_only: bool = True) -> Any:
    """The records under one agent's Hermes home. Close it."""
    if not modern():
        from hermes_state import SessionDB
        path = Path(home) / "state.db"
        return SessionDB(db_path=path, read_only=True) if read_only else SessionDB(db_path=path)
    from persistence_assembly import open_persistence, open_persistence_reader, profile_scope
    stack = ExitStack()
    try:
        store = stack.enter_context(open_persistence_reader(Path(home)) if read_only
                                    else open_persistence(profile_scope(home=Path(home)), eager=True))
        store.ready()
    except BaseException:
        stack.close()
        raise
    return Records(store, stack.close)


def records_of(owner: Any) -> Any:
    """The records a running part of Hermes (its gateway, one agent's session authority) already has open;
    None when it has none. Not Lekora's to close."""
    if owner is None:
        return None
    store = getattr(owner, "persistence", None)
    if store is not None:
        return Records(store)
    db = getattr(owner, "db", None) or getattr(owner, "_session_db", None)
    return getattr(db, "_db", db)  # the gateway's is behind an async face


def admissions(db: Any, session_id: str) -> list[dict]:
    """What waits or runs in a conversation, in order: ``admission_id``, ``status``, ``payload``."""
    if isinstance(db, Records):
        return db.admissions(session_id)
    from hermes_state_runtime import list_session_admissions
    return list_session_admissions(db, session_id=session_id)


def write_guard_error() -> type[BaseException]:
    """What Hermes raises when a turn holds the conversation it was asked to delete."""
    try:
        from persistence import SessionWriteGuarded
        return SessionWriteGuarded
    except ImportError:
        pass
    try:
        from hermes_state_errors import SessionActiveWriteGuardError
        return SessionActiveWriteGuardError
    except ImportError:  # an older Hermes
        return _Never


class _Never(Exception):
    pass
