"""Every ``private.*`` message (docs/private-chats-wire.md).

The gateway hands each one here and nothing else about Private: no ordinary handler, table, file folder or
push ever sees a private thing. Projects, chats and files live only in the encrypted store
(private_history.py); replies are written in the sealed room (private_room.py).

In the store, told apart by the shape of their id:

- ``pp_<hex>``: a project. Its records are its name, emoji and goal (the last one counts).
- ``pp_<hex>.f-<hex>``: one project file, alone, so that it can be removed.
- ``~gone``: one "gone" record per deleted agent (its ``profile_id``). A chat of that agent begun before it
  belongs to the deleted one: it can be read and deleted, not carried on by a new agent of the same name.
- ``<agent>.p-<hex>``: a chat. "meta" records say its project and title; the others are what was said. A
  reply or notice carries ``reply_to``, the question's ``seq``; a question with neither, and no turn running,
  was interrupted. "helper" records hold what a private helper found (private_tools.py): kept, not shown, not
  sent back to the model.

Also in the store, never listed: ``~job.…`` (private_jobs.py) and ``~calls.…`` (private_actions.py).

The PIN is checked by the store's key alone (private_pin.py), with the phone key every PIN request carries;
that key is used and dropped. Nothing here logs more than an error's type.
"""

from __future__ import annotations

import asyncio
import base64
import codecs
import contextlib
import inspect
import logging
import re
import uuid
import weakref
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Hashable, Optional

from .files import CHUNK_BYTES, guess_mime, kind_of, safe_name
from .private_files import MAX_FILE_BYTES, MAX_FILES_PER_MESSAGE, Shelf
from .private_history import PHONE_KEY_BYTES, PrivateHistory, PrivateHistoryError, PrivateSession, recordings_of
from .private_jobs import CONTEXT_CHARS, HermesTimes, PrivateJobError, PrivateJobs
from .private_pin import PinError, PinStorage, PrivatePin
from .private_room import PrivateRoomError
from .projects import DEFAULT_ICON, _icon

try:                                    # real outbound calls (docs/private-calls.md)
    from . import private_actions
except ImportError:  # pragma: no cover - a plugin without it
    private_actions = None

log = logging.getLogger(__name__)

MAX_PENDING_BYTES = 150 * 1024 * 1024    # uploads are held in memory: no plain copy is ever written
MAX_UPLOADS = 10                         # unfinished, per connection
MAX_TEXT = 100_000
MAX_NAME, MAX_GOAL, MAX_TITLE = 80, 2000, 100
CAPABILITIES = ["talk", "lookup", "memos"]       # memos: a voice memo's recording is kept with its chat
# What goes to the model with each turn, besides the words.
_CONTEXT_TEXT = 200_000                  # bytes of text files
_CONTEXT_IMAGES = 5
_CONTEXT_IMAGE_BYTES = 12 * 1024 * 1024
_JOB_HELD = 4 * 1024 * 1024              # of files' text a chat's jobs can read while phones are locked
_STOP_WAIT = 20.0

INTERRUPTED = "That reply was interrupted. Send it again."
NOT_HERE = "I can't do that from a private chat yet."
PAUSED = "Private chats are paused until Lekora is updated."
NO_JOBS = "Private jobs can't run on this Hermes."
NO_CALLS = "Private calls aren't available here."
AGENT_DELETED = "The agent this chat was with has been deleted. Start a new chat."
NO_KEY_SENT = "This iPhone didn't send the key for your private chats. Update Lekora and try again."
LOCKED = "Enter the private PIN again."
_GONE = "~gone"                           # where deleted agents are noted
# What may be answered on a connection that isn't unlocked.
_PIN_REQUESTS = ("private.status", "private.pin.set", "private.unlock", "private.pin.change", "private.pin.reset",
                 "private.lock")
# Their answers may wait for the calling service, so they don't hold up the other requests.
CALL_REQUESTS = ("private.call.", "private.card.")

_PROJECT = re.compile(r"pp_[0-9a-f]{32}")
_PROJECT_FILE = re.compile(r"(pp_[0-9a-f]{32})\.f-[0-9a-f]{32}")
_CHAT = re.compile(r"(.{1,100})\.p-[0-9a-f]{32}", re.S)
_COMMAND = re.compile(r"/[A-Za-z][\w-]*(\s|$)")
_HISTORY_CODES = {"LOCKED": "PRIVATE_LOCKED", "NOT_SET": "PIN_NOT_SET", "PIN_ALREADY_SET": "PIN_ALREADY_SET",
                  "PIN_FORMAT": "PIN_FORMAT", "PIN_WRONG": "PIN_WRONG", "UNKNOWN_FILE": "UNKNOWN_FILE",
                  "PHONE_KEY": "PRIVATE_PHONE_KEY",
                  "INVALID": "INVALID_REQUEST", "NO_CRYPTO": "PRIVATE_UNAVAILABLE",
                  "UNAVAILABLE": "PRIVATE_UNAVAILABLE", "NEWER": "PRIVATE_UNAVAILABLE",
                  "KEY_MISSING": "PRIVATE_DAMAGED", "KEY_DAMAGED": "PRIVATE_DAMAGED", "MISSING": "PRIVATE_DAMAGED",
                  "DAMAGED": "PRIVATE_DAMAGED"}
_JOB_CODES = {"INVALID": "INVALID_REQUEST", "UNAVAILABLE": "PRIVATE_UNAVAILABLE"}
_ACTION_ERRORS: tuple = (private_actions.ActionError,) if private_actions is not None else ()


class _Refuse(Exception):
    def __init__(self, code: str, reason: str, **extra: Any) -> None:
        super().__init__(code)
        self.code, self.reason, self.extra = code, reason, extra


def _invalid(reason: str = "That request isn't complete.") -> _Refuse:
    return _Refuse("INVALID_REQUEST", reason)


def _unknown_chat() -> _Refuse:
    return _Refuse("UNKNOWN_CHAT", "That private chat isn't here.")


def _phone_key(data: dict) -> bytes:
    """The key only the user's iPhones keep, taken out of the request so nothing else holds it."""
    value = data.pop("phone_key", None)
    try:
        key = base64.b64decode(value, validate=True) if isinstance(value, str) else b""
    except ValueError:
        key = b""
    if len(key) != PHONE_KEY_BYTES:
        raise _invalid(NO_KEY_SENT)
    return key


def _voice(value: Any) -> Optional[dict]:
    """``private.send``'s ``voice``, checked; None when it isn't a voice memo."""
    if value is None:
        return None
    if not isinstance(value, dict):
        raise _invalid()
    upload_id, duration, waveform = value.get("upload_id"), value.get("duration"), value.get("waveform")
    number = lambda n: isinstance(n, (int, float)) and not isinstance(n, bool)  # noqa: E731
    if not (isinstance(upload_id, str) and number(duration) and 0 <= duration <= 3600
            and isinstance(waveform, list) and len(waveform) <= 200 and all(number(n) and 0 <= n <= 1
                                                                            for n in waveform)):
        raise _invalid()
    return {"upload_id": upload_id, "duration": duration, "waveform": waveform}


def _new_id() -> str:
    return uuid.uuid4().hex


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _readable(read: Callable, *args: Any) -> tuple[Any, bool]:
    """(what can be read, whether part of it is damaged)."""
    try:
        return read(*args), False
    except PrivateHistoryError as exc:
        if exc.code == "DAMAGED" and exc.readable is not None:
            return exc.readable, True
        raise


def hermes_support() -> str:
    """"" when this Hermes can run private chats, else why not, in plain words. No model call. The room
    checks again before every reply."""
    try:
        from . import private_history, private_room
        private_history._Crypto()
        private_room._check_switches()
    except (PrivateHistoryError, PrivateRoomError) as exc:
        return exc.reason
    except Exception as exc:
        return f"Private chats can't run here ({type(exc).__name__})."
    return ""


def _past(records: list, names: dict, before: Optional[int] = None) -> list[dict]:
    """A chat as the model takes it: the answered questions (before ``before``), each with its answer, and what
    jobs and calls reported, in the order saved."""
    answers = {r["content"].get("reply_to"): r for r in records
               if r["role"] == "assistant" and r["content"].get("reply_to") is not None}
    out: list[dict] = []
    for record in records:
        if record["role"] == "assistant" and record.get("kind") == "result":
            out.append({"role": "assistant", "content": record["content"].get("text", "")})
            continue
        answer = answers.get(record["seq"])
        if record["role"] != "user" or answer is None or (before is not None and record["seq"] >= before):
            continue
        words = record["content"].get("text", "")
        attached = ", ".join(names.get(f, "a file") for f in record["content"].get("files") or [])
        if attached:
            words = f"{words}\n[Attached: {attached}]".strip()
        out += [{"role": "user", "content": words},
                {"role": "assistant", "content": answer["content"].get("text", "")}]
    return out


class _Turn:
    """One question, from saved to answered."""

    def __init__(self, chat_id: str, agent: str, seq: int, text: str, files: list, project_id: str,
                 session: Optional[PrivateSession]) -> None:
        self.chat_id, self.agent, self.seq, self.text = chat_id, agent, seq, text
        self.files, self.project_id, self.session = files, project_id, session
        self.draft_id = "pd_" + _new_id()
        self.streamed: list[str] = []
        self.reply: Optional[dict] = None
        self.stopped = False
        self.task: Optional[asyncio.Task] = None
        self.shelf: Optional[Shelf] = None         # the files this reply can see and has made


class _RoomHistory:
    """What the room reads and writes for one agent (its ``history``). Called off the event loop."""

    def __init__(self, gateway: "PrivateGateway", agent: str) -> None:
        self._gateway, self._agent = gateway, agent

    def load(self, chat_id: str) -> list[dict]:
        """The earlier questions with their answers, and job and call results; not this question or ones
        waiting."""
        turn = self._gateway._current[chat_id]
        records, _ = _readable(self._gateway.history.load, turn.session, chat_id)
        names = {f["file_id"]: f["name"]
                 for f in _readable(self._gateway.history.list_files, turn.session, chat_id)[0]}
        return _past(records, names, before=turn.seq)

    def append(self, chat_id: str, role: str, content: Any) -> None:
        turn = self._gateway._current.get(chat_id)
        # The question was saved when it arrived; a deleted chat gets nothing more.
        if role != "assistant" or turn is None or chat_id in self._gateway._gone:
            return
        made = list(turn.shelf.made) if turn.shelf else []
        turn.reply = self._gateway.history.append(
            chat_id, self._agent, "assistant",
            {"text": str(content), "reply_to": turn.seq, **({"files": made} if made else {})})

    def files(self, chat_id: str) -> Optional[Shelf]:
        """This reply's file tools. Without this the room offers none."""
        turn = self._gateway._current.get(chat_id)
        if turn is None:
            return None
        if turn.shelf is None:
            gateway, session, project_id = self._gateway, turn.session, turn.project_id
            turn.shelf = gateway._shelf(
                chat_id, self._agent,
                records=lambda: [f for part in gateway._held(session, project_id, chat_id) for f in part],
                read=lambda record: gateway.history.read_file(session, record["file_id"]))
        return turn.shelf

    def keep_helper(self, chat_id: str, found: dict) -> None:
        """What a helper found. Without this the room offers no helpers."""
        if chat_id in self._gateway._current and chat_id not in self._gateway._gone:
            self._gateway.history.append(chat_id, self._agent, "helper", found, kind="result")


def _room(profile_id: str, profile_home: Path, history: Any, recall: Callable, notes: Callable) -> Any:
    from .private_tools import ToolRoom
    return ToolRoom(profile_id, profile_home, history, recall, notes)


class _Memory:
    def recall(self, home: Path, query: str) -> str:
        from . import private_memory
        return private_memory.recall(home, query)

    def notes(self, home: Path) -> str:
        from . import private_memory
        return private_memory.notes(home)

    def status(self, home: Path) -> Any:
        from . import private_memory
        return private_memory.status(home)


class PrivateGateway:
    """``conn``: the gateway's connection object (hashable, ``push(text, key=None)``).

    - ``envelope(type, data, msg_id, profile_id) -> str``: Gateway._envelope.
    - ``profiles() -> [{profile_id, name, …}]``; ``profile_home(profile_id) -> Path``.
    - ``is_active(device_id)``: not revoked.
    - ``read_chat(profile_id, session_id) -> (title, [{role, text, at?}]) | None`` (or a coroutine): an
      ordinary conversation, to copy into a project.
    - ``supported``: False when this Hermes can't run private chats (``hermes_support``). What is already kept
      can still be read.
    - ``times``: what private jobs read schedules with; by default Hermes' own, and without it, no jobs.
    - ``restarting()``: Hermes is about to restart, so no job starts.
    - ``calls``: passed to PrivateActions (tests); ``private_calls.add_to_room()`` is the caller's, once.
    """

    def __init__(self, history: PrivateHistory, pin_storage: PinStorage, *,
                 envelope: Callable[..., str],
                 profiles: Callable[[], list],
                 profile_home: Callable[[str], Path],
                 is_active: Callable[[str], bool] = lambda device_id: True,
                 read_chat: Optional[Callable[[str, str], Any]] = None,
                 room: Callable[..., Any] = _room,
                 memory: Any = None,
                 supported: bool = True,
                 times: Any = None,
                 restarting: Callable[[], bool] = lambda: False,
                 calls: Optional[dict] = None,
                 clock: Callable[[], datetime] = _utc_now,
                 monotonic: Optional[Callable[[], float]] = None) -> None:
        self.history = history
        self.pin = PrivatePin(pin_storage, history, clock=clock,
                              **({"monotonic": monotonic} if monotonic else {}))
        self.supported, self._restarting = supported, restarting
        self._envelope, self._profiles, self._home = envelope, profiles, profile_home
        self._is_active, self._read_chat = is_active, read_chat
        self._make_room, self._memory, self._clock = room, memory or _Memory(), clock
        self._sessions: dict[Hashable, PrivateSession] = {}
        self._devices: dict[Hashable, str] = {}
        self._ended: "weakref.WeakSet" = weakref.WeakSet()
        self._rooms: dict[str, Any] = {}
        self._turns: dict[str, list[_Turn]] = {}       # per chat: running or waiting, oldest first
        self._current: dict[str, _Turn] = {}
        self._chat_locks: dict[str, asyncio.Lock] = {}
        self._gone: set[str] = set()                   # deleted chats: a late reply is dropped
        self._job_projects: dict[str, str] = {}        # chat -> project, to say whose files a job changed
        self._uploads: dict[str, dict] = {}
        self._cache: dict[str, tuple] = {}             # chat or project id -> (stamp, what was read)
        self._pin_lock = asyncio.Lock()
        self._lock = asyncio.Lock()                    # one request at a time; turns never take it
        self._closing = False
        self.jobs: Optional[PrivateJobs] = None
        if times is None:
            with contextlib.suppress(ImportError):
                times = HermesTimes()
        if times is not None:
            self.jobs = PrivateJobs(history, self._job_room, times, context_for=self._job_context,
                                    emit=self._job_event, may_start=self._may_start_jobs,
                                    orphaned=self._orphaned, files_for=self._job_shelf)
        self.actions: Any = None
        if private_actions is not None:
            self.actions = private_actions.PrivateActions(history, emit=self._push, **(calls or {}))

    # ---- what the gateway calls --------------------------------------------

    async def handle(self, conn: Hashable, device_id: str, type_: str, msg_id: Optional[str], data: dict) -> None:
        """One ``private.*`` request from a signed-in phone. Answers it; never raises."""
        handler = self._REQUESTS.get(type_)
        try:
            if conn not in self._ended:
                self._devices[conn] = device_id
            if type_.startswith(CALL_REQUESTS):     # may wait for the calling service: not under the lock
                await self._action(conn, msg_id, type_, data)
                return
            if type_.startswith("private.job."):
                async with self._lock:
                    if conn not in self._sessions:
                        raise _Refuse("PRIVATE_LOCKED", LOCKED)
                    await self._job(conn, msg_id, type_, data)
                return
            if handler is None:
                raise _invalid("Lekora doesn't know that request.")
            name, needs_unlock = handler
            if needs_unlock:
                async with self._lock:
                    if conn not in self._sessions:
                        raise _Refuse("PRIVATE_LOCKED", LOCKED)
                    await getattr(self, name)(conn, msg_id, data)
            else:
                async with self._pin_lock:
                    await getattr(self, name)(conn, msg_id, data)
        except _Refuse as exc:
            self._error(conn, msg_id, exc.code, exc.reason, **exc.extra)
        except PinError as exc:
            extra = {"wait_seconds": exc.wait_seconds} if exc.code in ("PIN_WRONG", "PIN_WAIT") else {}
            if exc.tries_left is not None:
                extra["tries_left"] = exc.tries_left
            self._error(conn, msg_id, exc.code, exc.reason, **extra)
        except PrivateHistoryError as exc:
            self._error(conn, msg_id, _HISTORY_CODES.get(exc.code, "PRIVATE_UNAVAILABLE"), exc.reason)
        except PrivateRoomError as exc:
            self._error(conn, msg_id, "PRIVATE_UNAVAILABLE", exc.reason)
        except PrivateJobError as exc:
            self._error(conn, msg_id, _JOB_CODES.get(exc.code, exc.code), exc.reason)
        except _ACTION_ERRORS as exc:
            self._error(conn, msg_id, exc.code, exc.reason)
        except Exception as exc:     # the type only: an error's words can quote what was said
            log.warning("Lekora: private request failed (%s)", type(exc).__name__)
            self._error(conn, msg_id, "PRIVATE_UNAVAILABLE", "That didn't work. Try again.")

    def disconnect(self, conn: Hashable) -> None:
        """The connection ended. A reply being written goes on and is saved."""
        self._ended.add(conn)
        self._lock_out(conn)
        self._devices.pop(conn, None)

    def paired(self, device_id: str) -> None:
        """A phone has just paired with a code from the computer (never on ``hello``)."""
        self.pin.paired(device_id)

    def hello(self, device_id: str) -> Optional[dict]:
        """``hello.ack.private``; None: private chats can't run on this Hermes and nothing private is kept."""
        try:
            pin_set = self.pin.is_set()
            if not (self.supported or pin_set):
                return None
            return {"pin_set": pin_set, "rev": 0, "can_reset": self.pin.can_reset(device_id)}
        except Exception as exc:
            log.warning("Lekora: private status failed (%s)", type(exc).__name__)
            return {"pin_set": True, "rev": 0, "can_reset": False}

    def busy(self) -> int:
        """Private replies being written or waiting, and jobs running."""
        return sum(len(turns) for turns in self._turns.values()) + (self.jobs.busy() if self.jobs else 0)

    def busy_for(self, conn: Hashable) -> int:
        """``busy`` as the restart may tell it to this connection: nothing unless it has Private unlocked."""
        return self.busy() if conn in self._sessions else 0

    async def agent_deleted(self, profile_id: str) -> None:
        """Its replies, jobs and calling line go with it. Its chats stay, to read or delete, and are noted as
        the deleted agent's so that a new one with the same name doesn't take them over (needs no PIN). Jobs
        not read since a restart are removed when they are. Also called when an agent is made."""
        async with self._lock:
            try:
                await asyncio.to_thread(self.history.append, _GONE, profile_id, "gone", {}, kind="action")
            except PrivateHistoryError as exc:
                if exc.code != "NOT_SET":            # no PIN yet: nothing is kept that could be taken over
                    log.warning("Lekora: a deleted agent's private chats couldn't be noted (%s)", exc.code)
            mine = [c for c in self._turns if c.rpartition(".p-")[0] == profile_id]
            tasks = [t.task for c in mine for t in self._turns[c] if t.task]
            for chat_id in mine:
                self._stop_chat(chat_id)
            if tasks:
                _, late = await asyncio.wait(tasks, timeout=_STOP_WAIT)
                for task in late:
                    task.cancel()
            self._rooms.pop(profile_id, None)        # it was made for the old agent's home
            for upload_id in [u for u, up in self._uploads.items() if up["agent"] == profile_id]:
                del self._uploads[upload_id]
            if self._sessions:
                await self._forget_cards(next(iter(self._sessions.values())))
        if self.jobs is not None:
            try:
                await self.jobs.delete_profile(profile_id)
            except Exception as exc:
                log.warning("Lekora: a deleted agent's private jobs weren't removed (%s)", type(exc).__name__)
        if self.actions is not None:
            try:
                await self.actions.forget_profile(profile_id)
            except Exception as exc:
                log.warning("Lekora: a deleted agent's calling line wasn't removed (%s)", type(exc).__name__)

    async def close(self) -> None:
        """The plugin is stopping. Unanswered questions show as interrupted afterwards."""
        self._closing = True
        tasks = [t.task for turns in self._turns.values() for t in turns if t.task]
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.wait(tasks, timeout=_STOP_WAIT)
        if self.jobs is not None:
            await self.jobs.close()
        for conn in list(self._sessions):
            self._lock_out(conn)

    # ---- locking and pushing -----------------------------------------------

    def _lock_out(self, conn: Hashable) -> None:
        """Forgets this connection's key. (A turn still being answered keeps its own reference until done.)"""
        self._sessions.pop(conn, None)
        for upload_id in [u for u, up in self._uploads.items() if up["conn"] is conn]:
            del self._uploads[upload_id]
        if not self._sessions:
            self._cache.clear()

    def _admit(self, conn: Hashable, session: PrivateSession) -> None:
        if conn not in self._ended:      # it didn't go away while the PIN was being checked
            self._sessions[conn] = session

    async def _opened(self, conn: Hashable) -> None:
        """A phone has just opened Private: waiting jobs and unfinished calls can be read."""
        session = self._sessions.get(conn)
        if session is None:
            return
        for part in (self.jobs, self.actions):
            if part is not None:
                try:
                    await part.unlock(session)
                except Exception as exc:     # a damaged part mustn't keep Private shut
                    log.warning("Lekora: private %s couldn't start (%s)", type(part).__name__, type(exc).__name__)
        await self._forget_cards(session)

    # ---- deleted agents ----------------------------------------------------

    def _gone_agents(self, session: PrivateSession) -> dict[str, int]:
        """{agent: the ``seq`` of when it was last deleted}."""
        return {r["profile_id"]: r["seq"] for r in _readable(self.history.load, session, _GONE)[0]}

    def _orphaned(self, session: PrivateSession, chat_id: str) -> bool:
        """This chat was begun with an agent that has been deleted since. Called off the event loop."""
        gone = self._gone_agents(session).get(chat_id.rpartition(".p-")[0])
        if gone is None:
            return False
        records = _readable(self.history.load, session, chat_id)[0]
        return bool(records) and records[0]["seq"] < gone

    async def _refuse_orphaned(self, conn: Hashable, chat_id: str) -> None:
        if await asyncio.to_thread(self._orphaned, self._sessions[conn], chat_id):
            raise _Refuse("UNKNOWN_PROFILE", AGENT_DELETED)

    async def _forget_cards(self, session: PrivateSession) -> None:
        """A deleted agent's waiting call cards: a new one's calling line mustn't dial them."""
        if self.actions is None:
            return

        def find() -> list[str]:
            if not self._gone_agents(session):
                return []
            return [row["chat_id"] for row in _readable(self.history.list_chats, session)[0]
                    if _CHAT.fullmatch(row["chat_id"]) and self._orphaned(session, row["chat_id"])]

        try:
            for chat_id in await asyncio.to_thread(find):
                self.actions.forget(chat_id)
        except Exception as exc:
            log.warning("Lekora: a deleted agent's call cards weren't dropped (%s)", type(exc).__name__)

    async def _regather(self, session: PrivateSession) -> None:
        """What scheduled jobs hold in memory is read again, so nothing removed or changed stays there."""
        if self.jobs is not None:
            await self.jobs.regather(session)

    def _lock_others(self, conn: Hashable) -> None:
        for other in list(self._sessions):
            if other is not conn:
                self._lock_out(other)
                other.push(self._envelope("private.locked", {}, None, None))

    def _push(self, type_: str, data: dict, agent: Optional[str] = None, but: Optional[Hashable] = None,
              key: Optional[str] = None) -> None:
        """To unlocked connections only. Nothing is kept for later."""
        if not self._sessions:
            return
        payload = self._envelope(type_, data, None, agent)
        for conn in list(self._sessions):
            if conn is not but and self._is_active(self._devices.get(conn, "")):
                conn.push(payload, key)

    def _result(self, conn: Hashable, msg_id: Optional[str], type_: str, data: dict,
                agent: Optional[str] = None) -> None:
        """Nothing private is answered on a connection that has been locked meanwhile."""
        if type_ not in _PIN_REQUESTS and conn not in self._sessions:
            self._error(conn, msg_id, "PRIVATE_LOCKED", LOCKED)
            return
        conn.push(self._envelope(f"{type_}.result", data, msg_id, agent))

    def _error(self, conn: Hashable, msg_id: Optional[str], code: str, reason: str, **extra: Any) -> None:
        conn.push(self._envelope("error", {"code": code, "reason": reason, "recoverable": True, **extra},
                                 msg_id, None))

    def _changed(self, what: str, but: Optional[Hashable] = None, **ids: str) -> None:
        self._push("private.changed", {"what": what, **ids}, but=but)

    # ---- the PIN -----------------------------------------------------------

    async def _status(self, conn, msg_id, data) -> None:
        device = self._devices[conn]

        def read() -> dict:
            return {"pin_set": self.pin.is_set(), "unlocked": conn in self._sessions,
                    "wait_seconds": self.pin.wait_seconds(), "can_reset": self.pin.can_reset(device)}

        self._result(conn, msg_id, "private.status", await asyncio.to_thread(read))

    async def _pin_set(self, conn, msg_id, data) -> None:
        phone_key = _phone_key(data)
        if not self.supported and not await asyncio.to_thread(self.pin.is_set):
            raise _Refuse("PRIVATE_UNAVAILABLE", PAUSED)
        self._admit(conn, await asyncio.to_thread(self.pin.set, data.get("pin"), phone_key))
        self._result(conn, msg_id, "private.pin.set", {})
        await self._opened(conn)

    async def _unlock(self, conn, msg_id, data) -> None:
        phone_key = _phone_key(data)
        self._admit(conn, await asyncio.to_thread(self.pin.unlock, self._devices[conn], data.get("pin"), phone_key))
        self._result(conn, msg_id, "private.unlock", {})
        await self._opened(conn)

    async def _pin_change(self, conn, msg_id, data) -> None:
        old, new, phone_key = data.get("old"), data.get("new"), _phone_key(data)
        async with self._lock:       # no other request is part way through when the others are locked
            await asyncio.to_thread(self.pin.change, old, new, phone_key)
            self._lock_others(conn)
            if conn not in self._sessions:
                self._admit(conn, await asyncio.to_thread(self.history.unlock, new, phone_key))
        self._result(conn, msg_id, "private.pin.change", {})
        await self._opened(conn)

    async def _pin_reset(self, conn, msg_id, data) -> None:
        if data.get("erase") is not True:
            raise _invalid("Choosing a new PIN erases everything private. Confirm that first.")
        device, new, phone_key = self._devices[conn], data.get("new"), _phone_key(data)
        await asyncio.to_thread(self.pin.may_reset, device, new)
        async with self._lock:
            await self._end_turns(list(self._turns))
            if self.jobs is not None:
                await self.jobs.forget_all()
            if self.actions is not None:
                self.actions.forget()
            self._uploads.clear()
            self._cache.clear()
            session = await asyncio.to_thread(self.pin.reset, device, new, phone_key)
            self._lock_others(conn)
            self._admit(conn, session)
        self._result(conn, msg_id, "private.pin.reset", {})
        await self._opened(conn)

    async def _lock_now(self, conn, msg_id, data) -> None:
        self._lock_out(conn)
        self._result(conn, msg_id, "private.lock", {})

    # ---- reading the store -------------------------------------------------

    def _message(self, chat_id: str, agent: str, record: dict, files: dict) -> dict:
        content, role = record["content"], record["role"]
        out = {"seq": record["seq"], "chat_id": chat_id, "profile_id": agent, "role": role,
               "text": content.get("text", ""), "at": record["created_at"]}
        for key in ("client_id", "reply_to", "notice", "code", "job_id", "voice"):
            if content.get(key) is not None:
                out[key] = content[key]
        attached = [files[f] for f in content.get("files") or [] if f in files]
        if attached:
            out["files"] = attached
        return out

    @staticmethod
    def _file(record: dict) -> dict:
        out = {"file_id": record["file_id"], "name": record["name"], "mime": record["mime"],
               "size": record["size"], "kind": kind_of(record["mime"]),
               "source": record["info"].get("source", "upload"), "created_at": record["created_at"]}
        if record["info"].get("made_by"):
            out["made_by"] = record["info"]["made_by"]
        if record.get("updated_at"):
            out["updated_at"] = record["updated_at"]
        return out

    def _read_chat_records(self, session: PrivateSession, chat_id: str) -> tuple[dict, list, bool]:
        """(meta, what was said, damaged). meta is {} for a chat that isn't here."""
        records, damaged = _readable(self.history.load, session, chat_id)
        meta: dict = {}
        said = []
        for record in records:
            if record["role"] == "meta":
                meta.update(record["content"])
            elif record["role"] != "helper":
                said.append(record)
        return meta, said, damaged

    def _read_index(self, session: PrivateSession) -> tuple[dict, dict, dict, bool]:
        """(projects, chats, project files by project, damaged), reading only what changed since last time."""
        rows, damaged = _readable(self.history.list_chats, session)
        projects: dict[str, dict] = {}
        chats: dict[str, dict] = {}
        files: dict[str, list] = {}
        for row in rows:
            ident = row["chat_id"]
            if ident.startswith("~"):          # jobs and calling lines, not chats
                continue
            stamp = (row["records"], row["files"], row["updated_at"])
            cached = self._cache.get(ident)
            if cached is None or cached[0] != stamp:
                cached = (stamp, self._read_one(session, ident, row))
                self._cache[ident] = cached
            value = cached[1]
            if value is None:
                continue
            if _PROJECT.fullmatch(ident):
                projects[ident] = dict(value)
            elif match := _PROJECT_FILE.fullmatch(ident):
                files.setdefault(match[1], []).extend(value)
            else:
                chats[ident] = dict(value)
                if shared := chats[ident].pop("shared"):   # listed with their project's files
                    files.setdefault(chats[ident]["project_id"], []).extend(shared)
        for held in files.values():
            held.sort(key=lambda f: f["created_at"])
        for project_id, project in projects.items():
            mine = [c for c in chats.values() if c["project_id"] == project_id]
            held = files.get(project_id, [])
            project["chats"], project["files"] = len(mine), len(held)
            project["updated_at"] = max([project["updated_at"], *(c["updated_at"] for c in mine),
                                         *(f.get("updated_at") or f["created_at"] for f in held)])
        gone = self._gone_agents(session) if chats else {}
        for chat in chats.values():
            chat["working"] = bool(self._turns.get(chat["chat_id"]))
            if self.actions is not None:       # cards waiting for a tap, calls being made
                chat.update(self.actions.now(chat["chat_id"]))
            if chat["profile_id"] in gone and self._orphaned(session, chat["chat_id"]):
                chat["agent_deleted"] = True
        return projects, chats, files, damaged

    def _read_one(self, session: PrivateSession, ident: str, row: dict) -> Any:
        """A project, a chat's summary, or a project file's list; None for what isn't listed."""
        if _PROJECT_FILE.fullmatch(ident):
            return [self._file(f) for f in _readable(self.history.list_files, session, ident)[0]]
        meta, said, _ = self._read_chat_records(session, ident)
        if _PROJECT.fullmatch(ident):
            if not meta.get("name"):
                return None
            return {"project_id": ident, "name": meta["name"], "goal": meta.get("goal", ""),
                    "icon": meta.get("icon") or DEFAULT_ICON,
                    "created_at": meta["created_at"], "updated_at": meta["updated_at"]}
        first = next((r for r in said if r["role"] == "user"), None)
        if not (said or meta.get("title")) or not _CHAT.fullmatch(ident) or not meta.get("project_id"):
            return None            # only a file was uploaded so far: not a chat yet
        words = [r for r in said if r["role"] != "notice" and r["content"].get("text")]
        held = _readable(self.history.list_files, session, ident)[0] if row["files"] else []
        shared = [{**self._file(f), **({} if f["info"].get("made_by") else {"added": False})}
                  for f in self._in_project(held, said)]
        asked = " ".join(first["content"].get("text", "").split())[:60] if first else ""
        return {"shared": shared, "chat_id": ident, "profile_id": row["profile_id"], "project_id": meta["project_id"],
                "title": meta.get("title") or asked or "Private chat",
                "preview": " ".join(words[-1]["content"]["text"].split())[:160] if words else "",
                "created_at": said[0]["created_at"] if said else row["created_at"],
                "updated_at": said[-1]["created_at"] if said else row["updated_at"]}

    @staticmethod
    def _in_project(held: list, said: list) -> list:
        """A chat's files that its project's list has too: what was sent in it and what agents made."""
        sent = {f for r in said for f in r["content"].get("files") or []}
        return [f for f in held if f["info"].get("made_by") or f["file_id"] in sent]

    async def _index(self, conn) -> tuple[dict, dict, dict, bool]:
        return await asyncio.to_thread(self._read_index, self._sessions[conn])

    async def _need_project(self, conn, project_id: Any) -> tuple[dict, dict, dict, bool]:
        projects, chats, files, damaged = await self._index(conn)
        if not isinstance(project_id, str) or project_id not in projects:
            raise _Refuse("UNKNOWN_PROJECT", "That private project isn't here.")
        return projects, chats, files, damaged

    def _agent_of(self, chat_id: Any, known: bool = True) -> str:
        match = _CHAT.fullmatch(chat_id) if isinstance(chat_id, str) else None
        if match is None:
            raise _invalid("That isn't a private chat.")
        if known:
            self._profile(match[1])
        return match[1]

    def _profile(self, agent: Any) -> dict:
        profile = next((p for p in self._profiles() if p["profile_id"] == agent), None)
        if profile is None:
            raise _Refuse("UNKNOWN_PROFILE", "That agent isn't here.")
        return profile

    async def _chat(self, conn, chat_id: Any) -> tuple[str, dict, list, bool]:
        """(agent, meta, what was said, damaged) of a chat that is here."""
        agent = self._agent_of(chat_id, known=False)
        meta, said, damaged = await asyncio.to_thread(self._read_chat_records, self._sessions[conn], chat_id)
        if not meta.get("project_id"):
            raise _unknown_chat()
        return agent, meta, said, damaged

    # ---- lists and projects ------------------------------------------------

    async def _list(self, conn, msg_id, data) -> None:
        projects, chats, _, damaged = await self._index(conn)
        newest = lambda rows: sorted(rows.values(), key=lambda r: r["updated_at"], reverse=True)  # noqa: E731
        capabilities = CAPABILITIES + (["jobs"] if self.jobs else []) + (["calls"] if self.actions else [])
        self._result(conn, msg_id, "private.list",
                     {"projects": newest(projects), "chats": newest(chats), "capabilities": capabilities,
                      **({"damaged": True} if damaged else {})})

    async def _agent(self, conn, msg_id, data) -> None:
        agent = data.get("profile_id")
        self._profile(agent)
        room = self._room_for(agent)

        def read() -> dict:
            ready, reason = room.available()
            lookup, why = (False, reason)
            if ready:
                ask = getattr(room, "lookup_status", None)
                lookup, why = ask() if ask else (False, "")
            memory = self._memory.status(self._home(agent))
            return {"profile_id": agent, "available": ready, "reason": reason, "lookup": lookup,
                    "lookup_reason": why, "memory_readable": memory.readable,
                    "memory_note": "" if memory.readable else memory.lost}

        self._result(conn, msg_id, "private.agent", await asyncio.to_thread(read), agent)

    @staticmethod
    def _words(value: Any, what: str, limit: int, empty: bool = False) -> str:
        if not isinstance(value, str) or len(value.strip()) > limit or not (empty or value.strip()):
            raise _invalid(f"The {what} can be up to {limit} characters." if empty
                           else f"The {what} needs 1 to {limit} characters.")
        return value.strip()

    async def _save_project(self, project_id: str, name: str, goal: str, icon: str, created_at: str) -> None:
        meta = {"name": name, "goal": goal, "icon": icon, "created_at": created_at,
                "updated_at": self._clock().isoformat()}
        await asyncio.to_thread(self.history.append, project_id, "*", "meta", meta)

    async def _project_create(self, conn, msg_id, data) -> None:
        name = self._words(data.get("name"), "name", MAX_NAME)
        goal = self._words(data.get("goal", ""), "goal", MAX_GOAL, empty=True)
        project_id = "pp_" + _new_id()
        await self._save_project(project_id, name, goal, _icon(data.get("icon")), self._clock().isoformat())
        projects, *_ = await self._index(conn)
        self._result(conn, msg_id, "private.project.create", {"project": projects[project_id]})
        self._changed("projects", but=conn, project_id=project_id)

    async def _project_get(self, conn, msg_id, data) -> None:
        project_id = data.get("project_id")
        projects, chats, files, damaged = await self._need_project(conn, project_id)
        mine = sorted((c for c in chats.values() if c["project_id"] == project_id),
                      key=lambda c: c["updated_at"], reverse=True)
        self._result(conn, msg_id, "private.project.get",
                     {"project": projects[project_id], "chats": mine, "files": files.get(project_id, []),
                      **({"damaged": True} if damaged else {})})

    async def _project_update(self, conn, msg_id, data) -> None:
        project_id = data.get("project_id")
        session = self._sessions[conn]
        projects, *_ = await self._need_project(conn, project_id)
        now = projects[project_id]
        name = self._words(data["name"], "name", MAX_NAME) if "name" in data else now["name"]
        goal = self._words(data["goal"], "goal", MAX_GOAL, empty=True) if "goal" in data else now["goal"]
        icon = _icon(data["icon"]) if "icon" in data else now["icon"]
        await self._save_project(project_id, name, goal, icon, now["created_at"])
        await self._regather(session)
        projects, *_ = await self._index(conn)
        self._result(conn, msg_id, "private.project.update", {"project": projects[project_id]})
        self._changed("projects", but=conn, project_id=project_id)

    async def _project_delete(self, conn, msg_id, data) -> None:
        project_id = data.get("project_id")
        await self._need_project(conn, project_id)
        session = self._sessions[conn]

        def members() -> tuple[list, list]:
            chats, held = [], []
            for row in _readable(self.history.list_chats, session)[0]:
                ident = row["chat_id"]
                if ident.startswith(project_id + ".f-"):
                    held.append(ident)
                elif _CHAT.fullmatch(ident) \
                        and self._read_chat_records(session, ident)[0].get("project_id") == project_id:
                    chats.append(ident)      # also one with only an upload, which isn't listed
            return chats, held

        chats, held = await asyncio.to_thread(members)
        await self._end_turns(chats)
        for upload_id in [u for u, up in self._uploads.items() if up["project_id"] == project_id]:
            del self._uploads[upload_id]
        for ident in chats:
            await self._forget_work(ident)
        for ident in [*chats, *held, project_id]:     # the project last: a crash leaves it to delete again
            await asyncio.to_thread(self.history.delete_chat, ident)
            self._cache.pop(ident, None)
        await self._regather(session)
        self._result(conn, msg_id, "private.project.delete", {"project_id": project_id})
        self._changed("projects", but=conn, project_id=project_id)

    async def _project_chat_copy(self, conn, msg_id, data) -> None:
        project_id, agent, session_id = data.get("project_id"), data.get("profile_id"), data.get("session_id")
        if not isinstance(session_id, str) or not session_id:
            raise _invalid()
        await self._need_project(conn, project_id)
        profile = self._profile(agent)
        if self._read_chat is None:
            raise _Refuse("PRIVATE_UNAVAILABLE", "Chats can't be copied here.")
        found = self._read_chat(agent, session_id)
        if inspect.isawaitable(found):
            found = await found
        if not found or not found[1]:
            raise _Refuse("UNKNOWN_CHAT", "That chat isn't here, or it's empty.")
        title, messages = found
        title = " ".join(str(title or "").split()) or "Chat"
        agent_name = profile.get("name") or agent
        lines = [f"[{m.get('at') or ''}] {'You' if m.get('role') == 'user' else agent_name}: {m.get('text') or ''}"
                 .replace("[] ", "") for m in messages]
        body = "\n\n".join(lines).encode("utf-8", "replace")
        if len(body) > _CONTEXT_TEXT // 2:     # the newest of a long one, so it is still read
            body = b"(Earlier messages left out.)\n\n" + \
                body[-(_CONTEXT_TEXT // 2):].decode("utf-8", "ignore").encode("utf-8")
        head = f"A copy of an ordinary chat with {agent_name}: {title}\n\n".encode("utf-8")
        record = await asyncio.to_thread(
            self.history.add_file, f"{project_id}.f-{_new_id()}", "*", safe_name(f"{title[:80]}.txt"), head + body,
            "text/plain", info={"source": "chat_copy"})
        self._result(conn, msg_id, "private.project.chat.copy", {"file": self._file(record)})
        self._changed("projects", but=conn, project_id=project_id)

    async def _project_file_remove(self, conn, msg_id, data) -> None:
        project_id, file_id = data.get("project_id"), data.get("file_id")
        session = self._sessions[conn]
        await self._need_project(conn, project_id)
        info = await asyncio.to_thread(self.history.file_info, session, str(file_id))
        holder = info["chat_id"]
        if match := _PROJECT_FILE.fullmatch(holder):
            if match[1] != project_id:
                raise _Refuse("UNKNOWN_FILE", "That file isn't in this project.")
            await asyncio.to_thread(self.history.delete_chat, holder)
        else:           # one of a chat's: what an agent made can go, what was sent in it stays with the chat
            meta = (await asyncio.to_thread(self._read_chat_records, session, holder))[0] \
                if _CHAT.fullmatch(holder) else {}
            if meta.get("project_id") != project_id:
                raise _Refuse("UNKNOWN_FILE", "That file isn't in this project.")
            if not info["info"].get("made_by"):
                raise _Refuse("UNKNOWN_FILE", "That file was sent in a chat. Delete the chat to erase it.")
            await asyncio.to_thread(self.history.delete_file, holder, info["file_id"])
        self._cache.pop(holder, None)
        await self._regather(session)
        self._result(conn, msg_id, "private.project.file.remove", {"project_id": project_id, "file_id": file_id})
        self._changed("projects", but=conn, project_id=project_id)

    # ---- chats -------------------------------------------------------------

    async def _history(self, conn, msg_id, data) -> None:
        chat_id, before, limit = data.get("chat_id"), data.get("before"), data.get("limit", 50)
        if not isinstance(limit, int) or (before is not None and not isinstance(before, int)):
            raise _invalid()
        limit = min(max(limit, 1), 200)
        agent, meta, said, damaged = await self._chat(conn, chat_id)
        held, _ = await asyncio.to_thread(_readable, self.history.list_files, self._sessions[conn], chat_id)
        files = {f["file_id"]: self._file(f) for f in held}
        if any(f not in files for r in said for f in r["content"].get("files") or []):
            # A reply can send one of the project's files, or change one made in another of its chats.
            _, project = await asyncio.to_thread(self._held, self._sessions[conn], meta["project_id"], chat_id)
            files.update((f["file_id"], self._file(f)) for f in project)
        answered = {r["content"].get("reply_to") for r in said if r["role"] != "user"}
        pending = {t.seq for t in self._turns.get(chat_id, ())}
        older = [r for r in said if before is None or r["seq"] < before]
        messages = []
        for record in older[-limit:]:
            messages.append(self._message(chat_id, agent, record, files))
            seq = record["seq"]
            if record["role"] == "user" and seq not in answered and seq not in pending:
                messages.append({"seq": seq, "chat_id": chat_id, "profile_id": agent, "role": "notice",
                                 "notice": "interrupted", "text": INTERRUPTED, "reply_to": seq,
                                 "at": record["created_at"]})
        out: dict = {"chat_id": chat_id, "messages": messages, "more": len(older) > limit,
                     "working": bool(pending)}
        turn = self._current.get(chat_id)
        if turn is not None and turn.streamed and turn.reply is None:
            out["draft"] = {"draft_id": turn.draft_id, "text": "".join(turn.streamed)}
        if damaged:
            out["damaged"] = True
        if await asyncio.to_thread(self._orphaned, self._sessions[conn], chat_id):
            out["agent_deleted"] = True
        self._result(conn, msg_id, "private.history", out, agent)

    async def _send_message(self, conn, msg_id, data) -> None:
        chat_id, text, client_id = data.get("chat_id"), data.get("text", ""), data.get("client_id")
        file_ids = data.get("files") or []
        agent = self._agent_of(chat_id)
        if not isinstance(text, str) or len(text) > MAX_TEXT or not isinstance(client_id, str) \
                or not 0 < len(client_id) <= 100 or not isinstance(file_ids, list) \
                or len(file_ids) > MAX_FILES_PER_MESSAGE or not all(isinstance(f, str) for f in file_ids):
            raise _invalid()
        if not text.strip() and not file_ids:
            raise _invalid("There's nothing to send.")
        words = text.strip()
        if words.split()[:1] == ["/stop"]:
            self._result(conn, msg_id, "private.send",
                         {"chat_id": chat_id, "stopped": self._stop_chat(chat_id)}, agent)
            return
        if _COMMAND.match(words):
            raise _Refuse("NOT_SUPPORTED", NOT_HERE)
        voice = _voice(data.get("voice"))
        session = self._sessions[conn]
        meta, said, _ = await asyncio.to_thread(self._read_chat_records, session, chat_id)
        held, _ = await asyncio.to_thread(_readable, self.history.list_files, session, chat_id)
        files = {f["file_id"]: self._file(f) for f in held}
        for record in said:            # sent again after a reconnect
            if record["role"] == "user" and record["content"].get("client_id") == client_id:
                if voice:                  # its recording is kept already: this copy is dropped
                    self._uploads.pop(voice["upload_id"], None)
                self._result(conn, msg_id, "private.send",
                             {"chat_id": chat_id, "message": self._message(chat_id, agent, record, files)}, agent)
                return
        await self._refuse_orphaned(conn, chat_id)
        if any(f not in files for f in file_ids):
            raise _Refuse("UNKNOWN_FILE", "One of those files isn't in this chat.")
        new_chat = not any(r["role"] == "user" for r in said)
        project_id = meta.get("project_id") or data.get("project_id")
        if not meta.get("project_id"):
            if project_id is None:
                raise _unknown_chat()
            await self._need_project(conn, project_id)
        room = self._room_for(agent)
        ready, reason = await asyncio.to_thread(room.available)
        if not ready:
            raise _Refuse("PRIVATE_UNAVAILABLE", reason)
        recording = None
        if voice:
            recording = self._upload(conn, voice["upload_id"])
            if recording.get("voice_for") != client_id or recording["chat_id"] != chat_id \
                    or len(recording["data"]) != recording["size"]:
                raise _Refuse("INVALID_FILE", "The recording didn't arrive completely; send it again.")
        if not meta.get("project_id"):
            self._gone.discard(chat_id)
            await asyncio.to_thread(self.history.append, chat_id, agent, "meta", {"project_id": project_id})
        content = {"text": text, "client_id": client_id, **({"files": file_ids} if file_ids else {})}
        if recording:      # saved with its words or not at all, and never as one of the chat's files
            kept = await asyncio.to_thread(
                self.history.add_file, recordings_of(chat_id), agent, recording["name"], bytes(recording["data"]),
                recording["mime"], info={"source": "voice"})
            self._uploads.pop(voice["upload_id"], None)
            content["voice"] = {"file_id": kept["file_id"], "duration": voice["duration"],
                                "waveform": voice["waveform"]}
        record = await asyncio.to_thread(self.history.append, chat_id, agent, "user", content)
        message = self._message(chat_id, agent, record, files)
        self._result(conn, msg_id, "private.send", {"chat_id": chat_id, "message": message}, agent)
        self._push("private.message", {"message": message}, agent, but=conn)
        if new_chat:
            self._changed("chats", but=conn, project_id=project_id, chat_id=chat_id)
        if file_ids:       # they are in the project's files now, on this phone too
            self._changed("projects", project_id=project_id)
        # ``session`` from before: if another phone's PIN change locked this one meanwhile, the turn still runs.
        turn = _Turn(chat_id, agent, record["seq"], text, file_ids, project_id, session)
        self._turns.setdefault(chat_id, []).append(turn)
        turn.task = asyncio.create_task(self._answer(turn))
        turn.task.add_done_callback(lambda task: self._finished(turn, task))

    async def _stop(self, conn, msg_id, data) -> None:
        chat_id = data.get("chat_id")
        agent = self._agent_of(chat_id, known=False)
        self._result(conn, msg_id, "private.stop", {"chat_id": chat_id, "stopped": self._stop_chat(chat_id)}, agent)

    def _stop_chat(self, chat_id: str) -> bool:
        turns = self._turns.get(chat_id, [])
        for turn in turns:
            turn.stopped = True
        if (turn := self._current.get(chat_id)) is not None:
            self._room_for(turn.agent).stop(chat_id)
        return bool(turns)

    async def _end_turns(self, chat_ids: list) -> None:
        """Stops these chats' replies and waits for them, so nothing is written after they are erased."""
        self._gone.update(chat_ids)
        tasks = [t.task for c in chat_ids for t in self._turns.get(c, []) if t.task]
        for chat_id in chat_ids:
            self._stop_chat(chat_id)
        if tasks:
            _, late = await asyncio.wait(tasks, timeout=_STOP_WAIT)
            for task in late:
                task.cancel()

    async def _rename(self, conn, msg_id, data) -> None:
        chat_id = data.get("chat_id")
        title = self._words(data.get("title"), "name", MAX_TITLE)
        agent, meta, _, _ = await self._chat(conn, chat_id)
        await asyncio.to_thread(self.history.append, chat_id, agent, "meta", {"title": title})
        self._result(conn, msg_id, "private.rename", {"chat_id": chat_id, "title": title}, agent)
        self._changed("chats", but=conn, project_id=meta["project_id"], chat_id=chat_id)

    async def _delete(self, conn, msg_id, data) -> None:
        chat_id = data.get("chat_id")
        session = self._sessions[conn]
        agent, meta, said, _ = await self._chat(conn, chat_id)
        await self._end_turns([chat_id])
        for upload_id in [u for u, up in self._uploads.items() if up["chat_id"] == chat_id]:
            del self._uploads[upload_id]
        await self._forget_work(chat_id)
        await asyncio.to_thread(self.history.delete_chat, chat_id)
        self._cache.pop(chat_id, None)
        await self._regather(session)
        self._result(conn, msg_id, "private.delete", {"chat_id": chat_id}, agent)
        if any(r["content"].get("files") for r in said):       # they left the project's files with it
            self._changed("projects", project_id=meta["project_id"])
        self._changed("chats", but=conn, project_id=meta["project_id"], chat_id=chat_id)

    async def _forget_work(self, chat_id: str) -> None:
        """A chat's jobs and calls, before it is erased (or they would write into it again)."""
        if self.jobs is not None:
            await self.jobs.delete_chat(chat_id)
        if self.actions is not None:
            self.actions.forget(chat_id)

    # ---- calls -------------------------------------------------------------

    async def _action(self, conn, msg_id, type_: str, data: dict) -> None:
        session = self._sessions.get(conn)
        if session is None:
            raise _Refuse("PRIVATE_LOCKED", LOCKED)
        if self.actions is None:
            raise _Refuse("PRIVATE_UNAVAILABLE", NO_CALLS)
        result = await private_actions.handle(self.actions, type_, session, data)
        self._result(conn, msg_id, type_, result)

    def _calling(self, turn: _Turn) -> Any:
        """Around a reply: this turn's agent may propose a call for this chat."""
        return contextlib.nullcontext() if self.actions is None else self.actions.calling(turn.chat_id, turn.agent)

    # ---- jobs --------------------------------------------------------------

    def _may_start_jobs(self) -> bool:
        return self.supported and not self._closing and not self._restarting()

    def _job_room(self, agent: str, chat_history: Any) -> Any:
        """A room for one job: it can't read the store, so it gets the history handed to it."""
        self._profile(agent)
        home = Path(self._home(agent))
        return self._make_room(agent, home, chat_history, lambda query: self._memory.recall(home, query),
                               lambda: self._memory.notes(home))

    def _job_context(self, session: PrivateSession, chat_id: str) -> tuple[list, list, list]:
        """What a job in this chat is given, read while Private is open: the latest of the chat, and the
        project's goal and files. Called off the event loop."""
        meta, _, _ = self._read_chat_records(session, chat_id)
        records, _ = _readable(self.history.load, session, chat_id)
        names = {f["file_id"]: f["name"] for f in _readable(self.history.list_files, session, chat_id)[0]}
        past, used = [], 0
        for message in reversed(_past(records, names)):
            used += len(message["content"])
            if used > CONTEXT_CHARS:
                break
            past.append(message)
        if not meta.get("project_id"):
            return past[::-1], [], []
        self._job_projects[chat_id] = meta["project_id"]
        files = self._about_and_files(session, meta["project_id"], chat_id, [])
        held, room = [], _JOB_HELD
        for record in sorted((f for part in self._held(session, meta["project_id"], chat_id) for f in part),
                             key=lambda f: (not f.get("elsewhere"), f.get("updated_at") or f["created_at"]),
                             reverse=True):
            data = None
            picture = record["mime"].startswith("image/") and record["mime"] != "image/svg+xml"
            if not picture and record["size"] <= room:        # whole or not at all: a job may change it
                data = self.history.read_file(session, record["file_id"])
                room -= len(data)
            held.append({**record, "data": data})
        return past[::-1], files, held

    def _job_event(self, event: str, data: dict) -> None:
        """From the scheduler, on the event loop: to unlocked phones only."""
        chat_id, agent = data.get("chat_id"), data.get("profile_id")
        if event == "job.changed":
            self._push("private.job.changed", {"job": data}, agent)
        elif event == "job.delta":
            self._push("private.job.delta",
                       {"job_id": data["id"], "chat_id": chat_id, "profile_id": agent, "text": data["text"]},
                       agent, key=f"private job {data['id']}")
        elif event == "job.deleted":
            self._push("private.job.deleted", {"job_id": data["id"], "chat_id": chat_id, "profile_id": agent}, agent)
        elif event == "job.result":
            made = {i: self._file(r) for i, r in data.get("made", {}).items()}
            self._push("private.message", {"message": self._message(chat_id, agent, data, made)}, agent)
            if made and (project_id := self._job_projects.get(chat_id)):
                self._push("private.changed", {"what": "projects", "project_id": project_id})

    async def _job_create(self, conn, data: dict) -> dict:
        """In a chat that's here, or (as ``private.send`` does) a new one of ``project_id``."""
        session, chat_id = self._sessions[conn], data.get("chat_id")
        agent = self._agent_of(chat_id)
        meta, said, _ = await asyncio.to_thread(self._read_chat_records, session, chat_id)
        new = not meta.get("project_id")
        project_id = meta.get("project_id") or data.get("project_id")
        if new:
            if project_id is None:
                raise _unknown_chat()
            await self._need_project(conn, project_id)
        await self._refuse_orphaned(conn, chat_id)
        ready, reason = await asyncio.to_thread(self._room_for(agent).available)
        if not ready:
            raise _Refuse("PRIVATE_UNAVAILABLE", reason)
        if new:       # before the job, which is given the project's goal and files
            self._gone.discard(chat_id)
            await asyncio.to_thread(self.history.append, chat_id, agent, "meta", {"project_id": project_id})
        try:
            job = await self.jobs.create(session, agent, chat_id, data.get("prompt"), data.get("schedule"),
                                         data.get("name") or "", data.get("times"))
        except Exception:
            if new:
                await asyncio.to_thread(self.history.delete_chat, chat_id)
                self._cache.pop(chat_id, None)
            raise
        if not meta.get("title") and not any(r["role"] == "user" for r in said):
            title = " ".join((job["name"] or job["prompt"]).split())[:60]     # listed before anything is said
            await asyncio.to_thread(self.history.append, chat_id, agent, "meta", {"title": title})
            self._changed("chats", but=conn, project_id=project_id, chat_id=chat_id)
        return job

    async def _job(self, conn, msg_id, type_: str, data: dict) -> None:
        jobs, session = self.jobs, self._sessions[conn]
        if jobs is None:
            raise _Refuse("PRIVATE_UNAVAILABLE", NO_JOBS)
        if not jobs.status()["loaded"]:
            await jobs.unlock(session)
        action, job_id = type_.removeprefix("private.job."), data.get("job_id")
        if action == "list":
            chat_id = data.get("chat_id")
            if chat_id is not None and not isinstance(chat_id, str):
                raise _invalid()
            out: dict = {"jobs": jobs.list(chat_id)}
        elif action == "create":
            out = {"job": await self._job_create(conn, data)}
        elif not isinstance(job_id, str):
            raise _invalid()
        elif action == "run":
            out = {"job": await jobs.run_now(job_id)}
        elif action == "stop":
            out = {"job_id": job_id, "stopped": await jobs.stop(job_id)}
        elif action == "pause":
            out = {"job": await jobs.pause(job_id)}
        elif action == "resume":
            out = {"job": await jobs.resume(job_id)}
        elif action == "delete":
            if not await jobs.delete(job_id):
                raise _Refuse("UNKNOWN_JOB", "That job isn't here any more.")
            out = {"job_id": job_id}
        else:
            raise _invalid("Lekora doesn't know that request.")
        self._result(conn, msg_id, type_, out)

    # ---- a turn ------------------------------------------------------------

    def _room_for(self, agent: str) -> Any:
        if agent not in self._rooms:
            home = Path(self._home(agent))
            self._rooms[agent] = self._make_room(
                agent, home, _RoomHistory(self, agent),
                lambda query: self._memory.recall(home, query), lambda: self._memory.notes(home))
        return self._rooms[agent]

    async def _answer(self, turn: _Turn) -> None:
        chat_id = turn.chat_id
        async with self._chat_locks.setdefault(chat_id, asyncio.Lock()):
            if chat_id in self._gone:
                return
            if turn.stopped:
                await self._notice(turn, "stopped", "Stopped.")
                return
            self._current[chat_id] = turn
            self._push("private.typing", {"chat_id": chat_id, "active": True}, turn.agent)

            def delta(piece: str) -> None:
                turn.streamed.append(piece)
                self._push("private.draft",
                           {"chat_id": chat_id, "draft_id": turn.draft_id, "text": "".join(turn.streamed)},
                           turn.agent, key=f"private draft {turn.draft_id}")

            failed: Optional[tuple[str, str]] = None
            try:
                room = self._room_for(turn.agent)
                attachments = await asyncio.to_thread(self._attachments, turn)
                if not turn.stopped:
                    with self._calling(turn):
                        await room.reply(chat_id, turn.text, delta, attachments)
            except asyncio.CancelledError:      # the plugin is stopping: what was made is still shown
                if self._keep_made(turn):
                    with contextlib.suppress(Exception):
                        self.history.append(chat_id, turn.agent, "notice",
                                            {"text": INTERRUPTED, "notice": "interrupted", "reply_to": turn.seq})
                raise
            except PrivateRoomError as exc:
                failed = (exc.code, exc.reason)
            except PrivateHistoryError as exc:
                failed = (_HISTORY_CODES.get(exc.code, "PRIVATE_UNAVAILABLE"), exc.reason)
            except Exception as exc:
                log.warning("Lekora: private reply failed (%s)", type(exc).__name__)
                failed = ("ERROR", "The private chat couldn't answer. Send it again.")
            finally:
                self._current.pop(chat_id, None)
            # A reply that failed after making a file still shows the file, then says what happened.
            only_files = turn.reply is None and await asyncio.to_thread(self._keep_made, turn)
            made = {i: self._file(r) for i, r in turn.shelf.made.items()} if turn.shelf else {}
            if turn.reply is not None:
                message = self._message(chat_id, turn.agent, turn.reply, made)
                self._push("private.message", {"message": {**message, "draft_id": turn.draft_id}}, turn.agent)
            if (turn.reply is None or only_files) and chat_id not in self._gone and not self._closing:
                if failed and not turn.stopped:
                    await self._notice(turn, "failed", failed[1], failed[0])
                else:
                    await self._notice(turn, "stopped", "Stopped.")
            if made and chat_id not in self._gone and not self._closing:
                self._changed("projects", project_id=turn.project_id)
                await self._regather(turn.session)        # so jobs have the new content

    def _keep_made(self, turn: _Turn) -> bool:
        """The room saved no reply, but files were made: a reply of just those, so they aren't lost from view."""
        if turn.reply is not None or not (turn.shelf and turn.shelf.made) or turn.chat_id in self._gone:
            return False
        try:
            turn.reply = self.history.append(turn.chat_id, turn.agent, "assistant",
                                             {"text": "", "reply_to": turn.seq, "files": list(turn.shelf.made)})
        except Exception as exc:
            log.warning("Lekora: a private reply's files weren't noted (%s)", type(exc).__name__)
            return False
        return True

    async def _notice(self, turn: _Turn, notice: str, text: str, code: Optional[str] = None) -> None:
        content = {"text": text, "notice": notice, "reply_to": turn.seq, **({"code": code} if code else {})}
        try:
            record = await asyncio.to_thread(self.history.append, turn.chat_id, turn.agent, "notice", content)
        except Exception as exc:          # can't be saved: still say it
            log.warning("Lekora: a private notice wasn't saved (%s)", type(exc).__name__)
            record = {"seq": turn.seq, "role": "notice", "content": content,
                      "created_at": self._clock().isoformat()}
        message = self._message(turn.chat_id, turn.agent, record, {})
        self._push("private.message", {"message": {**message, "draft_id": turn.draft_id}}, turn.agent)

    def _finished(self, turn: _Turn, task: asyncio.Task) -> None:
        if not task.cancelled() and (error := task.exception()) is not None:
            log.warning("Lekora: private reply failed (%s)", type(error).__name__)
        turns = self._turns.get(turn.chat_id, [])
        if turn in turns:
            turns.remove(turn)
        if not turns:
            self._turns.pop(turn.chat_id, None)
            self._chat_locks.pop(turn.chat_id, None)
            self._push("private.typing", {"chat_id": turn.chat_id, "active": False}, turn.agent)
        turn.session = None

    def _shelf(self, chat_id: str, agent: str, **how: Any) -> Shelf:
        return Shelf(self.history, chat_id, agent, alive=lambda: chat_id not in self._gone,
                     wrote=lambda holder: self._cache.pop(holder, None), **how)

    def _job_shelf(self, chat_id: str, agent: str, held: list) -> Shelf:
        """A job run's file tools. It can't read the store, so it reads what was gathered at the last unlock."""
        def read(record: dict) -> bytes:
            if record.get("data") is None:
                raise PrivateHistoryError("LOCKED", "A job can't open that file. Ask in the chat instead.")
            return record["data"]
        return self._shelf(chat_id, agent, records=lambda: list(held), read=read, held=held)

    def _held(self, session: PrivateSession, project_id: str, chat_id: str) -> tuple[list, list]:
        """(this chat's files; the project's: what the user added to it, and what was sent or made in its other
        chats). What was sent in another chat is marked ``elsewhere``: an agent can open it, it isn't sent along."""
        mine = list(_readable(self.history.list_files, session, chat_id)[0])
        project: list = []
        for row in _readable(self.history.list_chats, session)[0]:
            ident = row["chat_id"]
            if ident.startswith(project_id + ".f-"):
                project += _readable(self.history.list_files, session, ident)[0]
            elif ident != chat_id and row["files"] and _CHAT.fullmatch(ident):
                meta, said, _ = self._read_chat_records(session, ident)
                if meta.get("project_id") != project_id:
                    continue
                found = [f if f["info"].get("made_by") else {**f, "elsewhere": True}
                         for f in self._in_project(_readable(self.history.list_files, session, ident)[0], said)]
                if found and self._orphaned(session, ident):       # a new agent of the name mustn't change them
                    found = [{**f, "orphaned": True} for f in found]
                project += found
        return mine, project

    def _attachments(self, turn: _Turn) -> list[dict]:
        return self._about_and_files(turn.session, turn.project_id, turn.chat_id, turn.files)

    def _about_and_files(self, session: PrivateSession, project_id: str, chat_id: str, sent: list) -> list[dict]:
        """What goes with the words: the project's goal and files, and the files of this chat (``sent``: with
        this message), so the agent knows them without looking."""
        meta = self._read_chat_records(session, project_id)[0]
        mine, project = self._held(session, project_id, chat_id)
        now = [f for f in mine if f["file_id"] in sent]
        earlier = [f for f in mine if f["file_id"] not in sent]
        newest = lambda files: sorted(files, key=lambda f: f["created_at"], reverse=True)  # noqa: E731
        out: list[dict] = []
        left_out: list[str] = []
        text_room, images, image_room = _CONTEXT_TEXT, _CONTEXT_IMAGES, _CONTEXT_IMAGE_BYTES
        wanted = [(f, f["name"]) for f in now]
        wanted += [(f, f"Earlier in this chat - {f['name']}") for f in newest(earlier)]
        wanted += [(f, f"Project file - {f['name']}") for f in newest(project) if not f.get("elsewhere")]
        for record, name in wanted:
            image = record["mime"].startswith("image/") and record["mime"] != "image/svg+xml"
            current = record["file_id"] in sent
            fits = (images > 0 and record["size"] <= image_room) if image else record["size"] <= text_room
            if not fits and not current:
                left_out.append(record["name"])
                continue
            length = record["size"] if image else min(record["size"], _CONTEXT_TEXT)
            data = self.history.read_file(session, record["file_id"], 0, length)
            if not image and length < record["size"]:       # don't cut a character in half
                with contextlib.suppress(UnicodeDecodeError):
                    data = codecs.getincrementaldecoder("utf-8")().decode(data).encode("utf-8")
            if image:
                images, image_room = images - 1, image_room - len(data)
            elif b"\0" not in data:
                text_room -= len(data)
            else:
                data = b"\0"        # the room says it can't open it: no need to carry it all
            out.append({"name": name, "mime": record["mime"], "data": data})
        about = [f"This chat is in the private project \"{meta.get('name', '')}\"."]
        if meta.get("goal"):
            about.append(f"Its goal: {meta['goal']}")
        if left_out:
            about.append("Files too large to include here: " + ", ".join(left_out))
        return [{"name": "About this project.txt", "mime": "text/plain",
                 "data": "\n".join(about).encode("utf-8", "replace")}, *out]

    # ---- files -------------------------------------------------------------

    async def _file_begin(self, conn, msg_id, data) -> None:
        chat_id, project_id, size = data.get("chat_id"), data.get("project_id"), data.get("size")
        name, mime = data.get("name"), data.get("mime")
        if not isinstance(name, str) or not isinstance(size, int) or size < 0 \
                or not (mime is None or isinstance(mime, str)):
            raise _invalid()
        if size > MAX_FILE_BYTES:
            raise _Refuse("FILE_TOO_LARGE", "Private files can be up to 50 MB.")
        replaces = data.get("replaces")
        voice_for = data.get("voice_for")      # a voice memo's recording: the client_id of its message
        if voice_for is not None:
            if not (isinstance(voice_for, str) and 0 < len(voice_for) <= 100) or chat_id is None \
                    or replaces is not None:
                raise _invalid()
            for old in [u for u, up in self._uploads.items()       # an earlier try of the same message
                        if up["conn"] is conn and up.get("voice_for") == voice_for]:
                del self._uploads[old]
        if replaces is not None:
            chat_id, project_id = await self._replaced(conn, replaces, chat_id, project_id)
        agent = "*"
        if chat_id is not None:
            agent = self._agent_of(chat_id)
            await self._refuse_orphaned(conn, chat_id)
            meta = (await asyncio.to_thread(self._read_chat_records, self._sessions[conn], chat_id))[0]
            project_id = meta.get("project_id") or project_id
            if project_id is None:
                raise _unknown_chat()
        await self._need_project(conn, project_id)
        pending = list(self._uploads.values())
        if sum(u["size"] for u in pending) + size > MAX_PENDING_BYTES \
                or sum(1 for u in pending if u["conn"] is conn) >= MAX_UPLOADS:
            raise _Refuse("PRIVATE_UNAVAILABLE", "Too many files are arriving at once. Try again in a moment.")
        upload_id = "pu_" + _new_id()
        name = safe_name(name)
        self._uploads[upload_id] = {"conn": conn, "chat_id": chat_id, "project_id": project_id, "agent": agent,
                                    "name": name, "mime": guess_mime(name, mime), "size": size,
                                    "data": bytearray(), "replaces": replaces, "voice_for": voice_for}
        self._result(conn, msg_id, "private.file.begin", {"upload_id": upload_id, "chunk_size": CHUNK_BYTES})

    async def _replaced(self, conn, file_id: Any, chat_id: Any, project_id: Any) -> tuple:
        """(chat_id, project_id) of the file an upload is to take the place of: one the user added."""
        if not isinstance(file_id, str):
            raise _invalid()
        info = await asyncio.to_thread(self.history.file_info, self._sessions[conn], file_id)
        if info["info"].get("source", "upload") != "upload":
            raise _Refuse("INVALID_FILE", "Only files you added can be edited.")
        holder = info["chat_id"]
        match = _PROJECT_FILE.fullmatch(holder)
        if (chat_id is not None and chat_id != holder) or \
                (match and project_id is not None and project_id != match[1]):
            raise _Refuse("UNKNOWN_FILE", "That file isn't there.")
        return (None, match[1]) if match else (holder, project_id)

    def _upload(self, conn, upload_id: Any) -> dict:
        upload = self._uploads.get(upload_id) if isinstance(upload_id, str) else None
        if upload is None or upload["conn"] is not conn:
            raise _Refuse("UNKNOWN_FILE", "That upload isn't here; start again.")
        return upload

    async def _file_chunk(self, conn, msg_id, data) -> None:
        upload = self._upload(conn, data.get("upload_id"))
        try:
            chunk = base64.b64decode(str(data.get("data") or ""), validate=True)
        except (ValueError, TypeError):
            raise _Refuse("INVALID_FILE", "That piece of the file was damaged.") from None
        held = upload["data"]
        if data.get("offset") != len(held) or len(chunk) > CHUNK_BYTES or len(held) + len(chunk) > upload["size"]:
            raise _Refuse("INVALID_FILE", "That piece of the file was out of order.")
        held += chunk
        self._result(conn, msg_id, "private.file.chunk", {"upload_id": data["upload_id"], "received": len(held)})

    async def _file_end(self, conn, msg_id, data) -> None:
        upload = self._upload(conn, data.get("upload_id"))
        if upload["voice_for"] is not None:
            raise _Refuse("INVALID_FILE", "A voice memo's recording goes with its message.")
        if len(upload["data"]) != upload["size"]:
            raise _Refuse("INVALID_FILE", "The file didn't arrive completely; send it again.")
        project_id, chat_id, agent = upload["project_id"], upload["chat_id"], upload["agent"]
        await self._need_project(conn, project_id)
        if upload["replaces"] is not None:
            await self._file_replace(conn, msg_id, data["upload_id"], upload)
            return
        if chat_id is None:
            holder = f"{project_id}.f-{_new_id()}"
        else:
            holder = chat_id
            meta = (await asyncio.to_thread(self._read_chat_records, self._sessions[conn], chat_id))[0]
            if not meta.get("project_id"):
                self._gone.discard(chat_id)
                await asyncio.to_thread(self.history.append, chat_id, agent, "meta", {"project_id": project_id})
        record = await asyncio.to_thread(self.history.add_file, holder, agent, upload["name"],
                                         bytes(upload["data"]), upload["mime"], info={"source": "upload"})
        self._uploads.pop(data["upload_id"], None)
        self._result(conn, msg_id, "private.file.end", {"file": self._file(record)})
        if chat_id is None:
            self._changed("projects", but=conn, project_id=project_id)

    async def _file_replace(self, conn, msg_id, upload_id: str, upload: dict) -> None:
        """The new content under the same ``file_id``, all of it or the old stays."""
        session = self._sessions[conn]
        info = await asyncio.to_thread(self.history.file_info, session, upload["replaces"])
        record = await asyncio.to_thread(self.history.replace_file, info, bytes(upload["data"]),
                                         name=upload["name"], mime=upload["mime"])
        self._uploads.pop(upload_id, None)
        self._cache.pop(info["chat_id"], None)
        await self._regather(session)             # so jobs have the new content
        self._result(conn, msg_id, "private.file.end", {"file": self._file(record)})
        if upload["chat_id"] is None:
            self._changed("projects", but=conn, project_id=upload["project_id"])
        else:
            self._changed("chats", but=conn, project_id=upload["project_id"], chat_id=upload["chat_id"])

    async def _file_read(self, conn, msg_id, data) -> None:
        file_id, offset = data.get("file_id"), data.get("offset", 0)
        if not isinstance(file_id, str) or not isinstance(offset, int) or offset < 0:
            raise _invalid()
        session = self._sessions[conn]

        def read() -> tuple[int, bytes]:
            size = self.history.file_info(session, file_id)["size"]
            if offset > size:
                raise _Refuse("INVALID_FILE", "Can't read from there.")
            return size, self.history.read_file(session, file_id, offset, CHUNK_BYTES)

        size, chunk = await asyncio.to_thread(read)
        self._result(conn, msg_id, "private.file.read",
                     {"file_id": file_id, "offset": offset, "data": base64.b64encode(chunk).decode("ascii"),
                      "size": size, "done": offset + len(chunk) >= size})

    # type -> (method, needs an unlocked connection)
    _REQUESTS = {
        "private.status": ("_status", False), "private.pin.set": ("_pin_set", False),
        "private.unlock": ("_unlock", False), "private.pin.change": ("_pin_change", False),
        "private.pin.reset": ("_pin_reset", False), "private.lock": ("_lock_now", False),
        "private.list": ("_list", True), "private.agent": ("_agent", True),
        "private.project.create": ("_project_create", True), "private.project.get": ("_project_get", True),
        "private.project.update": ("_project_update", True), "private.project.delete": ("_project_delete", True),
        "private.project.chat.copy": ("_project_chat_copy", True),
        "private.project.file.remove": ("_project_file_remove", True),
        "private.history": ("_history", True), "private.send": ("_send_message", True),
        "private.stop": ("_stop", True), "private.rename": ("_rename", True), "private.delete": ("_delete", True),
        "private.file.begin": ("_file_begin", True), "private.file.chunk": ("_file_chunk", True),
        "private.file.end": ("_file_end", True), "private.file.read": ("_file_read", True),
    }
