"""Where private chats' messages, files and documents are kept (docs/designs/next/private-memory.md).

Nothing about a private chat goes into Hermes' database or ``lekora-files``. It is kept in one folder, in
``history.db``. **Writing needs no PIN; reading does:**

- ``create(pin, phone_key)`` makes a key pair (X25519). The public half is stored as it is, so records, files
  and job or call results can be added while every phone is locked. The private half is stored sealed with a
  key that takes **both** the PIN (through scrypt) and the phone key; ``unlock`` opens it into a session held
  only in memory.
- The **phone key** is 32 random bytes the user's iPhones keep. It is never written here, only a check of it
  (which says nothing about the PIN), so a copy of the files can't be used to guess the PIN.
- Each record is sealed to the public key, with AES-256-GCM. Chat ids, agent names, file names, roles, kinds,
  times and content are all inside; rows are found by a keyed hash. Only ``instance_id`` is readable. Which
  agent a record belongs to doesn't show: every one is tagged alike.
- A forgotten PIN or a lost phone key means the words are gone. There is no other key; ``start_over()``
  throws them away.
- **Changing the PIN does not change the key the records are sealed to**, and re-encrypts no record. Someone
  who kept a copy of the file and knows the old PIN and the phone key can still open everything, also what
  is written after the change. Only ``start_over()`` makes a new key.

**Limits.** A PIN is 6 digits: whoever holds both a copy of the file and the phone key can try all million
(scrypt makes that hours to days, not impossible). Both pass through this computer's memory while Private is
used. The keyed hash's key is stored plain, so a guessed chat or file id can be confirmed (chat and file ids
are random). Sizes, counts and file times show. Records are sealed, not signed: whoever can write the file
can add ones of their own, so nothing read from here is proof the owner asked for it. Wrong tries are **not**
counted here: ask ``PrivatePin`` first.

Encryption is ``cryptography``, which Hermes ships (tls.py uses it too). Without it nothing is kept: this
never falls back to writing in the clear.

Nothing damaged is ever replaced. A missing or damaged key, a missing or unreadable database, or a sealed
part that won't open raises ``PrivateHistoryError``; what still can be read comes with the error
(``readable``). Only ``create`` makes a history. Nothing here logs, and no error carries content or a PIN.

The methods block (SQLite, scrypt) and are safe to call from threads and from more than one process. The
folder must be outside the plugin's own, so that updating the plugin leaves it alone.
"""

from __future__ import annotations

import contextlib
import hashlib
import hmac
import io
import json
import os
import re
import secrets
import sqlite3
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, BinaryIO, Callable, Iterator, Optional, Union

FORMAT = b"1"
KINDS = ("message", "card", "action", "result")
CHUNK_BYTES = 384 * 1024   # as files.py sends them, so reading one piece opens one or two sealed parts
_SCRYPT = {"n": 2 ** 17, "r": 8, "p": 1}   # 128 MB and most of a second for every try at the PIN
_NONCE_BYTES = 12
_POINT_BYTES = 32
PHONE_KEY_BYTES = 32
_EVERY_AGENT = "*"         # what every row's profile_tag is made from (older rows: the agent's own name)
NO_PHONE_KEY = ("This iPhone doesn't have the key for your private chats. Turn on iCloud Keychain, or use the "
                "iPhone that made them.")
_BUSY_SECONDS = 30

_SCHEMA = (
    "CREATE TABLE meta (name TEXT PRIMARY KEY, value BLOB NOT NULL)",
    # One key pair per instance, for every agent. ``sum`` tells damage apart from a wrong PIN.
    "CREATE TABLE keys (instance_id TEXT PRIMARY KEY, profile_id TEXT NOT NULL, public BLOB NOT NULL,"
    " salt BLOB NOT NULL, n INTEGER NOT NULL, r INTEGER NOT NULL, p INTEGER NOT NULL, wrapped BLOB NOT NULL,"
    " phone BLOB NOT NULL, sum BLOB NOT NULL)",
    # profile_tag and chat_tag: keyed hashes of profile_id and chat_id, which are themselves sealed.
    "CREATE TABLE messages (seq INTEGER PRIMARY KEY AUTOINCREMENT, instance_id TEXT NOT NULL,"
    " profile_tag BLOB NOT NULL, chat_tag BLOB NOT NULL, body BLOB NOT NULL)",
    "CREATE INDEX messages_chat ON messages (instance_id, chat_tag, seq)",
    "CREATE TABLE files (file_tag BLOB PRIMARY KEY, instance_id TEXT NOT NULL,"
    " profile_tag BLOB NOT NULL, chat_tag BLOB NOT NULL, head BLOB NOT NULL)",
    "CREATE INDEX files_chat ON files (instance_id, chat_tag)",
    "CREATE TABLE chunks (file_tag BLOB NOT NULL, part INTEGER NOT NULL, instance_id TEXT NOT NULL,"
    " profile_tag BLOB NOT NULL, data BLOB NOT NULL, PRIMARY KEY (file_tag, part))",
)


class PrivateHistoryError(Exception):
    """``code``:

    - KEY_MISSING, KEY_DAMAGED, MISSING, DAMAGED, NEWER: the history can't be (fully) used. Nothing was
      changed. ``readable`` holds what could be read and ``damaged`` how many parts couldn't.
    - NOT_SET, PIN_ALREADY_SET, PIN_FORMAT, PIN_WRONG, PHONE_KEY (not this history's phone key), LOCKED: the
      PIN, the phone key or the session.
    - UNKNOWN_FILE, INVALID: the request.
    - NO_CRYPTO, UNAVAILABLE: this computer, now (no encryption library; disk full, busy, not permitted).
    """

    def __init__(self, code: str, reason: str, readable: Any = None, damaged: int = 0) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason
        self.readable, self.damaged = readable, damaged


def _damaged(what: str, readable: Any = None, damaged: int = 1) -> PrivateHistoryError:
    return PrivateHistoryError("DAMAGED", f"Part of the private history is damaged ({what}). "
                                          "Nothing was changed.", readable, damaged)


def _key_missing() -> PrivateHistoryError:
    return PrivateHistoryError("KEY_MISSING", "The private history's key is missing. Nothing was changed.")


def _key_damaged() -> PrivateHistoryError:
    return PrivateHistoryError("KEY_DAMAGED", "The private history's key is damaged. Nothing was changed.")


def _locked_error() -> PrivateHistoryError:
    return PrivateHistoryError("LOCKED", "Enter the private PIN again.")


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


class _Crypto:
    """The parts of ``cryptography`` used here, asked for only when needed."""

    def __init__(self) -> None:
        try:
            from cryptography.hazmat.primitives import hashes, serialization
            from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
            from cryptography.hazmat.primitives.ciphers.aead import AESGCM
            from cryptography.hazmat.primitives.kdf.hkdf import HKDF
            from cryptography.hazmat.primitives.kdf.scrypt import Scrypt
        except ImportError:
            raise PrivateHistoryError("NO_CRYPTO", "Private chats need the 'cryptography' library that comes "
                                                   "with Hermes, and it isn't here.") from None
        self.hashes, self.serialization = hashes, serialization
        self.PrivateKey, self.PublicKey = X25519PrivateKey, X25519PublicKey
        self.AESGCM, self.HKDF, self.Scrypt = AESGCM, HKDF, Scrypt

    def raw_public(self, private: Any) -> bytes:
        return private.public_key().public_bytes(self.serialization.Encoding.Raw, self.serialization.PublicFormat.Raw)

    def raw_private(self, private: Any) -> bytes:
        return private.private_bytes(self.serialization.Encoding.Raw, self.serialization.PrivateFormat.Raw,
                                     self.serialization.NoEncryption())

    def encrypt(self, key: bytes, data: bytes, *where: Any) -> bytes:
        """``where``: what the part belongs to, so it can't be moved to another chat, file or place."""
        nonce = secrets.token_bytes(_NONCE_BYTES)
        return nonce + self.AESGCM(key).encrypt(nonce, data, _where(where))

    def decrypt(self, key: bytes, blob: Any, *where: Any) -> Optional[bytes]:
        """None when it doesn't open (changed, cut short, moved, or another key)."""
        try:
            return self.AESGCM(key).decrypt(bytes(blob[:_NONCE_BYTES]), bytes(blob[_NONCE_BYTES:]), _where(where))
        except Exception:   # InvalidTag, or not even bytes of a sensible length
            return None

    def _shared(self, secret: bytes, sender: bytes, to: bytes) -> bytes:
        return self.HKDF(algorithm=self.hashes.SHA256(), length=32, salt=sender + to,
                         info=b"lekora-private/record").derive(secret)

    def seal_record(self, public: bytes, record: dict, *where: Any) -> bytes:
        """With the public key alone: a fresh sender key each time, thrown away here."""
        sender = self.PrivateKey.generate()
        point = self.raw_public(sender)
        key = self._shared(sender.exchange(self.PublicKey.from_public_bytes(public)), point, public)
        return point + self.encrypt(key, json.dumps(record).encode("ascii"), *where)

    def open_record(self, private: Any, public: bytes, blob: Any, *where: Any) -> Optional[dict]:
        try:
            point = bytes(blob[:_POINT_BYTES])
            key = self._shared(private.exchange(self.PublicKey.from_public_bytes(point)), point, public)
        except Exception:
            return None
        data = self.decrypt(key, blob[_POINT_BYTES:], *where)
        return None if data is None else json.loads(data)

    def wrap_key(self, pin: str, phone_key: bytes, salt: bytes, n: int, r: int, p: int) -> bytes:
        """What seals the private key: it takes both the PIN and the phone key."""
        slow = self.Scrypt(salt=salt, length=32, n=n, r=r, p=p).derive(pin.encode("ascii"))
        return self.HKDF(algorithm=self.hashes.SHA256(), length=32, salt=salt,
                         info=b"lekora-private/key").derive(slow + phone_key)


class PrivateSession:
    """What a right PIN gives: the private key, in memory only. ``close()`` to lock."""

    def __init__(self, crypto: _Crypto, private: Any, instance_id: str) -> None:
        self._crypto, self._private = crypto, private
        self.public = crypto.raw_public(private)
        self.instance_id = instance_id

    def close(self) -> None:
        self._private = None

    def __enter__(self) -> "PrivateSession":
        return self

    def __exit__(self, *_exc: Any) -> None:
        self.close()

    def _open(self, blob: Any, *where: Any) -> Optional[dict]:
        private = self._private
        if private is None:
            raise _locked_error()
        return self._crypto.open_record(private, self.public, blob, *where)


def _where(parts: tuple) -> bytes:
    return "\0".join(p.hex() if isinstance(p, bytes) else str(p) for p in parts).encode("utf-8", "surrogatepass")


def _tag(tag_key: bytes, kind: str, value: str) -> bytes:
    return hmac.new(tag_key, f"{kind}\0{value}".encode("utf-8", "surrogatepass"), hashlib.sha256).digest()


def _key_sum(instance_id: str, public: bytes, salt: bytes, n: int, r: int, p: int, wrapped: bytes,
             phone: bytes) -> bytes:
    return hashlib.sha256(_where((instance_id, public, salt, n, r, p, wrapped, phone))).digest()


def _phone_check(phone_key: bytes, salt: bytes) -> bytes:
    """Says whether a phone key is the right one. 256 random bits, so it can't be guessed from this, and the
    PIN isn't in it."""
    return hmac.new(phone_key, b"lekora-private/phone-key\0" + salt, hashlib.sha256).digest()


def check_phone_key_format(phone_key: Any) -> None:
    if not (isinstance(phone_key, bytes) and len(phone_key) == PHONE_KEY_BYTES):
        raise PrivateHistoryError("INVALID", "The phone's private key is missing or damaged.")


def _check_pin(*pins: Any) -> None:
    for pin in pins:
        if not (isinstance(pin, str) and re.fullmatch(r"[0-9]{6}", pin)):
            raise PrivateHistoryError("PIN_FORMAT", "The PIN is 6 digits.")


class PrivateHistory:
    def __init__(self, directory: Union[str, Path], instance_id: str, clock: Callable[[], datetime] = _utc_now) -> None:
        """Touches nothing yet: a damaged history is reported by the first call, not at start-up."""
        self.directory = Path(directory).absolute()
        self.instance_id = str(instance_id)
        self._clock = clock
        self._checked = False
        self._db_path = self.directory / "history.db"
        self._new_path = self.directory / "history.db.new"
        self._made_path = self.directory / "made"   # says there was a history, so losing it is noticed

    # ---- the PIN ------------------------------------------------------------

    def is_set(self) -> bool:
        """Whether there's a PIN here. False makes nothing; a lost or damaged history raises."""
        if not self._exists():
            return False
        with self._session() as (db, _tags):
            return self._key_row(db) is not None

    def create(self, pin: str, phone_key: bytes) -> PrivateSession:
        """The first PIN: makes the history if needed, and a new key pair. Returns it unlocked."""
        _check_pin(pin)
        check_phone_key_format(phone_key)
        crypto = _Crypto()   # fails here, before anything is written, without the library
        private = crypto.PrivateKey.generate()
        row = self._wrap(crypto, private, pin, phone_key)
        self._make()
        with self._session(write=True) as (db, _tags):
            if self._key_row(db) is not None:
                raise PrivateHistoryError("PIN_ALREADY_SET", "A PIN is already set.")
            db.execute("INSERT INTO keys (instance_id, profile_id, public, salt, n, r, p, wrapped, phone, sum) "
                       "VALUES (?,'*',?,?,?,?,?,?,?,?)", (self.instance_id, *row))
        return PrivateSession(crypto, private, self.instance_id)

    def check_phone_key(self, phone_key: bytes) -> None:
        """PHONE_KEY unless this is the key the history was made with. Never looks at the PIN, so a wrong one
        learns nothing about it."""
        check_phone_key_format(phone_key)
        self._require()
        with self._session() as (db, _tags):
            self._right_phone(self._good_key(db), phone_key)

    def unlock(self, pin: str, phone_key: bytes) -> PrivateSession:
        """A session that can read, or PIN_WRONG or PHONE_KEY. Counts nothing: see the note at the top."""
        _check_pin(pin)
        check_phone_key_format(phone_key)
        crypto = _Crypto()
        self._require()
        with self._session() as (db, _tags):
            row = self._good_key(db)
        return PrivateSession(crypto, self._unwrap(crypto, row, pin, phone_key), self.instance_id)

    def change_pin(self, old: str, new: str, phone_key: bytes) -> None:
        """Re-locks the same private key with the new PIN (and the same phone key). **The data key does not
        change:** no record is re-encrypted, open sessions go on, and a copy of the file made before still
        opens with the old PIN and the phone key, which also opens everything written afterwards. Only
        ``start_over()`` makes a new key."""
        _check_pin(old, new)
        check_phone_key_format(phone_key)
        crypto = _Crypto()
        self._require()
        with self._session(write=True) as (db, _tags):
            private = self._unwrap(crypto, self._good_key(db), old, phone_key)
            db.execute("UPDATE keys SET public = ?, salt = ?, n = ?, r = ?, p = ?, wrapped = ?, phone = ?, sum = ? "
                       "WHERE instance_id = ?", (*self._wrap(crypto, private, new, phone_key), self.instance_id))

    def start_over(self) -> None:
        """For a forgotten PIN: throws away this instance's records, files and keys, for good."""
        if not self._db_path.exists():
            with contextlib.suppress(FileNotFoundError):
                self._made_path.unlink()
            return
        self._delete_everything("chunks", "files", "messages", "keys")

    # ---- records (writing needs no PIN) -------------------------------------

    def append(self, chat_id: str, profile_id: str, role: str, content: Any, *, kind: str = "message",
               created_at: Optional[str] = None) -> dict:
        """One record, on disk when this returns. ``content``: text, or anything JSON can hold.
        ``kind``: "message", "card", "action" or "result"."""
        _need_ids(chat_id, profile_id)
        if kind not in KINDS:
            raise PrivateHistoryError("INVALID", "That isn't a kind of private record.")
        crypto = _Crypto()
        self._require()
        record = {"instance_id": self.instance_id, "profile_id": profile_id, "chat_id": chat_id, "kind": kind,
                  "role": role, "content": content, "created_at": created_at or self._now()}
        with self._session(write=True) as (db, tags):
            public = self._good_key(db)[0]
            chat, profile = _tag(tags, "chat", chat_id), _tag(tags, "profile", _EVERY_AGENT)
            sealed = crypto.seal_record(public, record, "message", self.instance_id, profile, chat)
            cur = db.execute("INSERT INTO messages (instance_id, profile_tag, chat_tag, body) VALUES (?,?,?,?)",
                             (self.instance_id, profile, chat, sealed))
            return {**record, "seq": cur.lastrowid}

    def load(self, session: PrivateSession, chat_id: str) -> list[dict]:
        """The chat's records, oldest first; [] for a chat that isn't here."""
        with self._reading(session) as (db, tags):
            chat = _tag(tags, "chat", chat_id)
            rows = db.execute("SELECT seq, profile_tag, body FROM messages WHERE instance_id = ? AND chat_tag = ? "
                              "ORDER BY seq", (self.instance_id, chat)).fetchall()
            records, bad = [], 0
            for seq, profile, body in rows:
                record = session._open(body, "message", self.instance_id, profile, chat)
                if record is None:
                    bad += 1
                else:
                    records.append({**record, "seq": seq})
        if bad:
            raise _damaged("some messages of this chat", records, bad)
        return records

    def list_chats(self, session: PrivateSession, profile_id: Optional[str] = None) -> list[dict]:
        """``{instance_id, profile_id, chat_id, records, files, created_at, updated_at}``, latest first."""
        chats: dict[bytes, dict] = {}
        bad = 0
        with self._reading(session) as (db, tags):
            def note(chat: bytes, record: dict) -> None:
                entry = chats.setdefault(chat, {
                    "instance_id": self.instance_id, "profile_id": record["profile_id"],
                    "chat_id": record["chat_id"], "records": 0, "files": 0,
                    "created_at": record["created_at"], "updated_at": record["created_at"]})
                entry["created_at"] = min(entry["created_at"], record["created_at"])
                entry["updated_at"] = max(entry["updated_at"], record.get("updated_at") or record["created_at"])

            counted = db.execute("SELECT chat_tag, COUNT(*), MIN(seq), MAX(seq) FROM messages "
                                 "WHERE instance_id = ? GROUP BY chat_tag", (self.instance_id,)).fetchall()
            for chat, count, first, last in counted:
                opened = {}
                for seq in {first, last}:
                    profile, body = db.execute("SELECT profile_tag, body FROM messages WHERE seq = ?", (seq,)).fetchone()
                    record = session._open(body, "message", self.instance_id, profile, chat)
                    if record is None:
                        bad += 1
                    else:
                        opened[seq] = record
                if not opened:   # both ends damaged: any other record still says whose chat this is
                    for profile, body in db.execute("SELECT profile_tag, body FROM messages WHERE instance_id = ? "
                                                    "AND chat_tag = ? ORDER BY seq", (self.instance_id, chat)):
                        record = session._open(body, "message", self.instance_id, profile, chat)
                        if record is not None:
                            opened[first] = record
                            break
                for seq in sorted(opened):
                    note(chat, opened[seq])
                if chat in chats:
                    chats[chat]["records"] = count
            for tag, profile, chat, head in db.execute(
                    "SELECT file_tag, profile_tag, chat_tag, head FROM files WHERE instance_id = ?",
                    (self.instance_id,)):
                record = session._open(head, "file", self.instance_id, profile, chat, tag)
                if record is None:
                    bad += 1
                    continue
                note(chat, record)
                chats[chat]["files"] += 1
        out = sorted(chats.values(), key=lambda c: c["updated_at"], reverse=True)
        if profile_id is not None:   # only the sealed record says whose it is
            out = [c for c in out if c["profile_id"] == profile_id]
        if bad:
            raise _damaged("some chats", out, bad)
        return out

    def delete_chat(self, chat_id: str) -> int:
        """The chat's records and files, and its voice memos' recordings, gone. Returns how many there were.
        Needs no PIN."""
        if not self._exists():
            return 0
        with self._session(write=True) as (db, tags):
            total = 0
            for ident in (chat_id, recordings_of(chat_id)):
                chat = _tag(tags, "chat", ident)
                db.execute("DELETE FROM chunks WHERE file_tag IN "
                           "(SELECT file_tag FROM files WHERE instance_id = ? AND chat_tag = ?)",
                           (self.instance_id, chat))
                total += db.execute("DELETE FROM files WHERE instance_id = ? AND chat_tag = ?",
                                    (self.instance_id, chat)).rowcount
                total += db.execute("DELETE FROM messages WHERE instance_id = ? AND chat_tag = ?",
                                    (self.instance_id, chat)).rowcount
            return total

    def delete_all(self) -> None:
        """Every private chat and file of this instance. The PIN stays."""
        if self._exists():
            self._delete_everything("chunks", "files", "messages")

    # ---- files and documents ------------------------------------------------

    def add_file(self, chat_id: str, profile_id: str, name: str, data: Union[bytes, BinaryIO],
                 mime: str = "application/octet-stream", *, kind: str = "file",
                 info: Optional[dict] = None) -> dict:
        """Needs no PIN. ``data``: the bytes, or a binary stream read to its end (a local one: other writes
        wait for it). All of it is kept, or none of it. Never hand it a plain copy made on disk for the
        purpose. ``kind``: "file" or "document"; ``info``: anything else to keep with it."""
        _need_ids(chat_id, profile_id)
        crypto = _Crypto()
        self._require()
        file_id = "pf_" + uuid.uuid4().hex
        file_key = secrets.token_bytes(32)   # its own, kept only inside the sealed head
        with self._session(write=True) as (db, tags):
            public = self._good_key(db)[0]
            tag = _tag(tags, "file", file_id)
            chat, profile = _tag(tags, "chat", chat_id), _tag(tags, "profile", _EVERY_AGENT)
            size = self._write_chunks(db, crypto, file_key, tag, profile, data)
            record = {"instance_id": self.instance_id, "profile_id": profile_id, "chat_id": chat_id,
                      "file_id": file_id, "name": name, "mime": mime, "kind": kind, "info": info or {},
                      "size": size, "chunk_size": CHUNK_BYTES, "created_at": self._now()}
            head = crypto.seal_record(public, {**record, "key": file_key.hex()},
                                      "file", self.instance_id, profile, chat, tag)
            db.execute("INSERT INTO files (file_tag, instance_id, profile_tag, chat_tag, head) VALUES (?,?,?,?,?)",
                       (tag, self.instance_id, profile, chat, head))
        return record

    def replace_file(self, info: dict, data: Union[bytes, BinaryIO], *, name: Optional[str] = None,
                     mime: Optional[str] = None) -> dict:
        """New content under the same ``file_id``: all of it, or the old stays. Needs no PIN. ``info``: the file as
        ``add_file``, ``file_info`` or ``list_files`` gave it. UNKNOWN_FILE if it has gone."""
        crypto = _Crypto()
        self._require()
        file_key = secrets.token_bytes(32)
        with self._session(write=True) as (db, tags):
            public = self._good_key(db)[0]
            tag = _tag(tags, "file", info["file_id"])
            chat, profile = _tag(tags, "chat", info["chat_id"]), _tag(tags, "profile", _EVERY_AGENT)
            if db.execute("SELECT 1 FROM files WHERE file_tag = ? AND instance_id = ? AND chat_tag = ?",
                          (tag, self.instance_id, chat)).fetchone() is None:
                raise PrivateHistoryError("UNKNOWN_FILE", "That file isn't here")
            db.execute("DELETE FROM chunks WHERE file_tag = ?", (tag,))
            size = self._write_chunks(db, crypto, file_key, tag, profile, data)
            record = {k: info[k] for k in ("instance_id", "profile_id", "chat_id", "file_id", "kind", "info",
                                           "created_at")}
            record.update(name=name or info["name"], mime=mime or info["mime"], size=size, chunk_size=CHUNK_BYTES,
                          updated_at=self._now())
            head = crypto.seal_record(public, {**record, "key": file_key.hex()},
                                      "file", self.instance_id, profile, chat, tag)
            db.execute("UPDATE files SET profile_tag = ?, head = ? WHERE file_tag = ?", (profile, head, tag))
        return record

    def delete_file(self, chat_id: str, file_id: str) -> bool:
        """One file of a chat, gone. Needs no PIN."""
        if not self._exists():
            return False
        with self._session(write=True) as (db, tags):
            tag, chat = _tag(tags, "file", str(file_id)), _tag(tags, "chat", chat_id)
            gone = db.execute("DELETE FROM files WHERE file_tag = ? AND instance_id = ? AND chat_tag = ?",
                              (tag, self.instance_id, chat)).rowcount
            if gone:
                db.execute("DELETE FROM chunks WHERE file_tag = ?", (tag,))
        return bool(gone)

    def file_info(self, session: PrivateSession, file_id: str) -> dict:
        with self._reading(session) as (db, tags):
            record = self._file(db, tags, session, file_id)[1]
        record.pop("key")
        return record

    def list_files(self, session: PrivateSession, chat_id: str) -> list[dict]:
        """The chat's files and documents, oldest first."""
        with self._reading(session) as (db, tags):
            chat = _tag(tags, "chat", chat_id)
            records, bad = [], 0
            for tag, profile, head in db.execute("SELECT file_tag, profile_tag, head FROM files "
                                                 "WHERE instance_id = ? AND chat_tag = ? ORDER BY rowid",
                                                 (self.instance_id, chat)):
                record = session._open(head, "file", self.instance_id, profile, chat, tag)
                if record is None:
                    bad += 1
                else:
                    record.pop("key")
                    records.append(record)
        if bad:
            raise _damaged("some files of this chat", records, bad)
        return records

    def read_file(self, session: PrivateSession, file_id: str, offset: int = 0,
                  length: Optional[int] = None) -> bytes:
        """The file's bytes, or ``length`` of them from ``offset``."""
        if offset < 0 or (length is not None and length < 0):
            raise PrivateHistoryError("INVALID", "Can't read from there")
        with self._reading(session) as (db, tags):
            tag, record = self._file(db, tags, session, file_id)
            size, step, key = record["size"], record["chunk_size"], bytes.fromhex(record["key"])
            end = size if length is None else min(size, offset + length)
            if offset >= end:
                return b""
            out = bytearray()
            for part in range(offset // step, (end - 1) // step + 1):
                row = db.execute("SELECT data FROM chunks WHERE file_tag = ? AND part = ?", (tag, part)).fetchone()
                chunk = None if row is None else session._crypto.decrypt(key, row[0], "chunk", self.instance_id,
                                                                         tag, part)
                if chunk is None or len(chunk) != min(step, size - part * step):
                    raise _damaged("a file")
                start = part * step
                out += chunk[max(offset - start, 0):end - start]
        return bytes(out)

    # ---- inside -------------------------------------------------------------

    def _write_chunks(self, db: sqlite3.Connection, crypto: _Crypto, file_key: bytes, tag: bytes, profile: bytes,
                      data: Union[bytes, BinaryIO]) -> int:
        """The content, sealed in pieces. Returns its size."""
        source = io.BytesIO(data) if isinstance(data, (bytes, bytearray, memoryview)) else data
        size = part = 0
        while True:
            chunk = _read_up_to(source, CHUNK_BYTES)
            if not chunk:
                return size
            db.execute("INSERT INTO chunks (file_tag, part, instance_id, profile_tag, data) VALUES (?,?,?,?,?)",
                       (tag, part, self.instance_id, profile,
                        crypto.encrypt(file_key, chunk, "chunk", self.instance_id, tag, part)))
            size, part = size + len(chunk), part + 1

    def _now(self) -> str:
        return self._clock().isoformat()

    def _exists(self) -> bool:
        if self._db_path.exists():
            return True
        if self._made_path.exists():
            raise PrivateHistoryError("MISSING", "The private history has gone. Nothing was changed.")
        return False

    def _require(self) -> None:
        if not self._exists():
            raise PrivateHistoryError("NOT_SET", "No private PIN is set yet.")

    def _wrap(self, crypto: _Crypto, private: Any, pin: str, phone_key: bytes) -> tuple:
        """The key row: (public, salt, n, r, p, wrapped, phone, sum)."""
        public, salt = crypto.raw_public(private), secrets.token_bytes(16)
        n, r, p = _SCRYPT["n"], _SCRYPT["r"], _SCRYPT["p"]
        wrapped = crypto.encrypt(crypto.wrap_key(pin, phone_key, salt, n, r, p), crypto.raw_private(private),
                                 "key", self.instance_id, public)
        phone = _phone_check(phone_key, salt)
        return (public, salt, n, r, p, wrapped, phone,
                _key_sum(self.instance_id, public, salt, n, r, p, wrapped, phone))

    @staticmethod
    def _right_phone(row: tuple, phone_key: bytes) -> None:
        if not hmac.compare_digest(_phone_check(phone_key, row[1]), row[6]):
            raise PrivateHistoryError("PHONE_KEY", NO_PHONE_KEY)

    def _unwrap(self, crypto: _Crypto, row: tuple, pin: str, phone_key: bytes) -> Any:
        self._right_phone(row, phone_key)
        public, salt, n, r, p, wrapped = row[:6]
        raw = crypto.decrypt(crypto.wrap_key(pin, phone_key, salt, n, r, p), wrapped, "key", self.instance_id,
                             public)
        if raw is None:   # the row is known whole and the phone key is right, so it's the PIN
            raise PrivateHistoryError("PIN_WRONG", "Wrong PIN.")
        private = crypto.PrivateKey.from_private_bytes(raw)
        if crypto.raw_public(private) != public:
            raise _key_damaged()
        return private

    def _key_row(self, db: sqlite3.Connection) -> Optional[tuple]:
        """This instance's (public, salt, n, r, p, wrapped, phone), checked; None before there's a PIN."""
        row = db.execute("SELECT public, salt, n, r, p, wrapped, phone, sum FROM keys WHERE instance_id = ?",
                         (self.instance_id,)).fetchone()
        if row is None:
            for table in ("messages", "files"):
                if db.execute(f"SELECT 1 FROM {table} WHERE instance_id = ?", (self.instance_id,)).fetchone():
                    raise _key_missing()
            return None
        try:
            good = hmac.compare_digest(_key_sum(self.instance_id, *row[:7]), row[7])
        except (TypeError, AttributeError):
            good = False
        if not good:
            raise _key_damaged()
        return tuple(row[:7])

    def _good_key(self, db: sqlite3.Connection) -> tuple:
        row = self._key_row(db)
        if row is None:
            raise PrivateHistoryError("NOT_SET", "No private PIN is set yet.")
        return row

    @contextlib.contextmanager
    def _reading(self, session: PrivateSession) -> Iterator[tuple[sqlite3.Connection, bytes]]:
        """A read transaction, for a session that still belongs to this history's key."""
        if session._private is None or session.instance_id != self.instance_id:
            raise _locked_error()
        self._require()
        with self._session() as (db, tags):
            row = db.execute("SELECT public FROM keys WHERE instance_id = ?", (self.instance_id,)).fetchone()
            if row is None:
                self._key_row(db)        # says so if the key went while its records stayed
                raise _locked_error()    # started over since
            if row[0] != session.public:
                raise _locked_error()
            yield db, tags

    def _file(self, db: sqlite3.Connection, tags: bytes, session: PrivateSession,
              file_id: str) -> tuple[bytes, dict]:
        tag = _tag(tags, "file", str(file_id))
        row = db.execute("SELECT profile_tag, chat_tag, head FROM files WHERE file_tag = ? AND instance_id = ?",
                         (tag, self.instance_id)).fetchone()
        if row is None:
            raise PrivateHistoryError("UNKNOWN_FILE", "That file isn't here")
        record = session._open(row[2], "file", self.instance_id, row[0], row[1], tag)
        if record is None:
            raise _damaged("a file")
        return tag, record

    def _delete_everything(self, *tables: str) -> None:
        with self._session(write=True) as (db, _tags):
            for table in tables:
                db.execute(f"DELETE FROM {table} WHERE instance_id = ?", (self.instance_id,))
        with contextlib.suppress(PrivateHistoryError):   # only gives space back: the deleting is done
            with self._session() as (db, _tags):
                db.commit()   # VACUUM runs outside a transaction
                db.execute("VACUUM")

    @contextlib.contextmanager
    def _session(self, write: bool = False) -> Iterator[tuple[sqlite3.Connection, bytes]]:
        """One transaction on a checked database, with the key for the hashes: committed if the block ends
        normally, else undone."""
        db = None
        try:
            db = self._connect(self._db_path)
            tags = self._verify(db)
            db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
            yield db, tags
            if db.in_transaction:
                db.execute("COMMIT")
        except sqlite3.OperationalError:   # busy, disk full, read-only: the data itself is fine
            raise PrivateHistoryError("UNAVAILABLE", "The private history can't be used right now.") from None
        except sqlite3.DatabaseError:
            raise _damaged("the database") from None
        except OSError:
            raise PrivateHistoryError("UNAVAILABLE", "The private history's folder can't be used.") from None
        finally:
            if db is not None:
                db.close()   # undoes anything not committed

    @staticmethod
    def _connect(path: Path) -> sqlite3.Connection:
        # mode=rw: never make an empty database in place of one that has gone.
        db = sqlite3.connect(path.as_uri() + "?mode=rw", uri=True, timeout=_BUSY_SECONDS, isolation_level=None)
        try:
            db.execute("PRAGMA synchronous = FULL")
            db.execute("PRAGMA fullfsync = ON")        # macOS: really on the disk
            db.execute("PRAGMA secure_delete = ON")    # what's deleted is wiped, not just unlisted
        except sqlite3.Error:
            db.close()
            raise
        return db

    def _verify(self, db: sqlite3.Connection) -> bytes:
        if db.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meta'").fetchone() is None:
            raise _damaged("the database is empty")
        meta = dict(db.execute("SELECT name, value FROM meta").fetchall())
        if meta.get("format") != FORMAT:
            raise PrivateHistoryError("NEWER", "The private history was written by a newer Lekora. "
                                               "Nothing was changed.")
        tags = meta.get("tags")
        # A changed hash key would find nothing, which would look like an empty history.
        if not isinstance(tags, bytes) or meta.get("check") != hashlib.sha256(tags).digest():
            raise _damaged("the database")
        if not self._checked:
            if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                raise _damaged("the database")
            self._checked = True
        if not self._made_path.exists():
            os.close(os.open(self._made_path, os.O_WRONLY | os.O_CREAT, 0o600))
        return tags

    def _make(self) -> None:
        """An empty database, built aside and moved into place, so a crash leaves none or a whole one."""
        try:
            self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
            with contextlib.suppress(OSError):
                os.chmod(self.directory, 0o700)
            with _locked(self.directory / "lock"):
                if self._exists():
                    return
                self._new_path.unlink(missing_ok=True)   # left by a crash; it held nothing
                os.close(os.open(self._new_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
                db = self._connect(self._new_path)
                try:
                    tags = secrets.token_bytes(32)
                    db.execute("BEGIN")
                    for statement in _SCHEMA:
                        db.execute(statement)
                    db.execute("INSERT INTO meta VALUES ('format', ?), ('tags', ?), ('check', ?)",
                               (FORMAT, tags, hashlib.sha256(tags).digest()))
                    db.execute("COMMIT")
                finally:
                    db.close()
                os.replace(self._new_path, self._db_path)
                _sync_folder(self.directory)
        except (sqlite3.Error, OSError):
            raise PrivateHistoryError("UNAVAILABLE", "The private history can't be made right now.") from None


def recordings_of(chat_id: str) -> str:
    """Where a chat's voice memos are kept: beside it, not in it, so that they are in no list of files and no
    agent's tools can see them."""
    return f"{chat_id}.voice"


def _need_ids(chat_id: Any, profile_id: Any) -> None:
    if not (isinstance(chat_id, str) and chat_id and isinstance(profile_id, str) and profile_id):
        raise PrivateHistoryError("INVALID", "A private record needs its chat and its agent.")


def _read_up_to(source: BinaryIO, size: int) -> bytes:
    """Exactly ``size`` bytes unless the stream ends first (a single read may give fewer)."""
    out = bytearray()
    while len(out) < size:
        piece = source.read(size - len(out))
        if not piece:
            break
        out += piece
    return bytes(out)


def _sync_folder(folder: Path) -> None:
    with contextlib.suppress(OSError):   # not possible on Windows
        fd = os.open(folder, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


@contextlib.contextmanager
def _locked(path: Path) -> Iterator[None]:
    """Waits until no other thread or process is making the history."""
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        try:
            import fcntl
            fcntl.flock(fd, fcntl.LOCK_EX)
        except ImportError:  # pragma: no cover - Windows
            import msvcrt
            msvcrt.locking(fd, msvcrt.LK_LOCK, 1)
        yield
    finally:
        os.close(fd)   # releases the lock
