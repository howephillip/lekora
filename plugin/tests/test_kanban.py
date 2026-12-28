"""The board (docs/kanban.md), with a stand-in for Hermes' kanban code."""

import asyncio
import base64
import json
import time
from pathlib import Path

import pytest

from lekora.kanban import UNSET, Kanban, KanbanError, describe_event
from tests.test_files import ask, fgw, file_store, phone  # noqa: F401  (fixtures)
from tests.test_gateway import env, recv
from tests.test_voice_replies import until

MOVES = {"triage": ["archived", "ready", "todo"], "todo": ["archived", "ready", "triage"],
         "ready": ["archived", "blocked", "done", "todo"], "running": ["archived", "blocked", "ready"],
         "blocked": ["archived", "ready"], "done": ["archived", "ready"], "archived": ["ready", "todo"]}


class FakeBoards:
    """Hermes' board as the plugin sees it (HermesBoards' shape)."""

    def __init__(self) -> None:
        self.tasks_ = {}
        self.links = set()   # (parent, child)
        self.comments = {}
        self.history = 0
        self.changed = []
        self.n = 0
        self.files = {}      # task id -> [{id, name, mime, size, by, created_at, data}]
        self.logs = {}
        self.boards_ = [{"slug": "default", "name": "Default", "icon": None, "color": None, "description": None}]
        self.current = "default"
        self.asked = []

    def _touch(self, task_id):
        self.history += 1
        self.changed.append(task_id)

    def resolve(self, board):
        if board in (None, ""):
            return self.current
        if any(b["slug"] == board for b in self.boards_):
            return board
        raise KanbanError("UNKNOWN_BOARD", "There's no such board")

    def boards(self):
        return [{**b, "current": b["slug"] == self.current,
                 "open": sum(n for s, n in self.counts(b["slug"]).items() if s not in ("done", "archived"))}
                for b in self.boards_]

    def counts(self, board):
        out = {}
        for t in self.tasks_.values():
            if t.get("board", "default") == board:
                out[t["status"]] = out.get(t["status"], 0) + 1
        return out

    def create_board(self, name, description, icon, color):
        slug = name.lower().replace(" ", "-")
        self.boards_.append({"slug": slug, "name": name, "icon": icon, "color": color, "description": description})
        return slug

    def edit_board(self, slug, fields):
        next(b for b in self.boards_ if b["slug"] == slug).update({k: v or None for k, v in fields.items()})

    def archive_board(self, slug):
        if slug == "default":
            raise KanbanError("INVALID_BOARD", "the 'default' board cannot be removed")
        self.boards_ = [b for b in self.boards_ if b["slug"] != slug]
        if self.current == slug:
            self.current = "default"

    def use_board(self, slug):
        self.current = slug

    def follow(self, board, task_ids):
        out = []
        for task_id in task_ids:
            t = self.tasks_.get(task_id)
            if t is None or t.get("board", "default") != board:
                out.append({"id": task_id, "status": "archived"})  # as Hermes' code says for a deleted one
                continue
            out.append({"id": task_id, "title": t["title"], "status": t["status"], "assignee": t.get("assignee"),
                        "completed_at": t.get("completed_at"), "created_at": t.get("created_at"),
                        "doing": t.get("doing"), "summary": t.get("summary"), "error": None})
        return out

    def workflow(self):
        return [{"key": k, "label": k.capitalize()} for k in ("triage", "todo", "ready", "running", "blocked", "done")], MOVES

    def _require(self, task_id):
        if task_id not in self.tasks_:
            raise KanbanError("UNKNOWN_TASK", "That task isn't on this board any more")
        return self.tasks_[task_id]

    def card(self, board, task_id):
        t = dict(self._require(task_id))
        t["waits_on"] = sum(1 for p, c in self.links if c == task_id and self.tasks_[p]["status"] != "done")
        t["comments"] = len(self.comments.get(task_id, []))
        t["attachments"] = len(self.files.get(task_id, []))
        parents = [p for p, c in self.links if c == task_id]
        t["steps"] = {"done": len(parents) - t["waits_on"], "total": len(parents)} if parents else None
        t.setdefault("due_at", None)
        t["needs"] = (t.get("needs") or t.get("body")) if t["status"] == "blocked" else None
        return t

    def tasks(self, board, archived=False):
        return [self.card(board, i) for i, t in self.tasks_.items()
                if t.get("board", "default") == board and (archived or t["status"] != "archived")]

    def search(self, board, query, status, assignee, offset, limit):
        found = []
        for t in self.tasks(board, archived=status == "archived"):
            words = " ".join([t.get("body") or ""] + [c["body"] for c in self.comments.get(t["id"], [])]).strip()
            text = f"{t['title']} {words}"
            if (status in (None, t["status"]) and (assignee is UNSET or t["assignee"] == assignee)
                    and all(w.lower() in text.lower() for w in query.split())):
                if query and words and not all(w.lower() in t["title"].lower() for w in query.split()):
                    t["match"] = words
                found.append(t)
        found.sort(key=lambda t: t["status"] == "done")
        return found[offset:offset + limit], len(found) > offset + limit

    def task(self, board, task_id):
        return {"task": self.card(board, task_id), "comments": self.comments.get(task_id, []), "runs": [],
                "parents": [], "children": [], "events": [], "warnings": [], "has_log": task_id in self.logs,
                "attachments": [{k: v for k, v in f.items() if k != "data"} for f in self.files.get(task_id, [])]}

    def log(self, board, task_id):
        self._require(task_id)
        if task_id not in self.logs:
            raise KanbanError("NO_LOG", "This task hasn't been worked on yet, so there's no log.")
        return {"text": self.logs[task_id], "truncated": False}

    def _file(self, task_id, attachment_id):
        for f in self.files.get(task_id, []):
            if f["id"] == attachment_id:
                return f
        raise KanbanError("UNKNOWN_FILE", "That file isn't on this task any more")

    def read_file(self, board, task_id, attachment_id, offset):
        f = self._file(task_id, attachment_id)
        piece = f["data"][offset:offset + 300_000]
        return {"offset": offset, "data": base64.b64encode(piece).decode("ascii"), "size": f["size"],
                "done": offset + len(piece) >= f["size"]}

    def attach(self, board, task_id, path, name, mime, author):
        self._require(task_id)
        data = Path(path).read_bytes()
        self.n_files = getattr(self, "n_files", 0) + 1
        self.files.setdefault(task_id, []).append({"id": self.n_files, "name": name, "mime": mime, "size": len(data),
                                                   "by": author, "created_at": time.time(), "data": data})
        self._touch(task_id)
        return self.card(board, task_id)

    def detach(self, board, task_id, attachment_id):
        self.files[task_id].remove(self._file(task_id, attachment_id))
        self._touch(task_id)
        return self.card(board, task_id)

    def models(self):
        return [{"slug": "openrouter", "name": "OpenRouter", "models": ["demo/fast", "demo/smart"]}]

    def assist(self, board, task_id, action, author):
        t = self._require(task_id)
        self.asked.append((task_id, action))
        if action == "estimate":
            return {"ok": True, "reason": None, "tokens": 45_000, "size": "S", "why": "One small change."}
        if t["status"] != "triage":
            raise KanbanError("MOVE_REFUSED", "Hermes does that only while a task is in Triage")
        t["status"] = "todo"
        self._touch(task_id)
        return {"ok": True, "reason": None, **({"made": 2} if action == "decompose" else {})}

    def delete(self, board, task_id, backup):
        if self._require(task_id)["status"] == "running":
            raise KanbanError("MOVE_REFUSED", "It's running now; stop it first, then delete it")
        backup(board, task_id, {k: v for k, v in self.task(board, task_id).items() if k != "attachments"})
        del self.tasks_[task_id]
        self.links = {l for l in self.links if task_id not in l}
        self._touch(task_id)

    def answer(self, board, task_id, text, author):
        if self._require(task_id)["status"] not in ("blocked", "review", "scheduled"):
            raise KanbanError("MOVE_REFUSED", "It isn't waiting for an answer any more")
        self.comment(board, task_id, text, author)
        return self.move(board, task_id, "ready")

    def create(self, board, *, title, body, assignee, priority, parents, triage, author, **extra):
        self.n += 1
        task_id = f"t_{self.n}"
        self.tasks_[task_id] = {"id": task_id, "title": title, "body": body, "assignee": assignee,
                                "priority": priority, "status": "triage" if triage else "todo", "by": author, "board": board,
                                "created_at": time.time(), **{k: v for k, v in extra.items() if v}}
        for p in parents:
            self._require(p)
            self.links.add((p, task_id))
        self._touch(task_id)
        return self.card(board, task_id)

    def edit(self, board, task_id, *, title=None, body=None, priority=None, due_at=UNSET, model=UNSET, provider=None,
             effort=UNSET):
        t = self._require(task_id)
        for key, value in (("title", title), ("body", body), ("priority", priority)):
            if value is not None:
                t[key] = value
        for key, value in (("due_at", due_at), ("model", model), ("effort", effort)):
            if value is not UNSET:
                t[key] = value
        self._touch(task_id)
        return self.card(board, task_id)

    def move(self, board, task_id, status, note=None, reviewer=None):
        t = self._require(task_id)
        if reviewer:
            t["assignee"] = reviewer
        t["note"] = note
        if status not in self.workflow()[1].get(t["status"], []):
            raise KanbanError("MOVE_REFUSED", f"A {t['status']} task can't be moved to {status}")
        if status == "ready" and any(c == task_id and self.tasks_[p]["status"] != "done" for p, c in self.links):
            raise KanbanError("MOVE_REFUSED", "It waits on tasks that aren't done")
        t["status"] = status
        self._touch(task_id)
        return self.card(board, task_id)

    def assign(self, board, task_id, assignee, stop=False):
        t = self._require(task_id)
        if t["status"] == "running":
            if not stop:
                raise KanbanError("MOVE_REFUSED", "It's running now; stop it first, then reassign it")
            t["status"] = "ready"
        t["assignee"] = assignee
        self._touch(task_id)
        return self.card(board, task_id)

    def comment(self, board, task_id, body, author):
        self._require(task_id)
        self.comments.setdefault(task_id, []).append({"author": author, "body": body})
        self._touch(task_id)
        return self.card(board, task_id)

    def link(self, board, task_id, parent_id, remove):
        self._require(task_id), self._require(parent_id)
        (self.links.discard if remove else self.links.add)((parent_id, task_id))
        self._touch(task_id)
        return self.card(board, task_id)

    def stop(self, board, task_id):
        t = self._require(task_id)
        if t["status"] != "running":
            raise KanbanError("MOVE_REFUSED", "It isn't running")
        t["status"] = "blocked"
        self._touch(task_id)
        return self.card(board, task_id)

    def changes(self, board, after):
        if after is None or self.history <= after:
            return self.history, []
        got = self.changed[after:]
        return self.history, list(dict.fromkeys(got))


def service(published=None, profiles=("assistant", "coder")):
    boards = FakeBoards()
    published = published if published is not None else []

    async def publish(board, ids):
        published.append((board, ids))
    return Kanban(boards, publish, profiles=lambda: list(profiles), author=lambda: "Phillip"), boards, published


async def test_create_edit_comment_and_read():
    kanban, boards, published = service()
    made = (await kanban.change("kanban.create", {"title": "  Write   the  report ", "body": "Two pages",
                                                  "assignee": "coder", "priority": 2}))["task"]
    assert made["title"] == "Write the report" and made["assignee"] == "coder" and made["status"] == "todo"
    assert boards.tasks_[made["id"]]["by"] == "Phillip"
    await kanban.change("kanban.edit", {"task_id": made["id"], "title": "Write it", "priority": 5})
    await kanban.change("kanban.comment", {"task_id": made["id"], "body": "Use the new numbers"})
    got = await kanban.task({"task_id": made["id"]})
    assert got["task"]["title"] == "Write it" and got["task"]["priority"] == 5 and got["task"]["comments"] == 1
    assert got["comments"][0] == {"author": "Phillip", "body": "Use the new numbers"}
    board = await kanban.board({})
    assert board["board"] == "default" and board["moves"] == MOVES and [t["id"] for t in board["tasks"]] == [made["id"]]
    assert [ids for _, ids in published] == [[made["id"]]] * 3  # phones hear about each change


async def test_bad_input_is_refused_plainly():
    kanban, boards, _ = service()
    for type_, data, code in (
            ("kanban.create", {"title": "  "}, "INVALID_TASK"),
            ("kanban.create", {"title": "x", "assignee": "nobody"}, "UNKNOWN_PROFILE"),
            ("kanban.create", {"title": "x", "priority": "high"}, "INVALID_TASK"),
            ("kanban.create", {"title": "x", "parents": "t_1"}, "INVALID_TASK"),
            ("kanban.create", {"title": "x" * 400}, "INVALID_TASK"),
            ("kanban.comment", {"task_id": "t_9", "body": "hi"}, "UNKNOWN_TASK"),
            ("kanban.move", {"task_id": "", "status": "done"}, "UNKNOWN_TASK"),
            ("kanban.create", {"title": "x", "board": "elsewhere"}, "UNKNOWN_BOARD")):
        with pytest.raises(KanbanError) as err:
            await kanban.change(type_, data)
        assert err.value.code == code
    made = (await kanban.change("kanban.create", {"title": "x"}))["task"]
    with pytest.raises(KanbanError) as err:
        await kanban.change("kanban.comment", {"task_id": made["id"], "body": "   "})
    assert err.value.code == "INVALID_TASK"


async def test_moves_follow_hermes_rules_and_links_hold_a_task_back():
    kanban, boards, _ = service()
    first = (await kanban.change("kanban.create", {"title": "Research"}))["task"]
    second = (await kanban.change("kanban.create", {"title": "Write", "parents": [first["id"]]}))["task"]
    assert second["waits_on"] == 1
    with pytest.raises(KanbanError) as err:
        await kanban.change("kanban.move", {"task_id": second["id"], "status": "ready"})
    assert err.value.code == "MOVE_REFUSED" and "waits on" in err.value.reason
    with pytest.raises(KanbanError):
        await kanban.change("kanban.move", {"task_id": first["id"], "status": "running"})  # only Hermes runs tasks
    await kanban.change("kanban.link", {"task_id": second["id"], "parent_id": first["id"], "remove": True})
    moved = (await kanban.change("kanban.move", {"task_id": second["id"], "status": "ready"}))["task"]
    assert moved["status"] == "ready" and moved["waits_on"] == 0
    await kanban.change("kanban.move", {"task_id": first["id"], "status": "archived"})
    assert [t["id"] for t in (await kanban.board({}))["tasks"]] == [second["id"]]
    assert len((await kanban.board({"archived": True}))["tasks"]) == 2
    restored = (await kanban.change("kanban.move", {"task_id": first["id"], "status": "todo"}))["task"]
    assert restored["status"] == "todo"
    await kanban.change("kanban.move", {"task_id": second["id"], "status": "done"})
    assert boards.tasks_[second["id"]]["note"] == "Marked done in Lekora by Phillip"  # Hermes wants evidence
    await kanban.change("kanban.move", {"task_id": first["id"], "status": "ready"})
    await kanban.change("kanban.move", {"task_id": first["id"], "status": "blocked", "note": "Needs a key"})
    assert boards.tasks_[first["id"]]["note"] == "Needs a key"


async def test_reassign_and_stop():
    kanban, boards, _ = service()
    made = (await kanban.change("kanban.create", {"title": "x", "assignee": "assistant"}))["task"]
    assert (await kanban.change("kanban.assign", {"task_id": made["id"], "assignee": "coder"}))["task"]["assignee"] == "coder"
    assert (await kanban.change("kanban.assign", {"task_id": made["id"], "assignee": None}))["task"]["assignee"] is None
    with pytest.raises(KanbanError):
        await kanban.change("kanban.stop", {"task_id": made["id"]})
    boards.tasks_[made["id"]]["status"] = "running"
    assert (await kanban.change("kanban.stop", {"task_id": made["id"]}))["task"]["status"] == "blocked"


async def test_watching_tells_phones_what_changed_elsewhere():
    kanban, boards, published = service()
    boards.history = 40  # a board with history already: nothing is announced on the first look
    boards.changed = ["old"] * 40
    await kanban.check()
    assert published == []
    boards.tasks_["t_x"] = {"id": "t_x", "title": "From an agent", "status": "todo"}
    boards._touch("t_x")
    boards._touch("t_x")
    await kanban.check()
    assert published == [("default", ["t_x"])]
    await kanban.check()
    assert len(published) == 1


def test_history_lines_are_plain_words():
    assert describe_event("status", {"status": "ready"}) == "Moved to Ready"
    assert describe_event("blocked", {"reason": "needs a key"}) == "Waiting for your answer: needs a key"
    assert describe_event("status", {"status": "triage"}) == "Moved to “To Sort Out”"
    assert describe_event("claimed", {"profile": "coder"}) == "Picked up by coder"
    assert describe_event("workspace_cleanup_deferred_shared", None) == "Workspace cleanup deferred shared"


async def test_the_phone_uses_the_board(fgw, store):
    kanban, boards, _ = service()
    fgw.kanban = Kanban(boards, fgw.publish_kanban_changed, profiles=lambda: ["assistant", "coder"],
                        author=lambda: "Phillip")
    ws = await phone(fgw, store)
    other = await phone(fgw, store)

    async def send(type_, data):
        await ws.send(env(store, type_, data, msg_id=type_))
        while True:
            got = await recv(ws)
            if got["type"] != "kanban.changed":
                return got

    got = await send("kanban.create", {"title": "Plan the trip", "assignee": "coder"})
    assert got["type"] == "kanban.create.result" and got["data"]["task"]["title"] == "Plan the trip"
    task_id = got["data"]["task"]["id"]
    changed = (await until(other, "kanban.changed"))[0]
    assert changed["data"] == {"board": "default", "task_ids": [task_id]} and "profile_id" not in changed
    got = await send("kanban.board", {})
    assert got["type"] == "kanban.board.result" and got["data"]["tasks"][0]["id"] == task_id
    got = await send("kanban.move", {"task_id": task_id, "status": "running"})
    assert got["type"] == "error" and got["data"]["code"] == "MOVE_REFUSED"
    await ws.close()
    await other.close()


async def test_without_a_board_the_phone_is_told(fgw, store):
    ws = await phone(fgw, store)
    got = await ask(ws, store, "kanban.board", {}, profile=None)
    assert got["type"] == "error" and got["data"]["code"] == "KANBAN_UNAVAILABLE"
    await ws.close()


async def test_search_finds_every_task_and_counts_them():
    kanban, boards, _ = service()
    for title, body in (("Fix the porch light", None), ("Call the bank", "about the porch loan"), ("Water plants", None)):
        await kanban.change("kanban.create", {"title": title, "body": body, "assignee": "coder"})
    boards.tasks_["t_1"]["status"] = "done"
    got = await kanban.search({"query": "  porch "})
    assert [t["id"] for t in got["tasks"]] == ["t_2", "t_1"] and got["more"] is False  # open ones first
    assert "porch" in got["tasks"][0]["match"] and "match" not in got["tasks"][1]
    assert [t["id"] for t in (await kanban.search({"status": "done"}))["tasks"]] == ["t_1"]
    assert (await kanban.search({"assignee": None}))["tasks"] == []
    first = await kanban.search({"limit": 2})
    assert len(first["tasks"]) == 2 and first["more"] is True
    assert (await kanban.board({}))["counts"] == {"done": 1, "todo": 2}
    with pytest.raises(KanbanError):
        await kanban.search({"limit": 500})


async def test_due_dates_models_and_other_details_are_checked():
    kanban, boards, _ = service()
    made = (await kanban.change("kanban.create", {"title": "x", "due_at": 1_800_000_000, "model": "demo/fast",
                                                  "provider": "openrouter", "effort": "high", "goal": True,
                                                  "max_minutes": 30}))["task"]
    kept = boards.tasks_[made["id"]]
    assert (kept["due_at"], kept["model"], kept["effort"], kept["goal"], kept["max_minutes"]) == (
        1_800_000_000, "demo/fast", "high", True, 30)
    await kanban.change("kanban.edit", {"task_id": made["id"], "title": "y"})
    assert kept["due_at"] == 1_800_000_000  # not sent: left alone
    await kanban.change("kanban.edit", {"task_id": made["id"], "due_at": None, "model": None})
    assert kept["due_at"] is None and kept["model"] is None and kept["effort"] == "high"
    for bad in ({"due_at": "tomorrow"}, {"due_at": -5}, {"effort": "huge"}, {"max_minutes": 0}, {"skills": "all"}):
        with pytest.raises(KanbanError):
            await kanban.change("kanban.create", {"title": "x", **bad})


async def test_answering_a_blocked_task_sends_it_on():
    kanban, boards, _ = service()
    made = (await kanban.change("kanban.create", {"title": "Pick a venue"}))["task"]
    boards.tasks_[made["id"]].update(status="blocked", needs="Lakeside or Mill House?")
    assert (await kanban.board({}))["tasks"][0]["needs"] == "Lakeside or Mill House?"
    with pytest.raises(KanbanError):
        await kanban.change("kanban.answer", {"task_id": made["id"], "text": "  "})
    got = (await kanban.change("kanban.answer", {"task_id": made["id"], "text": "Lakeside"}))["task"]
    assert got["status"] == "ready" and boards.comments[made["id"]][0] == {"author": "Phillip", "body": "Lakeside"}
    with pytest.raises(KanbanError):
        await kanban.change("kanban.answer", {"task_id": made["id"], "text": "Again"})


async def test_files_go_on_and_come_off_a_task(tmp_path):
    kanban, boards, _ = service()
    kanban.upload = lambda file_id: {"path": tmp_path / file_id, "name": "plan.txt", "mime": "text/plain"}
    (tmp_path / "f_1").write_bytes(b"the plan")
    made = (await kanban.change("kanban.create", {"title": "x"}))["task"]
    assert (await kanban.change("kanban.attach", {"task_id": made["id"], "file_id": "f_1"}))["task"]["attachments"] == 1
    [f] = (await kanban.task({"task_id": made["id"]}))["attachments"]
    assert f["name"] == "plan.txt" and f["by"] == "Phillip" and "data" not in f
    got = await kanban.file({"task_id": made["id"], "attachment_id": f["id"], "offset": 0})
    assert base64.b64decode(got["data"]) == b"the plan" and got["done"]
    await kanban.change("kanban.detach", {"task_id": made["id"], "attachment_id": f["id"]})
    with pytest.raises(KanbanError):
        await kanban.file({"task_id": made["id"], "attachment_id": f["id"]})


async def test_deleting_keeps_a_copy_first(tmp_path):
    kanban, boards, published = service()
    made = (await kanban.change("kanban.create", {"title": "Old idea"}))["task"]
    with pytest.raises(KanbanError):
        await kanban.delete({"task_id": made["id"]})  # nowhere to keep a copy: nothing is deleted
    assert made["id"] in boards.tasks_
    kanban.backups = tmp_path / "tasks"
    assert (await kanban.delete({"task_id": made["id"]}))["task_id"] == made["id"]
    assert boards.tasks_ == {} and published[-1] == ("default", [made["id"]])
    [copy] = (tmp_path / "tasks" / "default").glob("t_1-*.json")
    assert json.loads(copy.read_text())["task"]["title"] == "Old idea"


async def test_one_change_to_several_tasks_says_how_each_went():
    kanban, boards, _ = service()
    for title in ("a", "b"):
        await kanban.change("kanban.create", {"title": title})
    boards.tasks_["t_2"]["status"] = "blocked"
    got = await kanban.bulk({"task_ids": ["t_1", "t_2", "t_9"], "change": "kanban.move", "fields": {"status": "triage"}})
    assert [(r["task_id"], r["ok"]) for r in got["results"]] == [("t_1", True), ("t_2", False), ("t_9", False)]
    assert "can't be moved" in got["results"][1]["reason"]
    for bad in ({"task_ids": [], "change": "kanban.move"}, {"task_ids": ["t_1"], "change": "kanban.create"}):
        with pytest.raises(KanbanError):
            await kanban.bulk(bad)


async def test_boards_can_be_made_changed_used_and_put_away():
    kanban, boards, _ = service()
    made = await kanban.board_change("kanban.board.create", {"name": "House Work", "color": "#22c55e", "icon": "🏠"})
    assert made["board"] == "house-work" and [b["slug"] for b in made["boards"]] == ["default", "house-work"]
    await kanban.board_change("kanban.board.edit", {"board": "house-work", "name": "House"})
    assert boards.boards_[1]["name"] == "House" and boards.boards_[1]["icon"] == "🏠"  # not sent: left alone
    used = await kanban.board_change("kanban.board.use", {"board": "house-work"})
    assert [b["current"] for b in used["boards"]] == [False, True]
    await kanban.board_change("kanban.board.archive", {"board": "house-work"})
    assert boards.current == "default"
    for type_, bad in (("kanban.board.create", {"name": " "}), ("kanban.board.create", {"name": "x", "color": "red"}),
                       ("kanban.board.archive", {"board": "default"}), ("kanban.board.edit", {"board": "nope", "name": "x"})):
        with pytest.raises(KanbanError):
            await kanban.board_change(type_, bad)


async def test_hermes_helpers_run_only_when_asked():
    kanban, boards, _ = service()
    made = (await kanban.change("kanban.create", {"title": "Vague", "triage": True}))["task"]
    assert boards.asked == []
    size = await kanban.assist({"task_id": made["id"], "action": "estimate"})
    assert size["ok"] and size["tokens"] == 45_000
    split = await kanban.assist({"task_id": made["id"], "action": "decompose"})
    assert split["made"] == 2
    with pytest.raises(KanbanError):
        await kanban.assist({"task_id": made["id"], "action": "rewrite"})


async def test_a_running_task_moves_to_another_agent_only_when_stopped():
    kanban, boards, _ = service()
    made = (await kanban.change("kanban.create", {"title": "x", "assignee": "assistant"}))["task"]
    boards.tasks_[made["id"]]["status"] = "running"
    with pytest.raises(KanbanError):
        await kanban.change("kanban.assign", {"task_id": made["id"], "assignee": "coder"})
    got = (await kanban.change("kanban.assign", {"task_id": made["id"], "assignee": "coder", "stop": True}))["task"]
    assert got["assignee"] == "coder" and got["status"] == "ready"


# ---- trying again after a lost reply (docs/protocol.md) ----

async def test_a_request_sent_again_is_done_once():
    kanban, boards, published = service()
    ask = {"title": "Water the plants", "request_id": "req-0001"}
    first, again = await asyncio.gather(kanban.change("kanban.create", dict(ask)), kanban.change("kanban.create", dict(ask)))
    assert first == again and len(boards.tasks_) == 1 and len(published) == 1
    other = await kanban.change("kanban.create", {**ask, "request_id": "req-0002"})
    assert other["task"]["id"] != first["task"]["id"], "the same words from a new form are a new task"
    task_id = first["task"]["id"]
    for _ in range(2):
        await kanban.change("kanban.comment", {"task_id": task_id, "body": "Hi", "request_id": "req-0003"})
    assert len(boards.comments[task_id]) == 1
    boards.tasks_[task_id].update(status="blocked", needs="Which ones?")
    for _ in range(2):  # the second would be refused: the task isn't waiting any more
        got = await kanban.change("kanban.answer", {"task_id": task_id, "text": "All", "request_id": "req-0004"})
    assert got["task"]["status"] == "ready" and len(boards.comments[task_id]) == 2


async def test_a_refused_request_can_be_tried_again_and_old_apps_send_no_id():
    kanban, boards, _ = service()
    with pytest.raises(KanbanError):
        await kanban.change("kanban.create", {"title": " ", "request_id": "req-0001"})
    await kanban.change("kanban.create", {"title": "Now with a title", "request_id": "req-0001"})
    await kanban.change("kanban.create", {"title": "Same"})
    await kanban.change("kanban.create", {"title": "Same"})
    assert len(boards.tasks_) == 3


async def test_only_the_newest_requests_are_remembered():
    from lekora.once import Once
    once, done = Once(limit=2), []

    async def work():
        done.append(1)
        return len(done)
    for n in (1, 2, 3):
        await once.do("x", f"request-{n}", work)
    assert await once.do("x", "request-3", work) == 3 and await once.do("x", "request-1", work) == 4
