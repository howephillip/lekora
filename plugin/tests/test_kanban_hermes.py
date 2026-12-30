"""The board against Hermes' real kanban code (docs/kanban.md). Runs only where Hermes is installed,
on a throwaway board in a temporary Hermes home (never the instance's own board)."""

import base64

import pytest

kanban_db = pytest.importorskip("hermes_cli.kanban_db")

from lekora.kanban import UNSET, HermesBoards, KanbanError  # noqa: E402


@pytest.fixture
def boards(tmp_path, monkeypatch):
    home = tmp_path / "hermes-home"
    home.mkdir()
    monkeypatch.setenv("HERMES_HOME", str(home))
    for name in ("HERMES_KANBAN_DB", "HERMES_KANBAN_BOARD", "HERMES_KANBAN_HOME"):
        monkeypatch.delenv(name, raising=False)
    got = HermesBoards()
    assert str(kanban_db.kanban_db_path("default")).startswith(str(home))
    return got


def test_reading_an_empty_board(boards):
    slug = boards.resolve(None)
    assert slug == "default"
    assert [b["slug"] for b in boards.boards()] == ["default"]
    columns, moves = boards.workflow()
    assert [c["key"] for c in columns][:2] == ["triage", "todo"] and "archived" in moves["todo"]
    assert boards.tasks(slug) == []
    with pytest.raises(KanbanError) as err:
        boards.resolve("no-such-board")
    assert err.value.code == "UNKNOWN_BOARD"


def test_every_action(boards):
    first = boards.create("default", title="Research", body="Find sources", assignee="default", priority=1,
                          parents=[], triage=False, author="Phillip")
    second = boards.create("default", title="Write", body=None, assignee=None, priority=0,
                           parents=[first["id"]], triage=False, author="Phillip")
    assert second["waits_on"] == 1
    edited = boards.edit("default", first["id"], title="Research more", body=None, priority=3)
    assert edited["title"] == "Research more" and edited["priority"] == 3
    assert boards.comment("default", first["id"], "Use 2026 numbers", "Phillip")["comments"] == 1
    assert boards.assign("default", second["id"], "default")["assignee"] == "default"

    with pytest.raises(KanbanError) as err:
        boards.move("default", second["id"], "ready")  # it waits on Research
    assert err.value.code == "MOVE_REFUSED" and "Research" in err.value.reason
    with pytest.raises(KanbanError):
        boards.move("default", first["id"], "running")  # only Hermes runs tasks

    done = boards.move("default", first["id"], "done", "Found five sources")
    assert done["status"] == "done"
    assert boards.card("default", second["id"])["waits_on"] == 0
    boards.link("default", second["id"], first["id"], remove=True)
    detail = boards.task("default", second["id"])
    assert detail["parents"] == [] and detail["task"]["status"] in ("todo", "ready")

    archived = boards.move("default", first["id"], "archived")
    assert archived["status"] == "archived"
    assert first["id"] not in [t["id"] for t in boards.tasks("default")]
    assert first["id"] in [t["id"] for t in boards.tasks("default", archived=True)]
    restored = boards.move("default", first["id"], "todo")
    assert restored["status"] == "todo"

    detail = boards.task("default", first["id"])
    assert any(r["summary"] == "Found five sources" for r in detail["runs"]) or detail["task"]["summary"] == "Found five sources"
    blocked = boards.move("default", second["id"], "blocked", "Needs a key")
    assert blocked["status"] == "blocked"
    assert "Needs a key" in " ".join(e["summary"] for e in boards.task("default", second["id"])["events"])
    assert detail["comments"][0]["author"] == "Phillip" and detail["comments"][0]["body"] == "Use 2026 numbers"
    assert any(e["summary"] == "Created" for e in detail["events"])
    assert all(e["kind"] != "heartbeat" for e in detail["events"])

    with pytest.raises(KanbanError) as err:
        boards.stop("default", first["id"])
    assert err.value.code == "MOVE_REFUSED"
    # Stopping a running one: Hermes stops its worker, and it waits as blocked.
    from contextlib import closing
    with closing(kanban_db.connect(board="default") if hasattr(kanban_db, "connect") else boards._connect(board="default")) as conn:
        conn.execute("UPDATE tasks SET status = 'running', claim_lock = 'test-lock' WHERE id = ?", (first["id"],))
        conn.commit()
    stopped = boards.stop("default", first["id"])
    assert stopped["status"] == "blocked"
    assert any("Stopped" in e["summary"] for e in boards.task("default", first["id"])["events"])
    with pytest.raises(KanbanError) as err:
        boards.card("default", "t_missing")
    assert err.value.code == "UNKNOWN_TASK"


def test_changes_are_seen(boards):
    top, changed = boards.changes("default", None)
    assert changed == []
    made = boards.create("default", title="New", body=None, assignee=None, priority=0, parents=[],
                         triage=True, author="Phillip")
    assert made["status"] == "triage"
    later, changed = boards.changes("default", top)
    assert later > top and changed == [made["id"]]
    assert boards.changes("default", later) == (later, [])


def make(boards, title, **more):
    return boards.create("default", **{"title": title, "body": None, "assignee": None, "priority": 0, "parents": [],
                                       "triage": False, "author": "Phillip", **more})


def test_search_goes_through_every_task(boards):
    first = make(boards, "Fix the 50% porch light")
    second = make(boards, "Call the bank", body="It's about the porch loan")
    third = make(boards, "Water the plants", assignee="default")
    boards.comment("default", third["id"], "The porch ones too", "Phillip")
    boards.move("default", first["id"], "done", "Swapped the bulb")
    found, more = boards.search("default", "PORCH", None, UNSET, 0, 10)
    assert {t["id"] for t in found} == {first["id"], second["id"], third["id"]} and not more
    assert found[-1]["id"] == first["id"]  # finished ones last
    matches = {t["id"]: t.get("match") for t in found}
    assert matches[first["id"]] is None and "porch loan" in matches[second["id"]] and "porch ones" in matches[third["id"]]
    assert [t["id"] for t in boards.search("default", "50%", None, UNSET, 0, 10)[0]] == [first["id"]]
    assert boards.search("default", "5_%", None, UNSET, 0, 10)[0] == []
    assert [t["id"] for t in boards.search("default", "", "done", UNSET, 0, 10)[0]] == [first["id"]]
    assert [t["id"] for t in boards.search("default", "", None, "default", 0, 10)[0]] == [third["id"]]
    page, more = boards.search("default", "", None, UNSET, 0, 2)
    assert len(page) == 2 and more
    assert boards.counts("default")["done"] == 1


def test_due_date_model_and_thinking(boards):
    import inspect
    from hermes_cli import kanban_db
    if "due_at" not in inspect.signature(kanban_db.create_task).parameters:
        pytest.skip("this Hermes has no due dates")
    made = make(boards, "x", due_at=1_800_000_000, model="demo/fast", provider="openrouter", effort="high",
                goal=True, max_minutes=30)
    assert made["due_at"] == 1_800_000_000 and made["model"] == "demo/fast"
    detail = boards.task("default", made["id"])["task"]
    assert detail["effort"] == "high" and detail["goal"] is True and detail["max_minutes"] == 30
    boards.edit("default", made["id"], title=None, body=None, priority=None, due_at=None, model=None, effort=None)
    detail = boards.task("default", made["id"])["task"]
    assert detail["due_at"] is None and detail["model"] is None and detail["effort"] is None


def test_blocked_says_what_it_needs_and_an_answer_sends_it_on(boards):
    made = make(boards, "Pick a venue", assignee="default")
    boards.move("default", made["id"], "ready")
    assert boards.move("default", made["id"], "blocked", "Lakeside or Mill House?")["needs"] == "Lakeside or Mill House?"
    got = boards.answer("default", made["id"], "Lakeside", "Phillip")
    assert got["status"] in ("ready", "todo") and got["needs"] is None and got["comments"] == 1
    with pytest.raises(KanbanError):
        boards.answer("default", made["id"], "Again", "Phillip")


def test_files_on_a_task(boards, tmp_path):
    made = make(boards, "x")
    source = tmp_path / "plan.txt"
    source.write_bytes(b"the plan")
    assert boards.attach("default", made["id"], source, "plan.txt", "text/plain", "Phillip")["attachments"] == 1
    [f] = boards.task("default", made["id"])["attachments"]
    assert f["name"] == "plan.txt" and f["size"] == 8
    got = boards.read_file("default", made["id"], f["id"], 0)
    assert base64.b64decode(got["data"]) == b"the plan" and got["done"]
    other = make(boards, "y")
    with pytest.raises(KanbanError):
        boards.read_file("default", other["id"], f["id"], 0)  # only its own task's files
    assert boards.detach("default", made["id"], f["id"])["attachments"] == 0


def test_steps_log_and_delete(boards):
    first, second = make(boards, "One"), make(boards, "Two")
    last = make(boards, "Three", parents=[first["id"], second["id"]])
    boards.move("default", first["id"], "done", "ok")
    assert boards.card("default", last["id"])["steps"] == {"done": 1, "total": 2}
    with pytest.raises(KanbanError) as err:
        boards.log("default", last["id"])
    assert err.value.code == "NO_LOG"
    path = kanban_db.worker_log_path(last["id"], board="default")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\x1b[32mhello\x1b[0m\n")
    assert boards.log("default", last["id"]) == {"text": "hello\n", "truncated": False}
    kept = []
    boards.delete("default", last["id"], lambda board, task_id, task: kept.append(task))
    assert kept[0]["task"]["title"] == "Three"
    with pytest.raises(KanbanError):
        boards.card("default", last["id"])


def test_boards(boards):
    slug = boards.create_board("House Work", "Jobs at home", "🏠", "#22c55e")
    assert slug == "house-work" and boards.create_board("House work", None, None, None) == "house-work-2"
    boards.edit_board(slug, {"name": "House"})
    row = next(b for b in boards.boards() if b["slug"] == slug)
    assert row["name"] == "House" and row["color"] == "#22c55e" and row["open"] == 0
    boards.use_board(slug)
    assert boards.resolve(None) == slug
    boards.archive_board(slug)
    assert slug not in [b["slug"] for b in boards.boards()] and boards.resolve(None) == "default"
    with pytest.raises(KanbanError):
        boards.archive_board("default")


def test_hermes_model_list_and_helpers_are_there(boards):
    assert isinstance(boards.models(), list)
    made = make(boards, "x")
    with pytest.raises(KanbanError) as err:
        boards.assist("default", made["id"], "specify", "Phillip")  # only in Triage; no model is called
    assert err.value.code == "MOVE_REFUSED"
    api = boards._dashboard_api()
    assert all(hasattr(api, n) for n in ("specify_task_endpoint", "decompose_task_endpoint", "estimate_task_endpoint"))
