"""Private chats' scheduled and background jobs (docs/designs/next/private-actions.md).

Lekora runs these itself: Hermes' cron, ``/bg``, delegation and Board never hear of them, so no other chat or
agent is told. A job's words, its schedule and its results are kept only in the sealed private history.

- **Waiting for Private.** A job's words can only be read with the PIN. After the first unlock they are held
  in memory and jobs run with every phone locked. After Hermes restarts, jobs wait until Private is opened;
  what was due meanwhile then runs once, marked late.
- **No run storms.** However many times a job was missed (restart, sleep), it runs once, then at its next
  time. A run cut off by a restart is reported and never repeated by itself.
- **What a job knows.** A run can't read anything while locked, so the chat (and whatever ``context_for``
  adds) is read into memory when the job is made and again each time Private is opened.
- **Signed.** Anyone who can write the history file can add records to it, so a job only runs if it carries a
  signature made with a key that takes the PIN.

The work itself is the room's ``async reply(chat_id, text, on_delta, attachments)``. Jobs live in the history
under chat ids starting ``~job.`` (``is_job_store``): they aren't chats and must not be listed as ones.

Everything here runs on the gateway's event loop. Only types of failures are logged, never what was said.
"""

from __future__ import annotations

import asyncio
import contextlib
import contextvars
import copy
import hashlib
import hmac
import importlib
import importlib.util
import inspect
import json
import logging
import re
import uuid
from datetime import datetime, timedelta
from typing import Any, Callable, Optional

from .private_history import PrivateHistory, PrivateHistoryError, PrivateSession

log = logging.getLogger(__name__)

PREFIX = "~job."
AFTER_RESTART = "After Hermes restarts, private jobs wait until you open Private."
NAME_CHARS = 200
PROMPT_CHARS = 20_000
SCHEDULE_CHARS = 200
CONTEXT_CHARS = 20_000       # of the chat, unless context_for says otherwise
MAX_WAITING = 100            # jobs still to run
KEEP_FINISHED = 50
PARALLEL = 3                 # the room's workers are shared with live private chats
RUN_SECONDS = 30 * 60
TICK_SECONDS = 15.0          # the timer's own clock stops while the computer sleeps: look at the time often
LATE_AFTER = timedelta(minutes=5)
RETRY_AFTER = timedelta(minutes=1)
_STORE = re.compile(r"~job\.(pj_[0-9a-f]{32})\.([01])")


class PrivateJobError(Exception):
    """``code``: PRIVATE_LOCKED, UNKNOWN_JOB, INVALID_SCHEDULE, INVALID, TOO_MANY, UNAVAILABLE. The reason is
    plain and safe to show."""

    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def is_job_store(chat_id: Any) -> bool:
    """A place the history keeps a job, not a chat."""
    return isinstance(chat_id, str) and chat_id.startswith(PREFIX)


class HermesTimes:
    """Hermes' own reading of "every 2h", "0 9 * * 1-5", "in 30m" and the rest, so private jobs take the same
    words as cron jobs. Only its arithmetic is used; nothing is stored or registered with Hermes."""

    def __init__(self) -> None:
        for name in ("cron.jobs", "hermes_time"):
            if importlib.util.find_spec(name) is None:
                raise ImportError(name)

    def now(self) -> datetime:
        return importlib.import_module("hermes_time").now()

    def parse(self, text: str) -> dict:
        return importlib.import_module("cron.jobs").parse_schedule(text)

    def next_after(self, schedule: dict, after: datetime) -> Optional[datetime]:
        found = importlib.import_module("cron.jobs").compute_next_run(schedule, after.isoformat())
        return datetime.fromisoformat(found) if found else None


class _JobChat:
    """The history the room sees while it does a job. It can't read the chat (the phone is locked), so it gets
    what was read at the last unlock; the job saves its own result."""

    def __init__(self, context: list, files: Any = None) -> None:
        self._context, self._files = context, files

    def files(self, chat_id: str) -> Any:
        """The run's file tools (private_files.Shelf), or None."""
        return self._files

    def load(self, chat_id: str) -> list[dict]:
        return [dict(m) for m in self._context]

    def append(self, chat_id: str, role: str, content: Any) -> None:
        return None


def _signing_key(session: PrivateSession) -> bytes:
    private = getattr(session, "_private", None)
    if private is None:
        raise PrivateJobError("PRIVATE_LOCKED", "Enter the private PIN again.")
    return hmac.new(session._crypto.raw_private(private), b"lekora-private/jobs", hashlib.sha256).digest()


def _signature(key: bytes, job: dict) -> str:
    return hmac.new(key, json.dumps(job, sort_keys=True).encode("ascii"), hashlib.sha256).hexdigest()


def _when(text: str) -> datetime:
    return datetime.fromisoformat(text)


class PrivateJobs:
    """``history``: the instance's PrivateHistory. ``room_for(profile_id, chat_history)``: something with the
    room's ``reply``, reading and writing through ``chat_history`` (PrivateRoom's ``history``).
    ``context_for(session, chat_id) -> (earlier messages as {"role", "content"} text, attachments[, files])``: what
    a job in that chat is given (off the event loop; by default the chat's latest messages and nothing else).
    ``files_for(chat_id, profile_id, files)``: a run's file tools over those files (private_files.Shelf); what it
    makes is attached to the run's report.
    ``emit(event, data)``: "job.changed", "job.delta" (the whole text so far), "job.result", "job.deleted";
    **only ever send these to unlocked phones.** ``may_start()``: False while Hermes is restarting.
    ``orphaned(session, chat_id)``: that chat's agent has been deleted since (off the event loop); its jobs are
    removed as they are read, so an agent made later with the same name never runs them."""

    def __init__(self, history: PrivateHistory, room_for: Callable[[str, Any], Any], times: Any, *,
                 context_for: Optional[Callable[[PrivateSession, str], tuple]] = None,
                 emit: Optional[Callable[[str, dict], Any]] = None,
                 may_start: Optional[Callable[[], bool]] = None,
                 orphaned: Optional[Callable[[PrivateSession, str], bool]] = None,
                 files_for: Optional[Callable[[str, str, list], Any]] = None,
                 parallel: int = PARALLEL, tick: float = TICK_SECONDS, run_seconds: float = RUN_SECONDS) -> None:
        self._history, self._room_for, self._times = history, room_for, times
        self._emit, self._allowed = emit, may_start
        self._orphaned, self._files_for = orphaned, files_for
        self._context_for = context_for or self._chat_context
        self._context: dict[str, tuple] = {}          # per chat, in memory only
        self._tick_seconds, self._run_seconds = tick, run_seconds
        self._jobs: dict[str, dict] = {}
        self._key: Optional[bytes] = None             # None: nobody has opened Private since Hermes started
        self._slot: dict[str, int] = {}
        self._runs: dict[str, asyncio.Task] = {}      # due or running
        self._claimed: set[str] = set()               # past the queue
        self._calls: dict[str, asyncio.Task] = {}     # the room at work
        self._stop_asked: set[str] = set()
        self._waited: set[str] = set()                # overdue when first read
        self._not_before: dict[str, datetime] = {}
        self._unsaved: list[tuple] = []               # results the disk wouldn't take yet
        self._parallel = asyncio.Semaphore(parallel)
        self._loading = asyncio.Lock()
        self._writing = asyncio.Lock()
        self._wake = asyncio.Event()
        self._timer: Optional[asyncio.Task] = None
        self._sending: set = set()
        self._closing = False

    # ---- what the gateway calls -----------------------------------------------------------------

    async def unlock(self, session: PrivateSession) -> None:
        """Call every time a phone opens Private. The first time, the waiting jobs are read and start."""
        async with self._loading:
            if not await self._load(session):
                await self._gather(session, {j["chat_id"] for j in self._jobs.values()})
            self._wake.set()

    async def _load(self, session: PrivateSession) -> bool:
        """Reads the jobs, unless this history's are already here. Call with ``_loading`` held."""
        key = _signing_key(session)
        if self._key == key:
            return False
        if self._key is not None:          # the history was started over
            await self._drop()
        found, slots = await asyncio.to_thread(self._read, session, key)
        if self._orphaned is not None:
            await asyncio.to_thread(self._remove_orphaned, session, found)
        await self._gather(session, {j["chat_id"] for j in found.values()})
        self._jobs, self._slot, self._key = found, slots, key
        now = self._now()
        for job in list(found.values()):
            if job["running_since"]:
                await self._interrupted(job)
            elif self._due(job, now):
                self._waited.add(job["id"])
        if self._timer is None or self._timer.done():
            self._timer = self._task(self._timer_loop())
        return True

    def _remove_orphaned(self, session: PrivateSession, found: dict) -> None:
        for job_id, job in list(found.items()):
            try:
                if not self._orphaned(session, job["chat_id"]):
                    continue
                del found[job_id]                  # not run, whether or not the disk lets it go now
                for slot in (0, 1):
                    self._history.delete_chat(f"{PREFIX}{job_id}.{slot}")
            except PrivateHistoryError as exc:
                found.pop(job_id, None)
                log.warning("Lekora: a deleted agent's private job couldn't be removed (%s)", exc.code)

    async def regather(self, session: PrivateSession) -> None:
        """Call after something private was removed or changed: what jobs hold in memory is thrown away and
        read again."""
        async with self._loading:
            self._context.clear()
            await self._gather(session, {j["chat_id"] for j in self._jobs.values()})

    async def _gather(self, session: PrivateSession, chat_ids: set) -> None:
        for chat_id in chat_ids:
            try:
                messages, attachments, *files = await asyncio.to_thread(self._context_for, session, chat_id)
                self._context[chat_id] = (list(messages), list(attachments), list(files[0]) if files else [])
            except Exception as exc:       # the job still runs, knowing only its instructions
                self._context.pop(chat_id, None)
                log.warning("Lekora: a private job's context couldn't be read: %s", type(exc).__name__)

    def status(self) -> dict:
        """Safe without a PIN: no job's words, name or time."""
        loaded = self._key is not None
        return {"loaded": loaded, "running": self.busy(), "note": None if loaded else AFTER_RESTART}

    def busy(self) -> int:
        """Jobs running or waiting their turn now. A restart cuts them off."""
        return len(self._runs)

    def list(self, chat_id: Optional[str] = None) -> list[dict]:
        self._need_loaded()
        jobs = [j for j in self._jobs.values() if chat_id is None or j["chat_id"] == chat_id]
        return [self._view(j) for j in sorted(jobs, key=lambda j: j["created_at"])]

    async def create(self, session: PrivateSession, profile_id: str, chat_id: str, prompt: str,
                     schedule: Optional[str] = None, name: str = "", times: Optional[int] = None) -> dict:
        """``schedule`` None: a background job, run now. ``times``: stop a repeating one after that many."""
        if not all(isinstance(v, str) and v for v in (profile_id, chat_id)) or is_job_store(chat_id):
            raise PrivateJobError("INVALID", "A private job needs its chat and its agent.")
        if not isinstance(prompt, str) or not prompt.strip() or len(prompt) > PROMPT_CHARS:
            raise PrivateJobError("INVALID", "Say what the job should do (up to 20,000 characters).")
        if not isinstance(name, str) or len(name) > NAME_CHARS:
            raise PrivateJobError("INVALID", "That name is too long.")
        if times is not None and (type(times) is not int or times < 1):
            raise PrivateJobError("INVALID", "The number of runs must be 1 or more.")
        async with self._loading:
            await self._load(session)
            await self._gather(session, {chat_id})
        now = self._now()
        parsed, first = self._schedule(schedule, now)
        if sum(1 for j in self._jobs.values() if j["next_run_at"]) >= MAX_WAITING:
            raise PrivateJobError("TOO_MANY", f"There are already {MAX_WAITING} private jobs. Delete one first.")
        job = {"id": "pj_" + uuid.uuid4().hex, "instance_id": self._history.instance_id, "profile_id": profile_id,
               "chat_id": chat_id, "name": name.strip(), "prompt": prompt, "schedule": parsed, "times": times,
               "enabled": True, "runs": 0, "next_run_at": first.isoformat(),
               "running_since": None, "last_run_at": None, "last_status": None, "last_error": None,
               "created_at": now.isoformat(), "rev": 0}
        self._jobs[job["id"]] = job
        try:
            await self._save(job)
        except PrivateHistoryError as exc:
            self._jobs.pop(job["id"], None)
            raise PrivateJobError("UNAVAILABLE", exc.reason) from None
        if self._due(job, now):
            self._start(job["id"])
        self._changed(job)
        self._wake.set()
        finished = [j for j in self._jobs.values() if not j["next_run_at"] and j["id"] not in self._runs]
        for old in sorted(finished, key=lambda j: j["last_run_at"] or j["created_at"])[:-KEEP_FINISHED]:
            with contextlib.suppress(PrivateJobError):
                await self.delete(old["id"])
        return self._view(job)

    async def run_now(self, job_id: str) -> dict:
        """One run now, on top of the schedule."""
        job = self._need(job_id)
        self._start(job_id, manual=True)
        return self._view(job)

    async def stop(self, job_id: str) -> bool:
        """Stops the run that's under way (what arrived is kept). A repeating job keeps its schedule."""
        job = self._need(job_id)
        if job_id not in self._runs:
            return False
        queued = job_id not in self._claimed
        await self._cancel(job_id)
        if queued and self._due(job, self._now()):   # not started: this turn is skipped
            self._advance(job, self._now())
            job["last_status"] = "stopped"
            await self._save_or_say(job)
        self._changed(job)
        return True

    async def pause(self, job_id: str) -> dict:
        """No more runs until resumed. One already under way finishes (``stop`` ends it)."""
        job = self._need(job_id)
        job["enabled"] = False
        await self._save_or_say(job)
        self._changed(job)
        return self._view(job)

    async def resume(self, job_id: str) -> dict:
        """A repeating job goes on from now, without making up what it missed."""
        job = self._need(job_id)
        now = self._now()
        if not job["enabled"] and self._repeats(job) and self._due({**job, "enabled": True}, now):
            job["next_run_at"] = self._following(job, now)
        job["enabled"] = True
        await self._save_or_say(job)
        self._changed(job)
        self._wake.set()
        return self._view(job)

    async def delete(self, job_id: str) -> bool:
        """The job, gone; a run under way is stopped and saves nothing. Results already saved stay."""
        self._need_loaded()
        job = self._jobs.pop(job_id, None)
        if job is None:
            return False
        await self._cancel(job_id)
        try:
            async with self._writing:
                for slot in (0, 1):
                    await self._history_call(self._history.delete_chat, f"{PREFIX}{job_id}.{slot}")
        except PrivateHistoryError as exc:
            self._jobs[job_id] = job          # it is still on disk, so it isn't gone
            job["enabled"] = False
            raise PrivateJobError("UNAVAILABLE", exc.reason) from None
        self._slot.pop(job_id, None)
        if not any(j["chat_id"] == job["chat_id"] for j in self._jobs.values()):
            self._context.pop(job["chat_id"], None)
        self._waited.discard(job_id)
        self._not_before.pop(job_id, None)
        self._tell("job.deleted", {"id": job_id, "chat_id": job["chat_id"], "profile_id": job["profile_id"],
                                   "instance_id": job["instance_id"]})
        return True

    async def delete_chat(self, chat_id: str) -> int:
        """Call before a private chat is deleted, or a job would bring it back with its next result."""
        return await self._delete_where("chat_id", chat_id)

    async def delete_profile(self, profile_id: str) -> int:
        """Call when an agent is deleted."""
        return await self._delete_where("profile_id", profile_id)

    async def forget_all(self) -> None:
        """Call before every private chat is deleted, or the PIN is started over."""
        async with self._loading:
            await self._drop()

    async def idle(self) -> None:
        """Returns when nothing is running or waiting its turn."""
        while self._runs:
            await asyncio.wait(list(self._runs.values()))

    async def close(self) -> None:
        """Lekora is stopping. Runs under way are cut off and reported after the next unlock."""
        self._closing = True
        tasks = list(self._runs.values())
        if self._timer is not None:
            tasks.append(self._timer)
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.wait(tasks, timeout=20)

    # ---- the timer ------------------------------------------------------------------------------

    async def _timer_loop(self) -> None:
        while not self._closing:
            self._wake.clear()
            try:
                await self._tick()
            except Exception as exc:
                log.error("Lekora: the private jobs' timer: %s", type(exc).__name__)
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self._wake.wait(), self._delay())

    async def _tick(self) -> None:
        waiting, self._unsaved = self._unsaved, []
        for job_id, chat_id, profile_id, content, made in waiting:
            await self._deliver(job_id, chat_id, profile_id, content, made)
        if not self._may_start():
            return
        now = self._now()
        for job_id, job in list(self._jobs.items()):
            if self._due(job, now) and not (self._not_before.get(job_id, now) > now):
                self._start(job_id)

    def _delay(self) -> float:
        now = self._now()
        ahead = [(_when(j["next_run_at"]) - now).total_seconds() for j in self._jobs.values()
                 if j["enabled"] and j["next_run_at"]]
        return max(0.01, min([self._tick_seconds, *(s for s in ahead if s > 0)]))

    # ---- one run --------------------------------------------------------------------------------

    def _start(self, job_id: str, manual: bool = False) -> None:
        if self._closing or job_id in self._runs:
            return
        task = self._task(self._run(job_id, manual))
        self._runs[job_id] = task
        task.add_done_callback(lambda _: self._ended(job_id))

    def _ended(self, job_id: str) -> None:
        self._runs.pop(job_id, None)
        self._claimed.discard(job_id)
        self._calls.pop(job_id, None)
        self._stop_asked.discard(job_id)
        self._wake.set()

    async def _run(self, job_id: str, manual: bool) -> None:
        async with self._parallel:
            job = self._jobs.get(job_id)
            now = self._now()
            if job is None or not self._may_start() or not (manual or self._due(job, now)):
                return
            self._claimed.add(job_id)
            manual = manual and not self._due(job, now)   # its own time came: that is this run
            due = None if manual else _when(job["next_run_at"])
            before = {k: job[k] for k in ("next_run_at", "runs", "running_since")}
            job["running_since"] = now.isoformat()
            if not manual:
                self._advance(job, now)
            try:
                await self._save(job)       # on disk first: a crash mustn't make it run twice
            except PrivateHistoryError as exc:
                log.warning("Lekora: a private job waits, its history can't be written (%s)", exc.code)
                job.update(before)
                self._not_before[job_id] = now + RETRY_AFTER
                return
            self._changed(job)
            late = ""
            waited = job_id in self._waited
            if due is not None and now - due > LATE_AFTER and (job["schedule"] or waited):
                why = AFTER_RESTART if waited else "It couldn't start at that time."
                late = f"Late: it was due {due:%b} {due.day} at {due:%H:%M}. {why}"
            self._waited.discard(job_id)
            shelf = None
            if self._files_for is not None:
                context = self._context.get(job["chat_id"])
                shelf = self._files_for(job["chat_id"], job["profile_id"], context[2] if context else [])
            status, text, reason = await self._answer(job, shelf)
            if self._jobs.get(job_id) is not job:       # deleted meanwhile: it saves nothing
                if shelf is not None:
                    await asyncio.to_thread(shelf.discard)
                return
            if status == "ok":
                body = text or "(No reply.)"
            elif status == "stopped":
                body = f"{text}\n\n(Stopped.)".strip()
            else:
                body = f"{text}\n\nThis job didn't finish. {reason}".strip()
            await self._deliver(job_id, job["chat_id"], job["profile_id"], self._headed(job, late, body),
                                shelf.made if shelf is not None else None)
            job.update(running_since=None, last_run_at=self._now().isoformat(), last_status=status, last_error=reason)
            # Times that passed while this ran are skipped, not queued up.
            if self._repeats(job) and self._due({**job, "enabled": True}, self._now()):
                job["next_run_at"] = self._following(job, self._now())
            await self._save_quietly(job)
            self._claimed.discard(job_id)       # over: what is said now must say so
            self._changed(job)

    async def _answer(self, job: dict, shelf: Any = None) -> tuple[str, str, Optional[str]]:
        """(status, what the agent said, why it failed)."""
        job_id, said = job["id"], []
        if job_id in self._stop_asked:
            return "stopped", "", None

        def delta(piece: str) -> None:
            said.append(str(piece))
            self._tell("job.delta", {"id": job_id, "chat_id": job["chat_id"], "profile_id": job["profile_id"],
                                     "instance_id": job["instance_id"], "text": "".join(said)})

        messages, attachments, _ = self._context.get(job["chat_id"], ([], [], []))

        async def ask() -> str:
            room = self._room_for(job["profile_id"], _JobChat(messages, shelf))
            return await room.reply(job["chat_id"], job["prompt"], delta, attachments)

        call = self._calls[job_id] = asyncio.ensure_future(ask())
        try:
            done, _ = await asyncio.wait([call], timeout=self._run_seconds)
            if not done:
                call.cancel()
                await asyncio.wait([call])
                return "failed", "".join(said).strip(), "It took too long and was stopped."
        except asyncio.CancelledError:       # Lekora is stopping
            call.cancel()
            await asyncio.wait([call], timeout=16)
            raise
        error = None if call.cancelled() else call.exception()
        if call.cancelled() or job_id in self._stop_asked:
            return "stopped", "".join(said).strip(), None
        if error is not None:
            log.warning("Lekora: a private job failed: %s", type(error).__name__)
            # The room's reasons are written to be shown; anything else could quote the chat.
            reason = getattr(error, "reason", None) or f"Something went wrong ({type(error).__name__})."
            return "failed", "".join(said).strip(), str(reason)
        return "ok", str(call.result() or "".join(said)).strip(), None

    async def _interrupted(self, job: dict) -> None:
        """A restart cut this run off. It may have done part of its work, so it isn't run again by itself."""
        then = ("It runs again at its next time." if job["next_run_at"]
                else "It won't run again by itself; run it again if you still want it.")
        body = f"A restart interrupted this job, so it didn't finish. {then}"
        await self._deliver(job["id"], job["chat_id"], job["profile_id"], self._headed(job, "", body))
        job.update(running_since=None, last_status="interrupted", last_error=None)
        await self._save_quietly(job)

    @staticmethod
    def _headed(job: dict, late: str, body: str) -> str:
        title = job["name"] or job["prompt"].strip().splitlines()[0][:60]
        return "\n\n".join(p for p in (f"Job “{title}”", late, body) if p)

    async def _deliver(self, job_id: str, chat_id: str, profile_id: str, content: str,
                       made: Optional[dict] = None) -> None:
        """A result into its chat, locked or not, with the files the run made."""
        try:
            async with self._writing:
                if job_id not in self._jobs:
                    return
                record = await self._history_call(
                    lambda: self._history.append(
                        chat_id, profile_id, "assistant",
                        {"text": content, "job_id": job_id, **({"files": list(made)} if made else {})},
                        kind="result"))
        except PrivateHistoryError as exc:
            log.warning("Lekora: a private job's result isn't saved yet (%s)", exc.code)
            self._unsaved.append((job_id, chat_id, profile_id, content, made))
            return
        self._tell("job.result", {**record, "job_id": job_id, **({"made": dict(made)} if made else {})})

    # ---- times ----------------------------------------------------------------------------------

    def _now(self) -> datetime:
        return self._times.now()

    def _may_start(self) -> bool:
        return self._allowed is None or bool(self._allowed())

    @staticmethod
    def _due(job: dict, now: datetime) -> bool:
        return bool(job["enabled"] and job["next_run_at"] and _when(job["next_run_at"]) <= now)

    @staticmethod
    def _repeats(job: dict) -> bool:
        return bool(job["next_run_at"] and job["schedule"] and job["schedule"].get("kind") != "once")

    def _following(self, job: dict, after: datetime) -> Optional[str]:
        try:
            found = self._times.next_after(job["schedule"], after)
        except Exception as exc:
            log.warning("Lekora: a private job's next time can't be worked out: %s", type(exc).__name__)
            found = None
        return found.isoformat() if found and found > after else None

    def _advance(self, job: dict, now: datetime) -> None:
        """Counts a scheduled run and sets the one after it: always in the future, however late this one is."""
        job["runs"] += 1
        done = job["times"] is not None and job["runs"] >= job["times"]
        job["next_run_at"] = self._following(job, now) if self._repeats(job) and not done else None

    def _schedule(self, text: Optional[str], now: datetime) -> tuple[Optional[dict], datetime]:
        if text is None:
            return None, now
        if not isinstance(text, str) or not text.strip() or len(text) > SCHEDULE_CHARS:
            raise PrivateJobError("INVALID_SCHEDULE", "Say when the job should run.")
        try:
            parsed = self._times.parse(text)
            if parsed.get("kind") == "once":
                first = _when(parsed["run_at"])
                if first < now - timedelta(minutes=2):
                    raise PrivateJobError("INVALID_SCHEDULE", "That time has already passed.")
            else:
                first = self._times.next_after(parsed, now)
        except ValueError as exc:      # Hermes' own words about the schedule
            raise PrivateJobError("INVALID_SCHEDULE", str(exc)) from None
        if first is None:
            raise PrivateJobError("INVALID_SCHEDULE", "That schedule would never run.")
        return parsed, first

    # ---- keeping them ---------------------------------------------------------------------------

    async def _history_call(self, call: Callable, *args: Any) -> Any:
        return await asyncio.to_thread(call, *args)

    def _chat_context(self, session: PrivateSession, chat_id: str) -> tuple[list, list]:
        """The chat's latest messages."""
        try:
            records = self._history.load(session, chat_id)
        except PrivateHistoryError as exc:
            if exc.code != "DAMAGED":
                raise
            records = exc.readable or []
        out, used = [], 0
        for record in reversed(records):
            role, content = record.get("role"), record.get("content")
            text = content.get("text") if isinstance(content, dict) else content
            if role not in ("user", "assistant") or not isinstance(text, str) or not text:
                continue
            used += len(text)
            if used > CONTEXT_CHARS:
                break
            out.append({"role": role, "content": text})
        return out[::-1], []

    def _read(self, session: PrivateSession, key: bytes) -> tuple[dict, dict]:
        """Every job with a good signature, newest copy of each."""
        def readable(call: Callable, *args: Any) -> list:
            try:
                return call(*args)
            except PrivateHistoryError as exc:
                if exc.code != "DAMAGED":
                    raise
                return exc.readable or []

        jobs: dict[str, dict] = {}
        slots: dict[str, int] = {}
        refused = 0
        for chat in readable(self._history.list_chats, session):
            if not (found := _STORE.fullmatch(chat["chat_id"])):
                continue
            job_id, slot = found[1], int(found[2])
            for record in readable(self._history.load, session, chat["chat_id"]):
                try:
                    job, signed = record["content"]["job"], record["content"]["signature"]
                    good = (hmac.compare_digest(_signature(key, job), signed) and job["id"] == job_id
                            and job["instance_id"] == self._history.instance_id)
                except (KeyError, TypeError, ValueError):
                    good = False
                if not good:
                    refused += 1
                elif job_id not in jobs or job["rev"] > jobs[job_id]["rev"]:
                    jobs[job_id], slots[job_id] = job, slot
        if refused:
            log.warning("Lekora: ignored %d private job records that weren't made with the PIN", refused)
        return jobs, slots

    def _put(self, job: dict, key: bytes, slot: int) -> None:
        """The new copy first, then the old one goes: a crash leaves at least one."""
        where = f"{PREFIX}{job['id']}."
        self._history.append(where + str(slot), job["profile_id"], "job",
                             {"job": job, "signature": _signature(key, job)}, kind="action")
        with contextlib.suppress(PrivateHistoryError):     # the newer one wins when read
            self._history.delete_chat(where + str(1 - slot))

    async def _save(self, job: dict) -> None:
        async def write() -> None:
            async with self._writing:
                if self._jobs.get(job["id"]) is not job or self._key is None:
                    return
                job["rev"] += 1
                slot = 1 - self._slot.get(job["id"], 1)
                await self._history_call(self._put, copy.deepcopy(job), self._key, slot)
                self._slot[job["id"]] = slot

        await asyncio.shield(asyncio.ensure_future(write()))     # a stopped run still finishes writing

    async def _save_quietly(self, job: dict) -> None:
        try:
            await self._save(job)
        except PrivateHistoryError as exc:
            log.warning("Lekora: a private job's state isn't saved (%s)", exc.code)

    async def _save_or_say(self, job: dict) -> None:
        try:
            await self._save(job)
        except PrivateHistoryError as exc:
            raise PrivateJobError("UNAVAILABLE", exc.reason) from None

    # ---- the rest -------------------------------------------------------------------------------

    def _need_loaded(self) -> None:
        if self._key is None:
            raise PrivateJobError("PRIVATE_LOCKED", "Open Private first.")

    def _need(self, job_id: str) -> dict:
        self._need_loaded()
        job = self._jobs.get(job_id) if isinstance(job_id, str) else None
        if job is None:
            raise PrivateJobError("UNKNOWN_JOB", "That job isn't here any more.")
        return job

    async def _delete_where(self, field: str, value: str) -> int:
        if self._key is None:
            return 0
        gone = 0
        for job_id in [i for i, j in self._jobs.items() if j[field] == value]:
            gone += await self.delete(job_id)
        return gone

    async def _cancel(self, job_id: str) -> None:
        """Ends this job's run, if there is one, and waits for it to have finished."""
        task = self._runs.get(job_id)
        if task is None:
            return
        self._stop_asked.add(job_id)
        if job_id not in self._claimed:
            task.cancel()
        elif (call := self._calls.get(job_id)) is not None and not call.done():
            call.cancel()
        await asyncio.wait([task])

    async def _drop(self) -> None:
        """Forgets everything in memory, cutting off runs without saving anything."""
        self._jobs, self._key = {}, None
        self._context.clear()
        for job_id in list(self._runs):
            await self._cancel(job_id)
        self._slot.clear()
        self._waited.clear()
        self._not_before.clear()
        self._unsaved.clear()

    def _view(self, job: dict) -> dict:
        """A job as unlocked phones see it: the shape of a cron job, plus its chat."""
        schedule = job["schedule"] or {"kind": "background", "display": "Now"}
        state = "paused" if not job["enabled"] else "scheduled" if job["next_run_at"] else "completed"
        return {
            "id": job["id"], "instance_id": job["instance_id"], "profile_id": job["profile_id"],
            "chat_id": job["chat_id"], "name": job["name"] or None, "prompt": job["prompt"],
            "schedule": {k: schedule[k] for k in ("kind", "display", "expr", "minutes", "run_at")
                         if schedule.get(k) is not None},
            "state": state, "enabled": job["enabled"], "running": job["id"] in self._claimed,
            "next_run_at": job["next_run_at"], "last_run_at": job["last_run_at"],
            "last_status": job["last_status"], "last_error": job["last_error"],
            "repeat": {"times": job["times"], "completed": job["runs"]},
        }

    def _changed(self, job: dict) -> None:
        if self._jobs.get(job["id"]) is job:
            self._tell("job.changed", self._view(job))

    def _tell(self, event: str, data: dict) -> None:
        if self._emit is None:
            return
        try:
            sent = self._emit(event, data)
            if inspect.isawaitable(sent):
                task = asyncio.ensure_future(sent)
                self._sending.add(task)
                task.add_done_callback(self._sending.discard)
        except Exception as exc:
            log.warning("Lekora: a private job's update wasn't sent: %s", type(exc).__name__)

    @staticmethod
    def _task(work: Any) -> asyncio.Task:
        # An empty context: nothing of the request (or agent) that happened to start it.
        return contextvars.Context().run(asyncio.create_task, work)
