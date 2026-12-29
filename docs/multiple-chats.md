# Several chats per agent

Owner's request (approved 2026-12-28). Protocol: `protocol.md` §37. Plan: `designs/next/chats-plan.md`; what was proven on real Hermes: `designs/next/chats-proof.md`.

## What it is
- Each agent has any number of chats, all live at once: one can work while you talk in another.
- **New Chat** is instant: no `/new`, nothing stops. Today's chat stays as the agent's main chat.
- A past chat opened again becomes a live chat of its own; nothing else moves aside.
- Each chat has its own messages, unread mark, working and needs-you state, model and Status Updates. Whether replies are spoken, and in which style, is each chat's own too (a new chat starts with them off; the main chat keeps the agent's saved choice). The voice itself, files, documents and memory stay the agent's.
- An older app sees the main chat only. A newer app with an older plugin behaves as before.

## Chat keys
One string names a chat in the plugin and the app, and is Hermes' `chat_id`:

| Chat | Key |
|---|---|
| Main (today's) | `<profile>` |
| Any other | `<profile>.c-<uid>` (32 hex; never `:`) |
| Group | `group:<id>` (no other chats) |

It's split only at the edges: the wire (`profile_id` + `chat_id`), the store (same two columns, `chat_id` "" for main) and Hermes. Never `thread_id`: `/stop` and approvals crossed chats with it (`chats-proof.md`).

## Rules
- One Hermes conversation is never on two chats (the second one gets no reply).
- **Using a conversation in Lekora takes it over.** If Telegram or another app was on the same conversation, that app starts a fresh one with its next message. The old conversation stays in Lekora and in All Chats. A turn the other app has running is not interrupted: the phone's message waits for it.
- Lekora keeps chat → conversation itself: Hermes drops idle routes, and the chat is put back before its next message.
- A past chat is reopened with `switch_session` plus Hermes' session-authority rebind, never `/resume`, and only while nothing is running in it.
- Before anything is moved, every saved message without a conversation is tagged with one (by time), once per agent.

## Plugin

### `lekora/threads.py` (imports no Hermes)
- Keys: `parse`, `agent_of`, `is_extra`, `is_group`, `chat_key`, `new_chat_key`, `columns`, `from_columns`.
- Wire: `from_wire(profile_id, chat_id)` (ValueError), `wire(key)`.
- Hermes: `source_fields(key)` for `build_source`, `from_session_key(session_key, main_session_key)`.
- `ChatRegistry(store, binder, list_sessions)`, as `gateway.threads`:

| Call | Use |
|---|---|
| `await ready(key, project_id=None)` | Before saving and delivering any message of a chat: makes a new chat, or puts a dropped route back. If the saved conversation is still there but can't be taken, raises `LiveChatError` (try again; do not deliver); a new one is started only when `binder.exists` says it is gone |
| `await open(profile_id, session_id, aliases)` → `OpenedChat(key, created, moved)` | `chat.open`; send `moved` again. `LiveChatError(code, reason)` |
| `remember(key, session_id)` | After a turn or a `/new`; returns the other chat already on it, if any |
| `holder(profile_id, ids, excluding=)` | Is this conversation open elsewhere |
| `get`, `list`, `is_known`, `session` | Reading |
| `take_project(key)` | The project a new chat was started in |
| `forget_session(profile_id, ids)` → removed keys | After a chat is deleted |
| `tag(profile_id)`, `tag_all(ids)` | The one-time tagging (blocking) |

- `SessionBinder` is the Hermes side: `current(key)`, `holder(profile_id, session_id)`, `await start(key)`, `await bind(key, session_id)`. Its docstring is the contract; the recipe is in `chats-proof.md`.
- `list_sessions` is the reader of the **main** chat's conversations only (today's `_chat_sessions_for`), used by the tagging.

### Store (`lekora.db`)
- `events.chat_id` ("" main). `Event.chat` is the key; `Event.profile_id` stays the agent. Code that addresses a chat uses `.chat`.
- `append_event`, `messages_before`, `messages_after`, `events_for_chat`, `read_marker`, `mark_read` and app settings take a chat key. `events_for_profile` and `delete_session_events` cover all of an agent's chats.
- `recent_messages`, `messages_changed_since` and `fetch_events_since` give main chats and groups only, unless `all_chats=True`.
- `chats(instance_id, profile_id, chat_id, session_id, pending_project_id, last_at)`; `get_chat`, `list_chats`, `put_chat`, `delete_chat`, `move_session`.
- Saving a message remembers the conversation `session_tagger(chat key)` names, so the tagger must understand every key.
- Before `chat_id` is added to an existing database, a copy is written beside it (`lekora.db.before-chats`).
- Going back to an older plugin shows the other chats' messages in the main chat.

### Seams between the parts
Where one part calls another. Every parameter named `profile_id` that means a **chat** (publishing, `deliver_to_agent`, drafts, typing, cards, session readers, `ChatSessions.current`/`resume`, `Projects.note`/`switching`/`typing`) now takes a chat key; the signatures stay.

| Call | Written in | Called from |
|---|---|---|
| `gateway.threads: ChatRegistry \| None` (None: one chat per agent) | `gateway.py` declares, `plugin.py` sets | all |
| `LekoraService(..., session_binder: SessionBinder \| None = None)` | `plugin.py` | `hermes_adapter.py` |
| `ChatSessions(..., registry: ChatRegistry \| None = None)` | `chat_sessions.py` | `plugin.py` |
| `async ChatSessions.open(profile_id, session_id) -> OpenedChat`: finds it, checks permission as `resume` does, `registry.open` with `records.lineage`. `ChatError` or `LiveChatError` | `chat_sessions.py` | `gateway.py` (`chat.open`: send `moved`, `chat.read`, `chat.updated`) |
| `ChatSessions.describe(keys) -> {key: {session_id?, title?, preview?, project_id?}}` (blocking) | `chat_sessions.py` | `gateway.py` (`hello.ack.chats`, `chat.updated`; it adds `read`, `last_at`, `working`, `needs_you`) |
| `ChatSessions.delete(...)` result adds `removed: [keys]` (`registry.forget_session`) | `chat_sessions.py` | `gateway.py` |
| `await Projects.started(chat_key, session_id)`: `registry.take_project`, then puts the conversation in it | `projects.py` | `gateway.py`, after `ready` |

## App
- `ChatKey` (in `ProtocolMessages.swift`) splits and makes keys. Wherever the app passes a chat's `profileId` today (timeline, sending, drafts, read markers, `activeProfileId`), it passes a chat key, as group chats already do; anything about the agent uses `ChatKey.agent(of:)`.
- `GatewayClient`, "Several chats per agent": `hasMultipleChats`, `liveChats(of:)`, `newChat`, `showChat`, `openChat`, `agentHasUnread`, `agentIsWorking`.
- The app sends `hello.multi_chat` only once it routes messages by chat.

## Tests
Plugin `tests/test_threads.py`, `test_multi_chat_gateway.py`, `test_live_chats_history.py`; on real Hermes `test_hermes_lanes.py` and `test_adapter_chats_hermes.py` (including a reply in an extra chat reaching a phone in that chat). App `MultipleChatsTests`. Not yet tried: an upgrade of a real chat store, and the owner's phone.
