"""Status Updates: how many of Hermes' own notices a chat shows (spec: docs/status-updates.md).

Each chat (a chat key, ``threads.py``) has one setting, kept in the plugin's store (``app_settings``)
so every phone and a new phone get it (rule 3); a chat without its own follows its agent's main chat:

- ``minimal`` (the default): only notices that matter to the user (failures, and anything that
  needs their decision) show; board pings, memory recalls, busy and restart lines are hidden.
- ``all``: every notice shows.

The plugin keeps every notice, tagged with its group (``notices.py``); the phone filters. Messages
saved before notices were tagged are tagged once here, so older chats tidy up too.
"""

from __future__ import annotations

import logging
from typing import Any, Iterable

from . import notices
from .threads import agent_of

log = logging.getLogger(__name__)

KEY = "status_updates"
MINIMAL, ALL = "minimal", "all"
VALUES = (MINIMAL, ALL)
DEFAULT = MINIMAL

# Raise when notices.py learns new texts: saved messages are checked again on the next start.
TAGGED_VERSION = "1"
_TAGGED_META = "notices_tagged"
# Messages that are more than text are never Hermes' notices.
_NOT_NOTICES = ("card", "delegation", "artifact", "files", "voice", "review", "about")


class StatusUpdatesError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def get(store: Any, chat_key: str) -> str:
    value = store.get_app_setting(chat_key, KEY)
    if value not in VALUES and agent_of(chat_key) != chat_key:
        value = store.get_app_setting(agent_of(chat_key), KEY)  # a chat without its own follows the main one
    return value if value in VALUES else DEFAULT


def set_value(store: Any, chat_key: str, value: Any) -> str:
    if value not in VALUES:
        raise StatusUpdatesError("INVALID_SETTING", "Status updates are Minimal or All")
    store.set_app_setting(chat_key, KEY, value)
    return value


def for_chats(store: Any, chat_keys: Iterable[str]) -> dict[str, str]:
    """Every chat's setting (``hello.ack``), so the phone filters from the first message."""
    return {key: get(store, key) for key in chat_keys}


def tag_saved(store: Any) -> int:
    """Tag Hermes' notices among saved messages (once per TAGGED_VERSION): the board's pings and
    other notices saved as agent messages become system lines with their group. Each gets a new
    change number, so phones that already hold them receive them again. Returns how many."""
    if store.get_meta(_TAGGED_META) == TAGGED_VERSION:
        return 0
    changes: dict[int, dict] = {}
    for event in store.chat_messages():
        payload = event.payload
        role = payload.get("role")
        if role not in ("assistant", "system") or payload.get("notice"):
            continue
        if any(payload.get(k) for k in _NOT_NOTICES):
            continue
        found = notices.describe(str(payload.get("text") or ""))
        if found is None:
            continue
        updated = dict(payload, role="system", notice=found[1])
        if role != "system":
            updated["was_role"] = role  # what it was saved as, before it was recognised
        changes[event.seq] = updated
    store.replace_payloads(changes)
    store.set_meta(_TAGGED_META, TAGGED_VERSION)
    if changes:
        log.info("Lekora: tagged %d of Hermes' notices in saved chats", len(changes))
    return len(changes)
