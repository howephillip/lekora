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
import tempfile
import threading
import traceback
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Iterable, Optional, Protocol
from urllib.parse import urlsplit

from .websites import ascii_origin, ascii_url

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
    order: tuple = field(default=("", 0), compare=False)  # when it was saved, then its place in the vault
    stored: Optional[str] = field(default=None, compare=False)  # the website as Hermes has it

    @property
    def ref(self) -> dict:
        return {"profile_id": self.profile_id, "handle": self.handle}


def _newest_first(items: Iterable[_Saved]) -> list[_Saved]:
    """An agent can have the same login twice (Hermes appends): the newest is the one that counts."""
    return sorted(items, key=lambda s: s.order, reverse=True)


def _is_login_for(item: _Saved, keys: set) -> bool:
    return item.kind == "login" and bool(item.website and item.username) and (item.website, item.username) in keys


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
        self.lock = self._lock = threading.RLock()  # one request at a time: a change is several steps
        self._moved: dict[tuple[str, str], str] = {}  # (agent, handle before a move) -> its handle after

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
        for place, m in enumerate(self._store(profile_id).list_items()):
            if m.kind not in KINDS or not m.id:
                continue
            login = m.kind == "login"
            origin = str(m.origin) if m.origin else None
            out.append(_Saved(profile_id, str(m.id), m.kind, str(m.label or ""),
                              ascii_origin(origin) if origin else None,  # one form to compare and show (websites.py)
                              str(m.identifier) if login and m.identifier else None,
                              (str(getattr(m, "created_at", "") or ""), place), origin))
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

    def _names(self, profile_ids: Iterable[str]) -> str:
        return ", ".join(self._name_of(p) for p in dict.fromkeys(profile_ids))

    def _closed(self, profile_ids: Iterable[str]) -> VaultProblem:
        return VaultProblem("VAULT_FAILED", f"Couldn't open {self._names(profile_ids)}'s vault. Nothing was changed.")

    def _must_read(self, profile_id: str) -> list[_Saved]:
        items = self._read(profile_id)
        if items is None:
            raise self._closed([profile_id])
        return items

    @staticmethod
    def _entry(saved: list[_Saved]) -> dict:
        saved = [s for pid in dict.fromkeys(x.profile_id for x in saved)
                 for s in _newest_first(x for x in saved if x.profile_id == pid)]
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

    @staticmethod
    def _referred(refs: list[tuple[str, str]], held: dict) -> list[_Saved]:
        """The saved items the phone named, in its order; all of them or NOT_FOUND."""
        out = []
        for profile_id, handle in refs:
            saved = next((s for s in held[profile_id] if s.handle == handle), None)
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
            return self._backend.normalize_origin(ascii_url(url))  # punycode, whatever the phone sent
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
            raise self._closed([saved.profile_id]) from None

    def _current(self, named: list[tuple[str, str]]) -> list[tuple[str, str]]:
        """A copy that a move replaced is still the one the phone meant."""
        out = []
        for profile_id, handle in named:
            while (profile_id, handle) in self._moved:
                handle = self._moved[(profile_id, handle)]
            out.append((profile_id, handle))
        return list(dict.fromkeys(out))

    def logins_for(self, refs: Any) -> list[tuple[str, str]]:
        """(website, username) of each login ``refs`` name."""
        with self._lock:
            named = self._current(self._refs(refs))
            found = {pid: self._read(pid) or [] for pid in dict.fromkeys(p for p, _ in named)}
            return list(dict.fromkeys((s.website, s.username) for pid, handle in named for s in found[pid]
                                      if s.handle == handle and s.kind == "login"))

    def reveal(self, refs: Any) -> dict:
        named = self._refs(refs)
        with self._lock:
            named = self._current(named)
            held = {pid: self._must_read(pid) for pid in dict.fromkeys(p for p, _ in named)}
            saved = self._referred(named, held)
            if any(s.kind != "login" for s in saved):
                raise VaultProblem("INVALID_REQUEST", "Only a login's password can be shown")
            shown = []  # each agent's newest copy, in the order the phone named the agents
            for profile_id, items in held.items():
                keys = {(s.website, s.username) for s in saved if s.profile_id == profile_id}
                copies = [s for s in items if _is_login_for(s, keys)] or [s for s in saved if s.profile_id == profile_id]
                shown.append(_newest_first(copies)[0])
            passwords = [self._secret(s).get("password", "") for s in shown]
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
            # Whole or not at all: a crash mustn't leave half a copy (the original is never written again).
            fd, part = tempfile.mkstemp(prefix=".part-", dir=folder)  # made 0600
            try:
                with os.fdopen(fd, "wb") as out:
                    out.write(data)
                    out.flush()
                    os.fsync(out.fileno())
                os.chmod(part, 0o600)
                os.replace(part, target)
            finally:
                Path(part).unlink(missing_ok=True)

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

    def back_up(self, profile_id: str) -> None:
        """The same copy, before a change Hermes makes itself (the login card). Raises ``VaultProblem`` when the
        vault can't be read or copied: then there must be no change."""
        with self._lock:
            self._must_read(profile_id)
            self._backup_all([profile_id])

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
            found = {pid: self._read(pid) for pid in self._profiles()}  # None: couldn't be opened
            closed = [pid for pid in targets if found.get(pid) is None]
            if closed:
                raise self._closed(closed)
            # An agent that's losing it and can't be opened now doesn't hold up the others; it's said below.
            unseen = [pid for pid in dict.fromkeys(p for p, _ in named) if found.get(pid) is None]
            visible = [ref for ref in named if ref[0] not in unseen]
            if named and not visible:
                raise self._closed(unseen)
            entry = self._referred(visible, found)
            if any(s.kind != "login" for s in entry):
                raise VaultProblem("INVALID_REQUEST", "Only logins can be changed")
            everything = [s for items in found.values() if items for s in items]
            if entry:
                was = {(s.website, s.username) for s in entry}
                if len(was) > 1:
                    raise VaultProblem("INVALID_REQUEST", "Change one login at a time")
                if (website, username) not in was and any(_is_login_for(s, {(website, username)}) for s in everything):
                    raise VaultProblem("INVALID_REQUEST",
                                       "That login is already saved. Change or remove that one instead.")
                # Every copy of the entry being changed, also one the phone didn't know about yet.
                entry += [s for s in everything if _is_login_for(s, was) and s not in entry]

            # What each agent has of it now; when adding, a login already saved for that address is replaced.
            old: dict[str, list[_Saved]] = {}
            for s in entry or [s for pid in targets for s in found[pid] if _is_login_for(s, {(website, username)})]:
                old.setdefault(s.profile_id, []).append(s)
            old = {pid: _newest_first(items) for pid, items in old.items()}
            secrets = {(s.profile_id, s.handle): self._secret(s) for items in old.values() for s in items}

            def code_key(items: Iterable[_Saved]) -> Optional[str]:
                return next((secrets[(s.profile_id, s.handle)]["otp_secret"] for s in items
                             if "otp_secret" in secrets[(s.profile_id, s.handle)]), None)

            first = old[entry[0].profile_id][0] if entry else None  # the one the app shows
            first_secret = secrets[(first.profile_id, first.handle)] if first else {}
            shared_otp = code_key(s for items in old.values() for s in items)

            adds: list[tuple[str, str, dict]] = []      # (agent, label, secret)
            removes: list[tuple[str, str]] = []
            for profile_id in targets:
                mine = old.get(profile_id, [])  # newest first
                current = secrets[(mine[0].profile_id, mine[0].handle)] if mine else {}
                new_password = password or current.get("password") or first_secret.get("password")
                if not new_password:
                    raise VaultProblem("INVALID_REQUEST", "Enter a password")
                # An agent that had the login keeps its own key, or none (an older copy of its own counts: the newest
                # may have none). Only an agent new to the login is given one with it.
                otp = code_key(mine) if mine else shared_otp
                name = label or self._label(mine[0] if mine else first, website)
                same = next((s for s in mine if (s.stored, s.username, s.label) == (website, username, name)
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
            self._add_all(adds, website, had=set(old))
            left = [pid for pid, handle in removes if self._remove_one(pid, handle) is None]
            if changed:
                log.info("Lekora: a login was saved (vaults changed: %s; backed up first)", ", ".join(changed))
            if left:
                raise VaultProblem("VAULT_FAILED", f"Saved, but the old copy couldn't be removed for {self._names(left)}. "
                                                   "Refresh to see what's there.")
            if unseen:
                raise VaultProblem("VAULT_FAILED", f"Saved, but {self._names(unseen)}'s vault couldn't be opened, so it "
                                                   "may still have the old login.")
            found, _ = self._everyone()
        saved = [s for items in found.values() for s in items
                 if s.kind == "login" and (s.website, s.username) == (website, username)]
        if not saved:
            raise VaultProblem("VAULT_FAILED", "Hermes didn't keep that login")
        return {"item": self._entry(saved)}

    def move(self, website: str, username: str, refs: list, new_website: str) -> Optional[dict]:
        """The same login at ``new_website``, where its sign-in page turned out to be (vault_checks.py). Only the
        website changes: each agent keeps its own password and verification-code key. None if it isn't as ``refs``
        left it (changed or removed meanwhile). Refused if one is already saved there."""
        new_website = self._website(new_website)
        with self._lock:
            found, _ = self._everyone()
            everything = [s for items in found.values() for s in items]
            now = [s for s in everything if _is_login_for(s, {(website, username)})]
            if {(s.profile_id, s.handle) for s in now} != {(r["profile_id"], r["handle"]) for r in refs}:
                return None
            if any(_is_login_for(s, {(new_website, username)}) for s in everything):
                raise VaultProblem("INVALID_REQUEST", "That login is already saved. Change or remove that one instead.")
            adds = []
            for profile_id in dict.fromkeys(s.profile_id for s in now):
                mine = _newest_first(s for s in now if s.profile_id == profile_id)
                secrets = [self._secret(s) for s in mine]  # this agent's own, and no other's
                if not secrets[0].get("password"):
                    raise VaultProblem("VAULT_FAILED", "That login has no password saved")
                secret = {"identifier_type": identifier_type(username), "identifier": username,
                          "password": secrets[0]["password"]}
                otp = next((x["otp_secret"] for x in secrets if "otp_secret" in x), None)
                if otp:
                    secret["otp_secret"] = _otp_to_save(otp)
                adds.append((profile_id, self._label(mine[0], new_website), secret))
            agents = [profile_id for profile_id, _, _ in adds]
            self._backup_all(agents)
            added = dict(self._add_all(adds, new_website, had=set(agents)))
            left = []
            for s in now:
                if self._remove_one(s.profile_id, s.handle) is None:
                    left.append(s.profile_id)
                else:
                    self._moved[(s.profile_id, s.handle)] = added[s.profile_id]
            log.info("Lekora: a login moved to its sign-in page (vaults changed: %s; backed up first)", ", ".join(agents))
            if left:
                raise VaultProblem("VAULT_FAILED", f"The old copy couldn't be removed for {self._names(left)}.")
            found, _ = self._everyone()
            return self._entry([s for items in found.values() for s in items
                                if _is_login_for(s, {(new_website, username)})])

    @staticmethod
    def _label(before: Optional[_Saved], website: str) -> str:
        """The name a login keeps: its own, unless that was only its old website."""
        if before is None or not before.label or (before.website and before.label == _host(before.website)
                                                   and before.website != website):
            return _host(website)
        return before.label

    def _add_all(self, adds: list[tuple[str, str, dict]], website: str, had: set) -> list[tuple[str, str]]:
        """Every new copy, or none: a failure takes back the ones already added, and the old ones stay."""
        added: list[tuple[str, str]] = []
        for profile_id, label, secret in adds:
            try:
                added.append((profile_id, self._store(profile_id).add_item("login", label, secret, origin=website).id))
            except Exception as exc:
                log.error("Lekora: couldn't save a login to %s's vault: %s", profile_id, _what(exc))
                stuck = [pid for pid, handle in added if self._remove_one(pid, handle) is None]
                said = f"Couldn't save to {self._name_of(profile_id)}'s vault."
                if not stuck:
                    raise VaultProblem("VAULT_FAILED", f"{said} Nothing was changed.") from None
                both = [pid for pid in stuck if pid in had]
                new = [pid for pid in stuck if pid not in had]
                if both:
                    said += f" {self._names(both)} may now have both the old login and the new one."
                if new:
                    said += f" {self._names(new)} may now have the new login."
                raise VaultProblem("VAULT_FAILED", f"{said} Refresh to see what's there.") from None
        return added

    def remove(self, refs: Any) -> dict:
        """What ``refs`` name. A login goes wherever it's saved, also a copy the phone didn't know about yet."""
        named = self._refs(refs)
        with self._lock:
            named = self._current(named)
            found = {pid: self._read(pid) for pid in self._profiles()}  # None: couldn't be opened
            unseen = [pid for pid in dict.fromkeys(p for p, _ in named) if found.get(pid) is None]
            going = [s for pid, handle in named for s in found.get(pid) or [] if s.handle == handle]
            if not going:
                if unseen:
                    raise self._closed(unseen)
                raise VaultProblem("NOT_FOUND", "That has already been removed")
            keys = {(s.website, s.username) for s in going if s.kind == "login"}
            going += [s for items in found.values() if items for s in items
                      if _is_login_for(s, keys) and s not in going]
            changed = list(dict.fromkeys(s.profile_id for s in going))
            self._backup_all(changed)
            results = [(s.profile_id, self._remove_one(s.profile_id, s.handle)) for s in going]
        removed = sum(1 for _, done in results if done)
        log.info("Lekora: %d vault item(s) removed (vaults changed: %s; backed up first)", removed, ", ".join(changed))
        failed = [pid for pid, done in results if done is None]
        if failed:
            raise VaultProblem("VAULT_FAILED", f"Couldn't remove it for {self._names(failed)}. Refresh to see what's there.")
        if unseen:
            raise VaultProblem("VAULT_FAILED", f"Removed for the others, but {self._names(unseen)}'s vault couldn't be "
                                               "opened, so it may still be there.")
        return {"removed": removed}
