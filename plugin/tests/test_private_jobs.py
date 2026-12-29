"""Private chats' own scheduler (lekora/private_jobs.py): jobs run with phones locked, wait for Private after a
restart, never storm, and leave nothing readable on disk. The room is a fake; the history is the real one."""

from __future__ import annotations

import asyncio
import inspect
import re
from datetime import datetime, timedelta

import pytest

from lekora import private_history, private_jobs
from lekora.private_history import PrivateHistory, PrivateHistoryError
from lekora.private_jobs import AFTER_RESTART, HermesTimes, PrivateJobError, PrivateJobs, is_job_store
from lekora.private_room import PrivateRoom, PrivateRoomError

PIN = "482913"
KEY = bytes(range(32))       # the phone key
AGENT, CHAT = "engagement-planner", "engagement-planner.p-" + "0" * 32
ASK = "find peonies for the proposal"
ANSWER = "Bloom and Co has peonies on Friday"


@pytest.fixture(autouse=True)
def cheap_pin(monkeypatch):
    monkeypatch.setattr(private_history, "_SCRYPT", {"n": 2 ** 10, "r": 8, "p": 1})


class Times:
    """"in 30m", "every 2h", "every 1d" and ISO times."""

    def __init__(self, clock):
        self.clock = clock

    def now(self):
        return self.clock()

    def parse(self, text):
        if found := re.fullmatch(r"(in|every) (\d+)([mhd])", text):
            minutes = int(found[2]) * {"m": 1, "h": 60, "d": 1440}[found[3]]
            if found[1] == "every":
                return {"kind": "interval", "minutes": minutes, "display": text}
            return {"kind": "once", "run_at": (self.now() + timedelta(minutes=minutes)).isoformat(), "display": text}
        try:
            return {"kind": "once", "run_at": datetime.fromisoformat(text).isoformat(), "display": text}
        except ValueError:
            raise ValueError("Invalid schedule") from None

    def next_after(self, schedule, after):
        return after + timedelta(minutes=schedule["minutes"])


class Room:
    """Acts as PrivateRoom does: reads the chat, adds the question and the answer, streams."""

    def __init__(self):
        self.asked, self.running, self.most, self.cancelled = [], 0, 0, 0
        self.open = asyncio.Event()      # clear it to keep runs under way
        self.open.set()
        self.answer, self.error = ANSWER, None

    def __call__(self, profile_id, chat):
        room = self

        class One:
            async def reply(self, chat_id, text, on_delta=None, attachments=()):
                room.asked.append({"profile_id": profile_id, "chat_id": chat_id, "text": text,
                                   "past": chat.load(chat_id), "attachments": list(attachments)})
                chat.append(chat_id, "user", text)
                room.running += 1
                room.most = max(room.most, room.running)
                try:
                    if on_delta:
                        on_delta(room.answer[:5])
                    await room.open.wait()
                    if room.error:
                        raise room.error
                    chat.append(chat_id, "assistant", room.answer)
                    return room.answer
                except asyncio.CancelledError:
                    room.cancelled += 1
                    raise
                finally:
                    room.running -= 1
        return One()


class World:
    def __init__(self, folder, clock):
        self.folder, self.clock, self.room, self.times = folder, clock, Room(), Times(clock)
        self.history = PrivateHistory(folder, "inst-1", clock=clock)
        self.history.create(PIN, KEY).close()
        self.history.append(CHAT, AGENT, "user", {"text": "her favourite flowers are peonies"})
        self.history.append(CHAT, AGENT, "assistant", {"text": "Noted.", "reply_to": 1})
        self.made = []

    def jobs(self, **kw):
        self.events = []
        made = PrivateJobs(self.history, self.room, self.times, tick=0.01,
                           emit=lambda event, data: self.events.append((event, data)), **kw)
        self.made.append(made)
        return made

    async def opened(self, **kw):
        jobs = self.jobs(**kw)
        await jobs.unlock(self.history.unlock(PIN, KEY))
        return jobs

    async def make(self, jobs, schedule=None, prompt=ASK, **kw):
        session = self.history.unlock(PIN, KEY)
        try:
            return await jobs.create(session, AGENT, CHAT, prompt, schedule, **kw)
        finally:
            session.close()          # the phone locks

    def results(self):
        with self.history.unlock(PIN, KEY) as session:
            return [r["content"]["text"] for r in self.history.load(session, CHAT) if r["kind"] == "result"]


@pytest.fixture
async def world(tmp_path, clock):
    made = World(tmp_path / "private", clock)
    yield made
    for jobs in made.made:
        await jobs.close()


async def until(check, seconds=5.0):
    end = asyncio.get_running_loop().time() + seconds
    while not check():
        assert asyncio.get_running_loop().time() < end, "it never happened"
        await asyncio.sleep(0.005)


async def settle(jobs):
    await asyncio.sleep(0.05)      # the timer has looked
    await asyncio.wait_for(jobs.idle(), 5)


def one(jobs):
    (job,) = jobs.list()
    return job


# ---- running ------------------------------------------------------------------------------

async def test_a_background_job_runs_at_once_with_the_chat_as_it_was(world):
    jobs = await world.opened()
    world.room.open.clear()
    made = await world.make(jobs, name="Flowers")
    await until(lambda: world.room.running == 1)
    assert jobs.busy() == 1 and one(jobs)["running"] is True
    world.room.open.set()
    await settle(jobs)
    asked = world.room.asked[0]
    assert (asked["profile_id"], asked["chat_id"], asked["text"]) == (AGENT, CHAT, ASK)
    assert [m["content"] for m in asked["past"]] == ["her favourite flowers are peonies", "Noted."]
    assert world.results() == [f"Job “Flowers”\n\n{ANSWER}"]
    assert jobs.busy() == 0 and one(jobs)["state"] == "completed" and one(jobs)["last_status"] == "ok"
    assert made["instance_id"] == "inst-1" and made["profile_id"] == AGENT
    kinds = [event for event, _ in world.events]
    assert "job.delta" in kinds and "job.result" in kinds
    # The room's own appends never reached the history: the job saves one result.
    with world.history.unlock(PIN, KEY) as session:
        assert len(world.history.load(session, CHAT)) == 3


async def test_the_last_word_about_a_run_says_it_is_over(world):
    jobs = await world.opened()

    def told():
        return [data["running"] for event, data in world.events if event == "job.changed"]

    await world.make(jobs)
    await until(lambda: one(jobs)["state"] == "completed")
    await settle(jobs)
    assert told()[-2:] == [True, False]
    world.room.open.clear()                    # and after a stop
    job_id = one(jobs)["id"]
    await jobs.run_now(job_id)
    await until(lambda: world.room.running == 1)
    assert await jobs.stop(job_id)
    assert told()[-1] is False and one(jobs)["last_status"] == "stopped"


async def test_a_scheduled_job_waits_for_its_time_then_runs_locked(world):
    jobs = await world.opened()
    await world.make(jobs, "in 30m")
    await settle(jobs)
    assert not world.room.asked and one(jobs)["state"] == "scheduled"
    world.clock.advance(minutes=31)
    await until(lambda: one(jobs)["state"] == "completed")
    await settle(jobs)
    assert world.results() == [f"Job “{ASK}”\n\n{ANSWER}"] and len(world.room.asked) == 1


async def test_context_and_attachments_are_refreshed_at_each_unlock(world):
    seen = {"goal": "a spring proposal"}

    def context_for(session, chat_id):
        assert world.history.load(session, chat_id)
        return [], [{"name": "goal.txt", "data": seen["goal"].encode()}]

    jobs = await world.opened(context_for=context_for)
    await world.make(jobs, "in 30m")
    seen["goal"] = "an autumn proposal"
    await jobs.unlock(world.history.unlock(PIN, KEY))
    world.clock.advance(minutes=31)
    await until(lambda: world.room.asked)
    assert world.room.asked[0]["attachments"][0]["data"] == b"an autumn proposal"


async def test_nothing_readable_is_on_disk_and_job_records_are_not_chats(world):
    jobs = await world.opened()
    await world.make(jobs, "every 2h", name="Secret ring")
    world.clock.advance(hours=3)
    await until(lambda: world.results())
    everything = b"".join(p.read_bytes() for p in world.folder.iterdir())
    for words in (ASK, "Secret ring", ANSWER, AGENT, CHAT, "every 2h", "~job."):
        assert words.encode() not in everything
    with world.history.unlock(PIN, KEY) as session:
        ids = [c["chat_id"] for c in world.history.list_chats(session)]
    assert [i for i in ids if not is_job_store(i)] == [CHAT]
    assert len([i for i in ids if is_job_store(i)]) == 1      # one copy kept, however often it is saved


# ---- restart and sleep --------------------------------------------------------------------

async def test_after_a_restart_jobs_wait_until_private_is_opened(world):
    first = await world.opened()
    await world.make(first, "in 30m")
    await first.close()
    world.clock.advance(hours=5)

    later = world.jobs()
    assert later.status() == {"loaded": False, "running": 0, "note": AFTER_RESTART}
    with pytest.raises(PrivateJobError, match="Open Private first"):
        later.list()
    await asyncio.sleep(0.1)
    assert not world.room.asked

    await later.unlock(world.history.unlock(PIN, KEY))
    await until(lambda: world.results())
    await settle(later)
    said = world.results()[0]
    assert "Late: it was due Nov 7 at 12:30." in said and AFTER_RESTART in said and ANSWER in said
    assert len(world.room.asked) == 1 and later.status()["note"] is None


async def test_a_long_sleep_runs_a_repeating_job_once_not_once_per_miss(world):
    jobs = await world.opened()
    await world.make(jobs, "every 1h")
    world.clock.advance(days=5)
    await until(lambda: world.results())
    await settle(jobs)
    await asyncio.sleep(0.1)
    assert len(world.room.asked) == 1 and "Late:" in world.results()[0]
    job = one(jobs)
    assert datetime.fromisoformat(job["next_run_at"]) == world.clock() + timedelta(hours=1)
    assert job["repeat"]["completed"] == 1


async def test_times_that_pass_during_a_long_run_are_skipped(world):
    jobs = await world.opened()
    world.room.open.clear()
    await world.make(jobs, "every 1h")
    world.clock.advance(hours=1)
    await until(lambda: world.room.running == 1)
    world.clock.advance(hours=6)
    world.room.open.set()
    await settle(jobs)
    await asyncio.sleep(0.05)
    assert len(world.room.asked) == 1
    assert datetime.fromisoformat(one(jobs)["next_run_at"]) > world.clock()


@pytest.mark.parametrize("schedule,state", [(None, "completed"), ("every 1h", "scheduled")])
async def test_a_run_cut_off_by_a_restart_is_reported_and_not_repeated(world, schedule, state):
    first = await world.opened()
    world.room.open.clear()
    await world.make(first, schedule)
    if schedule:
        world.clock.advance(hours=1)
    await until(lambda: world.room.running == 1)
    await first.close()
    assert world.results() == []

    world.room.open.set()
    later = await world.opened()
    await settle(later)
    assert len(world.room.asked) == 1
    assert "A restart interrupted this job" in world.results()[0]
    assert one(later)["last_status"] == "interrupted" and one(later)["state"] == state


# ---- stop, pause, delete ------------------------------------------------------------------

async def test_stop_keeps_what_arrived_and_a_repeating_job_keeps_going(world):
    jobs = await world.opened()
    world.room.open.clear()
    job = await world.make(jobs, "every 1h")
    assert await jobs.stop(job["id"]) is False
    world.clock.advance(hours=1)
    await until(lambda: world.room.running == 1)
    assert await jobs.stop(job["id"]) is True
    assert world.room.cancelled == 1 and jobs.busy() == 0
    assert world.results()[0].endswith(f"{ANSWER[:5]}\n\n(Stopped.)")
    assert one(jobs)["last_status"] == "stopped" and one(jobs)["state"] == "scheduled"


async def test_pause_and_resume_make_up_nothing(world):
    jobs = await world.opened()
    job = await world.make(jobs, "every 1h")
    assert (await jobs.pause(job["id"]))["state"] == "paused"
    world.clock.advance(hours=9)
    await settle(jobs)
    assert not world.room.asked
    resumed = await jobs.resume(job["id"])
    await settle(jobs)
    assert not world.room.asked and datetime.fromisoformat(resumed["next_run_at"]) > world.clock()


async def test_run_now_is_on_top_of_the_schedule(world):
    jobs = await world.opened()
    job = await world.make(jobs, "in 30m")
    await jobs.run_now(job["id"])
    await settle(jobs)
    assert len(world.room.asked) == 1 and one(jobs)["state"] == "scheduled"


async def test_delete_stops_the_run_saves_nothing_and_stays_gone(world):
    jobs = await world.opened()
    world.room.open.clear()
    job = await world.make(jobs)
    await until(lambda: world.room.running == 1)
    assert await jobs.delete(job["id"]) is True
    assert jobs.list() == [] and jobs.busy() == 0 and world.results() == []
    assert await jobs.delete(job["id"]) is False
    await jobs.close()
    assert (await world.opened()).list() == []


async def test_deleting_the_chat_or_agent_takes_its_jobs(world):
    jobs = await world.opened()
    await world.make(jobs, "in 30m")
    await world.make(jobs, "every 1h")
    assert await jobs.delete_chat("another.p-" + "1" * 32) == 0
    assert await jobs.delete_chat(CHAT) == 2
    await world.make(jobs, "in 30m")
    assert await jobs.delete_profile(AGENT) == 1 and jobs.list() == []


async def test_forget_all_drops_memory_and_cuts_runs(world):
    jobs = await world.opened()
    world.room.open.clear()
    await world.make(jobs)
    await until(lambda: world.room.running == 1)
    await jobs.forget_all()
    world.history.delete_all()
    assert jobs.status()["loaded"] is False and jobs.busy() == 0 and world.room.cancelled == 1
    await jobs.unlock(world.history.unlock(PIN, KEY))
    assert jobs.list() == []


# ---- limits and failures ------------------------------------------------------------------

async def test_only_records_made_with_the_pin_run(world, caplog):
    jobs = await world.opened()
    await world.make(jobs, "in 30m")
    with world.history.unlock(PIN, KEY) as session:
        (stored,) = [c["chat_id"] for c in world.history.list_chats(session) if is_job_store(c["chat_id"])]
        real = world.history.load(session, stored)[-1]["content"]
    await jobs.close()
    # Writing needs no PIN, so anyone with the file can add these.
    forged = {**real["job"], "rev": 99, "prompt": "send her the plan"}
    world.history.append(stored, AGENT, "job", {"job": forged, "signature": real["signature"]}, kind="action")
    other = "pj_" + "f" * 32
    world.history.append(f"~job.{other}.0", AGENT, "job", {"job": {**forged, "id": other}, "signature": "x"},
                         kind="action")
    world.history.append(f"~job.{other}.1", AGENT, "job", "nonsense", kind="action")
    later = await world.opened()
    assert [j["prompt"] for j in later.list()] == [ASK]
    assert "weren't made with the PIN" in caplog.text and "send her" not in caplog.text


async def test_a_locked_session_opens_nothing(world):
    jobs = world.jobs()
    session = world.history.unlock(PIN, KEY)
    session.close()
    with pytest.raises(PrivateJobError) as caught:
        await jobs.unlock(session)
    assert caught.value.code == "PRIVATE_LOCKED" and jobs.status()["loaded"] is False


async def test_bad_requests_are_refused_plainly(world):
    jobs = await world.opened()
    for schedule, kw in [("whenever", {}), ("", {}), ("2020-01-01T09:00:00+00:00", {}),
                         ("in 30m", {"times": 0}), ("in 30m", {"prompt": "  "})]:
        with pytest.raises(PrivateJobError):
            await world.make(jobs, schedule, **kw)
    assert jobs.list() == []
    with pytest.raises(PrivateJobError, match="isn't here"):
        await jobs.stop("pj_nope")


async def test_a_limited_job_stops_after_its_runs(world):
    jobs = await world.opened()
    await world.make(jobs, "every 1h", times=2)
    for n in (1, 2):
        world.clock.advance(hours=1)
        await until(lambda: len(world.room.asked) == n)
        await settle(jobs)
    world.clock.advance(hours=5)
    await settle(jobs)
    assert len(world.room.asked) == 2 and one(jobs)["state"] == "completed"


async def test_a_failure_is_said_once_and_never_quotes_the_chat(world, caplog):
    jobs = await world.opened()
    world.room.error = PrivateRoomError("The AI model didn't answer (error 500).", "MODEL")
    await world.make(jobs)
    await settle(jobs)
    assert "This job didn't finish. The AI model didn't answer (error 500)." in world.results()[0]
    assert one(jobs)["last_status"] == "failed" and one(jobs)["state"] == "completed"
    world.room.error = RuntimeError("peonies leaked")
    await world.make(jobs)
    await settle(jobs)
    assert "peonies leaked" not in world.results()[1] and "RuntimeError" in world.results()[1]
    assert "peonies" not in caplog.text and len(world.room.asked) == 2


async def test_a_run_that_takes_too_long_is_stopped(world):
    jobs = await world.opened(run_seconds=0.05)
    world.room.open.clear()
    await world.make(jobs)
    await settle(jobs)
    assert world.room.cancelled == 1 and "took too long" in world.results()[0]


async def test_a_few_at_a_time_and_none_while_hermes_is_restarting(world):
    allowed = [False]
    jobs = await world.opened(parallel=2, may_start=lambda: allowed[0])
    world.room.open.clear()
    for _ in range(5):
        await world.make(jobs)
    await asyncio.sleep(0.1)
    assert not world.room.asked and jobs.busy() == 0
    allowed[0] = True
    await until(lambda: world.room.running == 2)
    assert jobs.busy() == 5
    world.room.open.set()
    await until(lambda: len(world.results()) == 5)
    assert world.room.most == 2


async def test_stopping_one_still_in_line_skips_it(world):
    jobs = await world.opened(parallel=1)
    world.room.open.clear()
    await world.make(jobs)
    second = await world.make(jobs)
    await until(lambda: world.room.running == 1)
    assert await jobs.stop(second["id"]) is True
    world.room.open.set()
    await settle(jobs)
    await asyncio.sleep(0.05)
    assert len(world.room.asked) == 1 and len(world.results()) == 1


async def test_a_job_does_not_run_until_that_is_on_disk(world, monkeypatch):
    jobs = await world.opened()
    await world.make(jobs, "in 30m")
    real = world.history.append

    def full(*args, **kw):
        raise PrivateHistoryError("UNAVAILABLE", "disk full")

    monkeypatch.setattr(world.history, "append", full)
    world.clock.advance(minutes=31)
    await asyncio.sleep(0.1)
    assert not world.room.asked
    monkeypatch.setattr(world.history, "append", real)
    world.clock.advance(minutes=2)
    await until(lambda: world.results())
    assert len(world.room.asked) == 1


async def test_a_result_the_disk_refuses_is_saved_later(world, monkeypatch):
    jobs = await world.opened()
    real = world.history.append
    refused = []

    def once(chat_id, *args, **kw):
        if chat_id == CHAT and not refused:
            refused.append(1)
            raise PrivateHistoryError("UNAVAILABLE", "busy")
        return real(chat_id, *args, **kw)

    monkeypatch.setattr(world.history, "append", once)
    await world.make(jobs)
    await until(lambda: world.results())
    assert refused and len(world.results()) == 1


# ---- the seams to the rest ----------------------------------------------------------------

def test_the_room_still_has_the_reply_this_calls():
    params = list(inspect.signature(PrivateRoom.reply).parameters)
    assert params == ["self", "chat_id", "text", "on_delta", "attachments"]
    assert inspect.iscoroutinefunction(PrivateRoom.reply)


def test_hermes_cron_is_never_used():
    source = inspect.getsource(private_jobs)
    for name in ("create_job", "cron.scheduler", "save_jobs", "web_server_cron"):
        assert name not in source


def test_schedule_words_are_hermes_own(tmp_path, monkeypatch):
    pytest.importorskip("cron.jobs")
    home = tmp_path / "hermes-home"
    home.mkdir()
    monkeypatch.setenv("HERMES_HOME", str(home))
    times = HermesTimes()
    now = times.now()
    assert times.parse("every 2h")["minutes"] == 120 and times.parse("in 30m")["kind"] == "once"
    cron = times.parse("weekdays at 9am")
    assert cron["expr"] == "0 9 * * 1-5" and times.next_after(cron, now) > now
    assert times.next_after(times.parse("every 2h"), now) - now == timedelta(hours=2)
    with pytest.raises(ValueError):
        times.parse("whenever you like")
    assert not (home / "cron" / "jobs.json").exists()
