"""Chats everywhere (spec: docs/continuity.md, protocol §30): every agent's conversations from every
app (Lekora, Desktop, Terminal, Telegram, …), read from Hermes' own session records, and the one
setting that lets Lekora continue a conversation started in another app.

* Where a conversation came from: Hermes' ``sessions.source``. Runs without a person (cron jobs,
  Board work, helpers, one-off runs, …) are "automated" and hidden unless asked for.
* ``Records``: what the plugin reads from Hermes, per agent, read-only. The real one is
  ``hermes_chats.HermesRecords`` (Hermes' own SessionDB, opened read-only); ``MemoryRecords`` is
  a stand-in with made-up conversations for tests and the demo host.
* ``ContinuitySetting``: the owner's choice (2026-12-23, AGENTS.md rule 8 exception) to make
  ``lekora-owner`` a Hermes admin for Lekora chats, so Hermes' own ``/resume <id> --all`` may
  continue a conversation from another app. Writes only ``platforms.lekora.extra.allow_admin_from``
  and ``group_allow_admin_from`` in the Default agent's config.yaml, through Hermes' own config
  writer, after a backup.
"""

from __future__ import annotations

import logging
import time
from pathlib import Path
from typing import Any, Callable, Optional, Protocol

log = logging.getLogger(__name__)

LEKORA_USER = "lekora-owner"
ADMIN_KEYS = ("allow_admin_from", "group_allow_admin_from")

# Hermes' sessions.source values for runs without a person (docs/continuity.md).
AUTOMATED_SOURCES = ("cron", "kanban", "subagent", "oneshot", "batch", "webhook", "api_server")

_LABELS = {
    "lekora": "Lekora", "desktop": "Desktop", "hermes_app": "Desktop",
    "tui": "Terminal", "cli": "Terminal", "local": "Terminal",
    "imessage": "iMessage", "bluebubbles": "iMessage", "whatsapp": "WhatsApp",
    "kanban": "Board", "subagent": "Helper", "oneshot": "One-off", "api_server": "API",
}

PREVIEW_CHARS = 160


def is_automated(source: Optional[str]) -> bool:
    return str(source or "").strip().lower() in AUTOMATED_SOURCES


def source_label(source: Optional[str]) -> str:
    """Where a conversation happened, as the app shows it ("Desktop", "Terminal", "Telegram", …)."""
    key = str(source or "").strip().lower()
    if not key:
        return "Unknown"
    return _LABELS.get(key) or key.replace("_", " ").capitalize()


def one_line(text: Any, limit: int = PREVIEW_CHARS) -> str:
    line = " ".join(str(text or "").split())
    return line if len(line) <= limit else line[: limit - 1].rstrip() + "…"


def snippet(text: str, query: str, before: int = 40, after: int = 80) -> Optional[str]:
    """The words around the first match of ``query`` (or of any of its words) in ``text``."""
    flat = " ".join(str(text or "").split())
    low = flat.lower()
    words = [query] + [w for w in query.split() if len(w) > 1]
    for word in words:
        at = low.find(word.lower())
        if at >= 0:
            start = max(at - before, 0)
            return ("…" if start else "") + flat[start:at + len(word) + after]
    return None


SORTS = ("recent", "messages", "cost")   # chats.list sort (§30): newest, most messages, highest cost


def cost_of(row: dict) -> Optional[float]:
    """What a conversation cost in USD, as Hermes counts it: the provider's own figure when it gave
    one (``actual_cost_usd``), else Hermes' estimate (``estimated_cost_usd``). None when unknown."""
    values = []
    for key in ("actual_cost_usd", "estimated_cost_usd"):
        try:
            values.append(float(row[key]) if row.get(key) is not None else None)
        except (TypeError, ValueError):
            values.append(None)
    actual, estimated = values
    if actual:
        return actual
    return estimated


class Records(Protocol):
    """One agent's Hermes conversations. Rows are summaries:
    ``{session_id, source, title, preview, started_at, last_at, messages, active, cost}``.
    Read-only, except ``delete`` (Hermes' own delete, the one its dashboard uses) and ``rename``
    (Hermes' own title setter, the one its ``/title`` command uses)."""

    def list(self, profile_id: str, *, include_automated: bool, limit: int, offset: int = 0,
             title_query: Optional[str] = None) -> list[dict]: ...

    def get(self, profile_id: str, session_id: str) -> Optional[dict]: ...

    def search(self, profile_id: str, query: str, *, include_automated: bool, limit: int) -> list[dict]:
        """Message hits: ``[{session_id, match}]``, best first."""

    def transcript(self, profile_id: str, session_id: str) -> list[dict]:
        """User and agent words only: ``[{id, role, text, at}]`` (``at`` Unix seconds)."""

    def tail(self, profile_id: str, session_id: str) -> int:
        """The newest message id in the conversation (0 when none)."""

    def after(self, profile_id: str, session_id: str, after_id: int) -> list[dict]:
        """User and agent messages newer than ``after_id``: ``[{id, role, text, at, gateway, internal, first}]``
        (``gateway``: came in through a messaging platform, e.g. Lekora; ``internal``: Hermes' own note;
        ``first``: for a message Hermes saved again while shortening the chat, the id it had before)."""

    def lineage(self, profile_id: str, session_id: str) -> list[str]:
        """The conversation's ids across Hermes' compressions, oldest first, the live one last."""

    def states(self, profile_id: str, ids: list[str]) -> Optional[dict[str, dict]]:
        """``{id: {compressed, active}}`` for those of ``ids`` there are; None when unreadable."""

    def ranked(self, profile_id: str, *, include_automated: bool, sort: str, limit: int,
               offset: int = 0) -> tuple[list[dict], bool]:
        """Non-empty conversations by ``sort`` ("messages" or "cost", biggest first, newest first on a
        tie): ``(the page at offset, whether more follow)``."""

    def delete(self, profile_id: str, session_id: str) -> str:
        """Hermes' own delete of a conversation (and its compression chain): "deleted", "active" (a turn
        is running in it: Hermes refused) or "missing"."""

    def rename(self, profile_id: str, session_id: str, title: str) -> tuple[str, Optional[str], Optional[str]]:
        """Hermes' own title change (``SessionDB.set_session_title``, as its ``/title`` does), with its
        rules (cleaned, at most 100 characters, unique): ``(result, new title, old title)``. ``result``:
        "renamed", "empty" (nothing left after Hermes cleaned it), "missing" or "busy" (changed at the same
        moment). Hermes' own refusal (too long, already in use, …) raises ``ValueError`` with its words."""


# ---- a stand-in Hermes (tests, demo host) ---------------------------------------------------

class MemoryRecords:
    """Made-up conversations, kept in memory, shaped like Hermes' records.

    ``add(profile, session_id, source, title, messages=[(role, text, at[, gateway])])``."""

    def __init__(self) -> None:
        self.sessions: dict[str, dict[str, dict]] = {}
        self.current_ids: dict[str, str] = {}
        self._next_id = 1

    # building ---------------------------------------------------------------
    def add(self, profile_id: str, session_id: str, source: str, title: Optional[str] = None,
            messages: Optional[list] = None, active: bool = False, started_at: Optional[float] = None,
            cost: Optional[float] = None) -> dict:
        row = {"id": session_id, "source": source, "title": title, "active": active, "messages": [],
               "started_at": started_at, "cost": cost, "origin": source}
        self.sessions.setdefault(profile_id, {})[session_id] = row
        for message in messages or []:
            self.say(profile_id, session_id, *message)
        if row["started_at"] is None:
            row["started_at"] = row["messages"][0]["at"] if row["messages"] else time.time()
        return row

    def say(self, profile_id: str, session_id: str, role: str, text: str, at: Optional[float] = None,
            gateway: bool = False, internal: bool = False) -> int:
        row = self.sessions[profile_id][session_id]
        message_id = self._next_id
        self._next_id += 1
        row["messages"].append({"id": message_id, "role": role, "text": text,
                                "at": float(at if at is not None else time.time()),
                                "gateway": gateway, "internal": internal})
        return message_id

    def resave(self, profile_id: str, session_id: str, message_id: int) -> int:
        """Hermes shortening a long chat: a message saved again under a new id, without the platform's id."""
        old = next(m for m in self.sessions[profile_id][session_id]["messages"] if m["id"] == message_id)
        new_id = self.say(profile_id, session_id, old["role"], old["text"], old["at"], False, old["internal"])
        self.sessions[profile_id][session_id]["messages"][-1]["first"] = old.get("first") or old["id"]
        old["replaced"] = True  # as in Hermes: only the copy is listed from now on
        return new_id

    def resume(self, profile_id: str, session_id: str) -> None:
        """Hermes' /resume: the Lekora chat is on it, and Hermes makes the conversation Lekora's."""
        self.sessions[profile_id][session_id]["source"] = "lekora"
        self.current_ids[profile_id] = session_id

    # Lekora's own chat (Past Chats' readers, docs/chats.md) -------------------
    def current(self, profile_id: str) -> Optional[str]:
        return self.current_ids.get(profile_id)

    def lekora_sessions(self, profile_id: str, limit: int) -> dict:
        rows = [self._summary(r) for r in self.sessions.get(profile_id, {}).values() if r["source"] == "lekora"]
        rows.sort(key=lambda r: r["last_at"] or 0, reverse=True)
        return {"current": self.current(profile_id),
                "sessions": [{"id": r["session_id"], "title": r["title"], "preview": r["preview"],
                              "started_at": r["started_at"], "last_active": r["last_at"]} for r in rows[:limit]]}

    # Records ------------------------------------------------------------------
    @staticmethod
    def _summary(row: dict) -> dict:
        said = [m for m in row["messages"] if m["role"] in ("user", "assistant") and m["text"] and not m["internal"]]
        last = max([m["at"] for m in row["messages"]] + [row["started_at"] or 0])
        return {"session_id": row["id"], "source": row["source"], "origin": row["origin"], "title": row["title"],
                "preview": one_line(said[-1]["text"]) if said else None,
                "started_at": row["started_at"], "last_at": last, "messages": len(said),
                "active": bool(row["active"]), "cost": row.get("cost")}

    def _rows(self, profile_id: str, include_automated: bool) -> list[dict]:
        rows = [self._summary(r) for r in self.sessions.get(profile_id, {}).values()
                if (include_automated or not is_automated(r["source"])) and not r.get("continued_as")]
        rows.sort(key=lambda r: r["last_at"] or 0, reverse=True)
        return rows

    def list(self, profile_id: str, *, include_automated: bool, limit: int, offset: int = 0,
             title_query: Optional[str] = None) -> list[dict]:
        rows = self._rows(profile_id, include_automated)
        if title_query:
            rows = [r for r in rows if title_query.lower() in (r["title"] or "").lower()]
        return rows[offset:offset + limit]

    def get(self, profile_id: str, session_id: str) -> Optional[dict]:
        row = self.sessions.get(profile_id, {}).get(session_id)
        return self._summary(row) if row else None

    def search(self, profile_id: str, query: str, *, include_automated: bool, limit: int) -> list[dict]:
        hits = []
        for row in self.sessions.get(profile_id, {}).values():
            if not include_automated and is_automated(row["source"]):
                continue
            for message in reversed(row["messages"]):
                if message["role"] in ("user", "assistant") and not message["internal"]:
                    found = snippet(message["text"], query)
                    if found and all(w.lower() in message["text"].lower() for w in query.split()):
                        hits.append({"session_id": row["id"], "match": found, "_at": message["at"]})
                        break
        hits.sort(key=lambda h: h.pop("_at"), reverse=True)
        return hits[:limit]

    def transcript(self, profile_id: str, session_id: str) -> list[dict]:
        row = self.sessions.get(profile_id, {}).get(session_id) or {"messages": []}
        gateway = {m["id"]: m["gateway"] for m in row["messages"]}
        return [{"id": m["id"], "role": m["role"], "text": m["text"], "at": m["at"],
                 "gateway": m["gateway"] or gateway.get(m.get("first"), False), "first": m.get("first")}
                for m in row["messages"]
                if m["role"] in ("user", "assistant") and m["text"] and not m["internal"] and not m.get("replaced")]

    def tail(self, profile_id: str, session_id: str) -> int:
        row = self.sessions.get(profile_id, {}).get(session_id) or {"messages": []}
        return max([m["id"] for m in row["messages"]] + [0])

    def after(self, profile_id: str, session_id: str, after_id: int) -> list[dict]:
        row = self.sessions.get(profile_id, {}).get(session_id) or {"messages": []}
        gateway = {m["id"]: m["gateway"] for m in row["messages"]}
        return [{**m, "gateway": m["gateway"] or gateway.get(m.get("first"), False)}
                for m in row["messages"]
                if m["id"] > after_id and m["role"] in ("user", "assistant") and not m.get("replaced")]

    def compress(self, profile_id: str, session_id: str, new_id: str) -> None:
        """Hermes shortens a long chat into a new conversation: the old one is listed no more."""
        old = self.sessions[profile_id][session_id]
        old["continued_as"] = new_id
        self.sessions[profile_id][new_id] = {**old, "id": new_id, "continued_as": None, "continues": session_id,
                                             "messages": list(old["messages"])}
        if self.current_ids.get(profile_id) == session_id:
            self.current_ids[profile_id] = new_id

    def lineage(self, profile_id: str, session_id: str) -> list[str]:
        rows = self.sessions.get(profile_id, {})
        ids = [session_id]
        while (rows.get(ids[0]) or {}).get("continues") in rows:
            ids.insert(0, rows[ids[0]]["continues"])
        while (rows.get(ids[-1]) or {}).get("continued_as") in rows:
            ids.append(rows[ids[-1]]["continued_as"])
        return ids

    def states(self, profile_id: str, ids: list[str]) -> Optional[dict[str, dict]]:
        rows = self.sessions.get(profile_id, {})
        return {i: {"compressed": bool(rows[i].get("continued_as")), "active": bool(rows[i].get("active"))}
                for i in ids if i in rows}

    def ranked(self, profile_id: str, *, include_automated: bool, sort: str, limit: int,
               offset: int = 0) -> tuple[list[dict], bool]:
        rows = [r for r in self._rows(profile_id, include_automated) if r["messages"] > 0]
        rows.sort(key=lambda r: (rank_key(r, sort), r["last_at"] or 0), reverse=True)
        return rows[offset:offset + limit], len(rows) > offset + limit

    def delete(self, profile_id: str, session_id: str) -> str:
        row = self.sessions.get(profile_id, {}).get(session_id)
        if row is None:
            return "missing"
        if row["active"]:
            return "active"
        del self.sessions[profile_id][session_id]
        return "deleted"

    MAX_TITLE = 100

    def rename(self, profile_id: str, session_id: str, title: str) -> tuple[str, Optional[str], Optional[str]]:
        row = self.sessions.get(profile_id, {}).get(session_id)
        if row is None:
            return "missing", None, None
        cleaned = " ".join(str(title or "").split())
        if not cleaned:
            return "empty", None, row["title"]
        if len(cleaned) > self.MAX_TITLE:  # Hermes' own words
            raise ValueError(f"Title too long ({len(cleaned)} chars, max {self.MAX_TITLE})")
        for other in self.sessions.get(profile_id, {}).values():
            if other is not row and other["title"] == cleaned:
                raise ValueError(f"Title '{cleaned}' is already in use by session {other['id']}")
        old, row["title"] = row["title"], cleaned
        return "renamed", cleaned, old


def rank_key(row: dict, sort: str) -> float:
    """What a conversation is sorted by in the "messages" and "cost" sorts."""
    if sort == "cost":
        return float(row.get("cost") or 0)
    return float(row.get("messages") or 0)


# ---- the setting that lets Lekora continue other apps' chats --------------------------------

class ContinuityError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def _as_list(raw: Any) -> list:
    """A YAML admin list as Hermes reads it (list, comma string or one value) -> list of strings."""
    if raw is None:
        return []
    if isinstance(raw, (list, tuple, set)):
        return [str(v).strip() for v in raw if str(v).strip()]
    if isinstance(raw, str):
        return [s.strip() for s in raw.split(",") if s.strip()]
    return [str(raw).strip()]


class ContinuitySetting:
    """``platforms.lekora.extra.allow_admin_from`` / ``group_allow_admin_from`` in Default's config.yaml.

    ``read``/``write``: Hermes' own config reader and writer (``routing_config.hermes_read/write``).
    ``backup(profile_id, path)``: the shared Lekora config backup (original kept, plus the 10 newest).
    ``refresh``: tells the running Hermes gateway about the new lists (no restart); optional."""

    def __init__(self, config_path: Callable[[], Path], read: Callable[[Path], dict],
                 write: Callable[[Path, dict], None], backup: Callable[[str, Path], Any],
                 refresh: Optional[Callable[[], Any]] = None) -> None:
        self._path = config_path
        self._read, self._write, self._backup = read, write, backup
        self._refresh = refresh
        self._cache: tuple[Any, bool] = (None, False)

    @staticmethod
    def _extra(cfg: dict) -> dict:
        platforms = cfg.get("platforms") if isinstance(cfg.get("platforms"), dict) else {}
        block = platforms.get("lekora") if isinstance(platforms.get("lekora"), dict) else {}
        extra = block.get("extra") if isinstance(block.get("extra"), dict) else {}
        # Hermes also reads these keys straight under platforms.lekora (an explicit extra: wins).
        return {**{k: block[k] for k in ADMIN_KEYS if k in block}, **extra}

    def allowed(self) -> bool:
        """Whether Default's settings list ``lekora-owner`` as an admin (DM and group)."""
        path = Path(self._path())
        try:
            stamp = path.stat().st_mtime_ns
        except OSError:
            return False
        if self._cache[0] == stamp:
            return self._cache[1]
        try:
            extra = self._extra(self._read(path) or {})
            ok = all(LEKORA_USER in _as_list(extra.get(key)) for key in ADMIN_KEYS)
        except Exception:
            log.debug("Lekora: couldn't read Default's settings", exc_info=True)
            ok = False
        self._cache = (stamp, ok)
        return ok

    def allow(self) -> dict:
        """Adds ``lekora-owner`` to both admin lists (keeping everyone already there). Backs up first."""
        path = Path(self._path())
        if not path.is_file():
            raise ContinuityError("UNAVAILABLE", "Default's settings (config.yaml) weren't found on this Hermes instance")
        cfg = dict(self._read(path) or {})
        extra_now = self._extra(cfg)
        missing = [key for key in ADMIN_KEYS if LEKORA_USER not in _as_list(extra_now.get(key))]
        backup = None
        if missing:
            backup = self._backup("default", path)
            platforms = dict(cfg.get("platforms") or {}) if isinstance(cfg.get("platforms"), dict) else {}
            block = dict(platforms.get("lekora") or {}) if isinstance(platforms.get("lekora"), dict) else {}
            extra = dict(block.get("extra") or {}) if isinstance(block.get("extra"), dict) else {}
            for key in missing:
                # Merge with what's there (in extra or straight under platforms.lekora); never remove anyone.
                values = _as_list(extra.get(key)) if key in extra else _as_list(block.get(key))
                extra[key] = values + [LEKORA_USER]
            block["extra"] = extra
            platforms["lekora"] = block
            cfg["platforms"] = platforms
            self._write(path, cfg)
            self._cache = (None, False)
            log.info("Lekora: added %s to Hermes' admin list for Lekora chats (%s; backup %s)",
                     LEKORA_USER, ", ".join(missing), backup)
        refreshed = True
        if self._refresh is not None:
            try:
                refreshed = bool(self._refresh())
            except Exception:
                log.warning("Lekora: couldn't tell the running Hermes about the new setting", exc_info=True)
                refreshed = False
        if not missing:
            changed = "Nothing needed changing: Lekora was already on Hermes' admin list for Lekora chats."
        else:
            changed = (f"Added Lekora ({LEKORA_USER}) to Hermes' admin list for Lekora chats "
                       f"(platforms.lekora.extra: {', '.join(missing)}) in the Default agent's settings ({path}). "
                       f"Backup first: {backup}." if backup else
                       f"Added Lekora ({LEKORA_USER}) to Hermes' admin list for Lekora chats "
                       f"(platforms.lekora.extra: {', '.join(missing)}) in the Default agent's settings ({path}).")
        if not refreshed:
            changed += " Restart Hermes for it to take effect."
        return {"allowed": True, "changed": changed}
