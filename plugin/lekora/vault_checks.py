"""Every login saved in the Vault has its sign-in page looked up (docs/vault.md, protocol.md §31).

``checker`` (login_page.py) is given an address and nothing else. A sign-in page on the same host or below it: the
login is moved there, through the Vault service (so it is backed up first). Anywhere else: only suggested.

A move must stay correctable, so ``memory`` keeps which logins were moved and which ones the user put back, as
hashes only (no website or username in Lekora's store). Everything else is held in memory and lost on a restart.
Nothing here imports Hermes; it runs on Lekora's event loop, with the vault's own work in threads.
"""

from __future__ import annotations

import asyncio
import contextlib
import hashlib
import logging
from dataclasses import dataclass
from typing import Any, Awaitable, Callable, Optional
from urllib.parse import urlsplit

from .login_page import BUSY, INVALID, NO_BROWSER, SAME_SITE, SUBDOMAIN, parse_website
from .vault import Vault, VaultProblem

log = logging.getLogger(__name__)

CHECKING, FOUND, CONFIRMED, ASK, NOT_FOUND = "checking", "found", "confirmed", "ask", "not_found"
PAGES_KEPT = 500  # sign-in page addresses remembered
MARKS_KEPT = 500  # moves, and corrections, remembered


@dataclass(eq=False)  # each save's check is its own: a later one takes its place
class _Check:
    status: str
    refs: frozenset                 # the saved copies it is about
    website: Optional[str] = None   # ask: the suggestion
    entered: Optional[str] = None   # found: where it was before it was moved
    page: Optional[str] = None      # ask: the address the suggestion's sign-in field was seen at
    chosen: bool = False            # the user took a suggestion: not to be moved or asked about again
    kept: bool = False              # the user put it back after a move: only ever asked, never moved

    def public(self) -> dict:
        out = {"status": self.status}
        if self.status == ASK:
            out["website"] = self.website
        if self.status == FOUND:
            out["entered"] = self.entered
        return out


class _Marks:
    """Which logins were moved (old -> new) and which were put back by the user, as hashes."""

    def __init__(self, memory: Any) -> None:
        self._memory = memory
        stored = (memory.load() if memory is not None else None) or {}
        self.moved: dict[str, str] = dict(stored.get("moved") or {})
        self.kept: dict[str, bool] = dict.fromkeys(stored.get("kept") or [], True)

    @staticmethod
    def of(website: str, username: str) -> str:
        return hashlib.sha256(f"{website}\n{username}".encode("utf-8")).hexdigest()

    def save(self) -> None:
        for held in (self.moved, self.kept):
            for old in list(held)[:-MARKS_KEPT]:
                del held[old]
        if self._memory is not None:
            self._memory.save({"moved": self.moved, "kept": list(self.kept)})

    def forget(self, website: str, username: str) -> None:
        """The login is gone: saving it again is a new one."""
        gone = self.of(website, username)
        self.kept.pop(gone, None)
        for old, new in list(self.moved.items()):
            if gone in (old, new):
                del self.moved[old]


def _refs(refs: Any) -> frozenset:
    return frozenset((r.get("profile_id"), r.get("handle")) for r in refs or [] if isinstance(r, dict))


def _key(item: dict) -> Optional[tuple[str, str]]:
    """A login's place in the list: its website and username."""
    if item.get("kind") != "login" or not item.get("website") or not item.get("username"):
        return None
    return item["website"], item["username"]


class VaultChecks:
    def __init__(self, vault: Vault, checker: Any, changed: Callable[[], Awaitable[None]],
                 memory: Any = None) -> None:
        self._vault, self._checker, self._changed = vault, checker, changed
        self._marks = _Marks(memory)    # touched only while holding the vault's lock
        self._checks: dict[tuple[str, str], _Check] = {}
        # Where a website's sign-in field was last seen: a website alone doesn't say which page.
        self._pages: dict[str, str] = {}
        self._tasks: set[asyncio.Task] = set()

    # ---- what the phone does ------------------------------------------------------

    async def save(self, refs: Any, website: Any, username: Any, password: Any, label: Any, agents: Any) -> dict:
        """``vault.save``, then the look-up."""
        result, came_from = await asyncio.to_thread(self._save, refs, website, username, password, label, agents)
        self.saved(result["item"], refs, None if came_from else website, came_from)
        return result

    def _save(self, refs: Any, website: Any, username: Any, password: Any, label: Any,
              agents: Any) -> tuple[dict, Optional[str]]:
        """(the vault's answer, the website typed when the login was saved somewhere else)."""
        marks, vault = self._marks, self._vault
        with vault.lock:
            typed = self._website_of(website)
            name = username.strip() if isinstance(username, str) else ""
            keep: Optional[str] = None   # the user is putting a moved login back
            came_from: Optional[str] = None
            if typed and name and refs:
                targets = set(marks.moved.values())
                for before, user in vault.logins_for(refs):
                    if typed != before and marks.of(before, user) in targets:  # changed by hand after a move
                        keep = user
            elif typed and name and marks.of(typed, name) not in marks.kept:
                target = self._moved_to(typed, name)
                if target:  # "add google.com" again is a change to the login that moved from there
                    website, came_from = target, typed
            result = vault.save(refs, website, username, password, label, agents)
            if keep is not None:
                marks.moved.pop(marks.of(typed, keep), None)
                marks.kept[marks.of(typed, name)] = True
                marks.save()
            return result, came_from

    def _moved_to(self, website: str, username: str) -> Optional[str]:
        """Where the login saved as ``website`` is now, if it was moved and nothing is saved at ``website``."""
        step, steps = self._marks.of(website, username), set()
        if step not in self._marks.moved:
            return None
        while step in self._marks.moved and step not in steps:
            steps.add(step)
            step = self._marks.moved[step]
        there = {_key(item) for item in self._vault.list()["items"]} - {None}
        if (website, username) in there:
            return None
        return next((w for w, u in there if u == username and self._marks.of(w, u) == step), None)

    def _website_of(self, value: Any) -> Optional[str]:
        try:
            return self._vault._website(value)
        except VaultProblem:
            return None  # the save says what's wrong with it

    async def remove(self, refs: Any) -> dict:
        return await asyncio.to_thread(self._remove, refs)

    def _remove(self, refs: Any) -> dict:
        with self._vault.lock:
            going = self._vault.logins_for(refs)
            result = self._vault.remove(refs)
            for website, username in going:
                self._marks.forget(website, username)
            self._marks.save()
        return result

    def dismiss(self, refs: Any) -> None:
        """The user keeps the website as it is."""
        going = _refs([{"profile_id": p, "handle": h} for p, h in self._vault._refs(refs)])
        for key, check in list(self._checks.items()):
            if check.refs & going:
                del self._checks[key]

    def annotate(self, items: list[dict]) -> None:
        for item in items:
            key = _key(item)
            check = self._checks.get(key) if key else None
            if check is not None and check.refs & _refs(item.get("refs")):  # not one removed and added again
                item["check"] = check.public()

    # ---- the look-up ------------------------------------------------------------------

    def saved(self, item: dict, before: Any = None, typed: Any = None, came_from: Optional[str] = None) -> None:
        """A save went through; ``before`` is the refs it changed, ``typed`` the website as sent and ``came_from``
        what was typed when the login was saved elsewhere. Adds ``item["check"]``."""
        key = _key(item)
        if key is None:
            return
        refs = _refs(item.get("refs"))
        chosen, seen_at = False, None
        for old_key, old in list(self._checks.items()):
            if old_key == key or old.refs & (refs | _refs(before)):
                if old.status == ASK and old.website == key[0]:
                    chosen, seen_at = True, old.page
                chosen = chosen or (old.chosen and old_key == key)
                del self._checks[old_key]
        check = self._checks[key] = _Check(CHECKING, refs, entered=came_from, chosen=chosen,
                                           kept=self._marks.of(*key) in self._marks.kept)
        item["check"] = check.public()
        task = asyncio.create_task(self._run(key, check, self._page_for(key[0], typed, seen_at)))
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    def _page_for(self, website: str, typed: Any, seen_at: Optional[str]) -> str:
        """What to look at: the exact page if one was typed, else where its field was last seen, else the website."""
        entered = parse_website(typed)
        if entered and urlsplit(entered.url).path.strip("/"):
            return entered.url
        return seen_at or self._pages.get(website, website)

    async def _run(self, key: tuple[str, str], check: _Check, address: str) -> None:
        try:
            found = await self._checker.check(address)  # an address, never the username or password
            # Remembered only for the website it belongs to, never for one that was merely suggested.
            if found.page and found.outcome in (SAME_SITE, SUBDOMAIN) and len(self._pages) < PAGES_KEPT:
                self._pages[found.origin] = found.page
            if self._checks.get(key) is not check:
                return  # saved again, or dismissed, meanwhile
            status = found.status
            if found.why in (NO_BROWSER, BUSY, INVALID):
                del self._checks[key]  # nothing was looked at, so nothing is claimed
            elif check.chosen and status in (FOUND, ASK):
                check.status = CONFIRMED  # it's where the sign-in page was seen; the user put it there
            elif status == FOUND and not check.kept:
                await self._move(key, check, found.origin)
            elif status in (FOUND, ASK):
                check.status, check.website, check.page = ASK, found.origin, found.page
            elif status == CONFIRMED and check.entered:
                check.status = FOUND  # it was saved where the earlier one had moved to
            else:
                check.status = status
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # its words could quote what's in the vault: only its kind
            log.error("Lekora: checking a login's sign-in page failed: %s", type(exc).__name__)
            if self._checks.get(key) is check:
                del self._checks[key]
        await self._changed()

    async def _move(self, key: tuple[str, str], check: _Check, website: str) -> None:
        try:
            item = await asyncio.to_thread(self._move_login, key, check.refs, website)
        except VaultProblem as exc:
            # One is already saved there, or the vault wouldn't take it: the user's to sort out.
            log.info("Lekora: a login wasn't moved to its sign-in page (%s)", exc.code)
            check.status, check.website = ASK, website
            return
        if self._checks.get(key) is check:
            del self._checks[key]
        if item is not None:  # None: changed or removed meanwhile
            self._checks.setdefault(_key(item), _Check(FOUND, _refs(item["refs"]), entered=key[0]))

    def _move_login(self, key: tuple[str, str], refs: frozenset, website: str) -> Optional[dict]:
        entered, username = key
        with self._vault.lock:
            item = self._vault.move(entered, username, [{"profile_id": p, "handle": h} for p, h in sorted(refs)],
                                    website)
            if item is not None:
                self._marks.moved[self._marks.of(entered, username)] = self._marks.of(item["website"], username)
                with contextlib.suppress(Exception):  # the move is done whatever the store says
                    self._marks.save()
        return item

    def close(self) -> None:
        for task in list(self._tasks):
            task.cancel()
        self._checker.close()
