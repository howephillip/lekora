"""What a private chat can do besides look things up: files of its own (private_files.py), a to-do list, reading
the agent's skills, and handing parts of a job to private helpers. Used by building ``ToolRoom`` where ``PrivateRoom`` would be; its history
must be able to keep what helpers find (``keep_helper``, or ``keep=``), or helpers aren't offered.

Hermes' own tools are offered only where this can say what they leave behind and how that is stopped. Anything
that can't be contained is not here:

- Commands and code (terminal, process_manage, execute_code), the browser and computer use can write anywhere
  on the computer and reach anything the agent can. Containing them would take a throwaway sandbox (a container
  with none of this computer's folders or keys in it, its output held in memory, deleted afterwards, and its
  network limited so nothing can be sent out). Lekora does not build one.
- Reading or changing the computer's files (read_file, search_files, write_file, patch) reaches the chat database
  and every other file, and private chats never look into other chats. Files made or added in a private project
  are kept in the sealed history instead, and have their own tools.
- Memory, past-chat search, writing skills, Hermes' schedules, the Board, sending messages, connected services,
  MCP servers and other add-ons' tools all keep what they are given.
- Making images, speech and video leaves the made file in Hermes' cache.

Phone calls (private_calls.py) are one more tool here: the agent can only put a card up for the user. It is
offered only in a room built with ``calling``, and never to a helper.

Helpers are not Hermes' delegation (that writes each helper's words to the chat database and to logs). Each is
another agent run sealed by the room itself, with the same memory and the tools above (minus helpers); what it
found goes into the private history. The model sees it as Hermes' ``delegate_task``, which is the one tool
every agent has whatever plugins it enables.
"""

from __future__ import annotations

import contextlib
import contextvars
import json
import os
import secrets
import threading
from concurrent.futures import ThreadPoolExecutor, wait
from typing import Any, Callable, ContextManager, Optional

from . import private_calls, private_files, private_room
from .private_room import PrivateRoom, PrivateTool, Seam, register_tool

__all__ = ["ToolRoom", "HELPER_ROLE", "SHAPE_SEAMS"]

HELPER_ROLE = "helper"          # how a helper's work is marked in the private history; never sent to the model
_MAX_AT_ONCE = 3
_MAX_PER_REPLY = 6
_MAX_RESULT = 20_000
# What a helper may have: by name, so a tool added to private chats later isn't a helper's until listed here.
_FOR_HELPERS = frozenset({"web_search", "web_extract", "todo_list", "skills_list", "skill_view"})
_PASS = private_room._PASS

_HELPER_NOTE = ("You are a helper doing one job for a private chat. You can't see that chat and nobody can answer "
                "questions while you work. Do the job and reply with what you found.")
_HELPERS_SCHEMA = {
    "name": "delegate_task",
    "description": ("Hand parts of the job to private helpers and wait for their answers. Each helper is a fresh "
                    "copy of you with your memory notes and the same look-up and skill tools. It sees nothing of "
                    f"this chat, so give it everything it needs. Up to {_MAX_AT_ONCE} run at once. What they do "
                    "stays inside this private chat."),
    "parameters": {"type": "object", "required": ["tasks"], "properties": {"tasks": {
        "type": "array", "maxItems": _MAX_AT_ONCE, "items": {
            "type": "object", "required": ["goal"], "properties": {
                "goal": {"type": "string", "description": "What this helper should find out or work out."},
                "context": {"type": "string", "description": "Facts it needs."}}}}}},
}


class _Job:
    """The private reply being written, for the tools that run inside it."""

    def __init__(self, room: "ToolRoom", turn: Any, chat_id: str) -> None:
        self.room, self.turn, self.chat_id = room, turn, chat_id
        self.offered: dict = {}
        self.helpers = 0
        self.lock = threading.Lock()


_JOB: contextvars.ContextVar[Optional[_Job]] = contextvars.ContextVar("lekora_private_job", default=None)
# True only while the room lists the tools of the agent it is about to use.
_LISTING: contextvars.ContextVar[bool] = contextvars.ContextVar("lekora_private_listing", default=False)


# ---- the seams ---------------------------------------------------------------------------------------

def _definitions(args, kwargs):
    """Helpers are described to the model as they work here. Only the room's own listing is changed: Hermes
    keeps what it lists for itself and hands it to other chats."""
    if not _LISTING.get():
        return _PASS
    original = type(args[0]).get_definitions
    while hasattr(original, "__wrapped__"):
        original = original.__wrapped__
    return [{"type": "function", "function": dict(_HELPERS_SCHEMA)}
            if d["function"]["name"] == "delegate_task" else d for d in original(*args, **kwargs)]


def _no_hermes_helper(args, kwargs):
    raise RuntimeError("Hermes' own helpers keep records, so they don't run in a private chat.")


# The room lists the offered tools itself (private_room._set_tools), so whatever Hermes hid, cached or grouped
# with them doesn't matter. The one thing left to change is how helpers are described.
SHAPE_SEAMS = (Seam("tools.registry", "ToolRegistry", "get_definitions", ("tool_names",), _definitions),)
_SKILL_SEAMS = (
    Seam("tools.skill_usage", "", "bump_view", ("skill_name",), lambda a, k: None),
    Seam("tools.skill_usage", "", "bump_use", ("skill_name",), lambda a, k: None),
    Seam("agent.skill_preprocessing", "", "run_inline_shell", ("command",),
         lambda a, k: "(This part of the skill runs a command, which a private chat can't.)"),
    Seam("pm", "", "ensure", ("name",), lambda a, k: None),              # a skill's programs aren't installed
)
# Where Hermes keeps delegation: one module in older versions; newer ones split the tool from the code behind it.
_DELEGATE_MODULES = ("tools.delegate_tool", "tools.delegate_task_tool")
_HELPER_SEAMS = (
    # The agent loop looks this name up as it goes. So does the tool registry, which newer Hermes gives its own
    # copy of the name.
    *(Seam(module, "", "delegate_task", ("goal", "tasks", "parent_agent"), lambda a, k: _delegate(a, k),
           if_present=module.endswith("_task_tool")) for module in _DELEGATE_MODULES),
    # And if Hermes ever finds another way in, no helper of its own can be built from here.
    Seam("tools.delegate_tool", "", "_build_child_agent", ("goal", "parent_agent"), _no_hermes_helper),
)


def _blocker(toolset: str) -> Callable[[], Optional[str]]:
    def blocker() -> Optional[str]:
        job = _JOB.get()
        if job is None:
            return "this private chat was opened without tools"
        if toolset == "delegation" and job.room._keep is None:
            return "there's nowhere private to keep what helpers find"
        from gateway.run import _load_gateway_config
        agent = (_load_gateway_config() or {}).get("agent") or {}
        if toolset in (agent.get("disabled_toolsets") or []):
            return f"{toolset} is switched off for this agent"
        return None
    return blocker


register_tool(PrivateTool(
    "todo_list", "todo", "tools.todo_tool",
    traces="nothing on disk: the list lives in the agent doing this one reply",
    contained_by="the agent is thrown away with the reply", blocker=_blocker("todo")))

for _name in ("skills_list", "skill_view"):
    register_tool(PrivateTool(
        _name, "skills", "tools.skills_tool",
        traces="a use count with the time; a skill may run commands or install programs as it opens",
        contained_by="nothing is counted, run or installed", seams=_SKILL_SEAMS,
        blocker=_blocker("skills")))

register_tool(PrivateTool(
    "delegate_task", "delegation", _DELEGATE_MODULES,
    traces="Hermes' helpers write their words to the chat database, live logs and the parent chat",
    contained_by="replaced by helpers the room runs itself; Hermes' own can't be built", seams=SHAPE_SEAMS + _HELPER_SEAMS,
    blocker=_blocker("delegation")))

private_calls.add_to_room()         # offered only inside ``private_calls.calling`` (see ToolRoom)
private_files.add_to_room()         # offered only where the history has somewhere to keep files (see ToolRoom)


# ---- helpers ------------------------------------------------------------------------------------------

def _refusal(reason: str) -> str:
    return json.dumps({"error": reason})


def _delegate(args, kwargs) -> Any:
    """What Hermes' ``delegate_task`` does while private (outside, Hermes' own runs)."""
    job = _JOB.get()
    if job is None or "delegate_task" not in job.offered:
        return _refusal("Helpers aren't available here.")
    tasks = kwargs.get("tasks")
    if not tasks and kwargs.get("goal"):
        tasks = [{"goal": kwargs["goal"], "context": kwargs.get("context")}]
    jobs = [(str(t["goal"]), str(t.get("context") or "")) for t in tasks or [] if isinstance(t, dict) and t.get("goal")]
    if not jobs:
        return _refusal("Give each helper a goal. Helpers can't be listed or steered in a private chat.")
    if len(jobs) > _MAX_AT_ONCE:
        return _refusal(f"Up to {_MAX_AT_ONCE} helpers at once.")
    with job.lock:
        if job.helpers + len(jobs) > _MAX_PER_REPLY:
            return _refusal(f"A reply can use {_MAX_PER_REPLY} helpers, and that would be more.")
        job.helpers += len(jobs)
    return json.dumps({"results": _run(job, jobs)}, ensure_ascii=False)


def _run(job: _Job, jobs: list) -> list[dict]:
    from tools.interrupt import is_interrupted
    offered = {name: tool for name, tool in job.offered.items() if name in _FOR_HELPERS}
    notes = private_room._quietly(job.room._notes)
    turns = [private_room._Turn() for _ in jobs]
    session = os.environ.get("HERMES_SESSION_ID")

    def one(turn: Any, goal: str, context: str) -> dict:
        _JOB.set(None)                  # this copy of the context only: a helper has no helpers
        done = {"goal": goal, "status": "failed", "result": ""}
        try:
            recalled = private_room._quietly(lambda: job.room._recall(goal))
            text = "\n\n".join(p for p in (_HELPER_NOTE, f"Job: {goal}", context and f"What you need: {context}") if p)
            streamed: list = []
            answer, failure = job.room._ask(turn, f"{job.chat_id}\0helper\0{secrets.token_hex(8)}", text, [], [],
                                            notes, recalled, offered, 0.45, streamed, lambda piece: None)
            if turn.stopped:
                done.update(status="stopped", result="".join(streamed).strip()[:_MAX_RESULT])
            elif failure:
                done["result"] = "The AI model didn't answer."     # the real text may quote the chat
            else:
                done.update(status="done", result=(answer or "".join(streamed).strip())[:_MAX_RESULT])
        except private_room.PrivateRoomError as exc:
            done["result"] = exc.reason
        except Exception as exc:
            done["result"] = f"The helper couldn't run ({private_room._where(exc)})."
        return done

    try:
        with ThreadPoolExecutor(len(jobs), thread_name_prefix="lekora-private-helper") as pool:
            futures = [pool.submit(contextvars.copy_context().run, one, turn, *wanted)
                       for turn, wanted in zip(turns, jobs)]
            pending = set(futures)
            while pending:
                _, pending = wait(pending, timeout=0.2)
                if pending and (job.turn.stopped or is_interrupted()):
                    for turn in turns:
                        turn.stopped = True
                        turn.interrupt()
    finally:
        if session is None:                     # helpers finishing out of order can leave one of theirs here
            os.environ.pop("HERMES_SESSION_ID", None)
        else:
            os.environ["HERMES_SESSION_ID"] = session
    results = [f.result() for f in futures]
    for result in results:
        try:
            job.room._keep(job.chat_id, dict(result))
        except Exception:
            result["not_saved"] = "This couldn't be saved to the private history."
    return results


# ---- the room with tools ------------------------------------------------------------------------------

class ToolRoom(PrivateRoom):
    """A ``PrivateRoom`` whose agent also has a to-do list, its skills (to read), private helpers and, with
    ``calling``, a way to ask for a phone call.

    ``keep(chat_id, {"goal", "status", "result"})``, or else ``history.keep_helper`` with the same arguments,
    stores what a helper found in the private history (under ``HELPER_ROLE``, which the room never sends back to
    the model). It runs in the agent's profile and the private context. Without either, there are no helpers.

    ``calling(chat_id, profile_id)``: a context manager each reply runs inside, which connects the call tool to
    this chat (``PrivateActions.calling``, or ``private_calls.calling`` with its ``PrivateCalls`` filled in).
    Without it, the call tool isn't offered.

    ``history.files(chat_id) -> private_files.Shelf``, if it has one: the reply can then make, change and read
    private files."""

    def __init__(self, *args: Any, keep: Optional[Callable[[str, dict], None]] = None,
                 calling: Optional[Callable[[str, str], ContextManager]] = None, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self._keep = keep or getattr(self._history, "keep_helper", None)
        self._calling = calling

    async def reply(self, chat_id: str, *args: Any, **kwargs: Any) -> str:
        connected = self._calling(chat_id, self.profile_name) if self._calling else contextlib.nullcontext()
        with connected:
            return await super().reply(chat_id, *args, **kwargs)

    def _turn(self, turn: Any, chat_id: str, *args: Any) -> str:
        token = _JOB.set(_Job(self, turn, chat_id))
        try:
            files = getattr(self._history, "files", None)
            with private_files.shelving(files(chat_id) if files else None):
                return super()._turn(turn, chat_id, *args)
        finally:
            _JOB.reset(token)

    def _ask(self, turn: Any, chat_id: str, text: str, files: list, past: list, notes: str, recalled: str,
             offered: dict, *args: Any) -> tuple[str, str]:
        if (job := _JOB.get()) is not None:
            job.offered = offered
        return super()._ask(turn, chat_id, text, files, past, notes, recalled, offered, *args)

    def _give_tools(self, agent: Any, offered: dict) -> None:
        token = _LISTING.set(True)
        try:
            super()._give_tools(agent, offered)
        finally:
            _LISTING.reset(token)
