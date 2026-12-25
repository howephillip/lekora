# Message delivery (2026-12-24)

A message you send either reaches your agent once, or stays on the phone and says so. Nothing you typed, picked or recorded disappears by itself.

## What you see
| Under your message | What it means |
|---|---|
| Sending… | On its way; your Hermes instance hasn't confirmed it yet |
| Offline · sends when connected | Kept on the phone; goes out by itself when the connection is back |
| (nothing) | Your Hermes instance has it |
| Not delivered, with the reason | Try Again sends it; Delete removes it from the phone |
| May not have arrived | The connection broke while it was being sent and Lekora can't tell. Try Again sends it again; Delete removes it from the phone |

- A message counts as sent when the instance answers with it, not when the iPhone has handed it over.
- Waiting messages survive quitting the app and pairing the same instance again. They go out in the order you wrote them, per chat.
- **Photos, files and voice notes** show in the chat at once and go to the agent you sent them to, also when you open another chat meanwhile. The phone keeps its copy until the instance has the message. They can be sent offline too.
- **"May not have arrived"** appears only with a Lekora plugin from before this feature (it can't recognise a message it already has, and doing something twice is worse than asking), and for approvals and answers.
- **Approvals and answers** (`/approve`, `/deny`, `/always`, `/cancel`, or a message typed while a question is waiting) are never sent by themselves later: by then they could answer something else. Buttons on cards are requests, not messages, and are never repeated either.
- **A dead connection is noticed.** A check that fails, or gets no answer and hears nothing else for 20 seconds, counts as disconnected; so does a message that isn't confirmed when the check it triggers goes unanswered. The app then reconnects.
- **Unsent text** stays in the message box per agent, also after quitting. Chosen attachments stay while the app runs.
- **Hands-free calls:** what you say while the connection is down is kept; the call says it's reconnecting and sends the words when it's back. Words still waiting when the call ends are sent as an ordinary message.
- **Forgetting an instance** deletes its waiting messages and unsent text; the question says how many are waiting.
- **A voice reply cut off by a restart** shows its text with a short explanation instead of loading for ever.

## Protocol
- `hello.ack` adds `resend_safe: true`: the plugin remembers every `chat.send` id for good, in its store, so sending one again is harmless. Without it the app never repeats a message by itself.
- After the messages that follow `hello.ack`, the plugin sends `replay.done` `{ "rev": 380 }` (only to phones that sent `since_rev`). Only then does the phone save "I have everything up to 380". With `replay: "recent"` it swaps its old messages for the new ones at that moment, not before. For a plugin without `resend_safe` the app asks for an empty `history.page` right after `hello`; requests are answered in order, so its answer marks the same point.
- A `chat.send` whose `id` the plugin already has isn't saved or given to the agent again. The phone that sent it gets the saved `chat.message` (with its `client_id`), or, when that message has since been deleted, `chat.received` `{ "client_id": "…" }`.
- A `chat.send` answered with `error` before it was saved isn't remembered, so Try Again uses the same id. When the agent failed after it was saved (`AGENT_ERROR`), Try Again is a new message with a new id.

## Stored data
- **Plugin**, `lekora.db`, `received_messages`: `instance_id`, `profile_id`, `client_id`, `seq`, `received_at`; one row per `client_id`, written together with the message. Filled once from the messages already saved. Kept when a chat or agent is deleted, so a late repeat can't bring a message back.
- **Phone**, next to the chat cache and with the same protection: `outbox-<instance>.json` (each message with its `instance_id`, `profile_id`, id, text, files, voice details and state), `drafts-<instance>.json`, and `Outgoing/<instance>/<message id>/` with the copies of files still to be sent (not in backups). A message leaves the outbox when its `client_id` comes back.

## Tests
- Plugin: `test_delivery.py`.
- App: `MessageDeliveryTests` in `AutoReconnectTests.swift`, against `FakeHost` (with and without `resend_safe`).
