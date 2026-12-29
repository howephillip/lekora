"""SQLite host store (lekora.db): the single source of truth for the plugin.

Every table carries ``instance_id`` (AGENTS.md rule 6). Tokens are never
stored in the clear: only salted SHA-256 hashes, compared in constant time.
"""

from __future__ import annotations

import hashlib
import json
import os
import secrets
import sqlite3
import threading
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable, Optional

from .threads import CHAT_MARK, MAIN_CHATS_EACH, agent_of, columns, from_columns, is_group

INVITE_TTL = timedelta(minutes=30)
DB_PATH_ENV = "LEKORA_DB_PATH"

SCHEMA = """
CREATE TABLE IF NOT EXISTS instance_metadata (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS pairing_invites (
    token_hash  TEXT PRIMARY KEY,
    instance_id TEXT NOT NULL,
    created_at  TEXT,
    expires_at  TEXT,
    used_at     TEXT,
    client_ip   TEXT
);
CREATE TABLE IF NOT EXISTS paired_devices (
    device_id         TEXT PRIMARY KEY,
    instance_id       TEXT NOT NULL,
    device_token_hash TEXT NOT NULL,
    device_name       TEXT,
    client_version    TEXT,
    paired_at         TEXT,
    last_seen_at      TEXT,
    revoked_at        TEXT
);
CREATE TABLE IF NOT EXISTS events (
    seq          INTEGER PRIMARY KEY AUTOINCREMENT,
    instance_id  TEXT NOT NULL,
    profile_id   TEXT NOT NULL,
    event_type   TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    created_at   TEXT,
    rev          INTEGER,
    chat_id      TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS events_profile_seq ON events (instance_id, profile_id, seq);
CREATE INDEX IF NOT EXISTS events_chat_seq ON events (instance_id, profile_id, chat_id, seq);
"""

# Several chats per agent (docs/multiple-chats.md). ``chat_id``: the chat's key, "" for the agent's main chat.
# ``session_id``: the Hermes conversation it is on (Hermes drops idle routes, so it's kept here); never the same
# one in two chats. ``pending_project_id``: the project a new chat was started in, until it's put there.
# Read markers and per-chat app settings are kept under the chat key, in their ``profile_id`` column.
CHATS = """
CREATE TABLE IF NOT EXISTS chats (
    instance_id        TEXT NOT NULL,
    profile_id         TEXT NOT NULL,
    chat_id            TEXT NOT NULL,
    session_id         TEXT,
    pending_project_id TEXT,
    last_at            REAL NOT NULL DEFAULT 0,
    PRIMARY KEY (instance_id, profile_id, chat_id)
);
"""
_KEEP: Any = object()   # put_chat: leave this column as it is

# Files (docs/files.md): what each stored file is; the bytes live in lekora-files/.
FILES = """
CREATE TABLE IF NOT EXISTS files (
    file_id     TEXT PRIMARY KEY,
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    name        TEXT NOT NULL,
    mime        TEXT NOT NULL,
    size        INTEGER NOT NULL,
    received    INTEGER NOT NULL DEFAULT 0,
    origin      TEXT NOT NULL,
    status      TEXT NOT NULL,
    created_at  TEXT
);
CREATE INDEX IF NOT EXISTS files_profile ON files (instance_id, profile_id);
"""

# Artifacts (docs/artifacts.md): pages, documents and code an agent made, with every version.
ARTIFACTS = """
CREATE TABLE IF NOT EXISTS artifacts (
    artifact_id TEXT PRIMARY KEY,
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    title       TEXT NOT NULL,
    kind        TEXT NOT NULL,
    language    TEXT,
    version     INTEGER NOT NULL,
    created_at  TEXT,
    updated_at  TEXT
);
CREATE INDEX IF NOT EXISTS artifacts_profile ON artifacts (instance_id, profile_id);
CREATE TABLE IF NOT EXISTS artifact_versions (
    artifact_id TEXT NOT NULL,
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    version     INTEGER NOT NULL,
    content     TEXT NOT NULL,
    author      TEXT NOT NULL,
    note        TEXT,
    created_at  TEXT,
    PRIMARY KEY (artifact_id, version)
);
-- What an artifact's page remembers (its localStorage), kept here so it survives closing the card,
-- a re-setup or a new phone (owner, 2026-11-22). One copy per artifact, across its versions.
CREATE TABLE IF NOT EXISTS artifact_page_state (
    artifact_id TEXT PRIMARY KEY,
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    state_json  TEXT NOT NULL,
    updated_at  TEXT
);
"""

# Group chats (docs/group-chats.md): a name and member agents; ``seen`` is, per member, the last
# message of the group it has been given (so it gets only what's new).
# MCP servers (docs/mcp.md): where each came from (Hermes catalog, the public registry, added by the
# user) and its description; Hermes' config doesn't say. profile_id "*": the same server on any agent.
MCP_ORIGINS = """
CREATE TABLE IF NOT EXISTS mcp_origins (
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    name        TEXT NOT NULL,
    info_json   TEXT NOT NULL,
    updated_at  TEXT,
    PRIMARY KEY (instance_id, profile_id, name)
);
"""

GROUPS = """
CREATE TABLE IF NOT EXISTS groups (
    group_id     TEXT PRIMARY KEY,
    instance_id  TEXT NOT NULL,
    name         TEXT NOT NULL,
    members_json TEXT NOT NULL,
    seen_json    TEXT NOT NULL DEFAULT '{}',
    created_at   TEXT,
    updated_at   TEXT
);
"""

# Projects (docs/projects.md): a name, an emoji and a goal; which chats and Board tasks are in them, and
# the files the user added.
# A chat is in at most one project. ``session_id`` is the chat's Hermes conversation now; ``earlier_json``
# the ids it had before Hermes compressed it (its older messages are tagged with those). A project's
# ``profile_id`` is the agent it was started from; its task and added-file rows carry the same.
PROJECTS = """
CREATE TABLE IF NOT EXISTS projects (
    project_id  TEXT PRIMARY KEY,
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    name        TEXT NOT NULL,
    icon        TEXT NOT NULL,
    goal        TEXT NOT NULL DEFAULT '',
    created_at  REAL NOT NULL,
    updated_at  REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS project_chats (
    instance_id  TEXT NOT NULL,
    profile_id   TEXT NOT NULL,
    session_id   TEXT NOT NULL,
    project_id   TEXT NOT NULL,
    earlier_json TEXT NOT NULL DEFAULT '[]',
    added_at     REAL NOT NULL,
    PRIMARY KEY (instance_id, profile_id, session_id)
);
CREATE TABLE IF NOT EXISTS project_tasks (
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    project_id  TEXT NOT NULL,
    board       TEXT NOT NULL,
    task_id     TEXT NOT NULL,
    added_at    REAL NOT NULL,
    PRIMARY KEY (instance_id, project_id, board, task_id)
);
CREATE TABLE IF NOT EXISTS project_files (
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    project_id  TEXT NOT NULL,
    file_id     TEXT NOT NULL,
    added_at    REAL NOT NULL,
    PRIMARY KEY (instance_id, project_id, file_id)
);
-- Files taken off a project: not listed for it, even when sent in one of its chats, until added again.
CREATE TABLE IF NOT EXISTS project_files_removed (
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    project_id  TEXT NOT NULL,
    file_id     TEXT NOT NULL,
    removed_at  REAL NOT NULL,
    PRIMARY KEY (instance_id, project_id, file_id)
);
"""

# What each agent's own keys are called (docs/keys.md): the words the user typed, never a value.
KEY_LABELS = """
CREATE TABLE IF NOT EXISTS key_labels (
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    name        TEXT NOT NULL,
    label       TEXT NOT NULL,
    group_name  TEXT,
    updated_at  REAL NOT NULL,
    PRIMARY KEY (instance_id, profile_id, name)
);
"""

# The app's own settings per agent (docs/voice.md: voice, speed, speak replies), kept on the
# Hermes instance so a new phone gets them too (AGENTS.md rule 3).
APP_SETTINGS = """
CREATE TABLE IF NOT EXISTS app_settings (
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    key         TEXT NOT NULL,
    value_json  TEXT NOT NULL,
    updated_at  TEXT,
    PRIMARY KEY (instance_id, profile_id, key)
);
"""

# The id of every message a phone sent (docs/message-delivery.md), so one sent again after a lost
# connection is recognised, also after a restart or once the message itself was deleted.
RECEIVED_MESSAGES = """
CREATE TABLE IF NOT EXISTS received_messages (
    instance_id TEXT NOT NULL,
    profile_id  TEXT NOT NULL,
    client_id   TEXT NOT NULL,
    seq         INTEGER NOT NULL,
    received_at TEXT,
    PRIMARY KEY (instance_id, client_id)
);
"""

# Read markers (docs/chat-history.md): per agent, "read up to seq N", shared by all phones.
READ_MARKERS = """
CREATE TABLE IF NOT EXISTS read_markers (
    instance_id   TEXT NOT NULL,
    profile_id    TEXT NOT NULL,
    last_read_seq INTEGER NOT NULL,
    updated_at    TEXT,
    PRIMARY KEY (instance_id, profile_id)
);
"""



def machine_name() -> str:
    """This computer's network name ("omacron", "raspberrypi"), without ".local"."""
    import socket
    name = socket.gethostname().split(".")[0].strip()
    return name or "Hermes"

class _PinStorage:
    """private_pin.PinStorage, in ``app_settings`` (profile "_private": no agent's)."""

    def __init__(self, store: "Store") -> None:
        self._store = store

    def load(self, instance_id: str) -> dict:
        return self._store.get_app_setting("_private", "pin") or {}

    def save(self, instance_id: str, state: dict) -> None:
        self._store.set_app_setting("_private", "pin", state)


class TokenInvalid(Exception):
    """Pairing token unknown or already used (wire code TOKEN_INVALID)."""


class TokenExpired(Exception):
    """Pairing token older than 30 minutes (wire code TOKEN_EXPIRED)."""


@dataclass(frozen=True)
class Device:
    device_id: str
    device_name: str
    client_version: str
    paired_at: Optional[str]
    last_seen_at: Optional[str]
    revoked_at: Optional[str]

    @property
    def active(self) -> bool:
        return self.revoked_at is None


@dataclass(frozen=True)
class Event:
    seq: int
    instance_id: str
    profile_id: str
    event_type: str
    payload: dict
    created_at: str
    rev: int = 0
    chat_id: str = ""          # "" : the agent's main chat (or a group's)

    @property
    def chat(self) -> str:
        """The chat key it's in (``lekora/threads.py``); ``profile_id`` stays the agent (or the group key)."""
        return from_columns(self.profile_id, self.chat_id)


def default_db_path() -> Path:
    override = os.environ.get(DB_PATH_ENV)
    if override:
        return Path(override).expanduser()
    return Path.home() / ".hermes" / "lekora.db"


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _seconds(iso: Optional[str]) -> float:
    """Unix seconds of a saved time; 0 when it can't be read."""
    try:
        at = datetime.fromisoformat(str(iso).replace("Z", "+00:00"))
    except ValueError:
        return 0.0
    return at.replace(tzinfo=at.tzinfo or timezone.utc).timestamp()


# Who agents are talking to before you choose a name (docs/your-name.md).
DEFAULT_USER_NAME = "the Lekora app's owner"

class Store:
    def __init__(
        self,
        path: Optional[os.PathLike | str] = None,
        clock: Callable[[], datetime] = _utc_now,
    ) -> None:
        self._clock = clock
        self._lock = threading.RLock()
        db_path = Path(path) if path is not None else default_db_path()
        self.path = db_path
        if str(db_path) != ":memory:":
            db_path.parent.mkdir(parents=True, exist_ok=True)
        self._db = sqlite3.connect(str(db_path), check_same_thread=False)
        self._db.row_factory = sqlite3.Row
        with self._lock:
            self._migrate_events()
            self._db.executescript(SCHEMA)
            self._db.commit()
        # Ensure identity + salt exist up front.
        self.instance_id = self.get_or_create_instance_id()
        self._salt = self._get_or_create_salt()
        with self._lock:
            self._create_read_markers()
            self._create_received_messages()
            self._db.executescript(FILES)
            self._db.executescript(APP_SETTINGS)
            self._db.executescript(ARTIFACTS)
            self._db.executescript(GROUPS)
            self._db.executescript(MCP_ORIGINS)
            self._db.executescript(PROJECTS)
            self._db.executescript(KEY_LABELS)
            self._db.executescript(CHATS)
            # The version last shown as a card (changes made outside the tools get one too).
            columns = {r[1] for r in self._db.execute("PRAGMA table_info(artifacts)")}
            if "announced" not in columns:
                self._db.execute("ALTER TABLE artifacts ADD COLUMN announced INTEGER")
                self._db.execute("UPDATE artifacts SET announced = version")
            self._db.commit()

    def _migrate_events(self) -> None:
        """Databases from before chat history: add change numbers (``rev = seq``). From before several chats
        per agent: a copy is kept beside the database (``<name>.before-chats``), then ``chat_id`` is added
        (every message is in its agent's main chat)."""
        exists = self._db.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='events'").fetchone()
        if not exists:
            return
        have = {r["name"] for r in self._db.execute("PRAGMA table_info(events)")}
        if "chat_id" not in have:
            self._copy_before("before-chats")
            self._db.execute("ALTER TABLE events ADD COLUMN chat_id TEXT NOT NULL DEFAULT ''")
        if "rev" not in have:
            self._db.execute("ALTER TABLE events ADD COLUMN rev INTEGER")
        self._db.execute("UPDATE events SET rev = seq WHERE rev IS NULL")

    def _copy_before(self, name: str) -> None:
        """A whole copy of the database before it's changed, once. Raises rather than change it uncopied."""
        if str(self.path) == ":memory:":
            return
        copy = self.path.with_name(f"{self.path.name}.{name}")
        if copy.exists():
            return
        part = copy.with_name(copy.name + ".part")
        part.unlink(missing_ok=True)
        os.close(os.open(part, os.O_CREAT | os.O_WRONLY, 0o600))
        target = sqlite3.connect(str(part))
        try:
            self._db.backup(target)
        finally:
            target.close()
        os.replace(part, copy)

    def _create_read_markers(self) -> None:
        existed = self._db.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='read_markers'").fetchone()
        self._db.executescript(READ_MARKERS)
        self._db.execute("CREATE INDEX IF NOT EXISTS events_rev ON events (instance_id, rev)")
        if not existed and self._meta_get("read_baseline") is None:
            # Everything stored before read markers existed counts as read.
            self._meta_set("read_baseline", str(self.current_seq()))
        if self._meta_get("rev_counter") is None:
            row = self._db.execute("SELECT COALESCE(MAX(rev), 0) AS r FROM events").fetchone()
            self._meta_set("rev_counter", str(max(int(row["r"]), self.current_seq())))
        self._db.commit()

    def _create_received_messages(self) -> None:
        self._db.executescript(RECEIVED_MESSAGES)
        # Messages saved without their id being remembered count too: those from before this table existed, and
        # those an older plugin saved after going back to it for a while. So at every start, from the last known on.
        self._db.execute(
            "INSERT OR IGNORE INTO received_messages (instance_id, profile_id, client_id, seq, received_at) "
            "SELECT instance_id, profile_id, json_extract(payload_json, '$.client_id'), seq, created_at "
            "FROM events WHERE seq > (SELECT COALESCE(MAX(seq), 0) FROM received_messages) "
            "AND event_type = 'chat.message' "
            "AND json_extract(payload_json, '$.client_id') IS NOT NULL ORDER BY seq")
        self._db.commit()

    def now(self) -> datetime:
        return self._clock()

    def close(self) -> None:
        with self._lock:
            self._db.close()

    # ---- instance metadata -------------------------------------------------

    def _meta_get(self, key: str) -> Optional[str]:
        row = self._db.execute(
            "SELECT value FROM instance_metadata WHERE key = ?", (key,)
        ).fetchone()
        return row["value"] if row else None

    def _meta_set(self, key: str, value: str) -> None:
        self._db.execute(
            "INSERT INTO instance_metadata (key, value) VALUES (?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (key, value),
        )

    def get_or_create_instance_id(self) -> str:
        with self._lock:
            existing = self._meta_get("instance_id")
            if existing:
                return existing
            new_id = "inst_" + uuid.uuid4().hex[:16]
            self._meta_set("instance_id", new_id)
            self._db.commit()
            return new_id

    def get_instance_name(self, default: Optional[str] = None) -> str:
        """The computer's name in the app: the one chosen in the app, else the plugin
        setting ``instance_name``, else the machine's own name (docs/multiple-instances.md)."""
        with self._lock:
            chosen = self._meta_get("instance_name_user") or self._meta_get("instance_name")
        return chosen or default or machine_name()

    def set_instance_name(self, name: str) -> None:
        """From the plugin setting (applied at every start; a name chosen in the app wins)."""
        with self._lock:
            self._meta_set("instance_name", name)
            self._db.commit()

    def rename_instance(self, name: str) -> str:
        """A name chosen in the app; kept on this computer so every phone sees it."""
        with self._lock:
            self._meta_set("instance_name_user", name)
            self._db.commit()
        return name

    def get_user_name(self) -> str:
        """What this Hermes instance's agents call you (docs/your-name.md); "" when not set."""
        with self._lock:
            return self._meta_get("user_name") or ""

    def set_user_name(self, name: str) -> str:
        """Chosen in the app (setup, or Settings); kept here so every phone and a new phone see it."""
        with self._lock:
            self._meta_set("user_name", name)
            self._db.commit()
        return name

    def user_name_for_agents(self) -> str:
        """The user as Hermes shows them to agents: your name, or until you choose one, plainly
        the app's owner (never "Lekora", which agents took for your name)."""
        return self.get_user_name() or DEFAULT_USER_NAME

    def get_persisted_port(self) -> Optional[int]:
        with self._lock:
            value = self._meta_get("bound_port")
        return int(value) if value else None

    def set_persisted_port(self, port: int) -> None:
        with self._lock:
            self._meta_set("bound_port", str(int(port)))
            self._db.commit()

    # ---- hashing -----------------------------------------------------------

    def _get_or_create_salt(self) -> str:
        with self._lock:
            salt = self._meta_get("hash_salt")
            if not salt:
                salt = secrets.token_hex(16)
                self._meta_set("hash_salt", salt)
                self._db.commit()
            return salt

    def _hash(self, token: str) -> str:
        return hashlib.sha256((self._salt + token).encode("utf-8")).hexdigest()

    # ---- pairing invites ---------------------------------------------------

    def create_invite(self) -> str:
        """Create a one-time 256-bit invite; returns the clear token (shown once)."""
        token = secrets.token_urlsafe(32)
        now = self._clock()
        with self._lock:
            self._db.execute(
                "INSERT INTO pairing_invites "
                "(token_hash, instance_id, created_at, expires_at) VALUES (?,?,?,?)",
                (self._hash(token), self.instance_id, _iso(now), _iso(now + INVITE_TTL)),
            )
            self._db.commit()
        return token

    def consume_invite(self, token: str, client_ip: Optional[str] = None) -> None:
        """Atomically spend an invite. Raises TokenInvalid / TokenExpired."""
        candidate = self._hash(token)
        now = self._clock()
        with self._lock:
            row = self._db.execute(
                "SELECT token_hash, expires_at, used_at FROM pairing_invites "
                "WHERE token_hash = ? AND instance_id = ?",
                (candidate, self.instance_id),
            ).fetchone()
            if row is None or not secrets.compare_digest(row["token_hash"], candidate):
                raise TokenInvalid()
            if row["used_at"] is not None:
                raise TokenInvalid()
            if _iso(now) >= row["expires_at"]:
                raise TokenExpired()
            cur = self._db.execute(
                "UPDATE pairing_invites SET used_at = ?, client_ip = ? "
                "WHERE token_hash = ? AND used_at IS NULL",
                (_iso(now), client_ip, candidate),
            )
            self._db.commit()
            if cur.rowcount != 1:
                raise TokenInvalid()

    # ---- devices -----------------------------------------------------------

    def register_device(
        self, device_name: str = "", client_version: str = ""
    ) -> tuple[str, str]:
        """Create a paired device; returns (device_id, clear device_token)."""
        device_id = "dev_" + uuid.uuid4().hex[:8]
        token = "sec_" + secrets.token_urlsafe(32)
        now = _iso(self._clock())
        with self._lock:
            self._db.execute(
                "INSERT INTO paired_devices (device_id, instance_id, device_token_hash, "
                "device_name, client_version, paired_at, last_seen_at) "
                "VALUES (?,?,?,?,?,?,?)",
                (device_id, self.instance_id, self._hash(token),
                 device_name, client_version, now, now),
            )
            self._db.commit()
        return device_id, token

    def verify_device_token(self, device_id: str, token: str) -> bool:
        candidate = self._hash(token)
        with self._lock:
            row = self._db.execute(
                "SELECT device_token_hash, revoked_at FROM paired_devices "
                "WHERE device_id = ? AND instance_id = ?",
                (device_id, self.instance_id),
            ).fetchone()
            # Compare against a dummy when the device is unknown so timing is similar.
            stored = row["device_token_hash"] if row else self._hash("")
            match = secrets.compare_digest(stored, candidate)
            if row is None or not match or row["revoked_at"] is not None:
                return False
            self._db.execute(
                "UPDATE paired_devices SET last_seen_at = ? WHERE device_id = ?",
                (_iso(self._clock()), device_id),
            )
            self._db.commit()
            return True

    def revoke_device(self, device_id: str) -> bool:
        with self._lock:
            cur = self._db.execute(
                "UPDATE paired_devices SET revoked_at = ? "
                "WHERE device_id = ? AND instance_id = ? AND revoked_at IS NULL",
                (_iso(self._clock()), device_id, self.instance_id),
            )
            self._db.commit()
            return cur.rowcount == 1

    def is_device_active(self, device_id: str) -> bool:
        """False once revoked, including by `hermes lekora devices --revoke` in another process."""
        with self._lock:
            row = self._db.execute(
                "SELECT revoked_at FROM paired_devices WHERE device_id = ? AND instance_id = ?",
                (device_id, self.instance_id),
            ).fetchone()
        return row is not None and row["revoked_at"] is None

    def list_devices(self) -> list[Device]:
        """All devices ever paired with this instance, oldest first (revoked ones included)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT device_id, device_name, client_version, paired_at, last_seen_at, "
                "revoked_at FROM paired_devices WHERE instance_id = ? "
                "ORDER BY paired_at, rowid",
                (self.instance_id,),
            ).fetchall()
        return [Device(r["device_id"], r["device_name"] or "", r["client_version"] or "",
                       r["paired_at"], r["last_seen_at"], r["revoked_at"]) for r in rows]

    # ---- events ------------------------------------------------------------

    def _next_rev(self) -> int:
        """The next change number (docs/chat-history.md). Only ever goes up, never reused."""
        rev = int(self._meta_get("rev_counter") or 0) + 1
        self._meta_set("rev_counter", str(rev))
        return rev

    def current_rev(self) -> int:
        with self._lock:
            return int(self._meta_get("rev_counter") or 0)

    @staticmethod
    def _event(r: sqlite3.Row) -> Event:
        return Event(r["seq"], r["instance_id"], r["profile_id"], r["event_type"],
                     json.loads(r["payload_json"]), r["created_at"], int(r["rev"] or r["seq"]), r["chat_id"] or "")

    # Past chats (docs/chats.md): chat key -> the Hermes conversation a new message belongs to.
    session_tagger: Optional[Callable[[str], Optional[str]]] = None

    def append_event(
        self, chat_key: str, event_type: str, payload: dict[str, Any], created_at: Optional[str] = None
    ) -> int:
        """``chat_key``: the chat (``lekora/threads.py``). ``created_at``: keep a copied message's own time
        (default: now). The conversation the tagger names is remembered as the chat's."""
        profile_id, chat_id = columns(chat_key)
        session = None
        if event_type == "chat.message" and "session" not in payload and self.session_tagger is not None:
            try:
                session = self.session_tagger(chat_key)
            except Exception:
                session = None
            if session:
                payload = {**payload, "session": session}
        with self._lock:
            now = _iso(self._clock())
            try:
                cur = self._db.execute(
                    "INSERT INTO events (instance_id, profile_id, event_type, "
                    "payload_json, created_at, rev, chat_id) VALUES (?,?,?,?,?,?,?)",
                    (self.instance_id, profile_id, event_type,
                     json.dumps(payload), created_at or now, self._next_rev(), chat_id),
                )
                seq = int(cur.lastrowid)
                if event_type == "chat.message" and payload.get("client_id"):
                    # Together with the message: it's never saved without its id being remembered.
                    self._db.execute(
                        "INSERT OR IGNORE INTO received_messages "
                        "(instance_id, profile_id, client_id, seq, received_at) VALUES (?,?,?,?,?)",
                        (self.instance_id, profile_id, str(payload["client_id"]), seq, now))
                if event_type == "chat.message" and not is_group(chat_key):
                    self._put_chat(chat_key, session_id=session or _KEEP,
                                   last_at=_seconds(created_at or now))
                self._db.commit()
            except Exception:
                # Nothing half-saved, which the next save would complete after the phone heard "not delivered".
                self._db.rollback()
                raise
            return seq

    def received_seq(self, client_id: str) -> Optional[int]:
        """The message a phone already sent with this id, or None (docs/message-delivery.md). The
        message itself may have been deleted since."""
        with self._lock:
            row = self._db.execute(
                "SELECT seq FROM received_messages WHERE instance_id = ? AND client_id = ?",
                (self.instance_id, client_id)).fetchone()
        return int(row["seq"]) if row else None

    def current_seq(self) -> int:
        """Highest seq ever issued. Never goes backwards, even after a deleted agent's
        events are removed (AUTOINCREMENT never reuses numbers)."""
        with self._lock:
            row = self._db.execute(
                "SELECT MAX(COALESCE((SELECT MAX(seq) FROM events WHERE instance_id = ?), 0),"
                " COALESCE((SELECT seq FROM sqlite_sequence WHERE name = 'events'), 0)) AS s",
                (self.instance_id,),
            ).fetchone()
        return int(row["s"])

    def fetch_events_since(self, last_seq: int, all_chats: bool = False) -> list[Event]:
        """``all_chats`` False: main chats and groups only (a phone that knows one chat per agent)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND seq > ? AND (? OR chat_id = '') ORDER BY seq",
                (self.instance_id, int(last_seq), bool(all_chats)),
            ).fetchall()
        return [self._event(r) for r in rows]

    def get_event(self, seq: int) -> Optional[Event]:
        with self._lock:
            row = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND seq = ?",
                (self.instance_id, int(seq))).fetchone()
        return self._event(row) if row else None

    def messages_changed_since(self, rev: int, limit: int, all_chats: bool = False) -> list[Event]:
        """Chat messages added or changed after change number ``rev``, oldest change
        first; at most ``limit`` (callers ask for one more to see if there are too many).
        ``all_chats`` False: main chats and groups only."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND rev > ? "
                "AND event_type = 'chat.message' AND (? OR chat_id = '') ORDER BY rev LIMIT ?",
                (self.instance_id, int(rev), bool(all_chats), int(limit)),
            ).fetchall()
        return [self._event(r) for r in rows]

    def recent_messages(self, per_chat: int, all_chats: bool = False,
                        extra_chats: int = MAIN_CHATS_EACH) -> list[Event]:
        """The newest ``per_chat`` messages of every agent's main chat and every group, in seq order; with
        ``all_chats``, also of each agent's ``extra_chats`` other chats with the newest messages."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM (SELECT *, ROW_NUMBER() OVER "
                "(PARTITION BY profile_id, chat_id ORDER BY seq DESC) AS n FROM events "
                "WHERE instance_id = ? AND event_type = 'chat.message' AND (chat_id = '' OR (? AND "
                "(profile_id, chat_id) IN (SELECT profile_id, chat_id FROM (SELECT profile_id, chat_id, "
                "ROW_NUMBER() OVER (PARTITION BY profile_id ORDER BY MAX(seq) DESC) AS k FROM events "
                "WHERE instance_id = ? AND event_type = 'chat.message' AND chat_id != '' "
                "GROUP BY profile_id, chat_id) WHERE k <= ?)))) "
                "WHERE n <= ? ORDER BY seq",
                (self.instance_id, bool(all_chats), self.instance_id, int(extra_chats), int(per_chat)),
            ).fetchall()
        return [self._event(r) for r in rows]

    def messages_before(self, chat_key: str, before_seq: Optional[int],
                        limit: int) -> tuple[list[Event], bool]:
        """One chat's newest ``limit`` messages older than ``before_seq`` (oldest first),
        and whether there are older ones still."""
        bound = int(before_seq) if before_seq is not None else 2**62
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND profile_id = ? AND chat_id = ? AND seq < ? "
                "AND event_type = 'chat.message' ORDER BY seq DESC LIMIT ?",
                (self.instance_id, *columns(chat_key), bound, int(limit) + 1),
            ).fetchall()
        has_more = len(rows) > limit
        return [self._event(r) for r in reversed(rows[:limit])], has_more

    def update_event_text(self, seq: int, text: str) -> Optional[Event]:
        """Replace a saved chat message's text in place (an agent's later correction).
        It gets a new change number, so phones that were away still receive it."""
        with self._lock:
            row = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND seq = ?",
                (self.instance_id, int(seq))).fetchone()
            if row is None or row["event_type"] != "chat.message":
                return None
            payload = json.loads(row["payload_json"])
            payload["text"] = text
            rev = self._next_rev()
            self._db.execute("UPDATE events SET payload_json = ?, rev = ? WHERE seq = ?",
                             (json.dumps(payload), rev, int(seq)))
            self._db.commit()
        return Event(row["seq"], row["instance_id"], row["profile_id"], row["event_type"],
                     payload, row["created_at"], rev, row["chat_id"] or "")

    def update_event_payload(self, seq: int, payload: dict[str, Any]) -> Optional[Event]:
        """Replace a saved chat message's payload (a card's new status). New change number."""
        with self._lock:
            row = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND seq = ?",
                (self.instance_id, int(seq))).fetchone()
            if row is None or row["event_type"] != "chat.message":
                return None
            rev = self._next_rev()
            self._db.execute("UPDATE events SET payload_json = ?, rev = ? WHERE seq = ?",
                             (json.dumps(payload), rev, int(seq)))
            self._db.commit()
        return Event(row["seq"], row["instance_id"], row["profile_id"], row["event_type"],
                     payload, row["created_at"], rev, row["chat_id"] or "")

    def pending_cards(self) -> list[Event]:
        """Approval and question cards still marked pending (docs/prompts.md)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND event_type = 'chat.message' "
                "AND json_extract(payload_json, '$.card.status') = 'pending' ORDER BY seq",
                (self.instance_id,)).fetchall()
        return [self._event(r) for r in rows]

    def working_helper_cards(self) -> list[Event]:
        """Delegated cards still open (docs/delegation.md)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND event_type = 'chat.message' "
                "AND json_extract(payload_json, '$.delegation.status') = 'working' ORDER BY seq",
                (self.instance_id,)).fetchall()
        return [self._event(r) for r in rows]

    def unspoken_replies(self) -> list[Event]:
        """Voice replies still waiting for their sound (docs/voice.md)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND event_type = 'chat.message' "
                "AND json_extract(payload_json, '$.voicing') IS NOT NULL "
                "AND json_type(payload_json, '$.spoken') IS NULL "
                "AND json_extract(payload_json, '$.voice_problem') IS NULL ORDER BY seq",
                (self.instance_id,)).fetchall()
        return [self._event(r) for r in rows]

    def chat_messages(self) -> list[Event]:
        """Every saved chat message, in order (for re-tagging Hermes' notices; status_updates.py)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND event_type = 'chat.message' ORDER BY seq",
                (self.instance_id,)).fetchall()
        return [self._event(r) for r in rows]

    def replace_payloads(self, payloads: dict[int, dict[str, Any]]) -> None:
        """Replace several chat messages' payloads at once, each with a new change number, so
        phones that already hold them receive them again."""
        if not payloads:
            return
        with self._lock:
            for seq, payload in sorted(payloads.items()):
                self._db.execute(
                    "UPDATE events SET payload_json = ?, rev = ? WHERE instance_id = ? AND seq = ? "
                    "AND event_type = 'chat.message'",
                    (json.dumps(payload), self._next_rev(), self.instance_id, int(seq)))
            self._db.commit()

    def get_meta(self, key: str) -> Optional[str]:
        with self._lock:
            return self._meta_get(key)

    def set_meta(self, key: str, value: str) -> None:
        with self._lock:
            self._meta_set(key, value)
            self._db.commit()

    def events_for_profile(self, profile_id: str) -> list[Event]:
        """One agent's events in order, of all its chats (a chat key counts as its agent)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND profile_id = ? ORDER BY seq",
                (self.instance_id, agent_of(profile_id))).fetchall()
        return [self._event(r) for r in rows]

    def events_for_chat(self, chat_key: str) -> list[Event]:
        """One chat's events in order."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND profile_id = ? AND chat_id = ? ORDER BY seq",
                (self.instance_id, *columns(chat_key))).fetchall()
        return [self._event(r) for r in rows]

    def delete_session_events(self, profile_id: str, session_id: str) -> int:
        """Removes Lekora's saved messages of one deleted Hermes conversation (those tagged with it;
        a copy was written first). Returns how many."""
        with self._lock:
            cur = self._db.execute(
                "DELETE FROM events WHERE instance_id = ? AND profile_id = ? "
                "AND json_extract(payload_json, '$.session') = ?",
                (self.instance_id, agent_of(profile_id), session_id))
            self._db.commit()
            return cur.rowcount

    def remove_messages(self, seqs: list[int]) -> int:
        """Removes saved chat messages (ones that shouldn't have been added; back the store up first).
        Phones that may hold them start again from the recent ones when they next connect. Returns how many."""
        with self._lock:
            removed = 0
            for seq in seqs:
                removed += self._db.execute(
                    "DELETE FROM events WHERE instance_id = ? AND seq = ? AND event_type = 'chat.message'",
                    (self.instance_id, int(seq))).rowcount
            if removed:
                self._meta_set("removed_at_rev", str(self._next_rev()))
            self._db.commit()
            return removed

    def removed_at_rev(self) -> int:
        """The change number of the last removal: a phone behind it may still show a removed message."""
        with self._lock:
            return int(self._meta_get("removed_at_rev") or 0)

    # ---- app settings (docs/voice.md) ------------------------------------------

    def get_app_setting(self, profile_id: str, key: str) -> Any:
        with self._lock:
            row = self._db.execute(
                "SELECT value_json FROM app_settings WHERE instance_id = ? AND profile_id = ? AND key = ?",
                (self.instance_id, profile_id, key)).fetchone()
        return json.loads(row["value_json"]) if row else None

    def set_app_setting(self, profile_id: str, key: str, value: Any) -> None:
        with self._lock:
            # No time on Private's row: it would say when Private was last opened (docs/private.md).
            at = None if profile_id == "_private" else _iso(self._clock())
            self._db.execute(
                "INSERT INTO app_settings (instance_id, profile_id, key, value_json, updated_at) VALUES (?,?,?,?,?)"
                " ON CONFLICT (instance_id, profile_id, key) DO UPDATE SET value_json = excluded.value_json,"
                " updated_at = excluded.updated_at",
                (self.instance_id, profile_id, key, json.dumps(value), at))
            self._db.commit()

    def pin_storage(self) -> "_PinStorage":
        """Where the private PIN's wrong-try count, wait and reset grants are kept (private_pin.py). Never
        the PIN or anything made from it."""
        return _PinStorage(self)

    def delete_app_settings(self, profile_id: str) -> None:
        """An agent's, and its chats'."""
        with self._lock:
            self._delete_by_chat_key("app_settings", profile_id)
            self._db.commit()

    def _delete_by_chat_key(self, table: str, profile_id: str) -> None:
        """Rows of a table keyed by chat key in ``profile_id``: the agent's and each of its chats'."""
        prefix = profile_id + CHAT_MARK
        self._db.execute(f"DELETE FROM {table} WHERE instance_id = ? AND (profile_id = ? OR substr(profile_id, 1, ?) = ?)",
                         (self.instance_id, profile_id, len(prefix), prefix))

    # ---- files (docs/files.md) ----------------------------------------------

    def now(self) -> datetime:
        return self._clock()

    def add_file(self, file_id: str, profile_id: str, name: str, mime: str, size: int,
                 origin: str, status: str, received: int = 0) -> None:
        with self._lock:
            self._db.execute(
                "INSERT INTO files (file_id, instance_id, profile_id, name, mime, size, received, origin, status, created_at)"
                " VALUES (?,?,?,?,?,?,?,?,?,?)",
                (file_id, self.instance_id, profile_id, name, mime, size, received, origin, status, _iso(self._clock())))
            self._db.commit()

    def get_file(self, file_id: str) -> Optional[dict]:
        with self._lock:
            row = self._db.execute(
                "SELECT * FROM files WHERE file_id = ? AND instance_id = ?", (file_id, self.instance_id)).fetchone()
        return dict(row) if row else None

    def update_file(self, file_id: str, **fields: Any) -> None:
        keys = [k for k in fields if k in ("received", "status", "size")]
        if not keys:
            return
        with self._lock:
            self._db.execute(
                f"UPDATE files SET {', '.join(k + ' = ?' for k in keys)} WHERE file_id = ? AND instance_id = ?",
                (*[fields[k] for k in keys], file_id, self.instance_id))
            self._db.commit()

    def files_usage(self) -> dict:
        with self._lock:
            row = self._db.execute(
                "SELECT COUNT(*) AS n, COALESCE(SUM(size), 0) AS bytes FROM files"
                " WHERE instance_id = ? AND status = 'ready'", (self.instance_id,)).fetchone()
        return {"bytes": int(row["bytes"]), "count": int(row["n"])}

    def stale_uploads(self, older_than: datetime) -> list[dict]:
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM files WHERE instance_id = ? AND status = 'uploading' AND created_at < ?",
                (self.instance_id, _iso(older_than))).fetchall()
        return [dict(r) for r in rows]

    def delete_files(self, file_ids: list[str]) -> None:
        with self._lock:
            self._db.executemany("DELETE FROM files WHERE file_id = ? AND instance_id = ?",
                                 [(f, self.instance_id) for f in file_ids])
            self._db.commit()

    def files_still_named(self, profile_id: str) -> list[dict]:
        """This agent's files that another agent's (or a group's) message still carries."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM files WHERE instance_id = ? AND profile_id = ? AND file_id IN ("
                " SELECT json_extract(f.value, '$.file_id') FROM events, json_each(events.payload_json, '$.files') AS f"
                " WHERE events.instance_id = ? AND events.profile_id != ? AND events.event_type = 'chat.message'"
                " UNION SELECT json_extract(f.value, '$.file_id') FROM events,"
                " json_each(events.payload_json, '$.spoken') AS f"
                " WHERE events.instance_id = ? AND events.profile_id != ? AND events.event_type = 'chat.message')",
                (self.instance_id, profile_id) * 3).fetchall()
        return [dict(r) for r in rows]

    def move_file(self, file_id: str, profile_id: str) -> None:
        with self._lock:
            self._db.execute("UPDATE files SET profile_id = ? WHERE file_id = ? AND instance_id = ?",
                             (profile_id, file_id, self.instance_id))
            self._db.commit()

    def delete_profile_files(self, profile_id: str) -> None:
        with self._lock:
            self._db.execute("DELETE FROM files WHERE instance_id = ? AND profile_id = ?",
                             (self.instance_id, profile_id))
            self._db.commit()

    def delete_profile_events(self, profile_id: str) -> int:
        """Remove a deleted agent's events, chats and read markers, so a new agent with the same
        name starts clean."""
        with self._lock:
            cur = self._db.execute(
                "DELETE FROM events WHERE instance_id = ? AND profile_id = ?",
                (self.instance_id, profile_id),
            )
            self._delete_by_chat_key("read_markers", profile_id)
            self._delete_by_chat_key("app_settings", profile_id)
            self._db.execute("DELETE FROM chats WHERE instance_id = ? AND profile_id = ?",
                             (self.instance_id, profile_id))
            self._db.execute("DELETE FROM instance_metadata WHERE key = ?", ("chats.tagged." + profile_id,))
            for table in ("artifacts", "artifact_versions", "artifact_page_state", "project_chats", "key_labels"):
                self._db.execute(f"DELETE FROM {table} WHERE instance_id = ? AND profile_id = ?",
                                 (self.instance_id, profile_id))
            # A project is every agent's: one started from this agent stays, as Default's.
            for table in ("projects", "project_tasks", "project_files", "project_files_removed"):
                self._db.execute(f"UPDATE {table} SET profile_id = 'default' WHERE instance_id = ? AND profile_id = ?",
                                 (self.instance_id, profile_id))
            self._db.commit()
            return cur.rowcount

    # ---- names of your own keys (docs/keys.md) ---------------------------------

    def key_labels(self) -> list[dict]:
        """``[{profile_id, name, label, group}]``, the one saved last last."""
        with self._lock:
            rows = self._db.execute(
                "SELECT profile_id, name, label, group_name AS \"group\" FROM key_labels WHERE instance_id = ?"
                " ORDER BY updated_at, rowid",
                (self.instance_id,)).fetchall()
        return [dict(r) for r in rows]

    def put_key_label(self, profile_id: str, name: str, label: str, group: Optional[str] = None) -> None:
        with self._lock:
            self._db.execute(
                "INSERT OR REPLACE INTO key_labels (instance_id, profile_id, name, label, group_name, updated_at)"
                " VALUES (?,?,?,?,?,?)",
                (self.instance_id, profile_id, name, label, group, self._clock().timestamp()))
            self._db.commit()

    def remove_key_label(self, profile_id: str, name: str) -> None:
        with self._lock:
            self._db.execute("DELETE FROM key_labels WHERE instance_id = ? AND profile_id = ? AND name = ?",
                             (self.instance_id, profile_id, name))
            self._db.commit()

    # ---- projects (docs/projects.md) ------------------------------------------

    def list_projects(self) -> list[dict]:
        """Every project, the one changed last first."""
        with self._lock:
            rows = self._db.execute("SELECT * FROM projects WHERE instance_id = ? ORDER BY updated_at DESC, rowid DESC",
                                    (self.instance_id,)).fetchall()
        return [dict(r) for r in rows]

    def get_project(self, project_id: str) -> Optional[dict]:
        with self._lock:
            row = self._db.execute("SELECT * FROM projects WHERE instance_id = ? AND project_id = ?",
                                   (self.instance_id, project_id)).fetchone()
        return dict(row) if row else None

    def add_project(self, project_id: str, profile_id: str, name: str, icon: str, goal: str) -> None:
        now = self._clock().timestamp()
        with self._lock:
            self._db.execute(
                "INSERT INTO projects (project_id, instance_id, profile_id, name, icon, goal, created_at, updated_at)"
                " VALUES (?,?,?,?,?,?,?,?)", (project_id, self.instance_id, profile_id, name, icon, goal, now, now))
            self._db.commit()

    def update_project(self, project_id: str, **fields: Any) -> None:
        """``name``, ``icon``, ``goal``; with none, only that it changed now."""
        keys = [k for k in ("name", "icon", "goal") if k in fields]
        with self._lock:
            self._db.execute(
                f"UPDATE projects SET {''.join(k + ' = ?, ' for k in keys)}updated_at = ?"
                " WHERE instance_id = ? AND project_id = ?",
                (*[fields[k] for k in keys], self._clock().timestamp(), self.instance_id, project_id))
            self._db.commit()

    def delete_project(self, project_id: str) -> None:
        """Only the grouping: chats, tasks and files stay."""
        with self._lock:
            for table in ("projects", "project_chats", "project_tasks", "project_files", "project_files_removed"):
                self._db.execute(f"DELETE FROM {table} WHERE instance_id = ? AND project_id = ?",
                                 (self.instance_id, project_id))
            self._db.commit()

    def project_chats(self, profile_id: Optional[str] = None) -> list[dict]:
        """``[{profile_id, session_id, project_id, earlier, added_at}]``, of one agent or all."""
        with self._lock:
            rows = self._db.execute(
                "SELECT profile_id, session_id, project_id, earlier_json, added_at FROM project_chats"
                " WHERE instance_id = ? AND (? IS NULL OR profile_id = ?) ORDER BY added_at, rowid",
                (self.instance_id, profile_id, profile_id)).fetchall()
        return [{"profile_id": r["profile_id"], "session_id": r["session_id"], "project_id": r["project_id"],
                 "earlier": json.loads(r["earlier_json"]), "added_at": r["added_at"]} for r in rows]

    def put_project_chat(self, profile_id: str, session_id: str, project_id: str, earlier: list[str],
                         added_at: Optional[float] = None, replaces: Optional[str] = None) -> None:
        """Saves a chat in a project; ``replaces``: the id it was saved under until now."""
        with self._lock:
            if replaces:
                self._db.execute(
                    "DELETE FROM project_chats WHERE instance_id = ? AND profile_id = ? AND session_id = ?",
                    (self.instance_id, profile_id, replaces))
            self._db.execute(
                "INSERT OR REPLACE INTO project_chats (instance_id, profile_id, session_id, project_id, earlier_json,"
                " added_at) VALUES (?,?,?,?,?,?)",
                (self.instance_id, profile_id, session_id, project_id, json.dumps(earlier),
                 self._clock().timestamp() if added_at is None else added_at))
            self._db.commit()

    def remove_project_chat(self, profile_id: str, session_id: str) -> None:
        with self._lock:
            self._db.execute("DELETE FROM project_chats WHERE instance_id = ? AND profile_id = ? AND session_id = ?",
                             (self.instance_id, profile_id, session_id))
            self._db.commit()

    def project_tasks(self) -> list[dict]:
        """``[{project_id, board, task_id, added_at}]``: the Board tasks added by hand."""
        with self._lock:
            rows = self._db.execute(
                "SELECT project_id, board, task_id, added_at FROM project_tasks WHERE instance_id = ?"
                " ORDER BY added_at, rowid", (self.instance_id,)).fetchall()
        return [dict(r) for r in rows]

    def add_project_task(self, profile_id: str, project_id: str, board: str, task_id: str) -> None:
        with self._lock:
            self._db.execute(
                "INSERT OR IGNORE INTO project_tasks (instance_id, profile_id, project_id, board, task_id, added_at)"
                " VALUES (?,?,?,?,?,?)",
                (self.instance_id, profile_id, project_id, board, task_id, self._clock().timestamp()))
            self._db.commit()

    def remove_project_task(self, project_id: str, board: str, task_id: str) -> bool:
        with self._lock:
            cur = self._db.execute(
                "DELETE FROM project_tasks WHERE instance_id = ? AND project_id = ? AND board = ? AND task_id = ?",
                (self.instance_id, project_id, board, task_id))
            self._db.commit()
            return cur.rowcount > 0

    def project_files(self, project_id: Optional[str] = None) -> list[dict]:
        """``[{project_id, file_id, added_at}]``: the files the user added, of one project or all,
        newest first."""
        with self._lock:
            rows = self._db.execute(
                "SELECT project_id, file_id, added_at FROM project_files WHERE instance_id = ?"
                " AND (? IS NULL OR project_id = ?) ORDER BY added_at DESC, rowid DESC",
                (self.instance_id, project_id, project_id)).fetchall()
        return [dict(r) for r in rows]

    def add_project_file(self, profile_id: str, project_id: str, file_id: str) -> None:
        with self._lock:
            self._db.execute(
                "INSERT OR IGNORE INTO project_files (instance_id, profile_id, project_id, file_id, added_at)"
                " VALUES (?,?,?,?,?)",
                (self.instance_id, profile_id, project_id, file_id, self._clock().timestamp()))
            self._db.execute(
                "DELETE FROM project_files_removed WHERE instance_id = ? AND project_id = ? AND file_id = ?",
                (self.instance_id, project_id, file_id))
            self._db.commit()

    def removed_project_files(self) -> set[tuple[str, str]]:
        """``{(project_id, file_id)}``: the files taken off a project and not added again."""
        with self._lock:
            rows = self._db.execute("SELECT project_id, file_id FROM project_files_removed WHERE instance_id = ?",
                                    (self.instance_id,)).fetchall()
        return {(r["project_id"], r["file_id"]) for r in rows}

    def remove_project_file(self, project_id: str, file_id: str) -> bool:
        with self._lock:
            cur = self._db.execute(
                "DELETE FROM project_files WHERE instance_id = ? AND project_id = ? AND file_id = ?",
                (self.instance_id, project_id, file_id))
            if cur.rowcount > 0:
                self._db.execute(
                    "INSERT OR REPLACE INTO project_files_removed (instance_id, profile_id, project_id, file_id,"
                    " removed_at) SELECT instance_id, profile_id, project_id, ?, ? FROM projects"
                    " WHERE instance_id = ? AND project_id = ?",
                    (file_id, self._clock().timestamp(), self.instance_id, project_id))
            self._db.commit()
            return cur.rowcount > 0

    def file_messages(self, file_id: str) -> list[dict]:
        """``[{profile_id, created_at, session}]``: the messages this file was sent with (voice notes
        aside)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT profile_id, created_at, json_extract(payload_json, '$.session') AS session FROM events"
                " WHERE instance_id = ? AND event_type = 'chat.message' AND instr(payload_json, ?) > 0"
                " AND json_extract(payload_json, '$.voice') IS NULL AND EXISTS (SELECT 1 FROM"
                " json_each(events.payload_json, '$.files') AS f WHERE json_extract(f.value, '$.file_id') = ?)",
                (self.instance_id, file_id, file_id)).fetchall()
        return [dict(r) for r in rows]

    def is_project_file(self, file_id: str) -> bool:
        """Whether the user added this file to any project."""
        with self._lock:
            return self._db.execute("SELECT 1 FROM project_files WHERE instance_id = ? AND file_id = ? LIMIT 1",
                                    (self.instance_id, file_id)).fetchone() is not None

    def project_artifact_cards(self, profile_id: str, sessions: list[str]) -> list[dict]:
        """``[{seq, created_at, artifact_id, session}]``: this agent's artifact cards that belong to one
        of ``sessions`` or to none saved (older ones, placed by time), oldest first. Only cards of the
        agent's own work there: the user's edits and changes made outside its tools land in whatever chat
        it is on, so they don't count."""
        marks = ",".join("?" for _ in sessions)
        with self._lock:
            rows = self._db.execute(
                "SELECT seq, created_at, json_extract(payload_json, '$.artifact.artifact_id') AS artifact_id,"
                " json_extract(payload_json, '$.session') AS session"
                " FROM events WHERE instance_id = ? AND profile_id = ? AND event_type = 'chat.message'"
                " AND json_extract(payload_json, '$.artifact.artifact_id') IS NOT NULL"
                " AND COALESCE(json_extract(payload_json, '$.artifact.action'), '') != 'edited'"
                " AND json_extract(payload_json, '$.artifact.outside') IS NULL"
                " AND (json_extract(payload_json, '$.session') IS NULL"
                f" OR json_extract(payload_json, '$.session') IN ({marks})) ORDER BY seq",
                (self.instance_id, profile_id, *sessions)).fetchall()
        return [dict(r) for r in rows]

    def project_events(self, profile_id: str, sessions: list[str]) -> list[Event]:
        """This agent's messages that carry files, a hand-off or a waiting card, and belong to one of
        ``sessions`` or to none saved (older ones, placed by time)."""
        marks = ",".join("?" for _ in sessions)
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND profile_id = ? AND event_type = 'chat.message'"
                " AND (json_extract(payload_json, '$.files') IS NOT NULL"
                " OR json_extract(payload_json, '$.delegation') IS NOT NULL"
                " OR json_extract(payload_json, '$.card.status') = 'pending')"
                " AND (json_extract(payload_json, '$.session') IS NULL"
                f" OR json_extract(payload_json, '$.session') IN ({marks})) ORDER BY seq",
                (self.instance_id, profile_id, *sessions)).fetchall()
        return [self._event(r) for r in rows]

    # ---- group chats (docs/group-chats.md) ------------------------------------

    @staticmethod
    def _group(row) -> dict:
        return {"group_id": row["group_id"], "name": row["name"], "members": json.loads(row["members_json"]),
                "seen": json.loads(row["seen_json"] or "{}"), "created_at": row["created_at"]}

    def list_groups(self) -> list[dict]:
        with self._lock:
            rows = self._db.execute("SELECT * FROM groups WHERE instance_id = ? ORDER BY created_at, group_id",
                                    (self.instance_id,)).fetchall()
        return [self._group(r) for r in rows]

    def get_group(self, group_id: str) -> Optional[dict]:
        with self._lock:
            row = self._db.execute("SELECT * FROM groups WHERE instance_id = ? AND group_id = ?",
                                   (self.instance_id, group_id)).fetchone()
        return self._group(row) if row else None

    def add_group(self, group_id: str, name: str, members: list[str]) -> None:
        now = _iso(self._clock())
        with self._lock:
            self._db.execute("INSERT INTO groups (group_id, instance_id, name, members_json, created_at, updated_at) "
                             "VALUES (?, ?, ?, ?, ?, ?)", (group_id, self.instance_id, name, json.dumps(members), now, now))
            self._db.commit()

    def update_group(self, group_id: str, *, name: Optional[str] = None, members: Optional[list[str]] = None,
                     seen: Optional[dict] = None) -> None:
        sets, args = ["updated_at = ?"], [_iso(self._clock())]
        for column, value in (("name", name), ("members_json", None if members is None else json.dumps(members)),
                              ("seen_json", None if seen is None else json.dumps(seen))):
            if value is not None:
                sets.append(f"{column} = ?")
                args.append(value)
        with self._lock:
            self._db.execute(f"UPDATE groups SET {', '.join(sets)} WHERE instance_id = ? AND group_id = ?",
                             (*args, self.instance_id, group_id))
            self._db.commit()

    def delete_group(self, group_id: str, chat_key: str) -> None:
        """The group and its saved messages."""
        with self._lock:
            self._db.execute("DELETE FROM groups WHERE instance_id = ? AND group_id = ?", (self.instance_id, group_id))
            self._db.execute("DELETE FROM events WHERE instance_id = ? AND profile_id = ?", (self.instance_id, chat_key))
            self._db.execute("DELETE FROM read_markers WHERE instance_id = ? AND profile_id = ?",
                             (self.instance_id, chat_key))
            self._db.execute("DELETE FROM app_settings WHERE instance_id = ? AND profile_id = ?",
                             (self.instance_id, chat_key))
            self._db.commit()

    def messages_after(self, chat_key: str, after_seq: int, limit: int) -> list[Event]:
        """A chat's newest ``limit`` messages after ``after_seq``, oldest first."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM (SELECT * FROM events WHERE instance_id = ? AND profile_id = ? AND chat_id = ? "
                "AND event_type = 'chat.message' AND seq > ? ORDER BY seq DESC LIMIT ?) ORDER BY seq",
                (self.instance_id, *columns(chat_key), int(after_seq), int(limit))).fetchall()
        return [self._event(r) for r in rows]

    # ---- several chats per agent (docs/multiple-chats.md) -----------------------

    @staticmethod
    def _chat_row(row: sqlite3.Row) -> dict:
        return {"key": from_columns(row["profile_id"], row["chat_id"]), "profile_id": row["profile_id"],
                "chat_id": row["chat_id"], "session_id": row["session_id"],
                "pending_project_id": row["pending_project_id"], "last_at": row["last_at"]}

    def get_chat(self, chat_key: str) -> Optional[dict]:
        """``{key, profile_id, chat_id, session_id, pending_project_id, last_at}``."""
        with self._lock:
            row = self._db.execute(
                "SELECT * FROM chats WHERE instance_id = ? AND profile_id = ? AND chat_id = ?",
                (self.instance_id, *columns(chat_key))).fetchone()
        return self._chat_row(row) if row else None

    def list_chats(self, profile_id: Optional[str] = None, limit: Optional[int] = None) -> list[dict]:
        """One agent's chats or every agent's, the one used last first."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM chats WHERE instance_id = ? AND (? IS NULL OR profile_id = ?)"
                " ORDER BY last_at DESC, rowid DESC LIMIT ?",
                (self.instance_id, profile_id, profile_id, -1 if limit is None else int(limit))).fetchall()
        return [self._chat_row(r) for r in rows]

    def put_chat(self, chat_key: str, session_id: Any = _KEEP, pending_project_id: Any = _KEEP,
                 last_at: Optional[float] = None) -> None:
        """Makes the chat or changes what's given (None clears). A conversation given to it is taken from any
        other chat of the agent. ``last_at`` only goes forward."""
        with self._lock:
            self._put_chat(chat_key, session_id, pending_project_id, last_at)
            self._db.commit()

    def _put_chat(self, chat_key: str, session_id: Any = _KEEP, pending_project_id: Any = _KEEP,
                  last_at: Optional[float] = None) -> None:
        profile_id, chat_id = columns(chat_key)
        where = (self.instance_id, profile_id, chat_id)
        self._db.execute("INSERT OR IGNORE INTO chats (instance_id, profile_id, chat_id) VALUES (?,?,?)", where)
        sets, args = ["last_at = MAX(last_at, ?)"], [last_at or 0]
        if session_id is not _KEEP:
            sets.append("session_id = ?")
            args.append(session_id)
            if session_id:
                self._db.execute(
                    "UPDATE chats SET session_id = NULL WHERE instance_id = ? AND profile_id = ? AND chat_id != ?"
                    " AND session_id = ?", (*where, session_id))
        if pending_project_id is not _KEEP:
            sets.append("pending_project_id = ?")
            args.append(pending_project_id)
        self._db.execute(f"UPDATE chats SET {', '.join(sets)} WHERE instance_id = ? AND profile_id = ?"
                         " AND chat_id = ?", (*args, *where))

    def delete_chat(self, chat_key: str) -> None:
        """An extra chat's row, read marker and settings (not its messages)."""
        with self._lock:
            self._db.execute("DELETE FROM chats WHERE instance_id = ? AND profile_id = ? AND chat_id = ?",
                             (self.instance_id, *columns(chat_key)))
            for table in ("read_markers", "app_settings"):
                self._db.execute(f"DELETE FROM {table} WHERE instance_id = ? AND profile_id = ?",
                                 (self.instance_id, chat_key))
            self._db.commit()

    def chat_has_messages(self, chat_key: str) -> bool:
        with self._lock:
            return self._db.execute(
                "SELECT 1 FROM events WHERE instance_id = ? AND profile_id = ? AND chat_id = ?"
                " AND event_type = 'chat.message' LIMIT 1", (self.instance_id, *columns(chat_key))).fetchone() is not None

    def move_session(self, chat_key: str, session_ids: list[str]) -> list[Event]:
        """Puts the agent's saved messages of these conversations (every id of one) in this chat. Each moved
        one gets a new change number; returns them, oldest first, to be sent again."""
        ids = [i for i in session_ids if i]
        if not ids:
            return []
        profile_id, chat_id = columns(chat_key)
        marks = ",".join("?" for _ in ids)
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM events WHERE instance_id = ? AND profile_id = ? AND chat_id != ?"
                " AND event_type = 'chat.message'"
                f" AND json_extract(payload_json, '$.session') IN ({marks}) ORDER BY seq",
                (self.instance_id, profile_id, chat_id, *ids)).fetchall()
            moved = []
            for row in rows:
                rev = self._next_rev()
                self._db.execute("UPDATE events SET chat_id = ?, rev = ? WHERE seq = ?", (chat_id, rev, row["seq"]))
                moved.append(Event(row["seq"], row["instance_id"], profile_id, row["event_type"],
                                   json.loads(row["payload_json"]), row["created_at"], rev, chat_id))
            if moved:
                self._put_chat(chat_key, last_at=_seconds(moved[-1].created_at))
            self._db.commit()
        return moved

    def has_untagged(self, profile_id: str) -> bool:
        """Whether any saved message of the agent names no conversation."""
        with self._lock:
            return self._db.execute(
                "SELECT 1 FROM events WHERE instance_id = ? AND profile_id = ? AND event_type = 'chat.message'"
                " AND json_extract(payload_json, '$.session') IS NULL LIMIT 1",
                (self.instance_id, profile_id)).fetchone() is not None

    def tag_untagged(self, profile_id: str, session_at: Callable[[Optional[str]], Optional[str]]) -> int:
        """Writes ``session_at(created_at)`` into each of the agent's messages that name no conversation (None:
        left alone). Change numbers stay: phones are already sent the same conversation. Returns how many."""
        with self._lock:
            rows = self._db.execute(
                "SELECT seq, payload_json, created_at FROM events WHERE instance_id = ? AND profile_id = ?"
                " AND event_type = 'chat.message' AND json_extract(payload_json, '$.session') IS NULL",
                (self.instance_id, profile_id)).fetchall()
            count = 0
            try:
                for row in rows:
                    session = session_at(row["created_at"])
                    if not session:
                        continue
                    self._db.execute("UPDATE events SET payload_json = ? WHERE seq = ?",
                                     (json.dumps({**json.loads(row["payload_json"]), "session": session}), row["seq"]))
                    count += 1
                self._db.commit()
            except Exception:
                self._db.rollback()
                raise
        return count

    # ---- artifacts (docs/artifacts.md) ----------------------------------------

    def add_artifact(self, artifact_id: str, profile_id: str, title: str, kind: str,
                     language: Optional[str], content: str, author: str, note: Optional[str] = None) -> None:
        now = _iso(self._clock())
        with self._lock:
            self._db.execute(
                "INSERT INTO artifacts (artifact_id, instance_id, profile_id, title, kind, language, version,"
                " created_at, updated_at, announced) VALUES (?,?,?,?,?,?,1,?,?,0)",
                (artifact_id, self.instance_id, profile_id, title, kind, language, now, now))
            self._db.execute(
                "INSERT INTO artifact_versions (artifact_id, instance_id, profile_id, version, content, author,"
                " note, created_at) VALUES (?,?,?,1,?,?,?,?)",
                (artifact_id, self.instance_id, profile_id, content, author, note, now))
            self._db.commit()

    def add_artifact_version(self, artifact_id: str, content: str, author: str, note: Optional[str] = None,
                             title: Optional[str] = None, base: Optional[int] = None) -> int:
        """A new version (returns its number). ``base``: the version the change was made from;
        a later one saved meanwhile raises ValueError (nothing is overwritten)."""
        now = _iso(self._clock())
        with self._lock:
            row = self._db.execute("SELECT * FROM artifacts WHERE artifact_id = ? AND instance_id = ?",
                                   (artifact_id, self.instance_id)).fetchone()
            if row is None:
                raise KeyError(artifact_id)
            if base is not None and base != row["version"]:
                raise ValueError(row["version"])
            version = row["version"] + 1
            self._db.execute(
                "INSERT INTO artifact_versions (artifact_id, instance_id, profile_id, version, content, author,"
                " note, created_at) VALUES (?,?,?,?,?,?,?,?)",
                (artifact_id, self.instance_id, row["profile_id"], version, content, author, note, now))
            self._db.execute("UPDATE artifacts SET version = ?, updated_at = ?, title = ? WHERE artifact_id = ?",
                             (version, now, title or row["title"], artifact_id))
            self._db.commit()
        return version

    # ---- MCP servers (docs/mcp.md) -------------------------------------------------

    def mcp_origin(self, name: str) -> Optional[dict]:
        with self._lock:
            row = self._db.execute("SELECT info_json FROM mcp_origins WHERE instance_id = ? AND profile_id = '*' AND name = ?",
                                   (self.instance_id, name)).fetchone()
        try:
            return json.loads(row["info_json"]) if row else None
        except ValueError:
            return None

    def set_mcp_origin(self, name: str, info: Optional[dict]) -> None:
        with self._lock:
            if info is None:
                self._db.execute("DELETE FROM mcp_origins WHERE instance_id = ? AND profile_id = '*' AND name = ?",
                                 (self.instance_id, name))
            else:
                self._db.execute(
                    "INSERT INTO mcp_origins (instance_id, profile_id, name, info_json, updated_at) VALUES (?,'*',?,?,?)"
                    " ON CONFLICT(instance_id, profile_id, name) DO UPDATE SET info_json = excluded.info_json,"
                    " updated_at = excluded.updated_at",
                    (self.instance_id, name, json.dumps(info), _iso(self._clock())))
            self._db.commit()

    def artifact_page_state(self, artifact_id: str) -> dict:
        with self._lock:
            row = self._db.execute("SELECT state_json FROM artifact_page_state WHERE artifact_id = ? AND instance_id = ?",
                                   (artifact_id, self.instance_id)).fetchone()
        try:
            return json.loads(row["state_json"]) if row else {}
        except ValueError:
            return {}

    def set_artifact_page_state(self, artifact_id: str, profile_id: str, state: dict) -> None:
        with self._lock:
            if state:
                self._db.execute(
                    "INSERT INTO artifact_page_state (artifact_id, instance_id, profile_id, state_json, updated_at)"
                    " VALUES (?,?,?,?,?) ON CONFLICT(artifact_id) DO UPDATE SET state_json = excluded.state_json,"
                    " updated_at = excluded.updated_at",
                    (artifact_id, self.instance_id, profile_id, json.dumps(state), _iso(self._clock())))
            else:
                self._db.execute("DELETE FROM artifact_page_state WHERE artifact_id = ? AND instance_id = ?",
                                 (artifact_id, self.instance_id))
            self._db.commit()

    def get_artifact(self, artifact_id: str) -> Optional[dict]:
        with self._lock:
            row = self._db.execute("SELECT * FROM artifacts WHERE artifact_id = ? AND instance_id = ?",
                                   (artifact_id, self.instance_id)).fetchone()
        return dict(row) if row else None

    def artifact_version(self, artifact_id: str, version: Optional[int] = None) -> Optional[dict]:
        with self._lock:
            if version is None:
                row = self._db.execute(
                    "SELECT * FROM artifact_versions WHERE artifact_id = ? AND instance_id = ?"
                    " ORDER BY version DESC LIMIT 1", (artifact_id, self.instance_id)).fetchone()
            else:
                row = self._db.execute(
                    "SELECT * FROM artifact_versions WHERE artifact_id = ? AND instance_id = ? AND version = ?",
                    (artifact_id, self.instance_id, version)).fetchone()
        return dict(row) if row else None

    def artifact_history(self, artifact_id: str) -> list[dict]:
        """Every version, newest first (without the content)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT version, author, note, created_at, length(content) AS size FROM artifact_versions"
                " WHERE artifact_id = ? AND instance_id = ? ORDER BY version DESC",
                (artifact_id, self.instance_id)).fetchall()
        return [dict(r) for r in rows]

    def list_artifacts(self, profile_id: str) -> list[dict]:
        """An agent's artifacts, most recently changed first."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM artifacts WHERE instance_id = ? AND profile_id = ? ORDER BY updated_at DESC, rowid DESC",
                (self.instance_id, profile_id)).fetchall()
        return [dict(r) for r in rows]

    def set_announced(self, artifact_id: str, version: int) -> None:
        with self._lock:
            self._db.execute("UPDATE artifacts SET announced = ? WHERE artifact_id = ? AND instance_id = ?",
                             (version, artifact_id, self.instance_id))
            self._db.commit()

    def unannounced_artifacts(self) -> list[dict]:
        """Artifacts with a newer version than their last card (changed some other way)."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM artifacts WHERE instance_id = ? AND (announced IS NULL OR version > announced)",
                (self.instance_id,)).fetchall()
        return [dict(r) for r in rows]

    def artifacts_export(self, profile_id: str) -> list[dict]:
        """Everything about an agent's artifacts, every version (for the backup when it's deleted)."""
        out = []
        for artifact in self.list_artifacts(profile_id):
            with self._lock:
                versions = self._db.execute(
                    "SELECT version, content, author, note, created_at FROM artifact_versions"
                    " WHERE artifact_id = ? AND instance_id = ? ORDER BY version",
                    (artifact["artifact_id"], self.instance_id)).fetchall()
            out.append({**artifact, "versions": [dict(v) for v in versions]})
        return out

    # ---- read markers --------------------------------------------------------

    def read_marker(self, profile_id: str) -> int:
        """Highest seq read in this chat (a chat key; any of the user's phones)."""
        with self._lock:
            row = self._db.execute(
                "SELECT last_read_seq FROM read_markers WHERE instance_id = ? AND profile_id = ?",
                (self.instance_id, profile_id)).fetchone()
            if row is not None:
                return int(row["last_read_seq"])
            return int(self._meta_get("read_baseline") or 0)

    def mark_read(self, profile_id: str, seq: int) -> bool:
        """Move the marker forward to ``seq``; never backwards. True if it moved."""
        seq = min(int(seq), self.current_seq())
        with self._lock:
            if seq <= self.read_marker(profile_id):
                return False
            self._db.execute(
                "INSERT INTO read_markers (instance_id, profile_id, last_read_seq, updated_at) "
                "VALUES (?,?,?,?) ON CONFLICT(instance_id, profile_id) DO UPDATE SET "
                "last_read_seq = excluded.last_read_seq, updated_at = excluded.updated_at",
                (self.instance_id, profile_id, seq, _iso(self._clock())))
            self._db.commit()
            return True
