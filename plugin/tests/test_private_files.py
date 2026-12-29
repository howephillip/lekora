"""Files the agent makes in private chats (lekora/private_files.py) and ``private.file.begin``'s ``replaces``,
with the real encrypted store and gateway, the real room's turn handling, and a stand-in for the model that
calls the file tools. Offering and calling them through Hermes is in test_private_files_hermes.py."""

import asyncio
import base64
import json
import uuid

import pytest

pytest.importorskip("cryptography")

from lekora import private_files  # noqa: E402
from lekora.private_room import PrivateRoomError  # noqa: E402
from lekora.private_tools import ToolRoom  # noqa: E402
from test_private_gateway import SECRET, World, chat, quick_scrypt  # noqa: E402, F401
from test_private_jobs import Times  # noqa: E402


class Scripted(ToolRoom):
    """The real room's turn, shelf and history calls; ``script(call, files)`` stands in for the model."""

    script = staticmethod(lambda call, files: "Fine.")
    seen: list = []

    def available(self):
        return True, ""

    def _in_profile(self, work):
        return work()

    def _ask(self, turn, chat_id, text, files, past, notes, recalled, offered, share, streamed, emit):
        Scripted.seen.append({name: data for name, _, data in files})

        def call(tool, /, **args):
            return json.loads(private_files._run(tool, args))
        said = Scripted.script(call, text)
        streamed.append(said)
        emit(said)
        return said, ""


@pytest.fixture
async def world(tmp_path):
    Scripted.script, Scripted.seen = staticmethod(lambda call, text: "Fine."), []
    w = World(tmp_path)
    w.gateway = w.make(room=Scripted)
    yield w
    await w.gateway.close()


def script(work):
    Scripted.script = staticmethod(work)


async def opened(world, goal=""):
    conn = await world.phone()
    return conn, await world.project(conn, goal=goal)


async def download(world, conn, file_id):
    out, offset = b"", 0
    while True:
        part = await world.ask(conn, "private.file.read", file_id=file_id, offset=offset)
        out += base64.b64decode(part["data"])
        offset = len(out)
        if part["done"]:
            return out.decode()


async def project_files(world, conn, project_id):
    return (await world.ask(conn, "private.project.get", project_id=project_id))["files"]


def everywhere_outside_the_store(world, word):
    return [str(p) for p in world.on_disk(word)]


async def test_a_made_app_is_on_the_reply_and_in_the_project_and_nowhere_in_the_clear(world, caplog):
    conn, project_id = await opened(world)
    chat_id = chat()
    results = []

    def make(call, text):
        results.append(call("lekora_create_artifact", title=f"{SECRET} calculator", kind="html",
                            content=f"<html>{SECRET} = 1 + 1</html>"))
        return "Here it is."
    script(make)
    await world.send(conn, chat_id, "make me a calculator", project_id)
    await world.settle()
    assert results[0]["success"], results
    reply = (await world.messages(conn, chat_id))[-1]
    (made,) = reply["files"]
    assert reply["role"] == "assistant" and made["name"] == f"{SECRET} calculator.html"
    assert made["made_by"] == "ted" and made["mime"] == "text/html" and made["source"] == "agent"
    assert made["file_id"] == results[0]["artifact_id"]
    pushed = [m["message"] for m in conn.of("private.message") if m["message"]["role"] == "assistant"]
    assert pushed[-1]["files"] == [made]
    assert await download(world, conn, made["file_id"]) == f"<html>{SECRET} = 1 + 1</html>"
    assert await project_files(world, conn, project_id) == [made]
    listed = await world.ask(conn, "private.list")
    assert listed["projects"][0]["files"] == 1 and "made" not in listed["chats"][0]
    assert everywhere_outside_the_store(world, SECRET) == []
    assert SECRET not in caplog.text


async def test_change_it_later_from_this_chat_and_from_another_of_the_project(world):
    conn, project_id = await opened(world)
    first, second = chat(), chat()
    made = {}

    def make(call, text):
        made.update(call("lekora_send_file", name="plan.md", content="one\ntwo\n"))
        return "Sent."
    script(make)
    await world.send(conn, first, "write a plan", project_id)
    await world.settle()

    def change(call, text):
        assert call("lekora_edit_artifact", artifact_id=made["artifact_id"],
                    edits=[{"find": "two", "replace": "three"}])["success"]
        assert call("lekora_read_artifact", artifact_id="plan.md")["content"] == "one\nthree\n"
        assert call("lekora_update_artifact", artifact_id=made["artifact_id"], content="four\n")["success"]
        listed = call("lekora_list_artifacts")["artifacts"]
        assert [(a["title"], a["yours"]) for a in listed] == [("plan.md", True)]
        return "Changed."
    for chat_id in (first, second):
        if chat_id == second:            # put it back, then change it from the other chat
            def change_back(call, text):
                assert call("lekora_update_artifact", artifact_id=made["artifact_id"], content="one\ntwo\n")["success"]
                return "ok"
            script(change_back)
            await world.send(conn, first, "back")
            await world.settle()
        script(change)
        await world.send(conn, chat_id, "change it", project_id)
        await world.settle()
        reply = (await world.messages(conn, chat_id))[-1]
        assert reply["role"] == "assistant" and [f["file_id"] for f in reply["files"]] == [made["artifact_id"]], reply
        assert reply["files"][0]["updated_at"]
    assert await download(world, conn, made["artifact_id"]) == "four\n"
    assert len(await project_files(world, conn, project_id)) == 1
    # What the agent is handed each turn is the new content.
    script(lambda call, text: "ok")
    await world.send(conn, second, "what's in it?")
    await world.settle()
    assert Scripted.seen[-1]["Project file - plan.md"] == b"four\n"


async def test_another_agent_reads_it_but_cannot_change_it(world):
    conn, project_id = await opened(world)
    script(lambda call, text: call("lekora_send_file", name="a.txt", content="ted's")["artifact_id"])
    await world.send(conn, chat("ted"), "make", project_id)
    await world.settle()
    file_id = (await project_files(world, conn, project_id))[0]["file_id"]
    tried = []

    def other(call, text):
        tried.append(call("lekora_project_files", file=file_id))
        tried.append(call("lekora_update_artifact", artifact_id=file_id, content="mine now"))
        tried.append(call("lekora_project_files"))
        return "ok"
    script(other)
    await world.send(conn, chat("default"), "change ted's", project_id)
    await world.settle()
    assert tried[0]["content"] == "ted's" and tried[0]["from"] == "made by ted"
    assert not tried[1]["success"] and "you made" in tried[1]["error"]
    assert [f["name"] for f in tried[2]["files"]] == ["a.txt"]
    assert await download(world, conn, file_id) == "ted's"


async def test_no_path_reads_the_computer_and_only_this_projects_files_are_seen(world, tmp_path):
    outside = tmp_path / "outside.txt"
    outside.write_text("on the computer")
    conn, project_id = await opened(world)
    other_project = await world.project(conn, name="Other")
    theirs = await world.upload(conn, b"another project's", "theirs.txt", project_id=other_project)
    tried = []

    def look(call, text):
        tried.append(call("lekora_send_file", path=str(outside)))
        tried.append(call("lekora_send_file", name=str(outside), content="x"))
        tried.append(call("lekora_read_artifact", artifact_id=str(outside)))
        tried.append(call("lekora_project_files", file=theirs["file_id"]))
        tried.append(call("lekora_send_file", file_id=theirs["file_id"]))
        tried.append(call("lekora_send_file", name="scan.pdf", content="%PDF"))
        return "ok"
    script(look)
    await world.send(conn, chat(), "look", project_id)
    await world.settle()
    assert [r["success"] for r in tried] == [False, True, False, False, False, False], tried
    assert tried[1]["name"] == "outside.txt"              # a name's folders are dropped; nothing was read
    assert "on the computer" not in json.dumps(tried)


async def test_a_reply_that_fails_or_is_stopped_after_making_a_file_still_shows_it(world):
    conn, project_id = await opened(world)
    failing, stopping = chat(), chat()

    def fail(call, text):
        call("lekora_send_file", name="half.txt", content="made before it failed")
        raise PrivateRoomError("The AI model didn't answer.", "MODEL")
    script(fail)
    await world.send(conn, failing, "make", project_id)
    await world.settle()
    messages = await world.messages(conn, failing)
    assert [m["role"] for m in messages] == ["user", "assistant", "notice"]
    assert messages[1]["text"] == "" and messages[1]["files"][0]["name"] == "half.txt"
    assert messages[2]["notice"] == "failed"

    def stop(call, text):
        call("lekora_send_file", name="stopped.txt", content="x")
        asyncio.run_coroutine_threadsafe(world.ask(conn, "private.stop", chat_id=stopping), loop).result(10)
        return "partial"
    loop = asyncio.get_running_loop()
    script(stop)
    await world.send(conn, stopping, "make", project_id)
    await world.settle()
    reply = (await world.messages(conn, stopping))[-1]
    assert reply["role"] == "assistant" and reply["files"][0]["name"] == "stopped.txt"


async def test_locking_mid_reply_still_saves_the_file(world):
    conn, project_id = await opened(world)
    chat_id = chat()
    loop = asyncio.get_running_loop()

    def lock_then_work(call, text):
        asyncio.run_coroutine_threadsafe(world.ask(conn, "private.lock"), loop).result(10)
        made = call("lekora_send_file", name="late.txt", content="written while locked")
        assert call("lekora_read_artifact", artifact_id=made["artifact_id"])["success"]
        return "done"
    script(lock_then_work)
    await world.send(conn, chat_id, "make", project_id)
    await world.settle()
    assert not [m for m in conn.of("private.message") if m["message"]["role"] == "assistant"]
    again = await world.phone()
    assert (await world.messages(again, chat_id))[-1]["files"][0]["name"] == "late.txt"


async def test_limits(world, monkeypatch):
    conn, project_id = await opened(world)
    monkeypatch.setattr(private_files, "MAX_FILE_BYTES", 10)
    tried = []

    def many(call, text):
        tried.append(call("lekora_send_file", name="big.txt", content="x" * 11))
        tried.extend(call("lekora_send_file", name=f"{n}.txt", content="x") for n in range(11))
        return "ok"
    script(many)
    await world.send(conn, chat(), "make", project_id)
    await world.settle()
    assert [r["success"] for r in tried] == [False] + [True] * 10 + [False], tried
    assert len(await project_files(world, conn, project_id)) == 10


async def test_a_made_file_can_be_removed_from_the_project_and_goes_with_its_chat(world):
    conn, project_id = await opened(world)
    chat_id = chat()
    script(lambda call, text: call("lekora_send_file", name=f"{len(text)}.txt", content="x")["name"])
    await world.send(conn, chat_id, "a", project_id)
    await world.send(conn, chat_id, "bb")
    await world.settle()
    first, _ = await project_files(world, conn, project_id)
    assert (await world.ask(conn, "private.project.file.remove", project_id=project_id,
                            file_id=first["file_id"]))["file_id"] == first["file_id"]
    assert [f["name"] for f in await project_files(world, conn, project_id)] == ["2.txt"]
    assert (await world.ask(conn, "private.file.read", file_id=first["file_id"], offset=0))["code"] == "UNKNOWN_FILE"
    await world.ask(conn, "private.delete", chat_id=chat_id)
    assert await project_files(world, conn, project_id) == []


async def test_a_job_makes_a_file_on_its_report_while_locked(world, clock):
    await world.gateway.close()
    world.gateway = world.make(room=Scripted, times=Times(clock))
    conn, project_id = await opened(world)
    chat_id = chat()
    await world.upload(conn, b"the budget is 10", "budget.txt", project_id=project_id)
    script(lambda call, text: "ok")
    await world.send(conn, chat_id, "hello", project_id)
    await world.settle()

    def job(call, text):
        budget = call("lekora_project_files", file="budget.txt")["content"]
        made = call("lekora_create_artifact", title="Report", kind="markdown", content=budget)
        assert call("lekora_edit_artifact", artifact_id=made["artifact_id"],
                    edits=[{"find": "10", "replace": "12"}])["success"]
        return "Reported."
    script(job)
    await world.ask(conn, "private.job.create", chat_id=chat_id, prompt="report")
    await world.until(lambda: any(m["message"].get("job_id") for m in conn.of("private.message")))
    await world.settle()
    report = [m["message"] for m in conn.of("private.message") if m["message"].get("job_id")][-1]
    (made,) = report["files"]
    assert made["name"] == "Report.md" and made["made_by"] == "ted"
    assert await download(world, conn, made["file_id"]) == "the budget is 12"
    assert (await world.messages(conn, chat_id))[-1]["files"] == [made]
    assert conn.of("private.changed")[-1] == {"what": "projects", "project_id": project_id}


async def test_a_deleted_jobs_run_keeps_nothing_it_made(world, clock):
    await world.gateway.close()
    world.gateway = world.make(room=Scripted, times=Times(clock))
    conn, project_id = await opened(world)
    chat_id, loop = chat(), asyncio.get_running_loop()

    def job(call, text):
        call("lekora_send_file", name="draft.txt", content="x")
        job_id = asyncio.run_coroutine_threadsafe(
            world.ask(conn, "private.job.list"), loop).result(10)["jobs"][0]["id"]
        asyncio.run_coroutine_threadsafe(world.gateway.jobs.delete(job_id), loop)
        import time
        time.sleep(0.3)
        return "done"
    script(job)
    await world.ask(conn, "private.job.create", chat_id=chat_id, project_id=project_id, prompt="draft")
    await world.until(lambda: conn.of("private.job.deleted"))
    await world.settle()
    assert await project_files(world, conn, project_id) == []


# ---- what was sent in the project's chats ---------------------------------------------------

async def test_files_sent_in_a_projects_chats_are_in_its_files(world):
    conn, project_id = await opened(world)
    elsewhere = await world.project(conn, name="Other")
    first, second = chat(), chat("default")
    other = await world.phone("ipad")
    sent = await world.upload(conn, b"from my phone", "receipt.txt", chat_id=first, project_id=project_id)
    await world.upload(conn, b"picked, never sent", "unsent.txt", chat_id=first, project_id=project_id)
    await world.send(conn, first, "look", project_id, files=[sent["file_id"]])
    await world.settle()
    for phone in (conn, other):
        assert {"what": "projects", "project_id": project_id} in phone.of("private.changed")
    assert await project_files(world, conn, project_id) == [{**sent, "added": False}]
    assert await project_files(world, conn, elsewhere) == []
    got = await world.ask(conn, "private.project.get", project_id=project_id)
    assert got["project"]["files"] == 1

    # Another chat of the project: the agent can list and open it, but it isn't sent along unasked.
    tried = []

    def look(call, text):
        tried.append(call("lekora_project_files"))
        tried.append(call("lekora_project_files", file="receipt.txt"))
        tried.append(call("lekora_send_file", file_id=sent["file_id"]))
        return "ok"
    script(look)
    await world.send(conn, second, "what did I send?", project_id)
    await world.settle()
    assert [f["name"] for f in tried[0]["files"]] == ["receipt.txt"]
    assert tried[1]["content"] == "from my phone" and tried[2]["success"]
    assert not any("receipt" in name for name in Scripted.seen[-1])
    assert (await world.messages(conn, second))[-1]["files"] == [sent]
    assert await project_files(world, conn, project_id) == [{**sent, "added": False}]

    refused = await world.ask(conn, "private.project.file.remove", project_id=project_id, file_id=sent["file_id"])
    assert refused["code"] == "UNKNOWN_FILE" and "chat" in refused["reason"]
    assert (await world.ask(conn, "private.project.file.remove", project_id=elsewhere,
                            file_id=sent["file_id"]))["code"] == "UNKNOWN_FILE"
    await world.ask(conn, "private.delete", chat_id=first)
    assert await project_files(world, conn, project_id) == []


# ---- the user's own edits -------------------------------------------------------------------

async def replace(world, conn, file_id, data, name="notes.md", **where):
    begun = await world.ask(conn, "private.file.begin", name=name, size=len(data), replaces=file_id, **where)
    if "code" in begun:
        return begun
    await world.ask(conn, "private.file.chunk", upload_id=begun["upload_id"], offset=0,
                    data=base64.b64encode(data).decode())
    return await world.ask(conn, "private.file.end", upload_id=begun["upload_id"])


async def test_the_user_edits_their_own_text_file_in_a_project_and_a_chat(world):
    conn, project_id = await opened(world)
    chat_id = chat()
    mine = await world.upload(conn, b"old project words", "notes.md", project_id=project_id)
    attached = await world.upload(conn, b"old chat words", "list.txt", chat_id=chat_id, project_id=project_id)
    script(lambda call, text: "ok")
    await world.send(conn, chat_id, "read them", files=[attached["file_id"]])
    await world.settle()
    other = await world.phone("ipad")

    done = await replace(world, conn, mine["file_id"], f"{SECRET} new".encode(), project_id=project_id)
    assert done["file"]["file_id"] == mine["file_id"] and done["file"]["size"] == len(f"{SECRET} new")
    assert done["file"]["created_at"] == mine["created_at"] and done["file"]["updated_at"]
    assert other.of("private.changed")[-1] == {"what": "projects", "project_id": project_id}
    assert await download(world, conn, mine["file_id"]) == f"{SECRET} new"
    listed = [f["file_id"] for f in await project_files(world, conn, project_id)]
    assert listed == [mine["file_id"], attached["file_id"]]
    assert (await replace(world, conn, attached["file_id"], b"new chat words", "list.txt"))["file"]
    assert (await world.messages(conn, chat_id))[0]["files"][0]["size"] == len(b"new chat words")

    await world.send(conn, chat_id, "again")
    await world.settle()
    assert Scripted.seen[-1]["Project file - notes.md"] == f"{SECRET} new".encode()
    assert Scripted.seen[-1]["Earlier in this chat - list.txt"] == b"new chat words"
    assert everywhere_outside_the_store(world, SECRET) == []


async def test_only_the_users_own_files_can_be_replaced_and_half_an_edit_changes_nothing(world):
    conn, project_id = await opened(world)
    other_project = await world.project(conn, name="Other")
    world.copies[("ted", "s1")] = ("Old chat", [{"role": "user", "text": "hi"}])
    copied = (await world.ask(conn, "private.project.chat.copy", project_id=project_id, profile_id="ted",
                              session_id="s1"))["file"]
    script(lambda call, text: call("lekora_send_file", name="a.txt", content="x")["name"])
    await world.send(conn, chat(), "make", project_id)
    await world.settle()
    made = next(f for f in await project_files(world, conn, project_id) if f.get("made_by"))
    mine = await world.upload(conn, b"keep me", "notes.md", project_id=project_id)
    for file_id in (copied["file_id"], made["file_id"]):
        assert (await replace(world, conn, file_id, b"no", project_id=project_id))["code"] == "INVALID_FILE"
    for where in ({"project_id": other_project}, {"chat_id": chat()}):
        assert (await replace(world, conn, mine["file_id"], b"no", **where))["code"] == "UNKNOWN_FILE"
    assert (await replace(world, conn, "pf_" + uuid.uuid4().hex, b"no"))["code"] == "UNKNOWN_FILE"
    begun = await world.ask(conn, "private.file.begin", name="notes.md", size=100, replaces=mine["file_id"])
    await world.ask(conn, "private.file.chunk", upload_id=begun["upload_id"], offset=0,
                    data=base64.b64encode(b"half").decode())
    assert (await world.ask(conn, "private.file.end", upload_id=begun["upload_id"]))["code"] == "INVALID_FILE"
    assert await download(world, conn, mine["file_id"]) == "keep me"

    # Nor can an agent change what the user added.
    tried = []

    def change(call, text):
        tried.append(call("lekora_update_artifact", artifact_id="notes.md", content="mine now"))
        tried.append(call("lekora_edit_artifact", artifact_id=mine["file_id"], edits=[{"find": "keep", "replace": "lose"}]))
        return "ok"
    script(change)
    await world.send(conn, chat(), "change my notes", project_id)
    await world.settle()
    assert [r["success"] for r in tried] == [False, False] and all("you made" in r["error"] for r in tried), tried
    assert await download(world, conn, mine["file_id"]) == "keep me"


def test_an_svg_goes_to_the_model_as_words_not_as_a_picture():
    from lekora.private_room import _message
    assert "<svg>tree</svg>" in _message("look", [("tree.svg", "image/svg+xml", b"<svg>tree</svg>")], "", None)


def test_a_replacement_that_fails_part_way_leaves_the_old(tmp_path):
    from lekora.private_history import PrivateHistory
    history = PrivateHistory(tmp_path / "p", "inst_a")
    session = history.create("274915", bytes(32))
    record = history.add_file("c", "ted", "a.txt", b"old", "text/plain")

    class Breaks:
        def read(self, size):
            raise OSError("gone")
    with pytest.raises(Exception):
        history.replace_file(record, Breaks())
    assert history.read_file(session, record["file_id"]) == b"old"
