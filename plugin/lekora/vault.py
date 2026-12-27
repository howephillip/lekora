"""The Vault: each agent's saved logins, from the phone (docs/vault.md, protocol.md §31).

The logins live in Hermes' own credential vault (encrypted, one per agent, in ``<agent's home>/vault/``);
Lekora keeps no copy. Before any write the agent's ``vault.json.enc`` is copied to
``<Hermes>/lekora-backups/vault/<agent>/`` (0600; the first copy forever plus the 10 newest; AGENTS.md
rule 8). Nothing here imports Hermes: the backend is passed in (see ``hermes_vault.py``).

A password never goes into a log line or an error: every reason here is fixed text, and what Hermes
raises is logged only as its kind and where (its own words can quote what was typed).
"""

from __future__ import annotations

import contextlib
import logging
import os
import threading
import traceback
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Iterable, Optional, Protocol
from urllib.parse import urlsplit

log = logging.getLogger(__name__)

VAULT_FILE = "vault.json.enc"
KINDS = ("login", "payment", "address")
KEEP_BACKUPS = 10
WEBSITE_LIMIT = 2000
TEXT_LIMIT = 200          # website names, usernames
PASSWORD_LIMIT = 4096
REFS_LIMIT = 500


class VaultProblem(Exception):
    """A refusal for the phone. ``reason`` is always our own words, never what was typed or stored."""

    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code = code
        self.reason = reason


class Item(Protocol):
    id: str
    kind: str
    label: str
    origin: Optional[str]
    identifier: Optional[str]


class AgentStore(Protocol):
    """One agent's vault, as Hermes' ``VaultStore``."""
    def list_items(self) -> list: ...
    def add_item(self, kind: str, label: str, secret: dict, origin: Optional[str] = None) -> Item: ...
    def remove_item(self, item_id: str) -> bool: ...
    def resolve_secret(self, item_id: str) -> dict: ...


class Backend(Protocol):
    def open(self, folder: Path) -> AgentStore: ...
    def normalize_origin(self, url: str) -> str: ...


def identifier_type(username: str) -> str:
    """Hermes' own rule for what kind of username a login has."""
    if "@" in username:
        return "email"
    return "phone" if username.lstrip("+").isdigit() else "username"


def _otp_to_save(stored: str) -> str:
    """A verification-code key as Hermes takes it. It stores unusual ones as ``SEED|digits|period|algo``,
    which its own ``add_item`` refuses; the same thing as an ``otpauth://`` link it accepts."""
    parts = stored.split("|")
    if len(parts) != 4:
        return stored
    seed, digits, period, algo = parts
    return f"otpauth://totp/login?secret={seed}&digits={digits}&period={period}&algorithm={algo}"


def _what(exc: BaseException) -> str:
    """For the log: which error, and where. Never its words, which may quote a secret."""
    frames = traceback.extract_tb(exc.__traceback__)
    place = f"{Path(frames[-1].filename).name}:{frames[-1].lineno}" if frames else "?"
    return f"{type(exc).__name__} at {place}"


def _host(origin: str) -> str:
    return origin.split("://", 1)[-1]


def _text(value: Any) -> bool:
    """A string that can be sent back to the phone."""
    if not isinstance(value, str):
        return False
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        return False
    return True


@dataclass
class _Saved:
    """One item in one agent's vault (no secrets)."""
    profile_id: str
    handle: str
    kind: str
    label: str
    website: Optional[str]
    username: Optional[str]

    @property
    def ref(self) -> dict:
        return {"profile_id": self.profile_id, "handle": self.handle}


class Vault:
    def __init__(self, profiles: Callable[[], Iterable[str]], home_of: Callable[[str], Path], backend: Backend,
                 backups: Path, clock: Callable[[], datetime] = lambda: datetime.now(timezone.utc),
                 name_of: Callable[[str], str] = lambda pid: pid) -> None:
        self._profiles = profiles
        self._home_of = home_of
        self._backend = backend
        self._backups = Path(backups)        # <Hermes>/lekora-backups/vault
        self._clock = clock
        self._name_of = name_of
        self._lock = threading.RLock()       # one request at a time: a change is several steps

    # ---- reading ------------------------------------------------------------

    def _folder(self, profile_id: str) -> Path:
        return Path(self._home_of(profile_id)) / "vault"

    def _store(self, profile_id: str) -> AgentStore:
        return self._backend.open(self._folder(profile_id))

    def _items(self, profile_id: str) -> list[_Saved]:
        """An agent's saved items. No vault file: none, and nothing is created by looking."""
        if not (self._folder(profile_id) / VAULT_FILE).exists():
            return []
        out = []
        for m in self._store(profile_id).list_items():
            if m.kind not in KINDS or not m.id:
                continue
            login = m.kind == "login"
            out.append(_Saved(profile_id, str(m.id), m.kind, str(m.label or ""), str(m.origin) if m.origin else None,
                              str(m.identifier) if login and m.identifier else None))
        return out

    def _read(self, profile_id: str) -> Optional[list[_Saved]]:
        try:
            return self._items(profile_id)
        except Exception as exc:
            log.warning("Lekora: couldn't read %s's vault: %s", profile_id, _what(exc))
            return None

    def _everyone(self) -> tuple[dict[str, list[_Saved]], list[str]]:
        found, unreadable = {}, []
        for profile_id in self._profiles():
            items = self._read(profile_id)
            if items is None:
                unreadable.append(profile_id)
            else:
                found[profile_id] = items
        return found, unreadable

    def _must_read(self, profile_id: str) -> list[_Saved]:
        items = self._read(profile_id)
        if items is None:
            raise VaultProblem("VAULT_FAILED", f"Couldn't open {self._name_of(profile_id)}'s vault. Nothing was changed.")
        return items

    @staticmethod
    def _entry(saved: list[_Saved]) -> dict:
        first = saved[0]
        entry: dict[str, Any] = {"kind": first.kind, "label": first.label}
        if first.website:
            entry["website"] = first.website
        if first.username:
            entry["username"] = first.username
        entry["refs"] = [s.ref for s in saved]
        entry["agents"] = list(dict.fromkeys(s.profile_id for s in saved))
        return entry

    def list(self) -> dict:
        with self._lock:
            found, unreadable = self._everyone()
        groups: dict[tuple, list[_Saved]] = {}
        for items in found.values():
            for s in items:
                key = (s.kind, s.website, s.username) if s.kind == "login" else (s.kind, s.profile_id, s.handle)
                groups.setdefault(key, []).append(s)
        entries = [self._entry(saved) for saved in groups.values()]
        entries.sort(key=lambda e: (KINDS.index(e["kind"]),
                                    (_host(e["website"]) if e.get("website") else e["label"]).lower(),
                                    e.get("username", "").lower()))
        return {"items": entries, "unreadable": unreadable}

    # ---- what the phone sends ------------------------------------------------

    def _agent(self, profile_id: Any, known: set[str]) -> str:
        if not isinstance(profile_id, str) or profile_id not in known:
            raise VaultProblem("UNKNOWN_PROFILE", "Unknown agent")
        return profile_id

    def _refs(self, refs: Any) -> list[tuple[str, str]]:
        if not isinstance(refs, list) or not refs or len(refs) > REFS_LIMIT:
            raise VaultProblem("INVALID_REQUEST", "Which login?")
        known = set(self._profiles())
        out = []
        for ref in refs:
            if not isinstance(ref, dict) or not isinstance(ref.get("handle"), str):
                raise VaultProblem("INVALID_REQUEST", "Which login?")
            out.append((self._agent(ref.get("profile_id"), known), ref["handle"]))
        return list(dict.fromkeys(out))

    def _referred(self, refs: list[tuple[str, str]]) -> list[_Saved]:
        """The saved items the phone named, in its order; all of them or NOT_FOUND."""
        read = {pid: {s.handle: s for s in self._must_read(pid)} for pid in dict.fromkeys(p for p, _ in refs)}
        out = []
        for profile_id, handle in refs:
            saved = read[profile_id].get(handle)
            if saved is None:
                raise VaultProblem("NOT_FOUND", "That has changed or been removed. Refresh and try again.")
            out.append(saved)
        return out

    def _website(self, value: Any) -> str:
        bad = VaultProblem("INVALID_REQUEST", "Enter a website, like example.com")
        if not _text(value) or not value.strip() or len(value) > WEBSITE_LIMIT:
            raise bad
        url = value.strip()
        if "://" not in url:
            url = "https://" + url
        if any(c.isspace() or not c.isprintable() for c in url):
            raise bad
        try:
            parts = urlsplit(url)
            if parts.scheme.lower() not in ("http", "https") or not parts.hostname:
                raise bad
            return self._backend.normalize_origin(url)
        except Exception:  # its words quote the address, which may carry a password
            raise bad from None

    @staticmethod
    def _username(value: Any) -> str:
        if not _text(value) or not value.strip():
            raise VaultProblem("INVALID_REQUEST", "Enter a username or email")
        if len(value.strip()) > TEXT_LIMIT:
            raise VaultProblem("INVALID_REQUEST", "That username is too long")
        return value.strip()

    @staticmethod
    def _password(value: Any) -> Optional[str]:
        """As typed (spaces count). None: keep the saved one."""
        if value is None:
            return None
        if not _text(value) or not value:
            raise VaultProblem("INVALID_REQUEST", "Enter a password")
        if len(value) > PASSWORD_LIMIT:
            raise VaultProblem("INVALID_REQUEST", "That password is too long")
        return value

    # ---- showing a password ----------------------------------------------------

    def _secret(self, saved: _Saved) -> dict:
        try:
            secret = self._store(saved.profile_id).resolve_secret(saved.handle)
            return {k: str(secret[k]) for k in ("password", "otp_secret") if secret.get(k)}
        except Exception as exc:
            log.warning("Lekora: couldn't open a login in %s's vault: %s", saved.profile_id, _what(exc))
            raise VaultProblem("VAULT_FAILED",
                               f"Couldn't open {self._name_of(saved.profile_id)}'s vault. Nothing was changed.") from None

    def reveal(self, refs: Any) -> dict:
        with self._lock:
            saved = self._referred(self._refs(refs))
            if any(s.kind != "login" for s in saved):
                raise VaultProblem("INVALID_REQUEST", "Only a login's password can be shown")
            passwords = [self._secret(s).get("password", "") for s in saved]
        if not passwords[0]:
            raise VaultProblem("VAULT_FAILED", "That login has no password saved")
        return {"password": passwords[0], "differs": any(p != passwords[0] for p in passwords)}

    # ---- writing ------------------------------------------------------------

    def _backup(self, profile_id: str) -> None:
        """Copy the agent's vault file before a change; keep the first copy plus the ten newest."""
        source = self._folder(profile_id) / VAULT_FILE
        if not source.is_file():
            return  # nothing to lose yet
        data = source.read_bytes()
        folder = self._backups / profile_id
        folder.mkdir(parents=True, exist_ok=True)
        with contextlib.suppress(OSError):
            os.chmod(folder, 0o700)

        def write(target: Path) -> None:
            fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as out:
                out.write(data)
            os.chmod(target, 0o600)

        original = folder / (VAULT_FILE + ".original")
        if not original.exists():
            write(original)
        stamp = self._clock().strftime("%Y%m%d-%H%M%S-%f")
        target, n = folder / f"{VAULT_FILE}.{stamp}", 1
        while target.exists():
            n += 1
            target = folder / f"{VAULT_FILE}.{stamp}-{n}"
        write(target)
        for old in sorted(folder.glob(VAULT_FILE + ".2*"))[:-KEEP_BACKUPS]:
            old.unlink(missing_ok=True)

    def _backup_all(self, profile_ids: Iterable[str]) -> None:
        for profile_id in profile_ids:
            try:
                self._backup(profile_id)
            except Exception as exc:
                log.error("Lekora: couldn't back up %s's vault: %s", profile_id, _what(exc))
                raise VaultProblem("VAULT_FAILED", f"Couldn't back up {self._name_of(profile_id)}'s vault first, "
                                                   "so nothing was changed.") from None

    def _remove_one(self, profile_id: str, handle: str) -> Optional[bool]:
        """True: removed. False: it wasn't there. None: the vault couldn't be written."""
        try:
            return bool(self._store(profile_id).remove_item(handle))
        except Exception as exc:
            log.error("Lekora: couldn't remove an item from %s's vault: %s", profile_id, _what(exc))
            return None

    def save(self, refs: Any, website: Any, username: Any, password: Any, label: Any, agents: Any) -> dict:
        """Add a login, or change the one ``refs`` name. The listed agents have it afterwards; with
        ``refs``, the others lose it. New copies are all written before any old one is removed."""
        known = set(self._profiles())
        if not isinstance(agents, list) or not agents:
            raise VaultProblem("INVALID_REQUEST", "Choose at least one agent")
        targets = list(dict.fromkeys(self._agent(p, known) for p in agents))
        named = self._refs(refs) if refs else []
        website, username = self._website(website), self._username(username)
        password = self._password(password)
        if password is None and not named:
            raise VaultProblem("INVALID_REQUEST", "Enter a password")
        if label is not None and (not _text(label) or len(label.strip()) > TEXT_LIMIT):
            raise VaultProblem("INVALID_REQUEST", "That name is too long")
        label = label.strip() if label else ""

        with self._lock:
            entry = self._referred(named) if named else []
            if any(s.kind != "login" for s in entry):
                raise VaultProblem("INVALID_REQUEST", "Only logins can be changed")
            held = {pid: self._must_read(pid) for pid in dict.fromkeys(targets + [s.profile_id for s in entry])}
            if entry:  # every copy of the entry being changed, also one the phone didn't know about yet
                was = {(s.website, s.username) for s in entry}
                for profile_id in self._profiles():
                    for s in held.get(profile_id) or self._read(profile_id) or []:
                        if s.kind == "login" and (s.website, s.username) in was and s not in entry:
                            entry.append(s)

            # What each agent has of it now: the entry, then any login already saved for the new address.
            old: dict[str, list[_Saved]] = {}
            for s in entry + [s for pid in targets for s in held[pid]
                              if s.kind == "login" and (s.website, s.username) == (website, username)]:
                if s not in old.setdefault(s.profile_id, []):
                    old[s.profile_id].append(s)
            secrets = {(s.profile_id, s.handle): self._secret(s) for items in old.values() for s in items}
            first = entry[0] if entry else None
            first_secret = secrets[(first.profile_id, first.handle)] if first else {}
            shared_otp = next((secrets[(s.profile_id, s.handle)]["otp_secret"] for s in entry
                               if "otp_secret" in secrets[(s.profile_id, s.handle)]), None)

            adds: list[tuple[str, str, dict]] = []      # (agent, label, secret)
            removes: list[tuple[str, str]] = []
            for profile_id in targets:
                mine = old.get(profile_id, [])
                current = secrets[(mine[0].profile_id, mine[0].handle)] if mine else {}
                new_password = password or current.get("password") or first_secret.get("password")
                if not new_password:
                    raise VaultProblem("INVALID_REQUEST", "Enter a password")
                otp = current.get("otp_secret") or shared_otp
                name = label or self._label(mine[0] if mine else first, website)
                same = next((s for s in mine if (s.website, s.username, s.label) == (website, username, name)
                             and secrets[(profile_id, s.handle)].get("password") == new_password
                             and secrets[(profile_id, s.handle)].get("otp_secret") == otp), None)
                if same is None:
                    secret = {"identifier_type": identifier_type(username), "identifier": username,
                              "password": new_password}
                    if otp:
                        secret["otp_secret"] = _otp_to_save(otp)
                    adds.append((profile_id, name, secret))
                removes += [(profile_id, s.handle) for s in mine if s is not same]
            removes += [(pid, s.handle) for pid, items in old.items() if pid not in targets for s in items]

            changed = list(dict.fromkeys([a[0] for a in adds] + [r[0] for r in removes]))
            self._backup_all(changed)
            self._add_all(adds, website)
            left = [pid for pid, handle in removes if self._remove_one(pid, handle) is None]
            if changed:
                log.info("Lekora: a login was saved (vaults changed: %s; backed up first)", ", ".join(changed))
            if left:
                names = ", ".join(self._name_of(p) for p in dict.fromkeys(left))
                raise VaultProblem("VAULT_FAILED", f"Saved, but the old copy couldn't be removed for {names}. "
                                                   "Refresh to see what's there.")
            found, _ = self._everyone()
        saved = [s for items in found.values() for s in items
                 if s.kind == "login" and (s.website, s.username) == (website, username)]
        if not saved:
            raise VaultProblem("VAULT_FAILED", "Hermes didn't keep that login")
        return {"item": self._entry(saved)}

    @staticmethod
    def _label(before: Optional[_Saved], website: str) -> str:
        """The name a login keeps: its own, unless that was only its old website."""
        if before is None or not before.label or (before.website and before.label == _host(before.website)
                                                   and before.website != website):
            return _host(website)
        return before.label

    def _add_all(self, adds: list[tuple[str, str, dict]], website: str) -> None:
        """Every new copy, or none: a failure takes back the ones already added, and the old ones stay."""
        added: list[tuple[str, str]] = []
        for profile_id, label, secret in adds:
            try:
                added.append((profile_id, self._store(profile_id).add_item("login", label, secret, origin=website).id))
            except Exception as exc:
                log.error("Lekora: couldn't save a login to %s's vault: %s", profile_id, _what(exc))
                for done in added:
                    self._remove_one(*done)
                raise VaultProblem("VAULT_FAILED", f"Couldn't save to {self._name_of(profile_id)}'s vault. "
                                                   "Nothing was changed.") from None

    def remove(self, refs: Any) -> dict:
        named = self._refs(refs)
        with self._lock:
            there = {pid: {s.handle for s in self._must_read(pid)} for pid in dict.fromkeys(p for p, _ in named)}
            going = [(pid, handle) for pid, handle in named if handle in there[pid]]
            if not going:
                raise VaultProblem("NOT_FOUND", "That has already been removed")
            changed = list(dict.fromkeys(pid for pid, _ in going))
            self._backup_all(changed)
            results = [(pid, self._remove_one(pid, handle)) for pid, handle in going]
        removed = sum(1 for _, done in results if done)
        log.info("Lekora: %d vault item(s) removed (vaults changed: %s; backed up first)", removed, ", ".join(changed))
        failed = [pid for pid, done in results if done is None]
        if failed:
            names = ", ".join(self._name_of(p) for p in dict.fromkeys(failed))
            raise VaultProblem("VAULT_FAILED", f"Couldn't remove it for {names}. Refresh to see what's there.")
        return {"removed": removed}
