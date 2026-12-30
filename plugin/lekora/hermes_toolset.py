"""The tools of an agent whose tools were never chosen for Lekora (docs/agent-tools.md).

Hermes gives such an agent the set named after the app, "hermes-lekora", which it makes up as its usual tools
while no set has that name. Lekora's own tools are registered under it (every saved list has that name), so
Hermes found a set of only those, and the agent had no web, files, terminal or memory (found 2026-12-30).

So Lekora names another default: Hermes' usual tools and Lekora's. Lekora's own are also named as a set that
belongs to the app (as Discord's are), because only the default agent's settings list Lekora as a plugin.
What a saved list turns on or off stays as it was.
In memory only: nothing is written to any file.
"""

from __future__ import annotations

import logging

log = logging.getLogger(__name__)

DEFAULT = "lekora-default"
OWN_TOOLS = "lekora-tools"


def give_usual_tools(platform: str, label: str, own: list[str]) -> bool:
    """``own``: the names of Lekora's tools."""
    try:
        try:
            from tools.toolsets import PLATFORMS, TOOLSETS, _HERMES_CORE_TOOLS, _get_platform_tools, resolve_toolset
        except ImportError:                                    # before Hermes 1.1
            from hermes_cli.tools_config import PLATFORMS, _get_platform_tools
            from toolsets import TOOLSETS, _HERMES_CORE_TOOLS, resolve_toolset
        TOOLSETS[OWN_TOOLS] = {"description": f"{label}'s own tools", "tools": list(own), "includes": []}
        TOOLSETS[DEFAULT] = {"description": f"Hermes' usual tools and {label}'s own",
                             "tools": [*_HERMES_CORE_TOOLS, *own], "includes": []}
        PLATFORMS[platform] = {"label": label, "default_toolset": DEFAULT}
        # Looked at as Hermes will, so a change in Hermes shows in its log and not as an agent without tools.
        given = {tool for name in _get_platform_tools({}, platform) for tool in resolve_toolset(name)}
        if {"terminal", "read_file", *own} <= given:
            return True
        log.warning("Lekora: agents whose tools were never chosen don't get Hermes' usual ones here; "
                    "choose them in Chat Settings > Tools")
    except Exception:
        log.warning("Lekora: couldn't set the usual tools for agents whose tools were never chosen", exc_info=True)
    return False
