"""``hermes lekora aimlapi-key``: ask for the AIML API key once and save it for every agent.

Typed with hidden input, written by Hermes' own ``.env`` writer into each agent's ``.env``, and
never printed. Each agent also gets the small provider folder that lets ``hermes`` commands and
board tasks use AIML API (aimlapi_provider.py). It doesn't switch any agent's model.
"""

from __future__ import annotations

import getpass
from typing import Callable, Optional

from . import profiles
from .aimlapi_provider import KEY_ENV, install_provider_folder


def run_aimlapi_key(out, ask: Optional[Callable[[str], str]] = None) -> int:
    try:
        from hermes_cli.config import require_env_writable, save_env_value
        from hermes_constants import reset_hermes_home_override, set_hermes_home_override
    except ImportError:
        print("This has to run inside Hermes: hermes lekora aimlapi-key", file=out)
        return 1
    try:
        key = (ask or getpass.getpass)("AIML API key (hidden; leave empty to change nothing): ").strip()
    except (EOFError, KeyboardInterrupt):
        key = ""
    if not key:
        print("Nothing changed.", file=out)
        return 0
    if len(key) > 500 or not key.isascii() or not key.isprintable() or any(c.isspace() for c in key):
        print("That doesn't look like a key (it has spaces or odd characters). Nothing changed.", file=out)
        return 1
    root = profiles.hermes_root()
    saved, failed, unfinished = [], [], []
    for agent in profiles.discover_profiles(root):
        name = agent.get("name") or agent["profile_id"]
        home = profiles.profile_home(agent["profile_id"], root)
        token = set_hermes_home_override(str(home))
        try:
            require_env_writable(KEY_ENV, "set")  # save_env_value refuses silently otherwise
            save_env_value(KEY_ENV, key)
            saved.append(name)
        except Exception as exc:
            # Only Hermes' own refusal text or the kind of error: never anything holding the key.
            reason = str(exc) if isinstance(exc, ValueError) and key not in str(exc) else type(exc).__name__
            failed.append(f"{name} ({reason})")
        finally:
            reset_hermes_home_override(token)
        if name in saved:
            try:
                install_provider_folder(home)  # leaves another add-on's own folder alone
            except (OSError, ValueError):  # ValueError: someone's file there isn't text
                unfinished.append(name)
    if saved:
        print(f"Saved the AIML API key for: {', '.join(saved)}", file=out)
        print("Restart Hermes (hermes gateway restart) so it starts using it.", file=out)
    if failed:
        print(f"Could not save it for: {', '.join(failed)}", file=out)
    if unfinished:
        print(f"Saved, but board tasks and `hermes chat` can't use it yet for: {', '.join(unfinished)}", file=out)
    return 0 if saved and not failed and not unfinished else 1
