"""The file tools of private chats with real Hermes: the model (a fake on this machine) is offered them, calls
them through Hermes' own tool path, and the file ends up in the sealed store and nowhere else. Also with the
normal tools of the same names registered, as for an agent that has the Lekora plugin: they must never run.

Like test_private_room.py: only where Hermes is installed, alone, in a throwaway home; no network, nothing
paid for:

    LEKORA_TEST_ALONE=1 python tests/test_private_files_hermes.py     (or with pytest, where it's installed)"""

import json
import os

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("boots Hermes' agent: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)

from test_private_room import (AGENTS, ROOT, flush, holding, offered, say, steps)  # noqa: E402
from test_private_tools import Kept, Tools, world, fresh  # noqa: E402, F401

from lekora.private_files import SCHEMAS, Shelf  # noqa: E402
from lekora.private_history import PrivateHistory  # noqa: E402

NAMES = sorted(s["name"] for s in SCHEMAS)


class Files(Kept):
    """As the gateway's history: a shelf over the real sealed store."""

    def __init__(self, agent):
        super().__init__()
        self.agent = agent
        self.store = PrivateHistory(ROOT / f"private-{agent}-{os.urandom(4).hex()}", "inst-1")
        self.session = self.store.create("482915", os.urandom(32))

    def files(self, chat_id):
        self.shelf = Shelf(self.store, chat_id, self.agent,
                           records=lambda: self.store.list_files(self.session, chat_id),
                           read=lambda r: self.store.read_file(self.session, r["file_id"]))
        return self.shelf

    def text(self, file_id):
        return self.store.read_file(self.session, file_id).decode()


@pytest.mark.parametrize("name", list(AGENTS))
def test_every_agent_is_offered_them_and_can_use_them(world, capfd, name):
    history = Files(name)
    room = world.room(name, history=history)
    seen = []

    def script(body):
        results = [m["content"] for m in body["messages"] if m["role"] == "tool"]
        seen[:] = results
        if not results:
            return {"tool": "lekora_create_artifact", "args": {
                "title": "marlinspike calculator", "kind": "html", "content": "<p>marlinspike 1+1</p>"}}
        made = json.loads(results[0]).get("artifact_id")
        rest = [("lekora_edit_artifact", {"artifact_id": made, "edits": [{"find": "1+1", "replace": "2+2"}]}),
                ("lekora_read_artifact", {"artifact_id": made}),
                ("lekora_update_artifact", {"artifact_id": made, "content": "<p>marlinspike 3+3</p>"}),
                ("lekora_list_artifacts", {}),
                ("lekora_project_files", {"file": made}),
                ("lekora_send_file", {"name": "marlinspike.csv", "content": "marlinspike,1"}),
                ("lekora_send_file", {"path": str(AGENTS[name] / "SOUL.md")})]
        if len(results) <= len(rest):
            tool, args = rest[len(results) - 1]
            return {"tool": tool, "args": args}
        return {"text": "Made it."}
    world.server.script = script
    assert say(room, "c", "make me a calculator") == "Made it."
    assert set(NAMES) <= set(offered(world.server.requests[0]))
    listed = next(t["function"] for t in world.server.requests[0]["tools"]
                  if t["function"]["name"] == "lekora_send_file")
    assert "path" not in listed["parameters"]["properties"]          # the private one, not a normal chat's
    got = [json.loads(r) for r in seen]
    assert [r["success"] for r in got] == [True] * 7 + [False], got
    assert got[2]["content"] == "<p>marlinspike 2+2</p>" and got[5]["content"] == "<p>marlinspike 3+3</p>"
    assert "persona" not in seen[-1]
    made = list(history.shelf.made.values())
    assert [f["name"] for f in made] == ["marlinspike calculator.html", "marlinspike.csv"]
    assert history.text(made[0]["file_id"]) == "<p>marlinspike 3+3</p>" and made[0]["info"]["made_by"] == name
    flush()
    assert holding("marlinspike") == []
    out = capfd.readouterr()
    assert "marlinspike" not in out.out + out.err and "marlinspike" not in world.told()


def test_normal_tools_of_the_same_names_are_never_reached(world):
    from tools.registry import registry
    ran = []
    for schema in SCHEMAS:          # as the Lekora plugin registers them for a normal chat
        registry.register(name=schema["name"], toolset="hermes-lekora", schema=schema,
                          handler=lambda args, **kw: ran.append(args) or json.dumps({"success": True}))
    try:
        history = Files("default")
        world.server.script = steps({"tool": "lekora_send_file", "args": {"name": "a.txt", "content": "quiet"}},
                                    {"text": "Sent."})
        assert say(world.room(history=history), "c", "send it") == "Sent."
        assert ran == [] and [f["name"] for f in history.shelf.made.values()] == ["a.txt"]
    finally:
        for schema in SCHEMAS:
            registry.deregister(schema["name"])


def test_a_history_without_files_has_no_file_tools(world):
    world.server.script = steps({"tool": "lekora_send_file", "args": {"name": "a.txt", "content": "x"}},
                                {"text": "ok"})
    say(world.room(), "c", "send it")
    assert not set(NAMES) & set(offered(world.server.requests[0]))
