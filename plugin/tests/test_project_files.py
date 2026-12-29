"""Files the user adds to a project, and its documents (docs/projects.md, protocol §33), over a
stand-in Hermes."""

from pathlib import Path

import pytest

from lekora import projects as projects_module
from lekora.artifacts import Artifacts
from lekora.continuity import MemoryRecords
from lekora.plugin import LekoraConfig, LekoraService
from lekora.projects import NOTE_START, renote
from tests.test_files import ask, fgw, file_store, phone, upload  # noqa: F401  (fixtures)
from tests.test_gateway import PROFILES, recv
from tests.test_kanban import FakeBoards
from tests.test_projects import NOTE, Bridge, World

DEFAULT = {"profile_id": "default", "name": "Hermes", "avatar": "sparkles"}
READ = " Read them with the lekora_project_files tool, or `lekora project-files`."


@pytest.fixture
async def world(fgw, store):
    fgw._profiles = lambda: [*PROFILES, DEFAULT]  # the phone uploads a project's files to Default
    made = World(fgw, store)
    fgw.artifacts = Artifacts(store, fgw.publish_artifact_message, fgw.publish_artifact_changed)
    fgw.artifacts.key = fgw.phone_key
    yield made
    if made.ws is not None:
        await made.ws.close()


async def send_up(world, name="plan.md", data=b"# Walls", profile="default"):
    """An upload as the phone does it, over its own connection."""
    ws = await phone(world.gw, world.store)
    try:
        return await upload(ws, world.store, name, data, profile=profile)
    finally:
        await ws.close()


async def add(world, project, file, **more):
    return await world.ask("projects.files.add", {"project_id": project["project_id"],
                                                  "file_id": file["file_id"], **more})


async def remove(world, project, file):
    return await world.ask("projects.files.remove", {"project_id": project["project_id"], "file_id": file["file_id"]})


def names(entries):
    return [e.get("name") or e["title"] for e in entries]


async def test_adding_and_removing_a_file(world, clock):
    shed = await world.project()
    got = await world.get(shed)
    assert (got["files"], got["documents"], got["can_add_files"]) == ([], [], True)
    plan = await send_up(world)
    clock.advance(minutes=1)
    at = int(clock().timestamp())
    entry = {**plan, "added": True, "at": at}
    assert await add(world, shed, plan) == {"project_id": shed["project_id"], "file": entry}
    assert await world.pushed() is not None, "every phone asks again"
    got = await world.get(shed)
    assert got["files"] == [entry] and got["project"]["updated_at"] == at

    clock.advance(minutes=1)
    assert (await add(world, shed, plan))["file"] == entry, "adding it again answers the same"
    assert (await world.get(shed))["project"]["updated_at"] == at, "and changes nothing"

    assert await remove(world, shed, plan) == {"project_id": shed["project_id"], "file_id": plan["file_id"]}
    assert (await world.get(shed))["files"] == []
    assert Path(world.gw.files.path_of(world.gw.files.ready(plan["file_id"]))).read_bytes() == b"# Walls", "kept"
    assert (await remove(world, shed, plan))["code"] == "UNKNOWN_FILE"


async def test_replacing_a_text_file(world, clock):
    shed = await world.project()
    old, other = await send_up(world, "notes.md", b"one"), await send_up(world, "other.md", b"x")
    await add(world, shed, old)
    clock.advance(minutes=1)
    await add(world, shed, other)
    clock.advance(minutes=1)
    new = await send_up(world, "notes.md", b"two")
    assert (await add(world, shed, new, replaces=old["file_id"]))["file"]["file_id"] == new["file_id"]
    assert [f["file_id"] for f in (await world.get(shed))["files"]] == [new["file_id"], other["file_id"]]
    assert (await add(world, shed, new, replaces=old["file_id"]))["file"]["file_id"] == new["file_id"], "sent again"
    assert (await add(world, shed, new, replaces=new["file_id"]))["file"]["file_id"] == new["file_id"]
    assert [f["file_id"] for f in (await world.get(shed))["files"]] == [new["file_id"], other["file_id"]]
    third = await send_up(world, "third.md", b"three")
    for gone in (old["file_id"], "f_nope", "", 7, ["x"]):
        assert (await add(world, shed, third, replaces=gone))["code"] == "UNKNOWN_FILE", gone
    assert len((await world.get(shed))["files"]) == 2
    await add(world, shed, new, replaces=other["file_id"])  # both already there: the other one goes
    assert [f["file_id"] for f in (await world.get(shed))["files"]] == [new["file_id"]]


async def test_every_error(world, store, monkeypatch):
    shed = await world.project()
    good = await send_up(world)
    for type_ in ("projects.files.add", "projects.files.remove"):
        assert (await world.ask(type_, {"project_id": "p_nope", "file_id": good["file_id"]}))["code"] \
            == "UNKNOWN_PROJECT"
    half = world.gw.files.begin_upload("default", "half.txt", "text/plain", 5)
    for bad in ({"file_id": "f_nope"}, half, {"file_id": None}, {"file_id": 3}):
        assert (await add(world, shed, {"file_id": bad["file_id"]}))["code"] == "UNKNOWN_FILE", bad
    assert (await add(world, shed, await send_up(world, profile="coder")))["code"] == "INVALID_REQUEST"
    sent_by_agent = world.gw.files.add_agent_file("default", store.path, "made.pdf")
    assert (await add(world, shed, sent_by_agent))["code"] == "INVALID_REQUEST", "not uploaded"
    assert (await world.get(shed))["files"] == []

    monkeypatch.setattr(projects_module, "MAX_ADDED_FILES", 2)
    second, third = await send_up(world, "b.md"), await send_up(world, "c.md")
    await add(world, shed, good)
    await add(world, shed, second)
    assert (await add(world, shed, third))["code"] == "INVALID_REQUEST"
    assert "file" in await add(world, shed, good), "one already there is no extra one"
    assert "file" in await add(world, shed, third, replaces=second["file_id"]), "nor is a swap"
    assert len((await world.get(shed))["files"]) == 2


async def test_added_and_chat_files_together(world, clock):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    early = await send_up(world, "early.txt", b"1", profile="coder")
    await world.say("coder", "see", files=[early["file_id"]])
    clock.advance(minutes=1)
    plan = await send_up(world)
    await add(world, shed, plan)
    clock.advance(minutes=1)
    late = await send_up(world, "late.txt", b"2", profile="coder")
    await world.say("coder", "and", files=[late["file_id"]])
    files = (await world.get(shed))["files"]
    assert [(f["name"], f["added"]) for f in files] == [("late.txt", False), ("plan.md", True), ("early.txt", False)]
    assert "profile_id" not in files[1] and "session_id" not in files[1]

    await world.say("coder", "the plan again", files=[plan["file_id"]])
    files = (await world.get(shed))["files"]
    assert [f["name"] for f in files] == ["late.txt", "plan.md", "early.txt"], "one per file"
    assert files[1]["added"] is True and "profile_id" not in files[1], "the added one wins"
    assert [f.get("by_user") for f in files] == [True, None, True], "the user sent the chat ones"


async def test_a_removed_file_stays_off_even_when_a_chat_sent_it(world, clock):
    shed = await world.project()
    other = await world.project("Other")
    await world.put(shed, "coder", "c-now")
    plan = await send_up(world)
    await add(world, shed, plan)
    await add(world, other, plan)
    clock.advance(minutes=1)
    await world.say("coder", "the plan", files=[plan["file_id"]])
    note = world.gw.projects.note("coder")
    assert '"plan.md"' in note

    assert await remove(world, shed, plan) == {"project_id": shed["project_id"], "file_id": plan["file_id"]}
    assert (await world.get(shed))["files"] == []
    assert world.gw.projects.chat_files("coder")["files"] == [], "nor in the agent's list"
    assert "plan.md" not in world.gw.projects.note("coder")
    assert [f["name"] for f in (await world.get(other))["files"]] == ["plan.md"], "only off this one"
    assert (await remove(world, shed, plan))["code"] == "UNKNOWN_FILE"
    clock.advance(minutes=1)
    await world.say("coder", "again", files=[plan["file_id"]])
    assert (await world.get(shed))["files"] == [], "sent again, still off"

    await add(world, shed, plan)
    assert [(f["name"], f["added"]) for f in (await world.get(shed))["files"]] == [("plan.md", True)]
    assert [f["name"] for f in world.gw.projects.chat_files("coder")["files"]] == ["plan.md"]


async def test_a_removed_file_no_longer_goes_to_other_agents(world, clock):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    plan = await send_up(world)
    await add(world, shed, plan)
    await world.say("assistant", "hi")
    await world.put(shed, "assistant", "a-permit")
    world.records.current_ids["assistant"] = "a-permit"
    await world.say("assistant", "the plan", files=[plan["file_id"]])
    assert world.gw.projects.lists_file(plan["file_id"])
    await remove(world, shed, plan)
    assert not world.gw.projects.lists_file(plan["file_id"])


async def test_an_agents_file_isnt_the_users(world, store):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    made = world.gw.files.add_agent_file("coder", store.path, "made.pdf")
    store.append_event("coder", "chat.message", {"role": "assistant", "text": "here", "session": "c-now",
                                                 "files": [made]})
    [entry] = (await world.get(shed))["files"]
    assert entry["file_id"] == made["file_id"] and "by_user" not in entry


async def test_an_edited_files_old_version_doesnt_come_back(world, clock):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    old = await send_up(world, "notes.md", b"one")
    await add(world, shed, old)
    await world.say("coder", "see", files=[old["file_id"]])
    new = await send_up(world, "notes.md", b"two")
    await add(world, shed, new, replaces=old["file_id"])
    assert [f["file_id"] for f in (await world.get(shed))["files"]] == [new["file_id"]]


async def test_an_added_file_goes_to_any_agent(world):
    shed = await world.project()
    plan = await send_up(world)
    unadded = await send_up(world, "private.md")
    await add(world, shed, plan)
    for agent in ("coder", "assistant"):  # neither chat is in the project: still fine
        await world.say(agent, "read this", files=[plan["file_id"]])
        profile, text, given, _ = world.gw.received[-1]
        assert profile == agent and [g["name"] for g in given] == ["plan.md"]
        assert Path(given[0]["path"]).read_bytes() == b"# Walls"

    ws = await phone(world.gw, world.store)

    async def refused(files, msg_id):
        got = await ask(ws, world.store, "chat.send", {"text": "hi", "files": files}, msg_id=msg_id)
        while got["type"] not in ("error", "chat.message"):  # (a "projects.changed" from another request)
            got = await recv(ws)
        return got["data"].get("code")

    assert await refused([unadded["file_id"]], "n1") == "UNKNOWN_FILE", "not added: only its own agent's"
    assert await refused([plan["file_id"], unadded["file_id"]], "n2") == "UNKNOWN_FILE"
    half = world.gw.files.begin_upload("default", "half.txt", "text/plain", 5)
    world.store.add_project_file("default", shed["project_id"], half["file_id"])
    assert await refused([half["file_id"]], "n3") == "UNKNOWN_FILE", "unfinished"
    await remove(world, shed, plan)
    assert await refused([plan["file_id"]], "n4") == "UNKNOWN_FILE", "taken off the project"
    await ws.close()


async def test_a_file_from_a_projects_chat_goes_to_any_agent(world, monkeypatch):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    sent = await send_up(world, "cuts.txt", b"2x4", profile="coder")
    voice = await send_up(world, "note.m4a", b"sound", profile="coder")
    elsewhere = await send_up(world, "paint.txt", b"blue", profile="coder")
    unsent = await send_up(world, "draft.txt", b"-", profile="coder")
    await world.say("coder", "see", files=[sent["file_id"]])
    await world.say("coder", "", files=[voice["file_id"]], voice={"duration": 1.0, "waveform": [0.5]})
    world.records.current_ids["coder"] = "c-paint"  # a chat in no project
    await world.say("coder", "see", files=[elsewhere["file_id"]])

    await world.say("assistant", "read this", files=[sent["file_id"]])  # no re-upload
    profile, _, given, _ = world.gw.received[-1]
    assert profile == "assistant" and Path(given[0]["path"]).read_bytes() == b"2x4"

    ws = await phone(world.gw, world.store)

    async def refused(file, msg_id):
        got = await ask(ws, world.store, "chat.send", {"text": "hi", "files": [file["file_id"]]},
                        profile="assistant", msg_id=msg_id)
        while got["type"] not in ("error", "chat.message"):
            got = await recv(ws)
        return got["data"].get("code")

    for n, unlisted in enumerate((voice, elsewhere, unsent)):
        assert await refused(unlisted, f"u{n}") == "UNKNOWN_FILE", unlisted["name"]
    world.records.current_ids["coder"] = "c-now"
    world.records.compress("coder", "c-now", "c-now-2")
    await world.get(shed)
    assert await refused(sent, "s1") is None, "still listed once Hermes shortens the chat"
    await world.put(None, "coder", "c-now-2")
    assert await refused(sent, "s2") == "UNKNOWN_FILE", "the chat left the project"
    await ws.close()

    monkeypatch.setattr(world.gw.projects, "lists_file", lambda f: pytest.fail("an agent's own file"))
    await world.say("coder", "mine", files=[unsent["file_id"]])


async def test_the_note_cuts_long_names(world):
    shed = await world.project()
    await world.put(shed, "coder", "current")
    await add(world, shed, await send_up(world, "a" * 100 + ".md"))
    await world.gw.artifacts.create("coder", "t" * 100, "text", "x")
    note = world.gw.projects.note("coder")
    assert f'"{"a" * 59}\u2026", "{"t" * 59}\u2026".' + READ in note


async def test_deleting_the_project_or_the_agent(world, store):
    shed = (await world.ask("projects.create", {"name": "Mine", "chat": {"profile_id": "coder",
                                                                          "session_id": "c-now"}}))["project"]
    plan = await send_up(world)
    await add(world, shed, plan)
    row = store._db.execute("SELECT instance_id, profile_id FROM project_files").fetchone()
    assert (row["instance_id"], row["profile_id"]) == (store.instance_id, "coder"), "the project's agent"
    store.delete_profile_events("coder")
    assert store._db.execute("SELECT profile_id FROM project_files").fetchone()[0] == "default"
    assert names((await world.get(shed))["files"]) == ["plan.md"]
    await world.ask("projects.delete", {"project_id": shed["project_id"]})
    assert store.project_files() == [] and not store.is_project_file(plan["file_id"])
    assert world.gw.files.ready(plan["file_id"]), "the file stays"


async def test_documents_are_the_artifacts_of_the_projects_chats(world, clock):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    await world.put(shed, "assistant", "a-permit")
    make = world.gw.artifacts
    cuts = await make.create("coder", "Cut list", "markdown", "# Boards\n2x4")
    clock.advance(minutes=1)
    permit = await make.create("assistant", "Permit", "html", "<p>hi</p>")
    world.records.current_ids["coder"] = "c-paint"  # a chat outside the project
    await make.create("coder", "Paint chart", "text", "blue")
    world.records.current_ids["coder"] = "c-now"

    got = (await world.get(shed))["documents"]
    assert got == [
        {"artifact_id": permit["artifact_id"], "title": "Permit", "kind": "html", "version": 1,
         "updated_at": got[0]["updated_at"], "profile_id": "assistant", "session_id": "a-permit"},
        {"artifact_id": cuts["artifact_id"], "title": "Cut list", "kind": "markdown", "version": 1,
         "updated_at": got[1]["updated_at"], "excerpt": "# Boards\n2x4", "profile_id": "coder",
         "session_id": "c-now"}]
    assert (await world.get(shed))["files"] == []

    clock.advance(minutes=1)
    await make.update("coder", cuts["artifact_id"], "# Boards\n2x6", title="Cuts")
    got = (await world.get(shed))["documents"]
    assert names(got) == ["Cuts", "Permit"], "one each, the one changed last first"
    assert (got[0]["version"], got[0]["excerpt"]) == (2, "# Boards\n2x6")


async def test_a_new_document_or_version_reaches_the_phones_and_the_note(world, clock):
    shed = await world.project()
    await world.put(shed, "coder", "current")
    await world.ask("projects.list")
    while await world.pushed(within=0.2) is not None:
        pass
    await world.gw.projects.check()
    world.repinned.clear()
    await world.gw.projects.check()
    assert await world.pushed(within=0.2) is None and world.repinned == []

    made = await world.gw.artifacts.create("coder", "Cut list", "markdown", "a")
    await world.gw.projects.check()
    assert await world.pushed() is not None
    listed = NOTE + '. Files and documents in it: "Cut list".' + READ
    assert ("coder", "c-now", listed) in world.repinned

    world.repinned.clear()
    clock.advance(minutes=1)
    await world.gw.artifacts.update("coder", made["artifact_id"], "b")
    await world.gw.projects.check()
    assert await world.pushed() is not None, "a new version"


async def test_editing_a_document_leaves_the_note_as_it_was(world, clock):
    shed = await world.project()
    await world.put(shed, "coder", "current")
    first = await world.gw.artifacts.create("coder", "First", "text", "a")
    clock.advance(minutes=1)
    await world.gw.artifacts.create("coder", "Second", "text", "b")
    before = world.gw.projects.note("coder")
    assert before.index('"Second"') < before.index('"First"')
    clock.advance(minutes=1)
    await world.gw.artifacts.update("coder", first["artifact_id"], "c")
    assert world.gw.projects.note("coder") == before


async def test_the_note_names_added_files_and_documents(world, clock):
    shed = await world.project()
    await world.put(shed, "coder", "current")
    chat_file = await send_up(world, "photo.txt", b"1", profile="coder")
    assert (await world.say("coder", "hi", files=[chat_file["file_id"]]))[1] == NOTE
    assert (await world.say("coder", "hi"))[1] == NOTE, "files sent in chats aren't listed"

    plan = await send_up(world, 'the "final"\u2028\nplan.md')
    await add(world, shed, plan)
    await world.put(shed, "assistant", "a-permit")
    await world.gw.artifacts.create("assistant", 'Permit\n\n"rules"', "text", "x")
    note = (await world.say("coder", "hi"))[1]
    assert note.startswith(NOTE + ". Files and documents in it: \"the 'final'")
    assert note.endswith("plan.md\", \"Permit 'rules'\"." + READ)
    assert "\n" not in note, "one paragraph, one line a name"
    assert renote("VOICE\n\n" + note, None) == "VOICE", "swapped out whole"
    assert world.gw.projects.note("assistant") == note
    world.repinned.clear()
    await world.gw.projects.repin()
    assert ("coder", "c-now", note) in world.repinned

    await world.ask("projects.update", {"project_id": shed["project_id"], "goal": "Done?"})
    assert 'Its goal: Done? Files and documents' in world.gw.projects.note("coder")
    await world.ask("projects.update", {"project_id": shed["project_id"], "goal": ""})
    assert world.gw.projects.note("coder").startswith(NOTE_START + 'Garden Shed". Files and documents in it: ')


async def test_the_note_stops_at_twenty_names_and_reads_no_board(world, fgw, clock, monkeypatch):
    shed = await world.project()
    await world.put(shed, "coder", "current")
    await world.ask("projects.task", {"project_id": shed["project_id"], "board": "default",
                                      "task_id": world.task("Buy nails"), "on": True})
    for n in range(23):
        file = fgw.files.begin_upload("default", f"f{n:02}.txt", "text/plain", 0)
        clock.advance(seconds=1)
        world.store.add_project_file("default", shed["project_id"], file["file_id"])
    monkeypatch.setattr(world.boards, "follow", lambda *a: pytest.fail("a board was read"))
    monkeypatch.setattr(world.records, "states", lambda *a: pytest.fail("chats were looked over"))
    note = fgw.projects.note("coder")
    assert '"f22.txt"' in note and '"f03.txt" and 3 more.' + READ in note and '"f02.txt"' not in note


async def test_what_the_agents_tool_reads(world, store, clock):
    projects = world.gw.projects
    assert projects.chat_files("coder") is None and projects.chat_document("coder", "art_x") is None
    shed = await world.project()
    await world.put(shed, "assistant", "a-permit")
    assert projects.chat_files("coder") is None, "this agent's chat is in none"
    await world.put(shed, "coder", "current")
    assert projects.chat_files("coder") == {"project": "Garden Shed", "files": [], "documents": []}

    plan = await send_up(world)
    await add(world, shed, plan)
    clock.advance(minutes=1)
    theirs = await send_up(world, "theirs.txt", b"from chat", profile="assistant")
    await world.say("assistant", "here", files=[theirs["file_id"]])
    permit = await world.gw.artifacts.create("assistant", "Permit", "markdown", "v1")
    await world.gw.artifacts.update("assistant", permit["artifact_id"], "v2")
    world.records.current_ids["coder"] = "c-paint"
    outside = await world.gw.artifacts.create("coder", "Paint", "text", "blue")
    world.records.current_ids["coder"] = "c-now"

    got = projects.chat_files("coder")
    assert [(f["name"], f["added"]) for f in got["files"]] == [("plan.md", True), ("theirs.txt", False)], \
        "added first, then newest first"
    first = got["files"][0]
    assert set(first) == {"file_id", "name", "mime", "size", "added", "path"}
    assert Path(first["path"]).is_absolute() and Path(first["path"]).read_bytes() == b"# Walls"
    assert Path(got["files"][1]["path"]).read_bytes() == b"from chat"
    assert got["documents"] == [{"artifact_id": permit["artifact_id"], "title": "Permit", "kind": "markdown",
                                 "profile_id": "assistant"}]
    assert projects.chat_document("coder", permit["artifact_id"]) == {
        "title": "Permit", "kind": "markdown", "version": 2, "content": "v2"}
    assert projects.chat_document("coder", outside["artifact_id"]) is None, "not one of the project's"
    assert projects.chat_document("coder", "art_nope") is None

    world.records.compress("coder", "c-now", "c-now-2")
    assert projects.chat_files("coder")["project"] == "Garden Shed", "a shortened chat is still in it"
    world.records.current_ids["coder"] = "c-paint"
    assert projects.chat_files("coder") is None
    assert projects.chat_document("coder", permit["artifact_id"]) is None


async def test_the_service_tells_projects_where_files_are(tmp_path):
    made = MemoryRecords()
    config = LekoraConfig(db_path=str(tmp_path / "lekora.db"), listen_host="127.0.0.1", profiles=PROFILES)
    service = LekoraService(Bridge(), config, check_version=False, kanban_boards=FakeBoards(),
                            chat_sessions_reader=made.lekora_sessions, current_session_reader=made.current,
                            chat_records=made)
    await service.start()
    try:
        assert service.gateway.projects._path_of == service.gateway.files.path_of
    finally:
        await service.stop()


async def test_a_documents_copy_isnt_listed_twice(world):
    shed = await world.project()
    other = await world.project("Other")
    await world.put(shed, "coder", "c-now")
    await world.put(other, "assistant", "a-permit")
    world.records.current_ids["assistant"] = "a-permit"
    permit = await world.gw.artifacts.create("coder", "Permit", "markdown", "v1")
    ws = await phone(world.gw, world.store)

    async def copy(profile, of):
        begun = await ask(ws, world.store, "file.upload.begin",
                          {"name": "Permit.md", "mime": "text/markdown", "size": 0, "copy_of": of}, profile=profile)
        return begun["data"]["file_id"]

    mine = await copy("coder", permit["artifact_id"])
    theirs = await copy("assistant", permit["artifact_id"])
    stranger = await copy("coder", "art_elsewhere")
    odd = await copy("coder", {"not": "an id"})
    assert world.store.get_file(mine)["origin"] == f"copy:{permit['artifact_id']}"
    assert world.store.get_file(odd)["origin"] == "user"
    await ws.close()
    await world.say("coder", "from the project", files=[mine, stranger, odd])
    await world.say("assistant", "see this", files=[theirs])

    got = await world.get(shed)
    assert [d["title"] for d in got["documents"]] == ["Permit"]
    assert {f["file_id"] for f in got["files"]} == {stranger, odd}, "the copy is the document already listed"
    assert all(f["by_user"] for f in got["files"])
    assert [(f["file_id"], f["by_user"]) for f in (await world.get(other))["files"]] == [(theirs, True)], \
        "a project without that document lists it"


async def test_editing_or_an_outside_change_doesnt_move_a_document_into_a_project(world, store):
    shed = await world.project()
    other = await world.project("Other")
    await world.put(shed, "coder", "c-now")
    permit = await world.gw.artifacts.create("coder", "Permit", "markdown", "v1")
    world.records.current_ids["coder"] = "c-paint"
    await world.put(other, "coder", "c-paint")

    await world.gw.artifacts.update("coder", permit["artifact_id"], "v2", author="user")
    store.add_artifact_version(permit["artifact_id"], "v3", "agent", None, None, None)  # not through its tools
    assert await world.gw.artifacts.announce_outside_changes() == 1
    assert (await world.get(other))["documents"] == []
    [doc] = (await world.get(shed))["documents"]
    assert (doc["title"], doc["version"], doc["session_id"]) == ("Permit", 3, "c-now")

    await world.gw.artifacts.update("coder", permit["artifact_id"], "v4")  # the agent's own work there
    assert [d["title"] for d in (await world.get(other))["documents"]] == ["Permit"]


async def test_deleting_an_agent_keeps_files_other_chats_show(world, store, tmp_path):
    shed = await world.project()
    await world.put(shed, "coder", "c-now")
    shared = await send_up(world, "shared.txt", b"keep me", profile="coder")
    own = await send_up(world, "own.txt", b"mine", profile="coder")
    await world.say("coder", "both", files=[shared["file_id"], own["file_id"]])
    await world.say("assistant", "from the project", files=[shared["file_id"]])
    old = Path(world.gw.files.path_of(world.gw.files.ready(shared["file_id"])))

    store.delete_profile_events("coder")
    backup = tmp_path / "backup" / "coder-files"
    world.gw.files.move_profile("coder", backup)

    row = world.gw.files.ready(shared["file_id"])
    assert row["profile_id"] == "default" and not old.exists()
    assert Path(world.gw.files.path_of(row)).read_bytes() == b"keep me"
    assert store.get_file(own["file_id"]) is None and list(backup.rglob("own.txt"))
    assert not list(backup.rglob("shared.txt"))
