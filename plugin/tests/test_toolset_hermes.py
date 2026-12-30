"""Which tools an agent has in Lekora, by real Hermes' own rules (docs/agent-tools.md). Runs only where Hermes
is installed, alone: it registers into Hermes' own tables."""

import os

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("changes Hermes' tables: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.platform_registry")

from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402
from tools.registry import registry  # noqa: E402

from lekora.hermes_files import TOOLSET as OWN  # noqa: E402
from lekora.hermes_toolset import give_usual_tools  # noqa: E402

try:
    from tools.toolsets import _get_platform_tools, resolve_toolset  # noqa: E402
except ImportError:
    from hermes_cli.tools_config import _get_platform_tools  # noqa: E402
    from toolsets import resolve_toolset  # noqa: E402


def tools(config):
    return {tool for name in _get_platform_tools(config, "lekora") for tool in resolve_toolset(name)}


def test_agents_get_their_usual_tools_and_saved_lists_stay_as_they_are():
    platform_registry.register(PlatformEntry(name="lekora", label="Lekora", adapter_factory=lambda c: None,
                                             check_fn=lambda: True))
    registry.register(name="lekora_send_file", toolset=OWN, handler=lambda args, **kw: "",
                      schema={"name": "lekora_send_file", "description": "x",
                              "parameters": {"type": "object", "properties": {}}})
    saved = [{"platform_toolsets": {"lekora": names}} for names in (["web", OWN], ["web", "file"], [OWN], [])]
    before = [tools(config) for config in saved]
    assert "terminal" not in tools({})                 # the fault: only Lekora's own

    assert give_usual_tools("lekora", "Lekora", ["lekora_send_file"])

    assert {"terminal", "read_file", "web_search", "memory", "lekora_send_file"} <= tools({})
    # Nothing a saved list left out comes on, except Lekora's own tools, which every agent has.
    assert [tools(config) - {"lekora_send_file"} for config in saved] == [had - {"lekora_send_file"} for had in before]
    assert "lekora_send_file" in tools(saved[1])
    assert all("terminal" not in had for had in before)
