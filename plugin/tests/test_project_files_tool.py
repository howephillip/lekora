"""lekora_project_files: a project's files and documents, for any agent (docs/agent-command.md)."""

import json
import sys
from types import SimpleNamespace

from lekora import agent_command, project_files_tool
from lekora.agent_bridge import TOOLS, AgentBridge, install_command, skill_text
from lekora.project_files_tool import PART, TOOL_NAME, project_files, run_tool
from tests.test_agent_command import run_command


class Projects:
    """A stand-in for Projects: ``coder``'s current chat is in "Launch"; no other agent's is."""

    def __init__(self, files=(), documents=(), contents=None):
        self.files, self.documents, self.contents = list(files), list(documents), contents or {}
        self.asked = []

    def chat_files(self, profile_id):
        self.asked.append(profile_id)
        if profile_id != "coder":
            return None
        return {"project": "Launch", "files": self.files, "documents": self.documents}

    def chat_document(self, profile_id, artifact_id):
        for d in self.documents:
            if profile_id == "coder" and d["artifact_id"] == artifact_id and artifact_id in self.contents:
                return {"title": d["title"], "kind": d["kind"], "version": 2, "content": self.contents[artifact_id]}
        return None


def file(tmp_path, name, data, mime="", file_id=None, added=True):
    path = tmp_path / (file_id or name)
    path.write_bytes(data)
    return {"file_id": file_id or f"f_{name}", "name": name, "mime": mime, "size": len(data), "added": added,
            "path": str(path)}


def document(artifact_id, title, by="writer", kind="markdown"):
    return {"artifact_id": artifact_id, "title": title, "kind": kind, "profile_id": by}


def ask(projects, chat="coder", **args):
    return json.loads(project_files(args, chat, projects))


def test_no_arguments_lists_files_and_every_agents_documents(tmp_path):
    projects = Projects([file(tmp_path, "brief.md", b"# Brief", "text/markdown"),
                         file(tmp_path, "shot.png", b"\x89PNG\0", "image/png", added=False)],
                        [document("art_1", "Plan"), document("art_2", "Notes", by="coder")])
    got = ask(projects)
    assert got["success"] and got["project"] == "Launch" and got["total"] == 4
    assert [(f["name"], f["size"], f["from"]) for f in got["files"]] == [
        ("brief.md", 7, "added by the user"), ("shot.png", 5, "sent in a chat")]
    assert got["files"][0]["path"] == projects.files[0]["path"]
    assert [(d["title"], d["artifact_id"], d["by"], d["yours"]) for d in got["documents"]] == [
        ("Plan", "art_1", "writer", False), ("Notes", "art_2", "coder", True)]
    assert ask(Projects())["message"] == "The project has no files or documents yet"


def test_a_long_list_comes_in_parts(tmp_path):
    projects = Projects([file(tmp_path, f"{n:03}-{'x' * 100}.md", b"x", file_id=f"f{n}") for n in range(400)],
                        [document("art_1", "Plan")])
    seen, offset = [], 0
    while offset is not None:
        got = ask(projects, offset=offset)
        assert len(json.dumps(got)) < PART + 5000
        seen += [f["file_id"] for f in got["files"]] + [d["artifact_id"] for d in got["documents"]]
        offset = got.get("next_offset")
    assert seen == [f"f{n}" for n in range(400)] + ["art_1"]


def test_text_files_come_back_as_their_text_by_name_or_id(tmp_path):
    projects = Projects([file(tmp_path, "Brief.md", "\ufeff# Caf\u00e9".encode(), "text/markdown"),
                         file(tmp_path, "data.json", b'{"a": 1}', "application/json"),
                         file(tmp_path, "rows.csv", b"a,b\n1,\xe9\n", "application/octet-stream")])
    for wanted in ("Brief.md", "brief.md", "f_Brief.md"):
        got = ask(projects, file=wanted)
        assert got["content"] == "# Caf\u00e9" and "next_offset" not in got, wanted
    assert ask(projects, file="data.json")["content"] == '{"a": 1}'
    assert ask(projects, file="rows.csv")["content"].startswith("a,b\n1,"), "not UTF-8: still readable"


def test_a_long_text_comes_in_parts_without_splitting_characters(tmp_path):
    text = "a" + "\u20ac" * PART   # three bytes each, so a plain cut would land inside one
    projects = Projects([file(tmp_path, "long.txt", text.encode(), "text/plain")],
                        [document("art_1", "Long")], {"art_1": text})
    for wanted in ("long.txt", "art_1"):
        parts, offset = [], 0
        while offset is not None:
            got = ask(projects, file=wanted, offset=offset)
            assert got["success"] and len(got["content"].encode()) <= PART
            parts.append(got["content"])
            offset = got.get("next_offset")
        assert "".join(parts) == text and len(parts) == 4, wanted
    past = ask(projects, file="long.txt", offset=10 ** 9)
    assert not past["success"] and "past the end" in past["error"]
    assert not ask(projects, file="art_1", offset=10 ** 9)["success"]
    assert not ask(projects, file="long.txt", offset=-1)["success"]
    assert not ask(projects, file="long.txt", offset="soon")["success"]


def test_a_part_stays_within_what_hermes_keeps_of_a_commands_output(tmp_path):
    text = ('"\n\x1b\\\u00e9' * 12_000) + "end"   # written as JSON, most of it doubles or more
    projects = Projects([file(tmp_path, "log.txt", ("\ufeff" + text).encode(), "text/plain")],
                        [document("art_1", "Log")], {"art_1": text})
    for wanted in ("log.txt", "art_1"):
        parts, offset = [], 0
        while offset is not None:
            got = project_files({"file": wanted, "offset": offset}, "coder", projects)
            assert len(got) < 50_000
            got = json.loads(got)
            parts.append(got["content"])
            offset = got.get("next_offset")
        assert "".join(parts) == text, wanted


def test_a_name_is_found_however_its_accents_are_stored(tmp_path):
    projects = Projects([file(tmp_path, "Cafe\u0301.md", b"menu", "text/markdown", file_id="f1")])
    assert ask(projects, file="caf\u00e9.md")["content"] == "menu"


def test_other_files_give_their_path(tmp_path):
    projects = Projects([file(tmp_path, "deck.pdf", b"%PDF-1.4", "application/pdf"),
                         file(tmp_path, "fake.txt", b"a\0b", "text/plain")])
    for wanted in ("deck.pdf", "fake.txt"):
        got = ask(projects, file=wanted)
        assert got["success"] and "content" not in got and "your own tools" in got["message"]
        assert got["path"].endswith(wanted)


def test_a_document_is_read_by_title_or_id_and_another_agents_cant_be_changed():
    projects = Projects(documents=[document("art_1", "Plan"), document("art_2", "Mine", by="coder")],
                        contents={"art_1": "# The plan", "art_2": "# Mine"})
    for wanted in ("art_1", "Plan", "plan"):
        got = ask(projects, file=wanted)
        assert got["content"] == "# The plan" and got["version"] == 2 and got["by"] == "writer"
        assert got["yours"] is False and "not change it" in got["message"]
    mine = ask(projects, file="Mine")
    assert mine["yours"] and "message" not in mine
    del projects.contents["art_1"]   # gone from the project since the list
    assert "any more" in ask(projects, file="art_1")["error"]


def test_the_same_name_twice_asks_for_the_id(tmp_path):
    projects = Projects([file(tmp_path, "Plan", b"a", file_id="f1"), file(tmp_path, "Plan", b"b", file_id="f2")],
                        [document("art_1", "Plan")], {"art_1": "c"})
    got = ask(projects, file="Plan")
    assert not got["success"]
    assert [m.get("file_id") or m.get("artifact_id") for m in got["matches"]] == ["f1", "f2", "art_1"]
    assert ask(projects, file="art_1")["content"] == "c"


def test_only_the_projects_own_files_can_be_read(tmp_path):
    secret = tmp_path / "secret.txt"
    secret.write_text("password")
    mine = tmp_path / "project"
    mine.mkdir()
    projects = Projects([file(mine, "brief.md", b"hello")])
    for wanted in (str(secret), "../secret.txt", "secret.txt", "/etc/passwd", "art_nope"):
        got = ask(projects, file=wanted)
        assert not got["success"] and "brief.md" in got["error"] and "password" not in json.dumps(got)
    (mine / "f_missing").write_bytes(b"")
    projects.files[0]["path"] = str(mine / "gone")
    assert "isn't on this machine" in ask(projects, file="brief.md")["error"]


def test_no_project_group_chats_and_no_projects_get_a_plain_answer(tmp_path):
    projects = Projects([file(tmp_path, "brief.md", b"hello")])
    assert "isn't in a project" in ask(projects, chat="writer")["error"]
    projects.asked.clear()
    group = ask(projects, chat="g.abc123.coder", file="brief.md")
    assert "Group chats" in group["error"] and projects.asked == [], "never the member's own chat's project"
    assert not ask(None)["success"]

    class Broken:
        def chat_files(self, profile_id):
            raise RuntimeError("database is locked")

    assert "database is locked" in ask(Broken())["error"]


def test_the_tool_answers_only_in_lekora_chats(tmp_path):
    gateway = SimpleNamespace(projects=Projects([file(tmp_path, "brief.md", b"hello")]))

    def run(platform="lekora", chat="coder", gw=gateway):
        return json.loads(run_tool({}, platform=platform, chat_id=chat, gateway=gw))

    assert run()["files"][0]["name"] == "brief.md"
    assert "Lekora chats" in run(platform="telegram")["error"]
    assert "Lekora chats" in run(chat="")["error"]
    assert "isn't running" in run(gw=None)["error"]
    assert "aren't available" in run(gw=SimpleNamespace(projects=None))["error"]


def test_the_command_is_the_same_request_as_the_tool():
    p = agent_command._parser()

    def req(*argv):
        return agent_command.request_for(p.parse_args(list(argv)))

    assert req("project-files") == (TOOL_NAME, {})
    assert req("project-files", "brief.md") == (TOOL_NAME, {"file": "brief.md"})
    assert req("project-files", "brief.md", "--offset", "30000") == (TOOL_NAME, {"file": "brief.md", "offset": 30000})
    assert TOOL_NAME in TOOLS
    assert set(project_files_tool.SCHEMA["parameters"]["properties"]) == {"file", "offset"}
    skill = skill_text("/x/lekora")
    assert "/x/lekora project-files" in skill and TOOL_NAME in skill
    assert 'project-files "' not in skill, "names never go on a shell line: ids do"


async def test_an_agent_reads_a_project_file_by_command(tmp_path):
    projects = Projects([file(tmp_path, "my brief.md", "Caf\u00e9 first".encode(), "text/markdown")])

    async def run(tool, args, chat_id):
        assert tool == TOOL_NAME
        return project_files(args, chat_id, projects)

    bridge = AgentBridge(tmp_path / "lekora-command", run)
    await bridge.start()
    command = install_command(tmp_path / "lekora-command", python=sys.executable)
    code, listed, err = await run_command(command, "project-files")
    assert code == 0 and listed["files"][0]["name"] == "my brief.md", err
    code, got, _ = await run_command(command, "project-files", "my brief.md")
    assert code == 0 and got["content"] == "Caf\u00e9 first"
    await bridge.stop()
