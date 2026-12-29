"""Projects (spec: docs/projects.md, protocol §33): a name over things the user already has.

A project holds chats (put in by the user), Board tasks (added by the user, plus the hand-offs made in
those chats), files (added by the user, plus the ones sent in those chats) and documents (the artifacts
whose cards are in those chats). Only Lekora's own store is written; nothing goes to Hermes' config,
chats or board.

Several chats per agent (docs/multiple-chats.md): each is in a project or not on its own, by the
conversation it's on. A ``profile_id`` here that means a chat (``note``, ``switching``, ``typing``,
``chat_files``) takes its chat key; what's stored is by agent. A chat started in a project is put in it
by ``started``; no other chat is touched.

A chat stays in its project when Hermes compresses it into a new conversation: the saved id is moved to
the live one (Hermes' own compression lineage, ``records.lineage``) each time projects are read and every
few seconds, and the earlier ids are kept, because older messages are tagged with them. A chat deleted
elsewhere leaves its project.

The agent is told the project's name and goal, and the names of the added files and documents, on turns
in a chat that's in a project (``note``; AGENTS.md rule 7 exception): Hermes' per-turn chat instruction,
never part of the user's message. A turn must not
be told about the chat the agent is leaving (``switching``/``switched``), and the copy of the instruction
Hermes keeps for turns it starts itself is put right when a project changes (``repin``).

Nothing here imports Hermes. Every method blocks (run it in a thread), except ``typing``, ``has_chats``,
``switching``, ``switched``, ``changed``, ``check`` and ``watch``. ``_lock`` covers writes to Lekora's
own store only: Hermes is never read while it's held.
"""

from __future__ import annotations

import asyncio
import json
import logging
import threading
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Awaitable, Callable, Optional

from .artifacts import card, excerpt
from .files import FileStore
from .store import Store
from .threads import agent_of, from_wire, is_extra

log = logging.getLogger(__name__)

NAME_LIMIT, GOAL_LIMIT, MAX_PROJECTS = 60, 200, 100
MAX_ADDED_FILES = 200     # files the user adds to one project
NOTE_NAMES = 20           # files and documents named in the note
NOTE_NAME_CHARS = 60      # and how much of each name
DEFAULT_ICON = "\U0001F4C1"  # a folder
DEFAULT_PROFILE = "default"
CURRENT = "current"
TYPING_SECONDS = 15.0     # Hermes says an agent is working every couple of seconds
FOLLOW_SECONDS = 60.0     # with no phone connected, how often compressed chats are followed
GONE_GRACE_SECONDS = 600  # a chat Hermes doesn't have (yet) is left out this long before it's taken out
SWITCH_WAIT_SECONDS = 10.0
# Commands that put the agent's chat on another conversation, and answers that must not wait for one
# (a /new that asks "Confirm /new" switches only once it's answered).
SWITCH_COMMANDS = ("new", "reset", "resume", "sessions", "branch", "fork")
ANSWER_COMMANDS = ("approve", "always", "cancel", "deny", "stop")
NOTE_START = 'This chat is part of the user\'s project "'
TITLE_CHARS, DETAIL_CHARS = 200, 300

# The cards that wait for the user (the model and choice pickers don't).
WAITING_CARDS = ("approval", "question", "confirm", "login")
# Board columns -> a project task's states. "review" waits for someone: nobody is working on it.
STATUS = {"triage": "waiting", "todo": "waiting", "scheduled": "waiting", "ready": "waiting", "review": "waiting",
          "running": "working", "blocked": "blocked", "done": "done"}
ORDER = {"blocked": 0, "working": 1, "waiting": 2, "done": 3}


class ProjectError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def _unknown_project() -> ProjectError:
    return ProjectError("UNKNOWN_PROJECT", "That project isn't there any more")


def _unknown_chat() -> ProjectError:
    return ProjectError("UNKNOWN_CHAT", "That chat isn't one of this agent's")


def _unknown_task() -> ProjectError:
    return ProjectError("UNKNOWN_TASK", "That task isn't on the board any more")


def _line(value: Any, limit: int) -> str:
    text = " ".join(str(value or "").split())
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


def _name(value: Any) -> str:
    name = " ".join(value.split()) if isinstance(value, str) else ""
    if not name:
        raise ProjectError("INVALID_REQUEST", "Give the project a name")
    if len(name) > NAME_LIMIT:
        raise ProjectError("INVALID_REQUEST", f"Keep the name to {NAME_LIMIT} characters or fewer")
    return name


def _goal(value: Any) -> str:
    if value is None:
        return ""
    if not isinstance(value, str):
        raise ProjectError("INVALID_REQUEST", "The goal must be words")
    goal = " ".join(value.split())
    if len(goal) > GOAL_LIMIT:
        raise ProjectError("INVALID_REQUEST", f"Keep the goal to {GOAL_LIMIT} characters or fewer")
    return goal


def _icon(value: Any) -> str:
    """One emoji; anything that plainly isn't one (words, plain punctuation) is the folder."""
    icon = value.strip() if isinstance(value, str) else ""
    if not icon or len(icon) > 16 or icon.isascii() or any(c.isalpha() or c.isspace() for c in icon):
        return DEFAULT_ICON
    return icon


def _command(text: Any) -> tuple[str, list[str]]:
    """(``new``, its arguments) of a typed slash command; ("", []) for anything else."""
    words = text.split() if isinstance(text, str) else []
    if not words or not text.startswith("/"):
        return "", []
    return words[0][1:].lower(), words[1:]


def _destination(command: str, args: list[str]) -> Optional[str]:
    """For a command that lists chats unless one is named (/resume, /sessions): the one named."""
    words = list(args)
    if command == "sessions":  # Hermes' own words for listing and searching
        while words and words[0].lower() in ("list", "ls", "browse", "all", "--all", "full", "--full"):
            words.pop(0)
        if words and words[0].lower() in ("search", "find"):
            return None
    return words[0] if words else None


def renote(prompt: Optional[str], note: Optional[str]) -> Optional[str]:
    """A per-turn chat instruction with its project note swapped for ``note`` (None: taken out); every
    other part (call, voice) stays as it was."""
    parts = [p for p in prompt.split("\n\n") if not p.startswith(NOTE_START)] if prompt else []
    if note:
        parts.append(note)
    return "\n\n".join(parts) or None


def _seconds(iso: Any) -> Optional[float]:
    try:
        parsed = datetime.fromisoformat(str(iso).replace("Z", "+00:00"))
    except ValueError:
        return None
    return (parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)).timestamp()


@dataclass
class _Held:
    """What one project holds right now."""
    chats: list[tuple[str, str]] = field(default_factory=list)   # (agent, the conversation now)
    tasks: list[dict] = field(default_factory=list)
    files: list[dict] = field(default_factory=list)              # added ones and the chats', newest first
    documents: list[dict] = field(default_factory=list)          # artifacts, the one changed last first
    needs: list[dict] = field(default_factory=list)              # waiting cards, newest first
    busy: int = 0                                                # chats with a turn running


class Projects:
    """``chats``: ChatSessions (its ``registry``, when there is one, keeps several chats per agent). ``boards``: Hermes' board (kanban.HermesBoards' shape), None when there
    is none. ``changed``: tells every phone to ask again. ``starts_fresh(agent)``: whether Hermes will
    answer the agent's next message in a new conversation. ``repin(agent, conversation, note)``: puts
    the note right in what Hermes keeps for its own turns (called on the event loop). ``path_of(row)``:
    where a stored file is on this machine (FileStore.path_of)."""

    def __init__(self, store: Store, chats: Any, profiles: Callable[[], list[str]], boards: Any = None,
                 changed: Optional[Callable[[], Awaitable[None]]] = None,
                 starts_fresh: Optional[Callable[[str], bool]] = None,
                 repin: Optional[Callable[[str, str, Optional[str]], None]] = None,
                 clock: Callable[[], float] = time.time,
                 path_of: Optional[Callable[[dict], Path]] = None) -> None:
        self.store = store
        self._path_of = path_of
        self.chats = chats
        self.boards = boards
        self._profiles = profiles
        self._changed = changed
        self._starts_fresh = starts_fresh
        self._repin = repin
        self._clock = clock
        self._lock = threading.RLock()         # one change to the memberships at a time
        # chat key -> (the conversation it's leaving, until when its next turn waits for the new one)
        self._switching: dict[str, tuple[str, float]] = {}
        self._typing: dict[str, float] = {}    # chat key -> when it last said it's working
        self._seen: Optional[str] = None       # what phones were last told about

    # ---- chats ------------------------------------------------------------------------

    def _keys(self, profile_id: str) -> list[str]:
        """The agent's chats: the main one, then the others."""
        registry = getattr(self.chats, "registry", None)
        if registry is None:
            return [profile_id]
        return [profile_id, *(c.key for c in registry.list(profile_id) if is_extra(c.key))]

    def _currents(self, profile_id: str) -> list[str]:
        """The conversations Hermes has the agent's chats on now."""
        return [session for session in map(self.chats.current, self._keys(profile_id)) if session]

    async def started(self, chat_key: str, session_id: Optional[str]) -> None:
        """Call after ``ChatRegistry.ready``: a chat started in a project goes into it, with the conversation
        it was given (None: not yet, so it's kept for the next message). Nothing else moves."""
        registry = getattr(self.chats, "registry", None)
        if registry is None or not session_id:
            return
        project_id = registry.take_project(chat_key)
        if not project_id:
            return
        profile_id = agent_of(chat_key)

        def put() -> bool:
            ids = self._lineage(profile_id, session_id)
            with self._lock:
                if self.store.get_project(project_id) is None:
                    return False  # deleted meanwhile
                self._put(profile_id, ids, project_id)
                return True

        if await asyncio.to_thread(put):
            await self.changed()

    def _lineage(self, profile_id: str, session_id: str) -> list[str]:
        """The chat's ids, oldest first, the live one last."""
        records = self.chats.records
        if records is None or not hasattr(records, "lineage"):
            return [session_id]
        try:
            ids = records.lineage(profile_id, session_id)
        except Exception:
            log.warning("Lekora: couldn't follow %s's chat %s", profile_id, session_id, exc_info=True)
            ids = []
        return ids if ids and session_id in ids else [session_id]

    def _states(self, profile_id: str, ids: list[str]) -> Optional[dict[str, dict]]:
        records = self.chats.records
        if records is None or not hasattr(records, "states"):
            return None
        try:
            return records.states(profile_id, ids)
        except Exception:
            log.warning("Lekora: couldn't check %s's chats", profile_id, exc_info=True)
            return None

    def _move(self, row: dict, ids: list[str]) -> None:
        """Saves a chat under the conversation Hermes has it on now (``ids``: its lineage)."""
        old, new = row["session_id"], ids[-1]
        with self._lock:
            now = next((r for r in self.store.project_chats(row["profile_id"]) if r["session_id"] == old), None)
            if now is None:
                return  # taken out meanwhile
            earlier = [i for i in dict.fromkeys(now["earlier"] + ids) if i != new]
            self.store.put_project_chat(row["profile_id"], new, now["project_id"], earlier,
                                        added_at=now["added_at"], replaces=old)
        log.info("Lekora: Hermes shortened %s's chat %s into %s; it stays in its project", row["profile_id"], old, new)

    def follow(self, profile_id: Optional[str] = None) -> tuple[list[dict], dict[str, Optional[dict]]]:
        """Every chat in a project (of one agent, or all) as it is now: compressed ones moved to their new
        conversation, ones deleted elsewhere taken out. Returns the chats Hermes has (or may have) and,
        per agent, what it said about them (None: its records can't be read)."""
        by_agent: dict[str, list[dict]] = {}
        for row in self.store.project_chats(profile_id):
            by_agent.setdefault(row["profile_id"], []).append(row)
        said: dict[str, Optional[dict]] = {}
        here: list[dict] = []
        for pid, rows in by_agent.items():
            currents = self._currents(pid)
            ids = [r["session_id"] for r in rows] + currents
            states = self._states(pid, ids)
            moved = False
            for row in rows:
                state = (states or {}).get(row["session_id"])
                if state and state["compressed"]:  # only these have somewhere to be followed to
                    lineage = self._lineage(pid, row["session_id"])
                    if lineage[-1] != row["session_id"]:
                        self._move(row, lineage)
                        moved = True
            if moved:
                rows = self.store.project_chats(pid)
                states = self._states(pid, [r["session_id"] for r in rows] + currents)
            said[pid] = states
            for row in rows:
                if states is None or row["session_id"] in states or row["session_id"] in currents:
                    here.append(row)
                elif states and self.store.now().timestamp() - row["added_at"] >= GONE_GRACE_SECONDS:
                    # (Only when Hermes has others of them: an empty database takes nothing out.)
                    self._take_out(row)
        here.sort(key=lambda r: r["added_at"])
        return here, said

    def _take_out(self, row: dict) -> None:
        with self._lock:
            self.store.remove_project_chat(row["profile_id"], row["session_id"])
            self.store.update_project(row["project_id"])
        log.info("Lekora: %s's chat %s was deleted elsewhere; it left its project", row["profile_id"], row["session_id"])

    def has_chats(self, profile_id: str) -> bool:
        """Whether any chat of this agent (or of the chat's agent) is in a project."""
        return bool(self.store.project_chats(agent_of(profile_id)))

    def note(self, profile_id: str) -> Optional[str]:
        """The chat instruction for this chat's next turn: the project it's in, or None."""
        session = self.chats.current(profile_id)
        rows = self.store.project_chats(agent_of(profile_id)) if session else []
        if not rows:
            return None
        if self._starts_fresh is not None:
            try:
                if self._starts_fresh(profile_id):
                    return None  # the message opens a new conversation, which is in no project
            except Exception:
                log.debug("Lekora: couldn't tell whether %s starts a new chat", profile_id, exc_info=True)
        project = self._project_of(profile_id, session, rows)
        if project is None:
            return None
        # The user's words, one line each, quoted as what they are: a name, a goal and names of files.
        name = " ".join(project["name"].split()).replace('"', "'")
        goal = " ".join(project["goal"].split())
        note = f'{NOTE_START}{name}".' + (f" Its goal: {goal}" if goal else "")
        try:
            listed = self._listed(project["project_id"])
        except Exception:
            log.warning("Lekora: couldn't list a project's files for the agent", exc_info=True)
            listed = ""
        if listed and goal and not goal.endswith((".", "!", "?")):
            note += "."
        return note + listed  # one paragraph: renote() tells the parts apart by blank lines

    def _project_of(self, profile_id: str, session: str, rows: list[dict]) -> Optional[dict]:
        """The project of the conversation this chat is on; ``rows``: its agent's chats in projects."""
        row = next((r for r in rows if session in (r["session_id"], *r["earlier"])), None)
        if row is None:  # compressed since last looked: only this chat's own history is read
            ids = self._lineage(agent_of(profile_id), session)
            row = self._matching(rows, ids)
            if row is not None and row["session_id"] in ids and ids[-1] != row["session_id"]:
                self._move(row, ids)
        return self.store.get_project(row["project_id"]) if row else None

    def _listed(self, project_id: str) -> str:
        """The note's last part: the names of the added files and the documents; "" when there are none.
        Read on every turn, so only the store (no boards, no look at the chats' state)."""
        names = [file["name"] for file, _ in self._added(self.store.project_files(project_id))]
        # Newest made first, not newest changed: an edit mustn't reorder the agent's instruction.
        documents = self._documents(self._where(self.store.project_chats(), project_id)).get(project_id, [])
        made = {d["artifact_id"]: str((self.store.get_artifact(d["artifact_id"]) or {}).get("created_at") or "")
                for d in documents}
        names += [d["title"] for d in sorted(documents, key=lambda d: made[d["artifact_id"]], reverse=True)]
        if not names:
            return ""
        quoted = ", ".join('"' + _line(n, NOTE_NAME_CHARS).replace('"', "'") + '"' for n in names[:NOTE_NAMES])
        if len(names) > NOTE_NAMES:
            quoted += f" and {len(names) - NOTE_NAMES} more"
        return (f" Files and documents in it: {quoted}. Read them with the lekora_project_files tool, "
                "or `lekora project-files`.")

    # ---- a chat being left (/new, /resume, /branch) -----------------------------------------

    def switching(self, profile_id: str, text: Any) -> bool:
        """``text`` is about to be handed to Hermes. When it's a command that puts this chat on
        another conversation, the next turn waits for that (``switched``). Whether it is one."""
        command, args = _command(text)
        if command not in SWITCH_COMMANDS:
            return False
        lists = command in ("resume", "sessions")
        named = _destination(command, args) if lists else None
        if lists and named is None:
            return False  # only listing them
        before = self.chats.current(profile_id)
        if before and named != before and self.has_chats(profile_id):
            self._switching[profile_id] = (before, time.monotonic() + SWITCH_WAIT_SECONDS)
        return True

    async def switched(self, profile_id: str, text: Any = None) -> bool:
        """Waits while a switch is under way. False: Hermes never moved, so what chat this turn lands in
        isn't known and nothing may be said about one."""
        pending = self._switching.get(profile_id)
        if pending is None:
            return True
        before, until = pending
        if time.monotonic() >= until:
            del self._switching[profile_id]  # asked long ago and never done: nothing is under way
            return True
        if _command(text)[0] in ANSWER_COMMANDS:
            return False
        while self.chats.current(profile_id) == before and time.monotonic() < until:
            await asyncio.sleep(0.05)
        moved = self.chats.current(profile_id) != before
        if self._switching.get(profile_id) is pending:
            del self._switching[profile_id]
        return moved

    def _leaving(self, profile_id: str) -> bool:
        pending = self._switching.get(profile_id)
        return bool(pending and time.monotonic() < pending[1] and self.chats.current(profile_id) == pending[0])

    # ---- chats in and out -------------------------------------------------------------------

    def _resolve_chat(self, profile_id: Any, session_id: Any, chat_id: Any = None) -> tuple[str, str]:
        """(agent, conversation id) from a request; "current" is the one the agent's chat is on
        (``chat_id``: which of its chats, else the main one)."""
        if not isinstance(profile_id, str) or profile_id not in self._profiles():
            raise ProjectError("UNKNOWN_PROFILE", "Unknown agent")
        if session_id == CURRENT:
            try:
                key = from_wire(profile_id, chat_id)
            except ValueError:
                raise ProjectError("INVALID_REQUEST", "That chat isn't one of this agent's")
            registry = getattr(self.chats, "registry", None)
            session_id = self.chats.current(key) or (registry.session(key) if registry is not None else None)
        if not isinstance(session_id, str) or not session_id:
            raise _unknown_chat()
        return profile_id, session_id

    def _check_chat(self, profile_id: str, session_id: str) -> None:
        if session_id not in self._currents(profile_id) and self.chats.find(profile_id, session_id) is None:
            raise _unknown_chat()

    @staticmethod
    def _matching(rows: list[dict], ids: list[str]) -> Optional[dict]:
        wanted = set(ids)
        return next((r for r in rows if wanted.intersection([r["session_id"], *r["earlier"]])), None)

    def _rows_of(self, profile_id: str, ids: list[str]) -> list[dict]:
        wanted = set(ids)
        return [r for r in self.store.project_chats(profile_id)
                if wanted.intersection([r["session_id"], *r["earlier"]])]

    def _put(self, profile_id: str, ids: list[str], project_id: Optional[str]) -> str:
        """Puts a chat (``ids``: its lineage) in a project (None: takes it out); returns its conversation
        id now. Call with ``_lock`` held."""
        earlier = dict.fromkeys(ids)
        for row in self._rows_of(profile_id, ids):
            earlier.update(dict.fromkeys([*row["earlier"], row["session_id"]]))
            self.store.remove_project_chat(profile_id, row["session_id"])
            if row["project_id"] != project_id:
                self.store.update_project(row["project_id"])
        if project_id is not None:
            self.store.put_project_chat(profile_id, ids[-1], project_id, [i for i in earlier if i != ids[-1]])
            self.store.update_project(project_id)
        return ids[-1]

    def forget_chat(self, profile_id: str, session_id: str) -> bool:
        """A deleted chat leaves its project. Whether it was in one."""
        with self._lock:
            rows = self._rows_of(profile_id, [session_id])
            for row in rows:
                self.store.remove_project_chat(profile_id, row["session_id"])
                self.store.update_project(row["project_id"])
            return bool(rows)

    def typing(self, profile_id: str, active: bool) -> None:
        if active:
            self._typing[profile_id] = self._clock()
        else:
            self._typing.pop(profile_id, None)

    def _busy(self, profile_id: str, session_id: str, states: Optional[dict]) -> bool:
        for key, at in list(self._typing.items()):
            if agent_of(key) == profile_id and self._clock() - at < TYPING_SECONDS \
                    and self.chats.current(key) == session_id:
                return True
        return bool(((states or {}).get(session_id) or {}).get("active"))

    # ---- what a project holds -----------------------------------------------------------

    def _where(self, rows: list[dict], project_id: Optional[str] = None) -> dict[str, dict[str, tuple[str, str]]]:
        """{agent: {any id a chat in a project has had: (project, its conversation now)}}, from the
        saved ``rows``, of one project or all."""
        known = set(self._profiles())
        where: dict[str, dict[str, tuple[str, str]]] = {}
        for row in rows:
            if row["profile_id"] in known and project_id in (None, row["project_id"]):
                ids = where.setdefault(row["profile_id"], {})
                for one in (*row["earlier"], row["session_id"]):
                    ids[one] = (row["project_id"], row["session_id"])
        return where

    def lists_file(self, file_id: str) -> bool:
        """Whether some project lists this file (added to it, or sent in one of its chats), so it may
        go with a message to any agent. Only the store is searched, but for a message saved without
        its conversation."""
        if self.store.is_project_file(file_id):
            return True
        where = self._where(self.store.project_chats())
        removed = self.store.removed_project_files()
        for sent in self.store.file_messages(file_id):
            ids = where.get(sent["profile_id"])
            if not ids:
                continue
            found = ids.get(sent["session"] or self.chats.session_of(sent["profile_id"], {}, sent["created_at"]))
            if found and (found[0], file_id) not in removed:
                return True
        return False

    def _added(self, rows: list[dict]) -> list[tuple[dict, dict]]:
        """(stored file, its project_files row) for each added file that's here."""
        out = []
        for row in rows:
            file = self.store.get_file(row["file_id"])
            if file is not None and file["status"] == "ready":
                out.append((file, row))
        return out

    @staticmethod
    def _added_entry(file: dict, added_at: float) -> dict:
        return {**FileStore.describe(file), "added": True, "at": int(added_at)}

    def _documents(self, where: dict[str, dict[str, tuple[str, str]]]) -> dict[str, list[dict]]:
        """Each project's documents: the artifacts whose cards are in its chats, one each, as they are
        now, the one changed last first. ``where``: {agent: {any id a chat has had: (project, its
        conversation now)}}."""
        cards: dict[str, dict[str, tuple[int, str, str]]] = {}  # project -> {artifact: (seq, agent, chat)}
        for profile_id, ids in where.items():
            for found in self.store.project_artifact_cards(profile_id, list(ids)):
                session = found["session"] or self.chats.session_of(profile_id, {}, found["created_at"])
                if session not in ids:
                    continue
                project, sid = ids[session]
                mine = cards.setdefault(project, {})
                artifact_id = str(found["artifact_id"])
                if artifact_id not in mine or found["seq"] > mine[artifact_id][0]:
                    mine[artifact_id] = (found["seq"], profile_id, sid)
        out: dict[str, list[dict]] = {}
        for project, found_cards in cards.items():
            documents = []
            for artifact_id, (seq, profile_id, sid) in found_cards.items():
                row = self.store.get_artifact(artifact_id)
                if row is None or row["profile_id"] != profile_id:
                    continue  # gone, or not this agent's: it couldn't be opened under it
                documents.append((str(row.get("updated_at") or ""), seq,
                                  {**card(row), "profile_id": profile_id, "session_id": sid}))
            out[project] = [d for _, _, d in sorted(documents, key=lambda d: d[:2], reverse=True)]
        return out

    def _gather(self) -> dict[str, _Held]:
        """Every project's chats, files, documents, waiting cards and tasks, read once for all of them."""
        rows, states = self.follow()
        held: dict[str, _Held] = {p["project_id"]: _Held() for p in self.store.list_projects()}
        rows = [r for r in rows if r["project_id"] in held]
        where = self._where(rows)
        for row in rows:
            project, pid, sid = row["project_id"], row["profile_id"], row["session_id"]
            if pid not in where:
                continue  # an agent that isn't offered
            held[project].chats.append((pid, sid))
            held[project].busy += int(self._busy(pid, sid, states.get(pid)))

        added: dict[str, dict[tuple[str, str], dict]] = {p: {} for p in held}   # project -> {(board, task): how}
        for row in self.store.project_tasks():
            if row["project_id"] in added:
                added[row["project_id"]][(row["board"], row["task_id"])] = {"added": "board", "at": row["added_at"]}

        files: dict[str, dict[str, tuple[int, dict]]] = {p: {} for p in held}   # project -> {file: (seq, file)}
        documents = self._documents(where)
        listed = {p: {d["artifact_id"] for d in found} for p, found in documents.items()}
        needs: dict[str, list[tuple[int, dict]]] = {p: [] for p in held}
        for pid, ids in where.items():
            for event in self.store.project_events(pid, list(ids)):
                payload = event.payload
                session = payload.get("session") or self.chats.session_of(pid, payload, event.created_at)
                if session not in ids:
                    continue
                project, sid = ids[session]
                at = _seconds(event.created_at) or 0
                self._files_of(files[project], event, pid, sid, at, listed.get(project, set()))
                need = self._need_of(payload, pid, sid)
                if need is not None:
                    needs[project].append((event.seq, need))
                for helper in (payload.get("delegation") or {}).get("helpers") or []:
                    if helper.get("task"):  # a Board hand-off (a sub-agent's work has no task)
                        key = (str(helper.get("board") or ""), str(helper["task"]))
                        added[project][key] = {"added": "handoff", "at": at}
        mine: dict[str, list[dict]] = {}
        for file, row in self._added(self.store.project_files()):
            mine.setdefault(row["project_id"], []).append(self._added_entry(file, row["added_at"]))
        removed = self.store.removed_project_files()
        for project, found in files.items():  # all newest first; one per file, an added one wins
            own = mine.get(project, [])
            left_out = {f["file_id"] for f in own} | {file_id for p, file_id in removed if p == project}
            sent = [{**f, "added": False} for _, f in sorted(found.values(), key=lambda f: f[0], reverse=True)
                    if f["file_id"] not in left_out]
            held[project].files = sorted(own + sent, key=lambda f: f["at"], reverse=True)
            held[project].documents = documents.get(project, [])
            held[project].needs = [n for _, n in sorted(needs[project], key=lambda n: n[0], reverse=True)]
        self._tasks_of(held, added)
        return held

    def _files_of(self, found: dict, event: Any, profile_id: str, session_id: str, at: float,
                  documents: set[str]) -> None:
        """``documents``: the project's; a file that is a copy of one (From Project) isn't listed again."""
        payload = event.payload
        if payload.get("voice"):
            return  # a voice note is something said, not a file sent
        for file in payload.get("files") or []:
            row = self.store.get_file(str(file.get("file_id") or ""))
            if row is None or row["status"] != "ready" or row["origin"].removeprefix("copy:") in documents:
                continue
            entry = {**file, "profile_id": profile_id, "session_id": session_id, "at": int(at)}
            if payload.get("role") == "user" or row["origin"] != "agent":
                entry["by_user"] = True  # the agent whose chat it is didn't make it
            found[row["file_id"]] = (event.seq, entry)

    def _need_of(self, payload: dict, profile_id: str, session_id: str) -> Optional[dict]:
        card = payload.get("card") or {}
        if card.get("status") != "pending" or card.get("kind") not in WAITING_CARDS:
            return None
        expires = _seconds(card.get("expires_at")) if card.get("expires_at") else None
        if expires is not None and expires < self._clock():
            return None
        kind = card["kind"]
        if kind == "question":
            title, detail = card.get("question"), None
        elif kind == "confirm":
            title, detail = card.get("title"), card.get("description")
        elif kind == "approval":
            title, detail = payload.get("text"), card.get("description")
        else:
            title, detail = payload.get("text"), None
        need = {"kind": "card", "profile_id": profile_id, "session_id": session_id,
                "title": _line(title or payload.get("text"), TITLE_CHARS)}
        if detail:
            need["detail"] = _line(detail, DETAIL_CHARS)
        return need

    def _tasks_of(self, held: dict[str, _Held], added: dict[str, dict]) -> None:
        """The tasks as the board has them now; one that's gone is left out."""
        if self.boards is None:
            return
        wanted: dict[str, set[str]] = {}
        for tasks in added.values():
            for board, task_id in tasks:
                wanted.setdefault(board, set()).add(task_id)
        nowhere = wanted.pop("", set())  # a hand-off whose card doesn't name its board yet
        if nowhere:
            for slug in self._slugs():
                wanted.setdefault(slug, set()).update(nowhere)
        found: dict[tuple[str, str], dict] = {}
        for board, ids in wanted.items():
            found.update(self._read_board(board, sorted(ids)))
        for project, tasks in added.items():
            entries: dict[tuple[str, str], tuple[float, dict]] = {}
            for (board, task_id), how in tasks.items():
                if not board:
                    board = next((b for b, t in found if t == task_id), "")
                task = found.get((board, task_id))
                if task is None:
                    continue
                at, kind = how["at"], how["added"]
                if (board, task_id) in entries:  # added by hand and handed off: a hand-off (it can't be removed)
                    first, other = entries[(board, task_id)]
                    at = min(at, first)
                    kind = "handoff" if "handoff" in (kind, other["added"]) else "board"
                entries[(board, task_id)] = (at, {**task, "added": kind})
            held[project].tasks = [task for _, task in sorted(entries.values(),
                                                              key=lambda e: (ORDER[e[1]["status"]], e[0]))]

    def _slugs(self) -> list[str]:
        try:
            return [b["slug"] for b in self.boards.boards()]
        except Exception:
            log.debug("Lekora: boards unreadable", exc_info=True)
            return []

    def _read_board(self, board: str, task_ids: list[str]) -> dict[tuple[str, str], dict]:
        try:
            self.boards.resolve(board)  # a removed board must not be made again by opening it
        except Exception:
            return {}
        try:
            rows = self.boards.follow(board, task_ids)
        except Exception:
            log.warning("Lekora: couldn't read board %s", board, exc_info=True)
            return {}
        out: dict[tuple[str, str], dict] = {}
        for row in rows:
            if "title" not in row:
                continue  # deleted
            if row.get("status") == "archived":
                if not row.get("completed_at"):
                    continue  # put away unfinished: no longer a task of the project
                status = "done"
            else:
                status = STATUS.get(str(row.get("status") or ""), "waiting")
            detail = {"working": row.get("doing"), "done": row.get("summary")}.get(status)
            if status == "blocked":
                try:
                    detail = self.boards.card(board, row["id"]).get("needs")
                except Exception:
                    log.debug("Lekora: couldn't read what %s waits for", row["id"], exc_info=True)
                detail = detail or row.get("error")
            task = {"board": board, "task_id": row["id"], "title": _line(row.get("title"), TITLE_CHARS),
                    "status": status}
            if row.get("assignee"):
                task["profile_id"] = str(row["assignee"])
            if detail:
                task["detail"] = _line(detail, DETAIL_CHARS)
            out[(board, row["id"])] = task
        return out

    def _summary(self, project: dict, held: _Held) -> dict:
        agents = {pid for pid, _ in held.chats} | {t.get("profile_id") for t in held.tasks}
        return {
            "instance_id": self.store.instance_id, "profile_id": project["profile_id"],
            "project_id": project["project_id"], "name": project["name"], "icon": project["icon"],
            "goal": project["goal"], "created_at": int(project["created_at"]),
            "updated_at": int(project["updated_at"]),
            "agents": [p for p in self._profiles() if p in agents],
            "chats": [{"profile_id": pid, "session_id": sid} for pid, sid in held.chats],
            "tasks_done": sum(1 for t in held.tasks if t["status"] == "done"),
            "tasks_total": len(held.tasks),
            "needs_you": len(held.needs) + sum(1 for t in held.tasks if t["status"] == "blocked"),
            "working": held.busy + sum(1 for t in held.tasks if t["status"] == "working"),
        }

    def _project(self, project_id: Any) -> dict:
        project = self.store.get_project(project_id) if isinstance(project_id, str) else None
        if project is None:
            raise _unknown_project()
        return project

    def _one(self, project_id: str) -> dict:
        held = self._gather()
        return self._summary(self._project(project_id), held.get(project_id) or _Held())

    # ---- requests ----------------------------------------------------------------------

    def list(self) -> dict:
        held = self._gather()
        projects = self.store.list_projects()
        if self._seen is None:
            self._seen = self._signature(held)  # what the phone now knows
        return {"projects": [self._summary(p, held.get(p["project_id"]) or _Held()) for p in projects]}

    def get(self, project_id: Any) -> dict:
        project = self._project(project_id)
        held = self._gather().get(project["project_id"]) or _Held()
        chats = []
        for pid, sid in held.chats:
            chat = self.chats.find(pid, sid)
            if chat is not None and (chat.get("messages") or chat.get("current")):
                chats.append(chat)  # as in All Chats: an empty chat left behind isn't listed
        chats.sort(key=lambda c: c.get("last_at") or 0, reverse=True)
        blocked = [{"kind": "task", "profile_id": t.get("profile_id") or project["profile_id"], "board": t["board"],
                    "task_id": t["task_id"], "title": t["title"], **({"detail": t["detail"]} if t.get("detail") else {})}
                   for t in held.tasks if t["status"] == "blocked"]
        return {"project": self._summary(project, held), "chats": chats, "tasks": held.tasks, "files": held.files,
                "documents": [self._with_excerpt(d) for d in held.documents], "needs": held.needs + blocked,
                "can_add_files": True}

    def _with_excerpt(self, document: dict) -> dict:
        latest = self.store.artifact_version(document["artifact_id"])
        start = excerpt(document["kind"], latest["content"]) if latest else None
        return {**document, "excerpt": start} if start else document

    def create(self, data: dict) -> dict:
        name, icon, goal = _name(data.get("name")), _icon(data.get("icon")), _goal(data.get("goal"))
        chat = data.get("chat")
        profile_id, ids = DEFAULT_PROFILE, None
        if chat is not None:
            if not isinstance(chat, dict):
                raise ProjectError("INVALID_REQUEST", "Which chat?")
            profile_id, session_id = self._resolve_chat(chat.get("profile_id"), chat.get("session_id"),
                                                        chat.get("chat_id"))
            self._check_chat(profile_id, session_id)
            ids = self._lineage(profile_id, session_id)
        with self._lock:
            if len(self.store.list_projects()) >= MAX_PROJECTS:
                raise ProjectError("INVALID_REQUEST", f"There can be {MAX_PROJECTS} projects at most. Delete one first.")
            project_id = "p_" + uuid.uuid4().hex[:12]
            self.store.add_project(project_id, profile_id, name, icon, goal)
            if ids is not None:
                self._put(profile_id, ids, project_id)
        return {"project": self._one(project_id)}

    def update(self, data: dict) -> dict:
        with self._lock:
            project_id = self._project(data.get("project_id"))["project_id"]
            fields: dict[str, str] = {}
            for key, clean in (("name", _name), ("icon", _icon), ("goal", _goal)):
                if data.get(key) is not None:
                    fields[key] = clean(data[key])
            if fields:
                self.store.update_project(project_id, **fields)
        return {"project": self._one(project_id)}

    def delete(self, data: dict) -> dict:
        with self._lock:
            project_id = self._project(data.get("project_id"))["project_id"]
            self.store.delete_project(project_id)
        return {"project_id": project_id}

    def assign(self, data: dict) -> dict:
        project_id = data.get("project_id")  # null (or left out): take the chat out
        profile_id, session_id = self._resolve_chat(data.get("profile_id"), data.get("session_id"),
                                                    data.get("chat_id"))
        if project_id is not None:
            self._project(project_id)
            self._check_chat(profile_id, session_id)
        ids = self._lineage(profile_id, session_id)
        if project_id is None and not self._rows_of(profile_id, ids):
            self._check_chat(profile_id, session_id)  # nothing to take out: still only this agent's chats
        with self._lock:
            if project_id is not None:
                self._project(project_id)  # still there
            session_id = self._put(profile_id, ids, project_id)
        return {"profile_id": profile_id, "session_id": session_id, "project_id": project_id}

    def task(self, data: dict) -> dict:
        task_id, board, on = data.get("task_id"), data.get("board"), data.get("on")
        project = self._project(data.get("project_id"))
        project_id = project["project_id"]
        if not isinstance(on, bool):
            raise ProjectError("INVALID_REQUEST", "Add the task or remove it?")
        if not isinstance(task_id, str) or not task_id:
            raise _unknown_task()
        if self.boards is None:
            raise ProjectError("UNAVAILABLE", "The board isn't available on this Hermes instance")
        try:
            board = self.boards.resolve(board)
        except Exception:
            if on or not isinstance(board, str):  # removing from a board that's gone still tidies up
                raise _unknown_task()
        if on:
            if not self._read_board(board, [task_id]):
                raise _unknown_task()
        else:
            held = self._gather().get(project_id) or _Held()
            if any(t["added"] == "handoff" and (t["board"], t["task_id"]) == (board, task_id) for t in held.tasks):
                raise ProjectError("INVALID_REQUEST", "A hand-off from one of the project's chats can't be removed")
        with self._lock:
            self._project(project_id)  # still there
            if on:
                self.store.add_project_task(project["profile_id"], project_id, board, task_id)
                self.store.update_project(project_id)
            elif self.store.remove_project_task(project_id, board, task_id):
                self.store.update_project(project_id)
        return {"project": self._one(project_id)}

    # ---- files the user adds ------------------------------------------------------------

    def files_add(self, data: dict) -> dict:
        file_id, replaces = data.get("file_id"), data.get("replaces")
        with self._lock:
            project = self._project(data.get("project_id"))
            project_id = project["project_id"]
            file = self.store.get_file(file_id) if isinstance(file_id, str) else None
            if file is None or file["status"] != "ready":
                raise ProjectError("UNKNOWN_FILE", "That file didn't arrive; send it again")
            have = {r["file_id"]: r["added_at"] for r in self.store.project_files(project_id)}
            if file_id not in have and (file["profile_id"] != DEFAULT_PROFILE or file["origin"] == "agent"):
                raise ProjectError("INVALID_REQUEST", "Upload the file to the default agent to add it to a project")
            if replaces is not None and not (isinstance(replaces, str) and replaces in have):
                if file_id not in have:  # else: asked again after it was done
                    raise ProjectError("UNKNOWN_FILE", "The file it replaces isn't in this project any more")
                replaces = None
            swapping = replaces is not None and replaces != file_id
            if file_id not in have and not swapping and len(have) >= MAX_ADDED_FILES:
                raise ProjectError("INVALID_REQUEST",
                                   f"A project can have {MAX_ADDED_FILES} added files. Remove one first.")
            if file_id not in have:
                self.store.add_project_file(project["profile_id"], project_id, file_id)
            if swapping:
                self.store.remove_project_file(project_id, replaces)
            if file_id not in have or swapping:
                self.store.update_project(project_id)
            added_at = next(r["added_at"] for r in self.store.project_files(project_id) if r["file_id"] == file_id)
        return {"project_id": project_id, "file": self._added_entry(file, added_at)}

    def files_remove(self, data: dict) -> dict:
        file_id = data.get("file_id")
        with self._lock:
            project_id = self._project(data.get("project_id"))["project_id"]
            if not isinstance(file_id, str) or not self.store.remove_project_file(project_id, file_id):
                raise ProjectError("UNKNOWN_FILE", "That file wasn't added to this project")
            self.store.update_project(project_id)
        return {"project_id": project_id, "file_id": file_id}

    # ---- for the agent's tool -----------------------------------------------------------

    def _current(self, profile_id: str) -> Optional[tuple[dict, _Held]]:
        """(the project, what it holds) for this chat now; None when it's in none."""
        session = self.chats.current(profile_id)
        rows = self.store.project_chats(agent_of(profile_id)) if session else []
        project = self._project_of(profile_id, session, rows) if rows else None
        if project is None:
            return None
        return project, self._gather().get(project["project_id"]) or _Held()

    def chat_files(self, profile_id: str) -> Optional[dict]:
        """The files and documents of the project this chat is in (None: in none). Each
        file has its ``path`` on this machine; added files come first, then newest first."""
        found = self._current(profile_id)
        if found is None:
            return None
        project, held = found
        files = []
        for entry in sorted(held.files, key=lambda f: not f["added"]):
            row = self.store.get_file(entry["file_id"])
            if row is None:
                continue
            path = str(Path(self._path_of(row)).absolute()) if self._path_of is not None else ""
            files.append({"file_id": row["file_id"], "name": row["name"], "mime": row["mime"],
                          "size": int(row["size"]), "added": entry["added"], "path": path})
        documents = [{k: d[k] for k in ("artifact_id", "title", "kind", "profile_id")} for d in held.documents]
        return {"project": project["name"], "files": files, "documents": documents}

    def chat_document(self, profile_id: str, artifact_id: str) -> Optional[dict]:
        """A document's latest version, only when it's one of the documents of the project this chat is
        in (else None)."""
        found = self._current(profile_id)
        if found is None or not any(d["artifact_id"] == artifact_id for d in found[1].documents):
            return None
        row, latest = self.store.get_artifact(artifact_id), self.store.artifact_version(artifact_id)
        if row is None or latest is None:
            return None
        return {"title": row["title"], "kind": row["kind"], "version": latest["version"], "content": latest["content"]}

    # ---- telling phones -----------------------------------------------------------------

    def _signature(self, held: dict[str, _Held]) -> str:
        """Everything a phone shows of the projects, to tell when it changed."""
        out = []
        for project in self.store.list_projects():
            one = held.get(project["project_id"]) or _Held()
            out.append([self._summary(project, one), one.tasks, one.needs,
                        [(f["file_id"], f["added"]) for f in one.files], one.documents])
        return json.dumps(out, sort_keys=True)

    def _turn(self, profile_id: str) -> tuple[Optional[str], Optional[str]]:
        return self.chats.current(profile_id), self.note(profile_id)

    async def repin(self) -> None:
        """Puts each chat's saved instruction right: it joined or left a project, or the project's name or
        goal changed."""
        if self._repin is None:
            return
        for key in [key for profile_id in self._profiles() for key in self._keys(profile_id)]:
            try:
                session, note = await asyncio.to_thread(self._turn, key)
                # Not while it's being left: what Hermes keeps then is for another chat.
                if session and not self._leaving(key):
                    self._repin(key, session, note)
            except Exception:
                log.warning("Lekora: couldn't update what Hermes keeps of %s's project", key, exc_info=True)

    async def changed(self) -> None:
        """A request changed something: every phone asks again."""
        self._seen = None
        await self.repin()
        if self._changed is not None:
            await self._changed()

    async def check(self) -> None:
        """One look: phones hear if anything they show is different (a card, a task, a file, a document,
        a chat), and what Hermes keeps of the note is put right (it names files and documents)."""
        if not self.store.list_projects():
            self._seen = None
            return
        signature = await asyncio.to_thread(lambda: self._signature(self._gather()))
        before, self._seen = self._seen, signature
        if before is None or before == signature:
            return
        await self.repin()
        if self._changed is not None:
            await self._changed()

    async def watch(self, active: Callable[[], bool] = lambda: True, every: float = 3.0) -> None:
        """Every few seconds while a phone is connected; without one, compressed chats are still followed."""
        followed = 0.0
        while True:
            try:
                if active():
                    await self.check()
                else:
                    self._seen = None
                    if time.monotonic() - followed >= FOLLOW_SECONDS:
                        followed = time.monotonic()
                        await asyncio.to_thread(self.follow)
            except Exception:
                log.debug("Lekora: checking projects failed", exc_info=True)
            await asyncio.sleep(every)
