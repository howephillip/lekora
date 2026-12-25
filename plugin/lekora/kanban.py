"""The board (spec: docs/kanban.md): Hermes' own kanban board, read and changed from the phone.

Boards are Hermes' (``~/.hermes/kanban.db`` and ``kanban/boards/<slug>/``), shared by every
agent. Everything goes through Hermes' own kanban code (``hermes_cli.kanban_db``), and status
moves through the very handlers Hermes' dashboard uses, so the dispatcher, its rules and the
task history stay right. Lekora keeps nothing about the board itself.
"""

from __future__ import annotations

import asyncio
import base64
import json
import importlib
import logging
import mimetypes
import re
import time
from contextlib import closing
from dataclasses import asdict
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Awaitable, Callable, Iterable, Optional

from .once import Once

log = logging.getLogger(__name__)

DONE_SHOWN = 100        # newest done (and archived) tasks sent with a board
EVENTS_SHOWN = 100
SUMMARY_CHARS = 200
TITLE_CHARS = 300
BODY_CHARS = 20_000
COMMENT_CHARS = 10_000
NEEDS_CHARS = 1_200
SEARCH_LIMIT = 60
LOG_BYTES = 60_000
FILE_CHUNK_BYTES = 384 * 1024
ADDS = ("kanban.create", "kanban.comment", "kanban.answer", "kanban.attach")  # may carry a request_id
QUIET_EVENTS = ("heartbeat",)   # a worker saying it's alive isn't a change
# Hermes' own bookkeeping, left out of the history people read.
INNER_EVENTS = QUIET_EVENTS + ("owner_admitted", "worker_bound", "worker_result", "respawn_guarded",
                               "skipped_nonspawnable")
STOPPED = "Stopped from Lekora"
EFFORTS = ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")
UNSET = object()                # "this field wasn't sent" (None clears it)


class KanbanError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code = code
        self.reason = reason


def _clip(text: Any, limit: int) -> Optional[str]:
    if not isinstance(text, str) or not text.strip():
        return None
    text = text.strip()
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


# The names the app's list uses (docs/kanban.md, "Words").
STATUS_NAMES = {"triage": "“To Sort Out”", "blocked": "“Waiting for Your Answer”", "review": "“To Review”"}


def describe_event(kind: str, payload: Optional[dict]) -> str:
    """A task's history line, in plain words."""
    p = payload if isinstance(payload, dict) else {}
    who = p.get("assignee") or p.get("profile") or p.get("author")
    reason = _clip(p.get("reason") or p.get("block_reason") or p.get("error"), 120)
    words = {
        "created": "Created",
        "edited": "Edited",
        "commented": f"Comment from {p['author']}" if p.get("author") else "Comment",
        "assigned": f"Assigned to {who}" if who else "Unassigned",
        "claimed": f"Picked up by {who}" if who else "Picked up",
        "spawned": "Worker started",
        "completed": "Done",
        "blocked": "Waiting for your answer" + (f": {reason}" if reason else ""),
        "unblocked": "No longer waiting",
        "scheduled": "Scheduled",
        "promoted": "Ready",
        "promoted_manual": "Moved to Ready",
        "archived": "Archived",
        "linked": "Now waits on another task",
        "unlinked": "No longer waits on a task",
        "review_requested": "Review requested",
        "review_reopened": "Sent back from review",
        "changes_requested": "Changes requested",
        "reclaimed": "Stopped" + (f": {reason}" if reason else ""),
        "crashed": "Worker crashed" + (f": {reason}" if reason else ""),
        "timed_out": "Timed out",
        "gave_up": "Gave up" + (f": {reason}" if reason else ""),
        "reprioritized": "Priority changed",
        "attached": "File added" + (f": {_clip(p.get('filename'), 80)}" if p.get("filename") else ""),
        "attachment_removed": "File removed" + (f": {_clip(p.get('filename'), 80)}" if p.get("filename") else ""),
        "specified": "Written up",
        "decomposed": "Split into tasks",
        "model_override_set": f"Model set to {p['model']}" if p.get("model") else "Back to the agent's model",
        "reasoning_effort_set": "Thinking changed",
        "dependency_wait": "Waiting on another task",
        "block_loop_detected": "Kept getting stuck; needs a look" + (f": {reason}" if reason else ""),
        "protocol_violation": "The worker stopped without reporting back",
    }
    if kind == "status" and p.get("status"):
        status = str(p["status"])
        return f"Moved to {STATUS_NAMES.get(status) or status.capitalize()}"
    return words.get(kind) or kind.replace("_", " ").capitalize()


class HermesBoards:
    """Hermes' kanban code, as the plugin uses it. Every method blocks (run it in a thread)."""

    def __init__(self) -> None:
        self.kb = importlib.import_module("hermes_cli.kanban_db")
        try:
            self._connect = importlib.import_module("hermes_cli.kanban_db_connect").connect
        except ImportError:  # older Hermes: one module
            self._connect = self.kb.connect
        self._dashboard: Any = None

    # ---- boards ---------------------------------------------------------------------

    def resolve(self, board: Any) -> str:
        if board is None or board == "":
            return str(self.kb.get_current_board())
        if not isinstance(board, str):
            raise KanbanError("UNKNOWN_BOARD", "There's no such board")
        try:
            slug = self.kb._normalize_board_slug(board) or self.kb.DEFAULT_BOARD
        except (ValueError, AttributeError):
            slug = board
        if slug != self.kb.DEFAULT_BOARD:
            if not self.kb.board_exists(slug) or self.kb.read_board_metadata(slug).get("archived"):
                raise KanbanError("UNKNOWN_BOARD", "There's no such board")
        return slug

    def boards(self) -> list[dict]:
        current = str(self.kb.get_current_board())
        out = []
        for meta in self.kb.list_boards(include_archived=False):
            slug = meta.get("slug")
            if slug:
                out.append({"slug": slug, "name": meta.get("name") or slug,
                            "icon": meta.get("icon") or None, "color": meta.get("color") or None,
                            "description": meta.get("description") or None, "current": slug == current,
                            "open": self._open_count(slug)})
        return out

    def _open_count(self, slug: str) -> Optional[int]:
        try:
            return sum(n for status, n in self.counts(slug).items() if status not in ("done", "archived"))
        except Exception:
            log.debug("Lekora: couldn't count board %s", slug, exc_info=True)
            return None

    def counts(self, board: str) -> dict[str, int]:
        """Every task by status (the board itself sends only the newest finished ones)."""
        with self._conn(board) as conn:
            return {r[0]: r[1] for r in conn.execute("SELECT status, COUNT(*) FROM tasks GROUP BY status")}

    def create_board(self, name: str, description: Optional[str], icon: Optional[str], color: Optional[str]) -> str:
        slug = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")[:48] or f"board-{int(time.time())}"
        taken = {m.get("slug") for m in self.kb.list_boards(include_archived=True)}
        base, n = slug, 2
        while slug in taken:
            slug, n = f"{base}-{n}", n + 1
        try:
            meta = self.kb.create_board(slug, name=name, description=description, icon=icon, color=color)
        except ValueError as exc:
            raise KanbanError("INVALID_BOARD", str(exc))
        return str(meta.get("slug") or slug)

    def edit_board(self, slug: str, fields: dict) -> None:
        self.kb.write_board_metadata(slug, **fields)

    def archive_board(self, slug: str) -> None:
        with self._conn(slug) as conn:
            if conn.execute("SELECT 1 FROM tasks WHERE status = 'running' LIMIT 1").fetchone():
                raise KanbanError("INVALID_BOARD", "A task on it is running. Stop it first.")
        try:
            self.kb.remove_board(slug, archive=True)
        except ValueError as exc:
            raise KanbanError("INVALID_BOARD", str(exc))

    def use_board(self, slug: str) -> None:
        self.kb.set_current_board(slug)

    def workflow(self) -> tuple[list[dict], dict[str, list[str]]]:
        from hermes_cli.kanban_workflow import ARCHIVED, DEFAULT_WORKFLOW
        columns = [{"key": c.key, "label": c.label} for c in DEFAULT_WORKFLOW]
        moves = {src: sorted(dsts) for src, dsts in DEFAULT_WORKFLOW.manual.items()}
        for key in DEFAULT_WORKFLOW.keys():
            moves.setdefault(key, [])
            if ARCHIVED not in moves[key]:
                moves[key].append(ARCHIVED)  # archiving is always allowed
        return columns, moves

    def _conn(self, board: str):
        try:
            self.kb.init_db(board=board)  # idempotent; a fresh install has no file yet
        except Exception:
            log.debug("Lekora: kanban init_db failed", exc_info=True)
        return closing(self._connect(board=board))

    # ---- reading --------------------------------------------------------------------

    def _cards(self, conn, tasks: list) -> list[dict]:
        ids = [t.id for t in tasks]
        if not ids:
            return []
        summaries = self.kb.latest_summaries(conn, ids)
        started = self.kb.current_run_started_ats(conn, ids) if hasattr(self.kb, "current_run_started_ats") else {}
        waits: dict[str, tuple[int, int]] = {}
        for row in conn.execute(
                "SELECT l.child_id, SUM(p.status NOT IN ('done', 'archived')), COUNT(*) "
                "FROM task_links l JOIN tasks p ON p.id = l.parent_id GROUP BY l.child_id"):
            waits[row[0]] = (int(row[1] or 0), int(row[2] or 0))
        comments = self._count(conn, "task_comments")
        files = self._count(conn, "task_attachments")
        needs = self._needs(conn, [t for t in tasks if t.status == "blocked"], summaries)
        out = []
        for t in tasks:
            open_, all_ = waits.get(t.id, (0, 0))
            card = self._card(t, summaries.get(t.id), started.get(t.id), open_, comments.get(t.id, 0))
            card.update({"attachments": files.get(t.id, 0), "needs": needs.get(t.id),
                         "steps": {"done": all_ - open_, "total": all_} if all_ else None})
            out.append(card)
        return out

    @staticmethod
    def _count(conn, table: str) -> dict[str, int]:
        try:
            return {r[0]: r[1] for r in conn.execute(f"SELECT task_id, COUNT(*) FROM {table} GROUP BY task_id")}
        except Exception:  # an older board without that table
            return {}

    @staticmethod
    def _needs(conn, blocked: list, summaries: dict) -> dict[str, Optional[str]]:
        """What each blocked task waits on a person for, in the words of whoever blocked it."""
        out: dict[str, Optional[str]] = {}
        for t in blocked:
            row = conn.execute(
                "SELECT payload FROM task_events WHERE task_id = ? AND kind IN ('blocked', 'gave_up', "
                "'block_loop_detected') ORDER BY id DESC LIMIT 1", (t.id,)).fetchone()
            try:
                payload = json.loads(row[0]) if row and row[0] else {}
            except (TypeError, ValueError):
                payload = {}
            reason = payload.get("reason") or payload.get("error") if isinstance(payload, dict) else None
            if reason == "initial_status":  # made blocked: the task itself is the question
                reason = None
            out[t.id] = _clip(reason or t.last_failure_error or t.body or summaries.get(t.id), NEEDS_CHARS)
        return out

    @staticmethod
    def _card(t, summary, running_since, waits_on, comments) -> dict:
        return {
            "due_at": getattr(t, "due_at", None), "block_kind": getattr(t, "block_kind", None),
            "model": getattr(t, "model_override", None),
            "failures": int(getattr(t, "consecutive_failures", 0) or 0),
            "id": t.id, "title": t.title, "status": t.status, "assignee": t.assignee,
            "priority": int(t.priority or 0), "created_at": t.created_at, "started_at": t.started_at,
            "completed_at": t.completed_at,
            "running_since": running_since if t.status == "running" else None,
            "summary": _clip(summary, SUMMARY_CHARS), "waits_on": waits_on, "comments": comments,
        }

    def card(self, board: str, task_id: str) -> dict:
        with self._conn(board) as conn:
            task = self._require(conn, task_id)
            return self._cards(conn, [task])[0]

    def tasks(self, board: str, archived: bool = False) -> list[dict]:
        with self._conn(board) as conn:
            tasks = self.kb.list_tasks(conn, include_archived=archived)
            open_ = [t for t in tasks if t.status not in ("done", "archived")]
            finished = []
            for status in ("done", "archived"):
                rows = [t for t in tasks if t.status == status]
                rows.sort(key=lambda t: t.completed_at or t.created_at or 0, reverse=True)
                finished += rows[:DONE_SHOWN]
            return self._cards(conn, open_ + finished)

    def search(self, board: str, query: str, status: Optional[str], assignee: Any, offset: int,
               limit: int) -> tuple[list[dict], bool]:
        """Every task with these words (title, description, result, comments, id), finished ones too:
        open ones first, then the newest. No words: that status's tasks, newest first (older pages)."""
        from .continuity import snippet
        where, args = [], []
        if status:
            where.append("t.status = ?")
            args.append(status)
        else:
            where.append("t.status != 'archived'")
        if assignee is not UNSET:
            where.append("t.assignee IS ?")
            args.append(assignee)
        for word in query.split()[:8]:
            like = "%" + word.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"
            # Ids are random letters and digits: only something as long as one counts, or "ad" finds half the board.
            by_id = "OR t.id LIKE ? ESCAPE '\\' " if len(word) >= 6 else ""
            where.append("(t.title LIKE ? ESCAPE '\\' OR t.body LIKE ? ESCAPE '\\' OR t.result LIKE ? ESCAPE '\\' "
                         f"{by_id}OR EXISTS (SELECT 1 FROM task_comments c "
                         "WHERE c.task_id = t.id AND c.body LIKE ? ESCAPE '\\'))")
            args += [like] * (5 if by_id else 4)
        with self._conn(board) as conn:
            ids = [r[0] for r in conn.execute(
                f"SELECT t.id FROM tasks t WHERE {' AND '.join(where)} "
                "ORDER BY t.status = 'done', COALESCE(t.completed_at, t.created_at) DESC, t.id LIMIT ? OFFSET ?",
                (*args, limit + 1, offset))]
            tasks = [t for t in (self.kb.get_task(conn, i) for i in ids[:limit]) if t is not None]
            cards = self._cards(conn, tasks)
            for card, task in zip(cards, tasks):
                if not query or all(w.lower() in task.title.lower() for w in query.split()):
                    continue
                texts = [task.body, task.result] + [
                    r[0] for r in conn.execute("SELECT body FROM task_comments WHERE task_id = ? ORDER BY id DESC", (task.id,))]
                card["match"] = next((m for m in (snippet(t, query) for t in texts if t) if m), None)
            return cards, len(ids) > limit

    def _require(self, conn, task_id: Any):
        task = self.kb.get_task(conn, task_id) if isinstance(task_id, str) and task_id else None
        if task is None:
            raise KanbanError("UNKNOWN_TASK", "That task isn't on this board any more")
        return task

    def task(self, board: str, task_id: str) -> dict:
        with self._conn(board) as conn:
            task = self._require(conn, task_id)
            card = self._cards(conn, [task])[0]
            full_summary = self.kb.latest_summary(conn, task_id) if hasattr(self.kb, "latest_summary") else None
            card.update({
                "summary": (full_summary or card["summary"]),
                "body": task.body or None, "result": task.result or None,
                "failures": int(task.consecutive_failures or 0),
                "last_error": _clip(task.last_failure_error, 500),
                "provider": getattr(task, "provider_override", None),
                "effort": getattr(task, "reasoning_effort", None),
                "skills": getattr(task, "skills", None),
                "goal": bool(getattr(task, "goal_mode", False)),
                "max_minutes": (getattr(task, "max_runtime_seconds", None) or 0) // 60 or None,
                "created_by": task.created_by or None,
            })

            def brief(ids: Iterable[str]) -> list[dict]:
                out = []
                for other in filter(None, (self.kb.get_task(conn, i) for i in ids)):
                    out.append({"id": other.id, "title": other.title, "status": other.status})
                return out

            events = [e for e in self.kb.list_events(conn, task_id) if e.kind not in INNER_EVENTS]
            return {
                "task": card,
                "comments": [{"id": c.id, "author": c.author, "body": c.body, "created_at": c.created_at}
                             for c in self.kb.list_comments(conn, task_id)],
                "runs": [{"id": r.id, "profile": r.profile, "status": r.status, "outcome": r.outcome,
                          "started_at": r.started_at, "ended_at": r.ended_at,
                          "summary": r.summary or None, "error": _clip(r.error, 500)}
                         for r in self.kb.list_runs(conn, task_id)],
                "parents": brief(self.kb.parent_ids(conn, task_id)),
                "children": brief(self.kb.child_ids(conn, task_id)),
                "attachments": self._files(conn, task_id),
                "warnings": self._warnings(conn, task_id),
                "has_log": self._has_log(board, task_id),
                "events": [{"id": e.id, "kind": e.kind, "created_at": e.created_at,
                            "summary": describe_event(e.kind, e.payload)} for e in events[-EVENTS_SHOWN:]],
            }

    def _files(self, conn, task_id: str) -> list[dict]:
        if not hasattr(self.kb, "list_attachments"):
            return []
        return [{"id": a.id, "name": a.filename, "size": int(a.size or 0), "by": a.uploaded_by or None,
                 "mime": a.content_type or mimetypes.guess_type(a.filename)[0] or "application/octet-stream",
                 "created_at": a.created_at} for a in self.kb.list_attachments(conn, task_id)]

    def _warnings(self, conn, task_id: str) -> list[dict]:
        """Hermes' own diagnosis of a task that's in trouble ("Running past its expired claim…")."""
        api = self._dashboard_api()
        try:
            found = api._compute_task_diagnostics(conn, [task_id]).get(task_id, []) if api is not None else []
            return [{"title": d.get("title") or d.get("kind"), "detail": _clip(d.get("detail"), 600),
                     "severity": d.get("severity") or "warning"} for d in found]
        except Exception:
            log.debug("Lekora: no diagnosis for %s", task_id, exc_info=True)
            return []

    def _has_log(self, board: str, task_id: str) -> bool:
        try:
            return self.kb.worker_log_path(task_id, board=board).exists()
        except Exception:
            return False

    def log(self, board: str, task_id: str) -> dict:
        """The end of the worker's own output."""
        with self._conn(board) as conn:
            self._require(conn, task_id)
        text = self.kb.read_worker_log(task_id, tail_bytes=LOG_BYTES, board=board)
        if text is None:
            raise KanbanError("NO_LOG", "This task hasn't been worked on yet, so there's no log.")
        size = self.kb.worker_log_path(task_id, board=board).stat().st_size
        text = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", text)  # terminal colours
        return {"text": text, "truncated": size > LOG_BYTES}

    def _attachment(self, conn, board: str, task_id: str, attachment_id: Any):
        found = self.kb.get_attachment(conn, attachment_id) if type(attachment_id) is int else None
        if found is None or found.task_id != task_id:
            raise KanbanError("UNKNOWN_FILE", "That file isn't on this task any more")
        return found

    def read_file(self, board: str, task_id: str, attachment_id: Any, offset: Any) -> dict:
        with self._conn(board) as conn:
            self._require(conn, task_id)
            found = self._attachment(conn, board, task_id, attachment_id)
        try:  # only ever a file in this board's own attachments folder (as Hermes' dashboard checks)
            path = Path(found.stored_path).resolve()
            path.relative_to(Path(self.kb.attachments_root(board=board)).resolve())
            size = path.stat().st_size
            if type(offset) is not int or not 0 <= offset <= size:
                raise KanbanError("INVALID_TASK", "Can't read from there")
            with open(path, "rb") as src:
                src.seek(offset)
                chunk = src.read(FILE_CHUNK_BYTES)
        except (ValueError, OSError):
            raise KanbanError("UNKNOWN_FILE", "That file is missing on the Hermes instance")
        return {"offset": offset, "data": base64.b64encode(chunk).decode("ascii"), "size": size,
                "done": offset + len(chunk) >= size}

    def models(self) -> list[dict]:
        """The models Hermes would run a task on (its dashboard's own list)."""
        api = self._dashboard_api()
        if api is None or not hasattr(api, "model_options"):
            return []
        return [{"slug": p.get("slug") or "", "name": p.get("label") or p.get("slug") or "",
                 "models": list(p.get("models") or [])} for p in api.model_options().get("providers", [])]

    # ---- changes --------------------------------------------------------------------

    def attach(self, board: str, task_id: str, path: Path, name: str, mime: Optional[str], author: str) -> dict:
        with self._conn(board) as conn:
            self._require(conn, task_id)
            cap = getattr(self.kb, "KANBAN_ATTACHMENT_MAX_BYTES", 25 * 1024 * 1024)
            if Path(path).stat().st_size > cap:
                raise KanbanError("FILE_TOO_LARGE", f"Hermes keeps files up to {cap // (1024 * 1024)} MB with a task")
            try:
                self.kb.store_attachment_bytes(conn, task_id, name, Path(path).read_bytes(), content_type=mime,
                                               uploaded_by=author, board=board)
            except ValueError as exc:
                raise KanbanError("INVALID_TASK", str(exc))
            return self._cards(conn, [self._require(conn, task_id)])[0]

    def detach(self, board: str, task_id: str, attachment_id: Any) -> dict:
        with self._conn(board) as conn:
            self._require(conn, task_id)
            self._attachment(conn, board, task_id, attachment_id)
            self.kb.delete_attachment(conn, attachment_id)
            return self._cards(conn, [self._require(conn, task_id)])[0]

    def answer(self, board: str, task_id: str, text: str, author: str) -> dict:
        """The person's answer to what a blocked (or reviewed) task waits for: a comment the agent reads,
        then the task goes on (Hermes' own unblock / reopen)."""
        with self._conn(board) as conn:
            task = self._require(conn, task_id)
            if task.status not in ("blocked", "review", "scheduled"):
                raise KanbanError("MOVE_REFUSED", "It isn't waiting for an answer any more")
        self.comment(board, task_id, text, author)
        return self.move(board, task_id, "ready")

    def delete(self, board: str, task_id: str, backup: Callable[[str, str, dict], None]) -> None:
        """For good, with Hermes' own delete; a copy is kept first."""
        with self._conn(board) as conn:
            if self._require(conn, task_id).status == "running":
                raise KanbanError("MOVE_REFUSED", "It's running now; stop it first, then delete it")
        backup(board, task_id, self.task(board, task_id))
        with self._conn(board) as conn:
            if not self.kb.delete_task(conn, task_id):
                raise KanbanError("UNKNOWN_TASK", "That task isn't on this board any more")

    def assist(self, board: str, task_id: str, action: str, author: str) -> dict:
        """Hermes' own AI helpers for a task: write it up, split it into tasks, or guess its size."""
        with self._conn(board) as conn:
            task = self._require(conn, task_id)
        if action != "estimate" and task.status != "triage":
            raise KanbanError("MOVE_REFUSED", "Hermes does that only while a task is in “To Sort Out”")
        api = self._dashboard_api()
        fn = getattr(api, {"specify": "specify_task_endpoint", "decompose": "decompose_task_endpoint",
                           "estimate": "estimate_task_endpoint"}[action], None)
        if fn is None:
            raise KanbanError("KANBAN_UNAVAILABLE", "This Hermes version can't do that")
        got = fn(task_id, board=board) if action == "estimate" else fn(task_id, SimpleNamespace(author=author), board=board)
        got = got if isinstance(got, dict) else {}
        out = {"ok": bool(got.get("ok")), "reason": _clip(got.get("reason"), 300)}
        if action == "estimate" and out["ok"]:
            out.update({"tokens": int(got.get("est_tokens") or 0), "size": got.get("complexity"),
                        "why": _clip(got.get("rationale"), 300)})
        elif action == "decompose" and out["ok"]:
            out["made"] = len(got.get("child_ids") or [])
        return out

    def options(self, conn, task_id: str, *, model: Any = UNSET, provider: Any = None, effort: Any = UNSET) -> None:
        """How the next run works: its own model (None: the agent's) and thinking (None: the agent's)."""
        try:
            if model is not UNSET:
                self.kb.set_model_override(conn, task_id, model, provider=provider if model else None)
            if effort is not UNSET:
                self.kb.set_reasoning_effort(conn, task_id, effort)
        except (ValueError, RuntimeError) as exc:
            raise KanbanError("INVALID_TASK", str(exc))
        except AttributeError:
            raise KanbanError("INVALID_TASK", "This Hermes version can't set that for one task")

    def create(self, board: str, *, title: str, body: Optional[str], assignee: Optional[str],
               priority: int, parents: list[str], triage: bool, author: str, due_at: Optional[int] = None,
               model: Optional[str] = None, provider: Optional[str] = None, effort: Optional[str] = None,
               goal: bool = False, max_minutes: Optional[int] = None, skills: Optional[list[str]] = None) -> dict:
        extra: dict[str, Any] = {}  # only what was chosen: older Hermes versions don't know them all
        for key, value in (("due_at", due_at), ("model_override", model), ("provider_override", provider if model else None),
                           ("reasoning_effort", effort), ("goal_mode", goal or None), ("skills", skills),
                           ("max_runtime_seconds", max_minutes * 60 if max_minutes else None)):
            if value is not None:
                extra[key] = value
        with self._conn(board) as conn:
            for parent in parents:
                self._require(conn, parent)
            try:
                task_id = self.kb.create_task(conn, title=title, body=body, assignee=assignee,
                                              created_by=author, priority=priority, parents=parents,
                                              triage=triage, **extra)
            except TypeError:
                raise KanbanError("INVALID_TASK", "This Hermes version can't set one of those for a task")
            except ValueError as exc:
                raise KanbanError("INVALID_TASK", str(exc))
            return self._cards(conn, [self._require(conn, task_id)])[0]

    def edit(self, board: str, task_id: str, *, title: Optional[str], body: Optional[str],
             priority: Optional[int], due_at: Any = UNSET, model: Any = UNSET, provider: Any = None,
             effort: Any = UNSET) -> dict:
        due = {} if due_at is UNSET else ({"clear_due": True} if due_at is None else {"due_at": due_at})
        with self._conn(board) as conn:
            self._require(conn, task_id)
            self.options(conn, task_id, model=model, provider=provider, effort=effort)
            try:
                if due or title is not None or body is not None or priority is not None:
                    self.kb.edit_task(conn, task_id, title=title, body=body, priority=priority, board=board, **due)
            except TypeError:
                raise KanbanError("INVALID_TASK", "This Hermes version has no due dates")
            except ValueError as exc:
                raise KanbanError("INVALID_TASK", str(exc))
            return self._cards(conn, [self._require(conn, task_id)])[0]

    def _dashboard_api(self):
        """Hermes' dashboard handlers for status moves (the same rules as dragging a card there)."""
        if self._dashboard is None:
            try:
                self._dashboard = importlib.import_module("plugins.kanban.dashboard.plugin_api")
            except Exception:
                log.warning("Lekora: Hermes' kanban dashboard code isn't available", exc_info=True)
                self._dashboard = False
        return self._dashboard or None

    def move(self, board: str, task_id: str, status: str, note: Optional[str] = None,
             reviewer: Optional[str] = None) -> dict:
        """``note``: why it's blocked, or what was done (Hermes asks for evidence before Done)."""
        with self._conn(board) as conn:
            task = self._require(conn, task_id)
            _, moves = self.workflow()
            if status == task.status:
                return self._cards(conn, [task])[0]
            if status not in moves.get(task.status, []):
                raise KanbanError("MOVE_REFUSED", f"A {task.status} task can't be moved to {status}")
            if status == "archived":
                ok = self.kb.archive_task(conn, task_id)
            else:
                api = self._dashboard_api()
                if api is None:
                    raise KanbanError("MOVE_REFUSED", "This Hermes version can't make that move from Lekora")
                payload = SimpleNamespace(result=None, summary=note if status in ("done", "review") else None,
                                          metadata=None, block_reason=note if status in ("blocked", "scheduled") else None,
                                          assignee=reviewer if status == "review" else None)
                try:
                    ok = api._apply_status(conn, task_id, status, payload, f"unknown status: {status}")
                except Exception as exc:  # the dashboard's refusals carry Hermes' words
                    raise KanbanError("MOVE_REFUSED", getattr(exc, "detail", None) or str(exc) or "Hermes refused")
            if not ok:
                raise KanbanError("MOVE_REFUSED", self._refusal(conn, task_id, status))
            return self._cards(conn, [self._require(conn, task_id)])[0]

    def _refusal(self, conn, task_id: str, status: str) -> str:
        api = self._dashboard_api()
        try:
            if api is not None and status == "ready":
                blockers = api._parents_blocking_ready(conn, task_id)
                if blockers:
                    names = ", ".join(f"“{b['title']}” ({b['status']})" for b in blockers)
                    return f"It waits on tasks that aren't done: {names}"
            if api is not None:
                reason = api._open_parent_refusal(conn, task_id, status)
                if reason:
                    return str(reason)
        except Exception:
            log.debug("Lekora: couldn't explain a refused move", exc_info=True)
        return f"Hermes didn't allow moving it to {status} from where it is now"

    def assign(self, board: str, task_id: str, assignee: Optional[str], stop: bool = False) -> dict:
        """``stop``: a running one is stopped first, and the new agent picks it up."""
        with self._conn(board) as conn:
            self._require(conn, task_id)
            try:
                ok = (self.kb.reassign_task(conn, task_id, assignee, reclaim_first=True, reason=STOPPED) if stop
                      else self.kb.assign_task(conn, task_id, assignee))
            except RuntimeError:
                raise KanbanError("MOVE_REFUSED", "It's running now; stop it first, then assign it")
            if not ok:
                raise KanbanError("MOVE_REFUSED", "Hermes didn't allow assigning it")
            return self._cards(conn, [self._require(conn, task_id)])[0]

    def comment(self, board: str, task_id: str, body: str, author: str) -> dict:
        with self._conn(board) as conn:
            self._require(conn, task_id)
            self.kb.add_comment(conn, task_id, author=author, body=body)
            return self._cards(conn, [self._require(conn, task_id)])[0]

    def link(self, board: str, task_id: str, parent_id: str, remove: bool) -> dict:
        with self._conn(board) as conn:
            self._require(conn, task_id)
            self._require(conn, parent_id)
            if parent_id == task_id:
                raise KanbanError("INVALID_TASK", "A task can't wait on itself")
            try:
                if remove:
                    self.kb.unlink_tasks(conn, parent_id, task_id)
                else:
                    self.kb.link_tasks(conn, parent_id, task_id)
            except (ValueError, RuntimeError) as exc:
                raise KanbanError("INVALID_TASK", str(exc))
            return self._cards(conn, [self._require(conn, task_id)])[0]

    def stop(self, board: str, task_id: str) -> dict:
        """Stop a running task's worker; it then waits as blocked (it would otherwise start again)."""
        with self._conn(board) as conn:
            task = self._require(conn, task_id)
            if task.status != "running":
                raise KanbanError("MOVE_REFUSED", "It isn't running")
            if not self.kb.reclaim_task(conn, task_id, reason=STOPPED):
                raise KanbanError("MOVE_REFUSED", "It had already stopped")
            try:
                self.kb.block_task(conn, task_id, reason=STOPPED)
            except Exception:
                log.debug("Lekora: a stopped task couldn't be parked as blocked", exc_info=True)
            return self._cards(conn, [self._require(conn, task_id)])[0]

    # ---- watching -------------------------------------------------------------------

    def created_since(self, board: str, after: Optional[int]) -> tuple[int, list[dict]]:
        """(the newest history id, tasks created since ``after``: ``{id, session_id, created_by,
        creator_task_id}``). ``after`` None: only where the history is now (docs/delegation.md)."""
        with self._conn(board) as conn:
            top = conn.execute("SELECT COALESCE(MAX(id), 0) FROM task_events").fetchone()[0]
            if after is None or top <= after:
                return top, []
            rows = conn.execute(
                "SELECT e.task_id, json_extract(e.payload, '$.creator_task_id'), t.session_id, t.created_by "
                "FROM task_events e JOIN tasks t ON t.id = e.task_id "
                "WHERE e.id > ? AND e.kind = 'created' ORDER BY e.id LIMIT 200", (after,)).fetchall()
            return top, [{"id": r[0], "creator_task_id": r[1], "session_id": r[2], "created_by": r[3]}
                         for r in rows]

    def follow(self, board: str, task_ids: Iterable[str]) -> list[dict]:
        """Where delegated tasks are now: status, who has it, what happened last, what it reported."""
        out = []
        with self._conn(board) as conn:
            for task_id in task_ids:
                task = self.kb.get_task(conn, task_id)
                if task is None:
                    out.append({"id": task_id, "status": "archived"})
                    continue
                last = conn.execute(
                    "SELECT kind, payload FROM task_events WHERE task_id = ? AND kind NOT IN ('heartbeat') "
                    "ORDER BY id DESC LIMIT 1", (task_id,)).fetchone()
                doing = None
                if last:
                    try:
                        payload = json.loads(last[1]) if last[1] else None
                    except (TypeError, ValueError):
                        payload = None
                    doing = describe_event(last[0], payload)
                summary = self.kb.latest_summary(conn, task_id) if hasattr(self.kb, "latest_summary") else None
                out.append({"id": task.id, "title": task.title, "status": task.status, "assignee": task.assignee,
                            "started_at": task.started_at, "completed_at": task.completed_at,
                            "created_at": task.created_at, "doing": doing,
                            "summary": task.result or summary or None,
                            "error": _clip(task.last_failure_error, 300)})
        return out

    def changes(self, board: str, after: Optional[int]) -> tuple[int, list[str]]:
        """(the newest history id, the tasks changed since ``after``), heartbeats left out.
        ``after`` None: only where the history is now."""
        with self._conn(board) as conn:
            top = conn.execute("SELECT COALESCE(MAX(id), 0) FROM task_events").fetchone()[0]
            if after is None or top <= after:
                return top, []
            marks = ",".join("?" for _ in QUIET_EVENTS)
            rows = conn.execute(
                f"SELECT DISTINCT task_id FROM task_events WHERE id > ? AND kind NOT IN ({marks}) LIMIT 500",
                (after, *QUIET_EVENTS)).fetchall()
            return top, [r[0] for r in rows]


class Kanban:
    """The board for phones: checks what they send, signs comments, tells phones what changed."""

    def __init__(self, boards: Any, publish: Callable[[str, list[str]], Awaitable[None]],
                 profiles: Callable[[], Iterable[str]], author: Callable[[], str],
                 backups: Optional[Path] = None, upload: Optional[Callable[[str], dict]] = None) -> None:
        self.backups = backups      # where a deleted task's copy goes
        self.upload = upload        # an uploaded file's {path, name, mime} by its id
        self.boards = boards        # HermesBoards (or a stand-in in tests)
        self.publish = publish      # (board, task ids): `kanban.changed` to every phone
        self.profiles = profiles    # the agents a task can be assigned to
        self.author = author        # who comments and new tasks are from (the user's name)
        self._cursors: dict[str, int] = {}
        self._once = Once()

    async def _run(self, fn: Callable, *args: Any, **kw: Any) -> Any:
        return await asyncio.to_thread(fn, *args, **kw)

    # ---- for the phone ---------------------------------------------------------------

    async def board(self, data: dict) -> dict:
        def read() -> dict:
            slug = self.boards.resolve(data.get("board"))
            columns, moves = self.boards.workflow()
            return {"board": slug, "boards": self.boards.boards(), "columns": columns, "moves": moves,
                    "counts": self.boards.counts(slug),
                    "tasks": self.boards.tasks(slug, archived=bool(data.get("archived")))}
        return await self._run(read)

    async def search(self, data: dict) -> dict:
        offset, limit = data.get("offset") or 0, data.get("limit") or SEARCH_LIMIT
        if type(offset) is not int or type(limit) is not int or offset < 0 or not 1 <= limit <= 200:
            raise KanbanError("INVALID_TASK", "offset and limit must be whole numbers")
        query = " ".join(str(data.get("query") or "").split())[:200]
        status = data.get("status") if isinstance(data.get("status"), str) and data.get("status") else None
        assignee = (data.get("assignee") or None) if "assignee" in data else UNSET

        def read() -> dict:
            slug = self.boards.resolve(data.get("board"))
            tasks, more = self.boards.search(slug, query, status, assignee, offset, limit)
            return {"board": slug, "tasks": tasks, "more": more}
        return await self._run(read)

    async def log(self, data: dict) -> dict:
        def read() -> dict:
            slug = self.boards.resolve(data.get("board"))
            return {"board": slug, **self.boards.log(slug, self._task_id(data.get("task_id")))}
        return await self._run(read)

    async def file(self, data: dict) -> dict:
        def read() -> dict:
            slug = self.boards.resolve(data.get("board"))
            return self.boards.read_file(slug, self._task_id(data.get("task_id")), data.get("attachment_id"),
                                         data.get("offset") or 0)
        return await self._run(read)

    async def models(self) -> dict:
        return {"providers": await self._run(self.boards.models)}

    async def assist(self, data: dict) -> dict:
        action = data.get("action")
        if action not in ("specify", "decompose", "estimate"):
            raise KanbanError("INVALID_TASK", "Unknown kind of help")
        slug = await self._run(self.boards.resolve, data.get("board"))
        task_id = self._task_id(data.get("task_id"))
        got = await self._run(self.boards.assist, slug, task_id, action, self.author())
        if action != "estimate" and got.get("ok"):
            await self._publish(slug, [task_id])
        return {"board": slug, "task_id": task_id, "action": action, **got}

    async def delete(self, data: dict) -> dict:
        slug = await self._run(self.boards.resolve, data.get("board"))
        task_id = self._task_id(data.get("task_id"))
        await self._run(self.boards.delete, slug, task_id, self._keep_copy)
        await self._publish(slug, [task_id])
        return {"board": slug, "task_id": task_id}

    def _keep_copy(self, board: str, task_id: str, task: dict) -> None:
        if self.backups is None:
            raise KanbanError("KANBAN_UNAVAILABLE", "Couldn't keep a copy first, so nothing was deleted")
        safe = re.sub(r"[^\w.-]", "_", task_id)
        folder = Path(self.backups) / re.sub(r"[^\w.-]", "_", board)
        folder.mkdir(parents=True, exist_ok=True)
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        (folder / f"{safe}-{stamp}.json").write_text(json.dumps(task, ensure_ascii=False, indent=2), encoding="utf-8")

    async def bulk(self, data: dict) -> dict:
        """The same change to several tasks; each one says how it went."""
        ids = data.get("task_ids")
        if not isinstance(ids, list) or not ids or len(ids) > 200 or not all(isinstance(i, str) and i for i in ids):
            raise KanbanError("INVALID_TASK", "Which tasks?")
        change = data.get("change")
        if change not in ("kanban.move", "kanban.assign", "kanban.edit", "kanban.delete"):
            raise KanbanError("INVALID_TASK", "That can't be done to several tasks at once")
        fields = data.get("fields") if isinstance(data.get("fields"), dict) else {}
        results = []
        for task_id in dict.fromkeys(ids):
            one = {**fields, "board": data.get("board"), "task_id": task_id}
            try:
                await (self.delete(one) if change == "kanban.delete" else self.change(change, one))
                results.append({"task_id": task_id, "ok": True})
            except KanbanError as exc:
                results.append({"task_id": task_id, "ok": False, "reason": exc.reason})
        return {"board": await self._run(self.boards.resolve, data.get("board")), "results": results}

    async def board_change(self, type_: str, data: dict) -> dict:
        """Making, renaming, putting away a board, or making it the one agents use."""
        def words(key: str, limit: int) -> Optional[str]:
            return self._text(data.get(key), limit)
        if type_ == "kanban.board.create":
            name = words("name", 60)
            if not name:
                raise KanbanError("INVALID_BOARD", "Give the board a name")
            slug = await self._run(self.boards.create_board, name, words("description", 500), words("icon", 16),
                                   self._color(data.get("color")))
        else:
            slug = await self._run(self.boards.resolve, data.get("board"))
            if type_ == "kanban.board.edit":
                fields: dict[str, Any] = {}
                if "name" in data:
                    fields["name"] = words("name", 60)
                    if not fields["name"]:
                        raise KanbanError("INVALID_BOARD", "Give the board a name")
                for key, limit in (("description", 500), ("icon", 16)):
                    if key in data:
                        fields[key] = words(key, limit) or ""
                if "color" in data:
                    fields["color"] = self._color(data.get("color")) or ""
                await self._run(self.boards.edit_board, slug, fields)
            elif type_ == "kanban.board.archive":
                await self._run(self.boards.archive_board, slug)
            else:
                await self._run(self.boards.use_board, slug)
        await self._publish(slug, [])
        return {"board": slug, "boards": await self._run(self.boards.boards)}

    @staticmethod
    def _color(value: Any) -> Optional[str]:
        if value in (None, ""):
            return None
        if not isinstance(value, str) or not re.fullmatch(r"#[0-9a-fA-F]{6}", value):
            raise KanbanError("INVALID_BOARD", "A colour looks like #22c55e")
        return value

    async def task(self, data: dict) -> dict:
        def read() -> dict:
            slug = self.boards.resolve(data.get("board"))
            return {"board": slug, **self.boards.task(slug, self._task_id(data.get("task_id")))}
        return await self._run(read)

    async def change(self, type_: str, data: dict) -> dict:
        if type_ in ADDS:  # sent again after a lost reply, it's still added once
            return await self._once.do(type_, data.get("request_id"), lambda: self._change(type_, data))
        return await self._change(type_, data)

    async def _change(self, type_: str, data: dict) -> dict:
        slug = await self._run(self.boards.resolve, data.get("board"))
        if type_ == "kanban.create":
            parents = data.get("parents") or []
            if not isinstance(parents, list) or not all(isinstance(p, str) and p for p in parents):
                raise KanbanError("INVALID_TASK", "parents must be task ids")
            card = await self._run(
                self.boards.create, slug, title=self._title(data.get("title")),
                body=self._text(data.get("body"), BODY_CHARS), assignee=self._assignee(data.get("assignee")),
                priority=self._priority(data.get("priority")) or 0, parents=parents[:50],
                triage=bool(data.get("triage")), author=self.author(), due_at=self._due(data.get("due_at")),
                model=self._text(data.get("model"), 200), provider=self._text(data.get("provider"), 100),
                effort=self._effort(data.get("effort")), goal=bool(data.get("goal")),
                max_minutes=self._minutes(data.get("max_minutes")), skills=self._skills(data.get("skills")))
        else:
            task_id = self._task_id(data.get("task_id"))
            if type_ == "kanban.edit":
                title = data.get("title")
                card = await self._run(
                    self.boards.edit, slug, task_id,
                    title=self._title(title) if title is not None else None,
                    body=self._text(data.get("body"), BODY_CHARS, keep_empty=True) if "body" in data else None,
                    priority=self._priority(data.get("priority")),
                    due_at=self._due(data["due_at"]) if "due_at" in data else UNSET,
                    model=self._text(data["model"], 200) if "model" in data else UNSET,
                    provider=self._text(data.get("provider"), 100),
                    effort=self._effort(data["effort"]) if "effort" in data else UNSET)
            elif type_ == "kanban.move":
                status = data.get("status")
                if not isinstance(status, str) or not status:
                    raise KanbanError("INVALID_TASK", "status is required")
                note = self._text(data.get("note"), COMMENT_CHARS)
                if status == "done" and not note:
                    note = f"Marked done in Lekora by {self.author()}"
                card = await self._run(self.boards.move, slug, task_id, status, note,
                                       self._assignee(data.get("reviewer")))
            elif type_ == "kanban.answer":
                words = self._text(data.get("text"), COMMENT_CHARS)
                if not words:
                    raise KanbanError("INVALID_TASK", "An answer needs some words")
                card = await self._run(self.boards.answer, slug, task_id, words, self.author())
            elif type_ == "kanban.attach":
                if self.upload is None:
                    raise KanbanError("KANBAN_UNAVAILABLE", "Files aren't available on this Hermes instance")
                got = await self._run(self.upload, str(data.get("file_id") or ""))
                card = await self._run(self.boards.attach, slug, task_id, got["path"], got["name"], got["mime"],
                                       self.author())
            elif type_ == "kanban.detach":
                card = await self._run(self.boards.detach, slug, task_id, data.get("attachment_id"))
            elif type_ == "kanban.assign":
                card = await self._run(self.boards.assign, slug, task_id, self._assignee(data.get("assignee")),
                                       bool(data.get("stop")))
            elif type_ == "kanban.comment":
                body = self._text(data.get("body"), COMMENT_CHARS)
                if not body:
                    raise KanbanError("INVALID_TASK", "A comment needs some words")
                card = await self._run(self.boards.comment, slug, task_id, body, self.author())
            elif type_ == "kanban.link":
                card = await self._run(self.boards.link, slug, task_id, self._task_id(data.get("parent_id")),
                                       bool(data.get("remove")))
            elif type_ == "kanban.stop":
                card = await self._run(self.boards.stop, slug, task_id)
            else:
                raise KanbanError("INVALID_TASK", f"Unknown board change: {type_}")
        await self._publish(slug, [card["id"]])
        return {"board": slug, "task": card}

    # ---- checks ----------------------------------------------------------------------

    @staticmethod
    def _task_id(value: Any) -> str:
        if not isinstance(value, str) or not value.strip():
            raise KanbanError("UNKNOWN_TASK", "Which task?")
        return value.strip()

    @staticmethod
    def _text(value: Any, limit: int, keep_empty: bool = False) -> Optional[str]:
        if value is None:
            return "" if keep_empty else None
        if not isinstance(value, str):
            raise KanbanError("INVALID_TASK", "Text expected")
        value = value.strip()
        if len(value) > limit:
            raise KanbanError("INVALID_TASK", f"That's too long (up to {limit} characters)")
        return value if value or keep_empty else None

    def _title(self, value: Any) -> str:
        title = self._text(value, TITLE_CHARS)
        if not title:
            raise KanbanError("INVALID_TASK", "A task needs a title")
        return " ".join(title.split())

    @staticmethod
    def _priority(value: Any) -> Optional[int]:
        if value is None:
            return None
        if isinstance(value, bool) or not isinstance(value, int) or not -100 <= value <= 100:
            raise KanbanError("INVALID_TASK", "Priority must be a whole number")
        return value

    @staticmethod
    def _due(value: Any) -> Optional[int]:
        if value is None:
            return None
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0 < value < 4_102_444_800:
            raise KanbanError("INVALID_TASK", "That isn't a date")
        return int(value)

    @staticmethod
    def _effort(value: Any) -> Optional[str]:
        if value in (None, ""):
            return None
        if value not in EFFORTS:
            raise KanbanError("INVALID_TASK", "Hermes doesn't know that thinking level")
        return value

    @staticmethod
    def _minutes(value: Any) -> Optional[int]:
        if value is None:
            return None
        if type(value) is not int or not 1 <= value <= 7 * 24 * 60:
            raise KanbanError("INVALID_TASK", "The time limit must be between a minute and a week")
        return value

    @staticmethod
    def _skills(value: Any) -> Optional[list[str]]:
        if not value:
            return None
        if not isinstance(value, list) or len(value) > 30 or not all(isinstance(s, str) and s.strip() for s in value):
            raise KanbanError("INVALID_TASK", "skills must be skill names")
        return [s.strip() for s in value]

    def _assignee(self, value: Any) -> Optional[str]:
        if value is None or value == "":
            return None
        if not isinstance(value, str) or value not in set(self.profiles()):
            raise KanbanError("UNKNOWN_PROFILE", "There's no such agent on this Hermes instance")
        return value

    # ---- watching --------------------------------------------------------------------

    async def _publish(self, board: str, task_ids: list[str]) -> None:
        try:
            await self.publish(board, task_ids)
        except Exception:
            log.debug("Lekora: couldn't tell phones about a board change", exc_info=True)

    async def check(self) -> None:
        """One look at every board's history; phones hear about what changed since the last look."""
        boards = await self._run(self.boards.boards)
        for board in boards:
            slug = board["slug"]
            top, changed = await self._run(self.boards.changes, slug, self._cursors.get(slug))
            self._cursors[slug] = top
            if changed:
                await self._publish(slug, changed)

    async def watch(self, every: float = 3.0, active: Callable[[], bool] = lambda: True) -> None:
        while True:
            try:
                if active():
                    await self.check()
                else:
                    self._cursors.clear()  # nobody's looking: start fresh when a phone is back
            except Exception:
                log.debug("Lekora: board check failed", exc_info=True)
            await asyncio.sleep(every)
