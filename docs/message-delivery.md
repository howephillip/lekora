# Message delivery (2026-12-24)

A message you send either reaches your agent once, or stays on the phone and says so. Nothing you sent disappears by itself. What you haven't sent yet: see Unsent text below.

## What you see
| Under your message | What it means |
|---|---|
| Sending… | On its way; your Hermes instance hasn't confirmed it yet |
| Offline · sends when connected | Kept on the phone; goes out by itself when the connection is back |
| (nothing) | Your Hermes instance has it |
| Not delivered, with the reason | Try Again sends it; Delete removes it from the phone |
| May not have arrived | The connection broke while it was being sent and Lekora can't tell. Try Again sends it again; Delete removes it from the phone |

- A message counts as sent when the instance answers with it, not when the iPhone has handed it over.
- Waiting messages survive quitting the app and pairing the same instance again. They go out in the order you wrote them, per chat. After catching up they're shown below the messages you missed, and so are ones that weren't delivered.
- **Photos, files and voice notes** show in the chat at once and go to the agent you sent them to, also when you open another chat meanwhile. The phone keeps its copy until the instance has the message. They can be sent offline too.
- **"May not have arrived"** appears with a Lekora plugin from before this feature (it can't recognise a message it already has, and doing something twice is worse than asking), for approvals and answers, and for a message that was handed over three times without an answer (something about it may be what breaks the connection).
- **Nothing goes out before the phone has caught up** with what it missed. If the agent has asked a question meanwhile, a message written before it isn't sent, because it would be taken as the answer: it says so, with Try Again.
- **An agent or group that's missing from the list** (Hermes sometimes lists fewer for a moment) keeps its waiting messages; they show again, and go, when it's back. Deleting an agent or group on this phone deletes them.
- **Delete** is also there while a message waits offline or its files are uploading.
- **A weak connection:** an upload that's cut off starts again by itself; after three times the message says "the connection is too weak", with Try Again.
- **Approvals and answers** (`/approve`, `/deny`, `/always`, `/cancel`, or a message typed while a question is waiting) are never sent by themselves later: by then they could answer something else. Buttons on cards are requests, not messages, and are never repeated either.
- **A dead connection is noticed.** A check that fails, or gets no answer and hears nothing else for 20 seconds (60 while a file is uploading), counts as disconnected; so does a message that isn't confirmed when the check it triggers goes unanswered. The app then reconnects. A try that reaches the instance but gets no further, or no answer within 30 seconds, counts as failed, and the next one waits like any other (`auto-reconnect.md`), also during a call.
- **Unsent text** stays in the message box per agent, also after quitting. Chosen photos and files, and a voice note you recorded but didn't send, stay with their chat only while the app runs: quitting or updating the app loses them.
- **Hands-free calls:** what you say while the connection is down is kept; the call says it's reconnecting and sends the words when it's back. Words still waiting when the call ends are sent as an ordinary message.
- **Forgetting an instance** deletes its waiting messages and unsent text; the question says how many are waiting.
- **A voice reply cut off by a restart** shows its text with a short explanation instead of loading for ever.

## In the plugin
- **A message waiting behind a reply another app is writing** is kept: it survives a Hermes restart and is given to the agent after it (if it can't be, the chat says to send it again). `/stop` in that chat drops what is waiting.
- **One dead phone holds up nobody.** Each connection has its own queue and its own writer; saving a message and giving it to the agent never wait for a phone. A connection that takes nothing for 60 seconds is dropped. Of a reply being written, a slow phone gets only the latest version.
- **The agent gets a chat's messages in the order they were sent**, also a text right after a photo or voice note, whose file is read first. None waits more than 10 seconds for the one before it. Other chats don't wait.
- **When Hermes stops,** messages just saved are still given to the agent (at most 3 seconds).
- **Known, both rare:** if Hermes is killed or the power fails right after a message is saved, the agent may not get it although the phone shows it as sent. If the agent can't take a message while the phone is offline, the phone doesn't hear about it.

## Protocol
- `hello.ack` adds `resend_safe: true`: the plugin remembers every `chat.send` id for good, in its store, so sending one again is harmless. Without it the app never repeats a message by itself.
- After the messages that follow `hello.ack`, the plugin sends `replay.done` `{ "rev": 380 }` (only to phones that sent `since_rev`). Only then does the phone save "I have everything up to 380". With `replay: "recent"` it swaps its old messages for the new ones at that moment, not before. For a plugin without `resend_safe` the app asks for an empty `history.page` right after `hello`; requests are answered in order, so its answer marks the same point.
- A `chat.send` whose `id` the plugin already has isn't saved or given to the agent again. The phone that sent it gets the saved `chat.message` (with its `client_id`), or, when that message has since been deleted, `chat.received` `{ "client_id": "…" }`.
- A `chat.send` answered with `error` before it was saved isn't remembered, so Try Again uses the same id. When the agent failed after it was saved (`AGENT_ERROR`), Try Again is a new message with a new id.

## Stored data
- **Plugin**, `lekora.db`, `received_messages`: `instance_id`, `profile_id`, `client_id`, `seq`, `received_at`; one row per `client_id`, written together with the message. Filled once from the messages already saved. Kept when a chat or agent is deleted, so a late repeat can't bring a message back.
- **Phone**, next to the chat cache and with the same protection: `outbox-<instance>.json` (each message with its `instance_id`, `profile_id`, id, text, files, voice details and state), `drafts-<instance>.json`, and `Outgoing/<instance>/<message id>/` with the copies of files still to be sent (not in backups). A message leaves the outbox when its `client_id` comes back. Each message is read on its own, whichever version of the app wrote it; what can't be understood is set aside as `outbox-<instance>.unreadable-….json`, and nothing is written over an outbox that can't be read yet.

## Tests
- Plugin: `test_delivery.py`, `test_dead_phones_and_order.py`.
- App: `MessageDeliveryTests` in `AutoReconnectTests.swift`, against `FakeHost` (with and without `resend_safe`).
