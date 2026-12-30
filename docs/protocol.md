# Protocol

One persistent WebSocket between app and plugin. Messages are JSON envelopes.

```
{ "v": 1, "id": "<uuid>", "type": "<name>", "instance_id": "...", "profile_id": "...", "ts": "<iso8601>", "data": { } }
```

## Rules
- **Versioning:** there is one version, 1. The app says so in `pair.request` (`supported_proto_versions`), in `hello` (`proto_version`) and in every envelope (`v`). A plugin that doesn't speak it answers `error` `INCOMPATIBLE_VERSION` and closes the connection. New things are optional fields and new message types, so an older app or plugin keeps working.
- **Ordering and replay:** every saved chat message has a `seq` that only goes up, per instance. On reconnect the app says what it has (`last_seq`, `since_rev`) and the plugin sends what it missed (§5). Only `chat.message` is sent again this way. Everything else the plugin sends by itself (`chat.draft`, `chat.typing`, `voice.*`, the `….changed` messages and so on) goes only to the phones connected at that moment.
- **Answers:** a request is answered with the same `id`: `<type>.result`, or where its section says so `.ack` or another name, or else `error`. `chat.send` has no result of its own: its saved `chat.message` comes back with `client_id`. No answer at all: `chat.read`, `voice.log`, `voice.timing`, `live.audio`.
- **Auth:** pairing produces a per-device key stored in the Keychain; revocable from the plugin.
- **Ports/addresses:** the plugin chooses a free port and advertises it during pairing. Nothing is hard-coded.

## Message families
| Messages | Section |
|---|---|
| `pair.*`, `hello`, `device.unpair`, `profile.*`, `profiles.changed` | 1 |
| `chat.send`, `chat.message`, `chat.draft`, `chat.typing` | 2 |
| `error` | 3 |
| `history.*`, `chat.read` | 5 |
| `prompt.*` | 6 |
| `commands.*` | 7 |
| `model.picker`, `models.*` | 8 |
| `settings.*` | 9 |
| `instance.*` | 10 |
| `file.*`, `files.usage` | 11 |
| `voice.*` | 13, 15, 17, 27 |
| `agent.tools.*` | 14 |
| `user.name.set` | 16 |
| `artifact.*`, `artifacts.list` | 18 |
| `chats.*`, `chat.history`, `chat.resume`, `chat.delete`, `chat.rename`, `continuity.allow` | 19, 30 |
| `kanban.*` | 20 |
| `schedule.*`, `schedules.*` | 21 |
| `delegation.stop` | 22 |
| `group.*`, `groups.*` | 23 |
| `analytics.get` | 24 |
| `skill.*`, `skills.*` | 25 |
| `mcp.*` | 26 |
| `live.*` | 28 |
| `status_updates.*` | 29 |
| `keys.*` | 34 |
| `hermes.*` | 35 |
| `chat_id`, `chat.open`, `chat.updated` | 37 |
| `setup.*` | 38 |

A new family gets its section here before any code is written for it.

---

## 1. `hello/pair` (Pairing & Connection Handshake)

Pairing is managed entirely by the plugin. It works whether the phone is on the local network, remote, or on Tailscale, without requiring a hard network lock or static IP.

### Step 1: Pairing Invitation
Upon plugin installation/startup, the plugin starts its WebSocket listener on a dynamically selected port and prints an invite URI (and terminal QR code):
```
lekora-pair://pair?token=<one_time_token>&instance_id=<instance_id>&endpoints=<url_encoded_csv>&fp=<cert_fingerprint>
```
All connections are encrypted (`wss://`); see `encryption.md`. `fp` is the host certificate's fingerprint, base64url(SHA-256(DER)) without padding. The phone accepts only that certificate and refuses links without `fp` or with plain `ws://` addresses. A link opened from outside the app asks the user before anything is sent.

Endpoints include all detected routes:
- Local LAN (e.g. `wss://192.168.1.50:48123`)
- Tailscale (e.g. `wss://hermes-host.tailnet.ts.net:48123` if Tailscale is detected)
- Remote host / domain (if configured)

### Step 2: `pair.request`
The app attempts connection against candidate endpoints. Once a WebSocket opens, the app sends:
```json
{
  "v": 1,
  "id": "pair-req-1",
  "type": "pair.request",
  "instance_id": "<instance_id>",
  "ts": "2026-11-07T12:00:00Z",
  "data": {
    "pairing_token": "<one_time_token>",
    "device_name": "Phillip's iPhone",
    "client_version": "1.0.0",
    "supported_proto_versions": [1]
  }
}
```

### Step 3: `pair.response`
The plugin validates the one-time token, generates a persistent `device_id` and cryptographically secure `device_token`, records them in its local SQLite `paired_devices` table, and returns:
```json
{
  "v": 1,
  "id": "pair-req-1",
  "type": "pair.response",
  "instance_id": "<instance_id>",
  "ts": "2026-11-07T12:00:01Z",
  "data": {
    "status": "ok",
    "proto_version": 1,
    "device_id": "dev_9f8e7d6c",
    "device_token": "sec_tok_5a4b3c2d1e0f...",
    "instance_name": "Primary Hermes",
    "endpoints": [
      "wss://192.168.1.50:48123",
      "wss://hermes-host.tailnet.ts.net:48123"
    ]
  }
}
```
*Note:* The phone saves `device_token` in iOS Keychain and `endpoints` in local storage.

### Step 4: Subsequent Connection Handshake (`hello`)
Whenever the app reconnects (local Wi-Fi, 5G via Tailscale, or remote), it connects to an available endpoint and sends:
```json
{
  "v": 1,
  "id": "hello-1",
  "type": "hello",
  "instance_id": "<instance_id>",
  "ts": "2026-11-07T12:05:00Z",
  "data": {
    "device_id": "dev_9f8e7d6c",
    "device_token": "sec_tok_5a4b3c2d1e0f...",
    "last_seq": 142,
    "client_version": "1.0.0",
    "proto_version": 1
  }
}
```

### Step 5: `hello.ack`

`hello.ack` also carries `endpoints`: the instance's addresses right now. The phone saves them, so new addresses need no re-pairing (docs/tailscale.md).
The plugin verifies the credentials against its store:
```json
{
  "v": 1,
  "id": "hello-1",
  "type": "hello.ack",
  "instance_id": "<instance_id>",
  "ts": "2026-11-07T12:05:01Z",
  "data": {
    "status": "ok",
    "current_seq": 150,
    "instance_name": "Primary Hermes",
    "user_name": "Sam",
    "continuity_allowed": false,
    "endpoints": ["wss://192.168.1.50:48123"],
    "profile_op_running": false,
    "profiles": [
      { "profile_id": "default", "name": "Default", "avatar": "sparkles" },
      { "profile_id": "work", "name": "Work", "avatar": "sparkles", "description": "Email and calendar" }
    ]
  }
}
```
`profiles` are the real Hermes profiles on the host, discovered live on every `hello` (`default` first, then named profiles alphabetically; deleted and parked profiles are left out). `profile_id` is the Hermes profile name; `name` is its `display_name` from `profile.yaml`, else a readable form of the id; `description` (optional) comes from `profile.yaml`. A `profile_id` on `chat.send` is checked against this list at send time, so a profile deleted since `hello` gets `UNKNOWN_PROFILE`.

Also in `hello.ack`:
- to every phone: `user_name` (§16), `continuity_allowed` (§30), `endpoints` (left out when the instance can't list its addresses), `profile_op_running` (below);
- only to a phone that sent `since_rev`: `rev`, `replay`, `read` and `message_times` (§5), `status_updates` (§29).

`profile_op_running` (bool, 2026-12-24), in `hello.ack` and in `profiles.changed` next to `profiles`: the instance is creating or deleting an agent right now, so the list is about to change. A phone told `true` in `hello.ack` gets a `profiles.changed` when that's over, also when it failed; that's how a phone whose connection dropped meanwhile learns how it ended (docs/agent-lifecycle.md). Optional both ways: an older app ignores it, and an older plugin leaves it out, which the app reads as "can't say" (it goes by the list alone, and says so when that doesn't settle it).

Immediately following `hello.ack`, the plugin replays all events with `seq > last_seq` (events 143 through 150) so the phone's cache catches up completely.

---

### Step 6: `device.unpair` (Client -> Host): the app's "Forget This Instance"
Sent on a fresh socket, **without** `hello` (no replay): it carries its own credentials.
```json
{
  "v": 1,
  "id": "c3d4e5f6-0000-4000-8000-000000000001",
  "type": "device.unpair",
  "instance_id": "<instance_id>",
  "ts": "2026-11-07T21:05:00Z",
  "data": { "device_id": "dev_8f7e6d5c", "device_token": "sec_..." }
}
```
The host verifies the token, revokes the device, replies `device.unpair.ack` with the same `id`, then closes this socket and any other open socket of that device (code 1000):
```json
{ "v": 1, "id": "<same id>", "type": "device.unpair.ack", "instance_id": "<instance_id>",
  "ts": "2026-11-07T21:05:00Z", "data": { "status": "ok", "device_id": "dev_8f7e6d5c" } }
```
A wrong or already-revoked token gets `error` `AUTH_FAILED` (the app treats "already revoked" as done). If the host can't be reached the app forgets locally anyway and points the user to `hermes lekora devices`.

### Adding and deleting agents: `profile.create`, `profile.delete` (spec: `agent-lifecycle.md`)
- `profile.create` `{name, description?}` → `profile.create.ack` `{status: "ok", profile}` (`profile` as in `hello.ack`).
- `profile.delete` `{profile_id, confirm}` (`confirm` repeats the `profile_id`) → `profile.delete.ack` `{status: "ok", profile_id, backup}` (where the copy made first is kept).
- `profiles.changed` (Host -> Client) `{profiles, profile_op_running}`: the new list, to every connected phone, the asking one too.
- These can take minutes; the phone's other messages don't wait for them.
- Errors, all recoverable: `INVALID_NAME`, `PROFILE_EXISTS`, `UNKNOWN_PROFILE`, `CANNOT_DELETE_DEFAULT`, `CONFIRMATION_REQUIRED`, `BACKUP_FAILED` (nothing was deleted), `PROFILE_OP_FAILED` (Hermes couldn't do it), `PROFILE_ADMIN_UNAVAILABLE` (not allowed on this instance).

## 2. Chat messages: `chat.send`, `chat.message`

### `chat.send` (Client -> Host)
What the user says to an agent, or to a group (`profile_id: "group:<id>"`, §23):
```json
{
  "v": 1,
  "id": "a1b2c3d4-e5f6-7a8b-9c0d-1e2f3a4b5c6d",
  "type": "chat.send",
  "instance_id": "<instance_id>",
  "profile_id": "assistant",
  "ts": "2026-11-07T21:05:00Z",
  "data": {
    "text": "What's on tomorrow?"
  }
}
```
It may also carry `files` (§11), `voice` (§12), `hands_free` (§15), `heard` (§27), `about` and `review` (§18).

### `chat.message` (Host -> Client)
A saved message, from either side:
```json
{
  "v": 1,
  "id": "e5f6a7b8-c9d0-1e2f-3a4b-5c6d7e8f9a0b",
  "type": "chat.message",
  "instance_id": "<instance_id>",
  "profile_id": "assistant",
  "ts": "2026-11-07T21:05:01Z",
  "data": {
    "seq": 106,
    "role": "assistant",
    "text": "Two meetings: 10:00 and 14:30."
  }
}
```
- `role`: `user`, `assistant`, `system` (one of Hermes' own lines, §29), or a card: `approval`, `question`, `confirm` (§6), `model`, `choice` (§8), `delegation` (§22).
- Optional fields, each in its own section: `rev`, `client_id`, `at` (§5), `draft_id` (below), `card` (§6, §8), `files` (§11), `voice`, `transcript` (§12), `voicing`, `spoken`, `voice_key`, `voice_problem`, `spoken_text` (§13), `artifact`, `about`, `review` (§18), `session` (§19), `delegation` (§22), `speaker` (§23), `notice` (§29), `from_app` (§30).

---

### Streaming: `chat.draft` and `chat.typing` (Host -> Client)
See `streaming.md`. Neither is stored or replayed.
- `chat.draft` `{draft_id, text, speaker?, discard?}`: the full text so far of a reply being written. Empty `text` drops it. In a group, `speaker` is the agent writing, and `discard: true` comes with the empty text when it had nothing to add.
- `chat.typing` `{active, status?, speaker?}`: whether the agent is working, and on what.
- A saved `chat.message` may carry `draft_id`, so the phone replaces that live bubble.
- A `chat.message` with a `seq` the phone already has replaces its text (an agent's correction).

---

## 3. `error` (Host -> Client)
Standardized error responses delivered when a request fails or session authentication fails:
```json
{
  "v": 1,
  "id": "d0e1f2a3-b4c5-6d7e-8f9a-0b1c2d3e4f5a",
  "type": "error",
  "instance_id": "<instance_id>",
  "ts": "2026-11-07T21:00:01Z",
  "data": {
    "code": "AUTH_FAILED",
    "reason": "Invalid or revoked device token",
    "recoverable": false
  }
}
```
Standard error codes: `TOKEN_EXPIRED`, `TOKEN_INVALID`, `AUTH_FAILED`, `INCOMPATIBLE_VERSION`.

Added by the host gateway (Phase 1):
- `INVALID_MESSAGE`: malformed JSON, a binary frame, wrong `instance_id`, empty `text`, or unknown message type.
- `UNKNOWN_PROFILE`: `chat.send` named a profile the host does not have (recoverable).
- `AGENT_ERROR`: the agent could not take the message (recoverable).
- `UNAVAILABLE`: this instance can't do that, or couldn't reach Hermes or a service for it just now; `reason` says which (recoverable). Features with their own code for this, such as `KANBAN_UNAVAILABLE`, use that one.

Each feature's own codes are in its section.

Auth-related errors (`TOKEN_*`, `AUTH_FAILED`, `INCOMPATIBLE_VERSION`) close the socket (code 1008) after the error is sent. So does a wrong `instance_id`, and anything malformed sent before signing in. An unauthenticated socket that sends nothing valid within 5 seconds is closed with code 1008.

## 4. Gateway behaviour notes (Phase 1)
- A successful `pair.request` also authenticates that socket; the app may send `hello` on the same socket straight afterwards.
- `chat.send` is stored as an event (`role: "user"`) and pushed to every connected device, the sender included, carrying `client_id` (the `chat.send` id) so the sender learns its `seq` (changed in Phase 2, see §5). Replies (`role: "assistant"`) go to every connected device. Replay after `hello.ack` includes both roles.
- A repeated `chat.send` `id` isn't saved or given to the agent again: the sender gets the saved message back, on any connection (`resend_safe`, §5). Older plugins only ignore a repeat on the same connection.
- `device.unpair` is accepted before authentication (like `hello`).
- Revocation is checked on every message from an authenticated socket and before every broadcast. A device revoked while connected (e.g. by `hermes lekora devices --revoke` in another process) gets `error` `AUTH_FAILED` for its next message and the socket closes (1008); it receives no further broadcasts.


## 5. Chat history and read state (Phase 2; spec: `chat-history.md`)
All additions are optional fields or new types; protocol version stays 1.

### `hello` adds `since_rev`
`{ ..., "last_seq": 142, "since_rev": 377 }`. `since_rev` is the highest `rev` the phone has seen (0 = no cache). Without it, the host replays everything after `last_seq` as before.

### `hello.ack` adds `rev`, `replay`, `read`
`resend_safe: true` (2026-12-24, message-delivery.md): the plugin remembers every `chat.send` id for good, so a repeat is answered with the saved message (or `chat.received` `{client_id}` when it has been deleted since) and never given to the agent twice. After the replayed messages it then sends `replay.done` `{rev}`, with the `hello`'s `id`; only then does the phone save `rev`. Phones that don't send `since_rev` don't get `replay.done`.

```json
{ "status": "ok", "current_seq": 150, "instance_name": "Primary Hermes", "profiles": [ ... ],
  "rev": 380, "replay": "changes", "read": { "default": 148, "bruce": 120 } }
```
- `replay: "changes"`: the `chat.message`s that follow are every message changed after `since_rev`, in `rev` order (new ones and corrections).
- `replay: "recent"`: the newest 50 messages of each agent follow, in `seq` order. The phone drops its cached saved messages first (its unsent ones stay). Also sent when saved messages were removed after `since_rev`, so the phone drops them too.
- `read`: each listed agent's read marker (highest `seq` read).

### `chat.message` adds `rev` and `client_id`
`{ "seq": 151, "role": "user", "text": "Hi", "rev": 381, "client_id": "<the chat.send id>" }`. `client_id` only on user messages sent from a phone. A message with a `seq` the phone already has replaces its text (corrections carry a new `rev`).

### `history.fetch` (Client -> Host) / `history.page` (Host -> Client)
```json
{ "type": "history.fetch", "profile_id": "bruce", "data": { "before_seq": 120, "limit": 100 } }
{ "type": "history.page", "id": "<same id>", "profile_id": "bruce",
  "data": { "messages": [ { "seq": 80, "role": "assistant", "text": "...", "rev": 80 } ], "has_more": true } }
```
`messages` are that agent's newest messages older than `before_seq` (all, when omitted), oldest first; `limit` is capped at 100. Unknown agent: `error` `UNKNOWN_PROFILE`.

### `chat.read` (both directions)
`{ "type": "chat.read", "profile_id": "bruce", "data": { "seq": 151 } }`. From a phone: the host moves the agent's marker to `seq` (never backwards) and sends the same `chat.read` to the user's other connected phones. No reply.

### `at` on messages (Phase 2; spec: `agents-home.md`)
`chat.message` data and each `history.page` message carry `at`: when the host saved the message, UTC ISO 8601 (`"2026-11-08T22:42:05Z"`). Optional for the phone: older hosts don't send it. `hello.ack` carries `message_times: true` from hosts that do.

## 6. Permission and question cards (Phase 2; spec: `prompts.md`)

### Cards are chat messages
A card is a `chat.message` with `role` `approval` or `question` and a `card` object; `text` is a one-line summary (for previews and older apps). Status changes resend the same `seq` with a new `rev` (like corrections), so replays and other phones stay in step.
```json
{ "seq": 210, "role": "approval", "rev": 412, "at": "2026-11-08T23:10:00Z",
  "text": "Wants to run: rm -rf ./build",
  "card": { "kind": "approval", "id": "c_5f2a91", "status": "pending",
            "command": "rm -rf ./build", "description": "recursive delete",
            "choices": ["once", "session", "always", "deny"], "smart_denied": false,
            "expires_at": "2026-11-08T23:15:00Z" } }
{ "seq": 214, "role": "question", "rev": 420, "text": "Asks: Which venue?",
  "card": { "kind": "question", "id": "c_77b0c3", "status": "pending",
            "question": "Which venue?", "choices": ["Ramen512", "Kemuri"], "multi_select": false } }
```
A third kind, `confirm` (role `confirm`), is a slash command such as /new asking to be confirmed: `title`, `description`, `choices` `["once","always","cancel"]`, `expires_at`; statuses `pending`, `confirmed_once`, `confirmed_always`, `cancelled`, `answered_in_chat`, `closed`, `expired`. It's answered with `choice`, like an approval.

`status`:
- approval: `pending`, `allowed_once`, `allowed_session`, `allowed_always`, `denied`, `timed_out`, `answered_in_chat`, `closed`, `expired`;
- question: `pending`, `answered`, `answered_in_chat`, `closed`, `expired`.

Answered cards add `answer` (question) or `reason` (a denial's reason). `expires_at` is optional.

### `prompt.respond` (Client -> Host) / `prompt.respond.ack` (Host -> Client)
```json
{ "type": "prompt.respond", "profile_id": "bruce",
  "data": { "card_id": "c_5f2a91", "choice": "deny", "reason": "not now" } }
{ "type": "prompt.respond", "profile_id": "bruce",
  "data": { "card_id": "c_77b0c3", "answers": ["Ramen512"] } }        // or "text": "my own answer"
{ "type": "prompt.respond.ack", "id": "<same id>", "data": { "card_id": "c_5f2a91", "status": "denied" } }
```
- `choice` is one of the card's `choices`.
- `answers`: one or more of the question's choices (several only if `multi_select`).
- `text`: a typed answer ("Other…" or an open question).

A card that's no longer pending (answered on another phone, timed out…) is not an error: the ack carries its current `status`. If Hermes no longer has the request (e.g. it restarted), the card becomes `expired` and the ack says so.

Errors (`error`, same `id`), recoverable:
- `UNKNOWN_CARD`: no such card for that agent.
- `INVALID_ANSWER`: a choice not offered, or an empty answer.

## 7. Slash commands (Phase 2; spec: `slash-commands.md`)
```json
{ "type": "commands.list", "profile_id": "bruce", "data": {} }
{ "type": "commands.list.result", "id": "<same id>", "profile_id": "bruce",
  "data": { "fingerprint": "3f9c0a1b2c3d4e5f",
            "commands": [ { "name": "approvals", "description": "Show or change approval mode",
                            "args": "[manual|smart|off]", "choices": ["manual", "smart", "off"],
                            "aliases": [], "group": "hermes", "category": "Configuration" } ] } }
```
- `group` is one of `hermes`, `plugin`, `skill` or `quick`.
- `fingerprint` changes when the list changes.
- An empty list means the host couldn't read Hermes' commands.
- An unknown agent gets `error` `UNKNOWN_PROFILE`.

## 8. Model and choice pickers (Phase 2; spec: `model-picker.md`)
Cards (§6) with `kind` `model` or `choice`:
```json
{ "kind": "model", "id": "c_1", "status": "pending", "current_model": "claude-opus-5-5", "current_provider": "anthropic",
  "providers": [ { "slug": "anthropic", "name": "Anthropic", "models": ["claude-opus-5-5", "claude-sonnet-5-5"],
                   "is_current": true, "total_models": 2, "model_labels": { "…": "Free" } } ] }
{ "kind": "choice", "id": "c_2", "status": "pending", "title": "**Reasoning**: medium",
  "options": [ { "value": "low", "label": "Low", "is_current": false } ] }
```
Answers use `prompt.respond`:
- model: `{card_id, model, provider, confirmed?}`. The ack may be `needs_confirmation` with `message` (why Hermes wants you to confirm); answer again with `confirmed: true`.
- choice: `{card_id, choice: value}`.

Several answers to model cards in one chat are handled one at a time, in order; the phone's other requests don't wait for them.

Statuses: `pending`, `chosen` (model cards add `chosen: {model, provider, provider_name}`, choice cards add `answer`), `failed`, `closed`, `expired`.

### The Model button: `model.picker` (Client -> Host) / `model.picker.result` (Host -> Client)
```json
{ "type": "model.picker", "profile_id": "bruce", "data": {} }
{ "type": "model.picker.result", "id": "<same id>", "profile_id": "bruce", "data": { "card": { "kind": "model", "id": "c_9", "status": "pending", … } } }
```
- The host sends Hermes `/model` without saving a chat line; Hermes' picker comes back as `card` (a `model` card as above) to this phone only. It is never saved as a chat message or sent to other phones.
- Answer it with `prompt.respond` as usual. The ack's status applies; no `chat.message` updates follow for it (only Hermes' confirmation line after a switch).
- `prompt.respond` `{card_id, cancel: true}`: the picker was put away; the ack is `closed`. Allowed for `model` and `choice` cards (others: `INVALID_ANSWER`).
- Errors (`error`, same `id`, recoverable): `UNKNOWN_PROFILE`; `UNAVAILABLE` with `reason` when Hermes doesn't open its list (its own words, e.g. the agent is busy) or doesn't within 30 seconds, or for a group chat.

### Model details (owner's request, 2026-11-09)
Plain requests, each answered with `<type>.result` (same `id`):
- `models.catalog`
  - Sent: `{provider, models?}` (`profile_id` set).
  - Answer: `{provider, complete, models: [{id, name?, maker?, maker_name?, created?, context?, input?, output?, cache_read?, free?, reasoning?, vision?, tools? (can use tools; not from OpenRouter, whose list has only those that can)}]}`.
  - Prices are USD per 1M tokens.
  - For OpenRouter and AIML API (`aimlapi`), `models` is the whole tool-capable catalog (`complete: true`); otherwise, details of the given ids where Hermes knows them.
  - AIML API models may also carry `files`, `web_search`, `audio`, `zdr` (bools), `discount` (0…1), `popular` (rank, 1 = most; the list comes popular first), `description` and `max_output`.
- `models.hosts`
  - Sent: `{model, provider?}` (no `provider`: OpenRouter).
  - Answer: `{model, hosts: [{name, tag, input?, output?, cache_read?, discount?, context?, max_output?, quantization?, uptime?, status (OpenRouter's own number)}], routing: {mode, hosts}}`.
- `models.routing.set`
  - Sent: `{model, mode: balanced|cheapest|fastest|one|prefer|only|custom, hosts?: [tag…], no_training?: bool}`.
  - Answer: `{mode, hosts, no_training, backup}`, where `backup` is null when nothing changed.
  - `models.hosts` routing also carries `no_training`, and hosts carry `country`, `privacy_url` and `terms_url`.
  - `custom` keeps a setting made by hand and changes only its `data_collection` (`no_training`).
  - Errors: `INVALID_ROUTING` (no hosts for prefer/only, a new host not serving the model, or `custom` with nothing made by hand) and `UNKNOWN_MODEL`.
- AIML API (`provider: "aimlapi"` on `models.hosts` and `models.routing.set`):
  - `models.hosts` answers `{model, provider: "aimlapi", hosts, routing}`. Hosts are AIML's first choice (`default: true`), then fallbacks cheapest first; `tag` is AIML's provider key, `discount` 0, `max_output`, `quantization`, `uptime`, `status`, `country`, `privacy_url` and `terms_url` null. `routing` is `{mode, hosts, no_training, sort?}`.
  - `models.routing.set` is `{model, provider: "aimlapi", mode: balanced|one, hosts?, no_training?, sort?: price|throughput}`, answered `{mode, hosts, no_training, sort?, backup}`. `balanced` is Automatic (no setting). `one` uses `hosts[0]`; `sort` and `no_training` count only for `opentree` and are dropped otherwise. A model only OpenTree runs sends `one` with `["opentree"]` when either is set, `balanced` when both are default.
  - A setting made by hand that doesn't fit reads as `mode: "custom"`. `INVALID_ROUTING`: a company that doesn't run the model (a saved one that stopped may stay). `UNKNOWN_MODEL`: not a tool-capable AIML model.
- All three: `UNKNOWN_PROFILE`, and `UNAVAILABLE` when OpenRouter, AIML API or Hermes couldn't be asked. `models.hosts` and `models.routing.set` without a `model`: `INVALID_MESSAGE`.

`prompt.respond` for a model card also accepts any model from OpenRouter's catalog when the provider is `openrouter` (likewise AIML's when it is `aimlapi`), and `scope`: `session` | `global`. With a scope, the host sends Hermes `/model <id> --provider <slug> --<scope>` under its own message id, waits for Hermes' reply (up to 25 seconds), and `chosen` carries the `scope`. The ack's `status` (since 2026-12-24):
- `needs_confirmation` with `message`: Hermes' own question (price, training on your data, a long chat). `confirmed: true` for the same model, provider and scope answers it; another choice or `cancel` answers it no.
- `switched`: Hermes said it switched (the Model button's list). A card in the chat gets `chosen`, and its ack also carries `switched: true`.
- `asked`: Hermes hasn't said anything in time. What it says later shows in the chat, a question as a `confirm` card.
- An `error` `UNAVAILABLE` with Hermes' words when it refuses; the list stays open for another choice.
- Older plugins answer `chosen` as soon as the command was passed on, so with a scope it only means Hermes was asked.

## 9. Per-chat settings (Phase 2; spec: `chat-settings.md`)
Plain requests with `profile_id` set, each answered with `<type>.result` (same `id`):
- `settings.get`
  - Sent: `{}`.
  - Answer (any part may be `null` = unknown): `{model: {model, provider, this_chat}, reasoning: {effort, this_chat}, show_reasoning, fast, yolo, personality: {current, options: [{name, description}]}, approvals, title, usage: {input_tokens, output_tokens, total_tokens, context_tokens, context_length, cost_usd}}`.
- `settings.set`
  - Sent: `{key, value}`. Keys: `reasoning` (none|minimal|low|medium|high|xhigh|max|ultra|reset), `show_reasoning` (bool), `fast` (normal|fast|auto|ultrafast), `yolo` (bool), `personality` (a listed name or `none`), `approvals` (manual|smart|off), `title` (text, max 100).
  - Answer: `{key, command}`, the Hermes command sent, or `null` when nothing needed changing.
- `settings.action`
  - Sent: `{action: new|compress|undo|retry}`.
  - Answer: `{action, command}`.
- Errors: `INVALID_SETTING`, `UNKNOWN_PROFILE`, `UNAVAILABLE` (Hermes' settings couldn't be reached).

## 10. Several Hermes instances (Phase 2; spec: `multiple-instances.md`)
- Each instance is its own connection; every envelope's `instance_id` says which instance it's from. The app ignores envelopes whose `instance_id` isn't the connection's.
- `hello.ack` / `pair.response` `instance_name`: the name chosen in the app, else the `instance_name` plugin setting, else the machine's network name.
- `instance.rename` (Client -> Host)
  - Sent: `{name}` (1–40 characters, spaces collapsed).
  - Answer: `instance.rename.result` `{instance_name}`.
  - Errors: `INVALID_NAME`.
- `instance.changed` (Host -> Client): `{instance_name, user_name}`, sent to the other connected phones after a rename, or when your name changes (§16).

## 11. Files (Phase 3; spec: `files.md`)
A file: `{file_id, name, mime, size, kind: image|video|audio|document}`.
- `chat.message` may carry `files: [file…]` (text may then be empty).
- `chat.send` accepts `files: [file_id…]` (max 10, uploaded to the same agent; `text` may be empty when files are given).
- Upload (Client -> Host, `profile_id` set), each answered with `<type>.result`:
  - `file.upload.begin` `{name, mime, size, copy_of?}` → `{file_id, chunk_size}`. `copy_of`: the `artifact_id` of the document this upload is a copy of (From Project, §33); a project that lists that document doesn't list the file too.
  - `file.upload.chunk` `{file_id, offset, data}` (base64, at most `chunk_size` bytes, in order) → `{file_id, received}`.
  - `file.upload.end` `{file_id}` → `{file}`.
- `file.read` `{file_id, offset}` → `{file_id, offset, data, size, done}` (up to 384 KB per answer).
- `files.usage` `{}` → `{bytes, count}`. This and `file.read` need no `profile_id`.
- Errors: `FILE_TOO_LARGE` (over 100 MB), `UNKNOWN_FILE`, `INVALID_FILE` (bad offset, size mismatch, too many files), `UNAVAILABLE` (the instance couldn't store it).

## 12. Voice notes (Phase 4; spec: `voice.md`)
- `chat.send` may carry `voice: {duration, waveform}` with exactly one uploaded audio file: a voice note. `duration` in seconds; `waveform` up to 64 levels from 0 to 1.
- `chat.message` for it carries the same `voice`, and `transcript` (text) once Hermes has transcribed it (the message is resent with a new `rev`).
- Errors: `INVALID_FILE` (not exactly one audio file, or damaged details), `UNAVAILABLE` in a group chat (no voice notes there yet).

## 13. Hearing replies (Phase 4; spec: `voice.md` §2)
Requests with `profile_id` set, answered with `<type>.result`:
- `voice.settings.get` `{}` → `{settings: {speak: off|voice_notes|always, engine: iphone|hermes, voice: <iPhone voice id>|null, rate: 0…1}, hermes_voice: {available, provider}}`.
- `voice.settings.set` `{settings}` → `{settings}`; other phones get `voice.settings.changed` `{settings}`. With a `chat_id` (§37), `speak` and `style` are that chat's own (off until switched on; without one, the main chat's) and the rest is the agent's. Both are accepted for a chat before its first message.
- `voice.speak` `{seq}` (an agent reply) → `{seq, file, files}`: the reply in the agent's Hermes voice (all parts, in order), read with `file.read`.
- Settings also carry `style: tts|personality`, `style_source: hermes|preset|custom`, `style_preset` (a Hermes personality name), `style_instructions` (the user's own, text or null) and `fillers`, `pauses`, `pace` (0–2 each); `voice.settings.get` also returns `default_style_instructions` (the built-in speech rules).
- Voice mode (`speak` not off, with a Hermes voice): `voice.reply` (Host -> Client) `{message_id, style, problem?}` as soon as a reply is going to be a voice note (and again with `problem` if its audio can't be played on iPhone); `voice.segment` `{message_id, index, file}` for each spoken part as it's made. `message_id` is the live draft id, or the saved message's `voice_key`. The saved `chat.message` carries `voicing` (style) from the start, then `spoken: [file…]` (and `voice_problem`) when done. (`spoken_text` / `script` appear only on replies from the first personality-voice version, which rewrote replies.)
- Errors: `INVALID_SETTING`, `VOICE_UNAVAILABLE`, `UNKNOWN_MESSAGE`.

## 14. Agent tools in Lekora chats (spec: `agent-tools.md`)
- `agent.tools.get` `{}` → `{toolsets: [{key, label, description, enabled}], elsewhere: {platform: [keys]}, lekora_skill: on|off|missing}` (`lekora_skill`: Lekora's own tools for this agent, through its skill; docs/agent-command.md).
- `agent.tools.set` `{changes: {key: bool}}` → the same, read back from Hermes, plus `problem` if a change didn't apply.
- Errors: `INVALID_SETTING`, `BACKUP_FAILED`, `TOOLS_FAILED`, `UNAVAILABLE`.

## 15. Hands-free (spec: `voice.md` §3)
- `chat.send` may carry `hands_free: true` (text recognised on the phone, or a voice note): the reply is spoken (as with voice replies "always"), whatever the chat's own setting. Its text may contain sound tags such as `[laughs]` (voice.md §3, "The vibe").
- `voice.segment` may carry `data`: the part's audio (base64) when it's small (≤ 256 KB), so the phone keeps it as if fetched and plays it at once.
- `voice.log` (phone → plugin, no reply; `profile_id`): `{line}` (up to 300 characters), a hands-free diagnostics line for the instance's log; never what was said.
- `voice.timing` (phone → plugin, no reply; `profile_id`): `{silence_wait, recognize, audio_received, playing, total}` in seconds, for the first sound of a hands-free reply. The plugin logs it next to its own timings.

## 16. Your name (spec: `your-name.md`)
- `hello.ack` carries `user_name` ("" until chosen).
- `user.name.set` `{name}` (up to 80 characters; "" clears) → `user.name.set.result` `{user_name}`; other phones get `instance.changed` `{instance_name, user_name}`.

## 17. Direct voice (spec: `voice.md` §4)
- `voice.reply` may carry `streaming: true`: the reply's sound also comes as `voice.stream`.
- `voice.stream` (plugin → phones, not stored; `profile_id`): `{message_id, index, chunk, rate, data, last?}`: part `index` of the reply, chunk number `chunk`, 16-bit little-endian mono PCM at `rate` Hz (base64). `last: true` (empty `data`) ends the part. The saved part follows as `voice.segment`.
  - With `codec: "opus"` (only to a phone that said it can, see `call.state`): `rate` is 24000 and `data` is base64 of Opus packets, each preceded by its length (2 bytes, big-endian); mono, 20 ms each. `skip` (with a part's first chunk): samples to drop from the start of the decoded sound. About a tenth of the size.
  - `end: true` (no `data`; `index` is the number of parts): the whole reply has been sent; the phone plays whatever it still holds.
- `call.state` (phone → plugin, no reply; `profile_id`): `{on, codecs: ["opus"]}`, when a hands-free call starts or ends and after every connect. `voice.stream` goes only to phones in a call, and to older apps that never send this (as PCM).
- `voice.direct.get` → `voice.direct.get.result` `{settings, keys, hermes_streaming, labels}`: `settings` `{source: auto|fish|elevenlabs|openai|off, fish {voice_id, model, speed}, elevenlabs {voice_id, model_id}, openai {base_url, model, voice}}`; `keys` per service: "app", the Hermes `.env` name in use, or ""; `hermes_streaming`: e.g. "Hermes (elevenlabs)" or null; `labels`: each service's name to show.
- `voice.direct.set` `{settings, key?: {provider, value}}` (value "" forgets a saved key) → `voice.direct.set.result` (same as get). Keys are never sent to phones.
- `voice.direct.test` `{text?}` → `voice.direct.test.result` `{file}`: a short sample in the chosen voice. Errors, with the reason in plain words: `VOICE_NOT_STREAMING` (this choice can't stream), `VOICE_NOT_CHOSEN`, `VOICE_NOT_FOUND`, `VOICE_KEY_REFUSED`, `VOICE_NO_CREDIT`, `VOICE_BUSY`, `VOICE_UNREACHABLE`, `VOICE_FAILED`.
- All three: `UNKNOWN_PROFILE`, `UNAVAILABLE`.

## 18. Artifacts (spec: `artifacts.md`)
- `chat.message` may carry `artifact` `{artifact_id, title, kind (html|markdown|code|svg|text|mermaid|react), language?, version, updated_at, excerpt?, action (created|updated|edited), outside?}`: a card (`outside: true`: changed some other way than the agent's tools, so it doesn't count for projects, §33). `excerpt`: the first lines of code, markdown or text (up to 14 lines, 900 characters), for the card's preview; only here, not in the lists below. A user message may carry `about` (same fields, no action): "ask to change" this artifact.
- `chat.send` may carry `about` `{artifact_id}` and, with it, `review` `[{line_start, line_end, quote, comment}]` (up to 100; text may be empty): a review. The saved message carries `review`; the agent receives every comment in line order with its lines quoted. Otherwise the plugin adds the artifact's title, id and version to what the agent receives (the saved message stays as typed).
- `artifacts.list` → `artifacts.list.result` `{artifacts: [{artifact_id, title, kind, language?, version, updated_at}]}` (newest change first).
- `artifact.get` `{artifact_id, version?}` → `artifact.get.result` `{artifact_id, title, kind, language?, version, shown_version, content, versions: [{version, author (agent|user), note?, created_at, size}], page_state?: {key: value}}` (`page_state`: what the page keeps in localStorage, saved between openings).
- `artifact.save` `{artifact_id, content, base_version?, note?}` → `artifact.save.result` `{artifact}`; error `ARTIFACT_CHANGED` when a newer version exists than `base_version` (without it, saved whatever is there). Content is up to 2 million characters.
- `artifact.changed` (plugin → phones, not stored): `{artifact}` after any new version.
- `artifact.state.save` `{artifact_id, state: {key: value}}` (text keys and values, up to 1 MB; `{}` clears) → `{artifact_id, saved: true}`; error `TOO_LARGE`.
- Errors: `UNKNOWN_ARTIFACT`, `UNKNOWN_VERSION`, `INVALID_ARTIFACT` (nothing in it, or a field that isn't right), `ARTIFACT_TOO_LARGE`, `UNKNOWN_PROFILE`, `UNAVAILABLE`.

## 19. Past chats (spec: `chats.md`)
- `chat.message` may carry `session`: the Hermes conversation it belongs to.
- `chats.list`: see §30, which replaced the first version (it now lists every app's chats, in pages). With `query`, only chats whose title or messages contain it, each with `match` (the matching words; left out when only the title matches).
- `chat.history` `{session_id}` → `chat.history.result` `{session_id, messages}` (that conversation's newest 500 messages, as `chat.message` data).
- `chat.resume` `{session_id}` → `chat.resume.result` `{session_id}`: the plugin sends Hermes' own `/resume <id>`. Error `UNKNOWN_CHAT` for a conversation that isn't this agent's.

## 20. Board (spec: `kanban.md`)

**Trying again.** `kanban.create`, `kanban.comment`, `kanban.answer`, `kanban.attach` and `schedule.create` take `request_id?` (8 to 100 characters, the same on every try of one form). The plugin does a request once and answers a repeat with the first result; refusals aren't remembered. It keeps the newest 200 in memory. An older plugin ignores the field, so the app also looks at the list before it sends again.

No `profile_id`: boards are shared by every agent on the instance. `board` is a board slug; omitted or empty means Hermes' current (main) board. Times are seconds since 1970. Fields marked † are new with the rebuilt Board: an older plugin leaves them out, and answers the message types marked † with `INVALID_MESSAGE`.

**Reading**
- `kanban.board` `{board?, archived?: bool}` → `{board, boards: [board info], columns: [{key, label}], moves: {status: [status…]}, counts†: {status: number}, tasks: [card]}`. `tasks`: every open one and the newest 100 done (with `archived`, also the newest 100 archived); `counts` is every task. `moves` is Hermes' allowed manual moves (plus `archived` always, and `archived` → restore).
  - Board info: `{slug, name, icon?, color?† ("#22c55e"), description?†, current, open?† (tasks not done or archived)}`.
  - Card: `{id, title, status, assignee?, priority, created_at, started_at?, completed_at?, running_since? (only while running), summary? (up to 200 characters), waits_on (unfinished tasks it waits on), comments, attachments† (how many files), steps?†: {done, total} (of the tasks it waits on), due_at?†, needs?† (blocked only: what it needs, up to 1,200 characters), block_kind?† (needs_input, capability, dependency, transient), model?† (its own model), failures†}`.
- `kanban.search`† `{board?, query, status?, assignee?, offset?, limit? (1–200, default 60)}` → `{board, tasks: [card + {match?}], more: bool}`. Every word (the first 8, of up to 200 characters) must be in the title, description, result, a comment or, for words of 6 letters or more, the id. Open ones first, then the newest. Without `status`: everything but archived. `assignee` left out: everyone's; null: nobody's. An empty `query` gives that status's tasks, newest first (older pages). `match`: the words around what was found, when it isn't all in the title.
- `kanban.task` `{board?, task_id}` → `{board, task: card + {body?, result?, last_error?, provider?†, effort?†, skills?†: [name], goal†: bool, max_minutes?†, created_by?†} (summary whole), comments: [{id, author, body, created_at}], runs: [{id, profile?, status, outcome?, started_at, ended_at?, summary?, error?}], parents: [{id, title, status}], children: [{id, title, status}], attachments†: [{id, name, size, mime, by?, created_at}], warnings†: [{title, detail?, severity: warning|error|critical}], has_log†: bool, events: [{id, kind, created_at, summary}]}` (newest 100 events; heartbeats and Hermes' bookkeeping left out).
- `kanban.log`† `{board?, task_id}` → `{board, text, truncated}`: the last 60,000 bytes of what the worker printed, without terminal colours.
- `kanban.file`† `{board?, task_id, attachment_id, offset?}` → `{offset, data (base64, up to 384 KiB), size, done}`: a file on the task, in pieces.
- `kanban.models`† `{}` → `{providers: [{slug, name, models: [id]}]}`: what a task can be run on.

**Changes to a task**, each → `<type>.result` `{board, task: card}`:
- `kanban.create` `{board?, title (up to 300 characters), body? (up to 20,000), assignee?, priority? (−100 to 100), parents?: [id] (the first 50 count), triage?: bool, due_at?†, model?†, provider?†, effort?†, goal?†: bool, max_minutes?† (1–10,080), skills?†: [name] (up to 30)}`. `effort`: none, minimal, low, medium, high, xhigh, max or ultra.
- `kanban.edit` `{board?, task_id, title?, body?, priority?, due_at?†, model?† (with provider?), effort?†}`: only what is sent changes; null clears `due_at`, `model` and `effort` (back to the agent's own).
- `kanban.move` `{board?, task_id, status, note? (up to 10,000), reviewer?† (for review)}` (`archived` archives; from archived, restores). `note`: why it's blocked, or what was done.
- `kanban.assign` `{board?, task_id, assignee, stop?†: bool}` (null unassigns; a running task is refused unless `stop`, which stops it first).
- `kanban.answer`† `{board?, task_id, text (up to 10,000)}`: a comment signed with the user's name, then on to Ready. Only blocked, review or scheduled tasks.
- `kanban.comment` `{board?, task_id, body (up to 10,000)}` (signed with the user's name).
- `kanban.link` `{board?, task_id, parent_id, remove?: bool}` (the task waits on `parent_id`).
- `kanban.attach`† `{board?, task_id, file_id}`: a file the phone uploaded (`file.upload.*`), copied to the task. Hermes' own limit applies (25 MB unless it says otherwise).
- `kanban.detach`† `{board?, task_id, attachment_id}`: Hermes deletes the file.
- `kanban.stop` `{board?, task_id}` (a running task: its worker is stopped, it waits as blocked).

**Other changes**
- `kanban.delete`† `{board?, task_id}` → `{board, task_id}`. For good; a copy is written on the instance first (`<Hermes>/lekora-backups/tasks/<board>/`), without which nothing is deleted.
- `kanban.bulk`† `{board?, task_ids: [id] (1–200), change: kanban.move|kanban.assign|kanban.edit|kanban.delete, fields: {…}}` → `{board, results: [{task_id, ok, reason?}]}`: that change with the same fields to each, one refusal not stopping the others.
- `kanban.assist`† `{board?, task_id, action: specify|decompose|estimate}` → `{board, task_id, action, ok, reason?, made? (decompose: new tasks), tokens?, size? (S, M, L), why? (estimate)}`. Asks a model on the instance, so only when the user taps it; can take a minute or two. `ok: false` with a reason isn't an error. `specify` and `decompose` only in Triage.
- `kanban.board.create`† `{name (up to 60), description? (up to 500), icon? (up to 16), color?}`, `kanban.board.edit`† `{board, name?, description?, icon?, color?}` (only what is sent; "" clears), `kanban.board.archive`† `{board}`, `kanban.board.use`† `{board}` (makes it the current one), each → `{board, boards: [board info]}`.

`kanban.changed` (plugin → phones, not stored): `{board, task_ids}` after anything changes on a board (a heartbeat doesn't count; `task_ids` is empty when the board itself changed).

Errors: `KANBAN_UNAVAILABLE` (Hermes without a board, or without that feature), `UNKNOWN_BOARD`, `INVALID_BOARD`† (name, colour, or a board that can't be archived), `UNKNOWN_TASK`, `INVALID_TASK` (a field that isn't right, or that this Hermes version doesn't have), `MOVE_REFUSED` (Hermes' reason as text), `UNKNOWN_PROFILE` (assignee), `UNKNOWN_FILE`† and `FILE_TOO_LARGE`† (task files), `NO_LOG`† (never worked on).

## 21. Schedules (spec: `scheduler.md`)
`profile_id` is the agent the schedule belongs to (every request but `schedules.list` without one and `schedule.preview` needs it).
- `schedules.list` `{}` (no `profile_id`: every agent's) → `schedules.list.result` `{jobs: [job]}`. A job: `{id, profile_id, name, prompt, schedule: {kind: cron|interval|once, display, expr?, minutes?, run_at?}, state (scheduled|paused|completed|error|running), enabled, next_run_at?, last_run_at?, last_status?, last_error?, deliver, repeat: {times?, completed}, model?, provider?, skills: [], script: bool}` (times ISO 8601 with offset).
- `schedule.preview` `{schedule}` → `{kind, display, expr?, minutes?, run_at?, next: [ISO…] (up to 3)}`; error `INVALID_SCHEDULE` with Hermes' hint.
- `schedule.draft` `{description}` (up to 2000 characters) → `{name?, prompt, schedule, preview}` (preview as `schedule.preview`): a cron job drafted by Hermes' model from the user's words; nothing is created. Errors `DRAFT_UNAVAILABLE`, `DRAFT_FAILED`.
- `schedule.create` `{name?, prompt, schedule, deliver? ("lekora" = this agent's Lekora chat, the default; "local"; or a Hermes target), repeat? (int), model?, provider?, skills?, request_id?}` → `{job}`.
- `schedule.update` `{job_id, changes: {name?, prompt?, schedule?, deliver?, repeat? (null = forever), model? (null = default), skills?}, provider?}` → `{job}`. `provider` goes with a changed `model` ("" = none chosen); it sits beside `changes` because an older plugin refuses changes it doesn't know.
- `schedule.pause` / `schedule.resume` / `schedule.run` `{job_id}` → `{job}` (`schedule.run`: the next scheduler tick; refused while paused).
- `schedule.delete` `{job_id}` → `{job_id}`.
- `schedule.runs` `{job_id}` → `{runs: [{id, started_at, ended_at?, status: ok|failed|running, title}]}`, newest first (up to 30).
- `schedule.output` `{job_id, run_id}` → `{text}`: what that run produced (its Hermes output document's response, or the whole document; up to 60,000 characters).
- `schedules.changed` (plugin → phones, not stored; `profile_id`): `{}` after any change to that agent's schedules.
- Errors: `SCHEDULES_UNAVAILABLE`, `UNKNOWN_PROFILE`, `UNKNOWN_SCHEDULE`, `INVALID_SCHEDULE`, `SCHEDULE_REFUSED` (Hermes' reason as text).

## 22. Delegation (spec: `delegation.md`)
- A Delegated card is a `chat.message` with `role: "delegation"`, `text` (a one-line summary for anything that can't draw the card) and `delegation` `{status: working|done, helpers: [item]}` (`working` while any item is open). An item: `{id, parent? (the item that delegated it), goal, agent? (profile_id of who does it; absent for a sub-agent), task?, board? (board handoffs), status: waiting|working|finishing|blocked|done|failed|stopped|timed_out, doing? (what's happening now), steps, started_at, ended_at?, summary? (what came back, up to 4000 characters)}` (times ISO 8601 UTC). Updated in place: same `seq`, new `rev`, at most once a second.
- `delegation.stop` `{seq, helper_id?}` → `delegation.stop.result` `{stopped: [id]}`: a working sub-agent is interrupted; a running board task's worker is stopped (it waits as blocked, like the Board's Stop). No `helper_id`: everything stoppable on that card. Errors `UNKNOWN_CARD` (finished, or nothing to stop), `UNAVAILABLE`.

## 23. Group chats (spec: `group-chats.md`)
A group's chat key is `group:<group_id>`; it is used as `profile_id` on every message of the group, both ways.
- `groups.list` `{}` → `groups.list.result` `{groups: [group]}`. A group: `{group_id, name (up to 60 characters; a longer one is cut), members: [profile_id], created_at}`.
- `group.create` `{name, members}` (2+ known agents) → `group.create.result` `{group}`. `group.update` `{group_id, name?, members?}` → `{group}`. `group.delete` `{group_id}` → `{group_id}` (its messages are deleted too).
- `group.start` `{from, members}` (an agent's id, and the agents @mentioned in its chat) → `{group, created}`: the group with exactly those agents (made when there's none, named after them), which then gets a system message "From your chat with <name>" and that chat's last 5 user/agent messages (at their original times).
- `group.details` `{group_id}` → `{group, members: [{profile_id, model?, title?, usage: {input_tokens?, output_tokens?, total_tokens?, context_tokens?, context_length?, cost_usd?}}], totals: {cost_usd?, input_tokens?, output_tokens?}}`: each member's side of the group, read from Hermes as for a one-to-one chat's settings.
- `groups.changed` (plugin → phones, not stored): `{groups}` after any change.
- `chat.send` with `profile_id: "group:<id>"`: the user's message to the group (text and files as usual). `chat.message`, `chat.draft` and `chat.typing` for a group carry `speaker` (the agent's profile_id) on agent messages. `history.fetch`, `chat.read`, `prompt.respond`, `artifacts.*` and `file.*` take the group key like an agent's id.
- `hello.ack` `read` includes each group's key.
- Errors: `UNKNOWN_GROUP`, `INVALID_GROUP` (name missing, fewer than two members, unknown agent).

## 24. Analytics (spec: `analytics.md`)
- `analytics.get` `{days: 1|7|30, profile_id?}` → `analytics.get.result` `{days, since (ISO date), totals: {cost_usd, tokens, sessions}, daily: [{day (YYYY-MM-DD), cost_usd, tokens}], by_agent: [{profile_id, cost_usd, tokens, sessions}], by_model: [{model, cost_usd, tokens}], by_source: [{source, cost_usd, tokens}], estimated: bool, accounts: [account]}`. With `profile_id`, only that agent. `source` is Hermes' platform name (`lekora`, `telegram`, `cron`, `subagent`, `kanban`, `cli`, …) or `background` (background tasks).
- An account: `{provider, title, plan?, windows: [{label, used_percent?, detail?, reset_at?}], details: [line], unavailable_reason?, agents: [profile_id]}`; a provider that reports nothing is only `{provider, unavailable_reason, agents}`. As Hermes' own account checks word them.
- Errors: `INVALID_REQUEST` (days other than 1, 7 or 30), `UNKNOWN_PROFILE`, `UNAVAILABLE`.

## 25. Skills (spec: `skills.md`)
`profile_id` is the agent the skills belong to (not for `skills.search` / `skill.scan`).
- `skills.list` → `{skills: [skill]}`. A skill: `{name, description, category?, source: builtin|hub|local|lekora, enabled, essential, trust?}` (`essential`: can't be turned off; `lekora`: Lekora's own lekora-tools skill, on/off only, docs/agent-command.md).
- `skills.all` (no `profile_id`) → `{skills: [{name, description, category?, agents: [{profile_id, source, enabled, essential, trust?}]}]}`: every skill across every agent (owner, 2026-11-22: one Skills page).
- `skill.copy` `{name, to: [profile_id]}` (`profile_id`: an agent that has it) → `{name, added: [profile_id], failed: [{profile_id, reason}]}`: a catalog skill is installed by Hermes for them (same identifier), any other copied.
- `skill.get` `{name}` → `{skill, content}` (its SKILL.md).
- `skill.enable` `{name, enabled}` → `{skill}` (backs up the agent's config.yaml first; changes only `skills.disabled`).
- `skills.search` `{query}` → `{results: [{name, identifier, source, trust_level, description}]}`.
- `skill.scan` `{identifier}` → `{name, identifier, source, trust_level, verdict (safe|caution|dangerous), summary, policy (allow|ask|block), policy_reason, findings: [{severity, category, file, line, description}] (up to 50)}`.
- `skill.install` `{identifier}` → `{skill}`; error `INSTALL_REFUSED` with Hermes' reason.
- `skill.remove` `{name}` → `{name, backup?}`.
- `skill.draft` `{description}` → `{name, description, category?, content}` (nothing saved).
- `skill.save` `{name, content, category?, create: bool, base?}` → `{skill}`; errors `INVALID_SKILL`, `SKILL_EXISTS`, `UNKNOWN_SKILL`, `SKILL_CHANGED`. `base`: SHA-256 (hex) of the content an edit started from; when the file is different now, nothing is saved. Without it, saved as before.
- Errors: `UNKNOWN_PROFILE`, `UNKNOWN_SKILL`, `INVALID_REQUEST` (also: turning off or removing a skill Hermes needs, removing or editing Lekora's own), `REMOVE_FAILED`, `SKILLS_UNAVAILABLE`, `SKILLS_FAILED` (Hermes couldn't do it), `DRAFT_UNAVAILABLE`, `DRAFT_FAILED`.

## 26. MCP servers (spec: `mcp.md`)
`profile_id` is the agent concerned (`mcp.enable`, `mcp.remove`, `mcp.test`, `mcp.copy` (the agent that has it), `mcp.signin.start`); the rest have none.
- `mcp.all` → `{servers: [{name, description, source: catalog|registry|custom|plugin, kind: url|command, url?, command?, auth: none|key|oauth, agents: [{profile_id, enabled, tools ("all" | "N selected" | "N left out"), signed_in? (oauth only)}]}]}`. Secret values are never sent.
- `mcp.catalog` `{query?}` → `{entries: [{name, description, auth: none|api_key|oauth, needs: [{name, prompt, secret, required, default?}], preregistered, url?, vetted: true, installed_for: [profile_id]}]}`.
- `mcp.registry.search` `{query}` → `{results: [{id, name, title, description, version, kind: url|command|null, needs, runnable, reason?, website?, repository?, vetted: false}]}`; error `REGISTRY_UNAVAILABLE`.
- `mcp.add` `{source: catalog|registry|custom, name? (catalog, custom; optional for registry), id? (registry), to: [profile_id], values?: {need name: value}, url?, bearer?, oauth?, command?, args?, env?, description?}` → `{name, added: [profile_id], failed: [{profile_id, reason}], test?: {ok, tools?, failure?, error?, sign_in?}}`. Errors `MISSING_VALUE`, `CANT_RUN`, `SIGN_IN_ON_HERMES`, `INVALID_REQUEST`.
- `mcp.copy` `{name, to: [profile_id]}` → `{name, added, failed}` (its keys and sign-in are copied on the instance).
- `mcp.enable` `{name, enabled}` → `{name, enabled}`. `mcp.remove` `{name}` → `{name}` (confirmed in the app). Both back up the agent's config first.
- `mcp.test` `{name}` → `{ok, tools?: [{name, description}], failure?, error?, sign_in?}`.
- `mcp.signin.start` `{name, redirect_uri: lekora://mcp-oauth | http://127.0.0.1:<port>/callback, share_with?: [profile_id]}` → `{flow_id, status: starting|authorization_required|approved|error, authorization_url?, error?}`.
- `mcp.signin.finish` `{flow_id, callback_url}` → `{status, tools?, error?}` (on approval the sign-in is also copied to `share_with`). Sent again within 10 minutes, it gets the same outcome. `mcp.signin.cancel` `{flow_id}` → `{cancelled}`.
- Errors: `UNKNOWN_PROFILE`, `UNKNOWN_SERVER`, `UNKNOWN_FLOW`, `INVALID_REQUEST`, `REJECTED` (Hermes' safety check), `MCP_UNAVAILABLE`, `MCP_FAILED`.

## 27. Calls, polished (spec: `voice.md` §3)
- `chat.send` with `hands_free` may carry `heard`: what of the agent's reply (all its messages of that turn) was actually played when the user cut in; `""`: none of it. Left out when nothing was cut off. Ignored outside a call. The plugin also stops making and sending the voice of replies the user has cut off.
- `voice.stream`'s last chunk of a part carries `text`, that part's words.
- `voice.call_model.get` `{}` → `{model, provider}` or `{}` (calls use the main model). `voice.call_model.set` `{model, provider}` → the same (`""` model: back to the main model). Changes only `auxiliary.voice_chat`, backed up first. Errors: `INVALID_REQUEST` (not a model that can answer calls), `UNKNOWN_PROFILE` (a group too: it has no call model), `UNAVAILABLE`.
  - Both answers carry `aimlapi: true` when the agent has an AIML API key (`AIMLAPI_API_KEY`), and leave it out otherwise. With `provider: "aimlapi"` the model must be in AIML's tool-capable list.

## 28. Live calls (spec: `live-calls.md`)
`profile_id` is the agent.
- `live.engine.get` `{}` → `{engine: agent|gpt-live|fish-live, engines: [{id, name, available, reason?}]}`. `live.engine.set` `{engine}` → the same (kept until changed).
- `live.start` `{engine}` → `{engine, session_id?, livekit_url?, token?}` (Fish: a single-use LiveKit pass). Errors `NO_KEY` (GPT-Live without an OpenAI key), `UNAVAILABLE` (also Fish without its key), `LIVE_FAILED`.
- `live.audio` `{data}` both ways, base64 16-bit 24 kHz mono, GPT-Live only. No reply, never stored.
- `live.event` (plugin → phone) `{kind: transcript|working|done|error|closed, who?, text?}`.
- `live.ask` `{text}` → `{text}`: Fish's ask_agent tool, answered by the agent within 110 s.
- `live.mute` `{muted}` → `{muted}` (only GPT-Live's sound goes through the instance; Fish is muted on the phone). `live.stop` `{}` → `{stopped: true}`, also when there was no call; a call also ends when its phone disconnects.
- Any of these: `INVALID_REQUEST`, `UNKNOWN_PROFILE`, `UNAVAILABLE`, `LIVE_FAILED`.

## 29. Status Updates (spec: `status-updates.md`)
- `chat.message` with `role: "system"` may carry `notice`: one of Hermes' own notices, by group: `board` (task board pings), `memory` (memory add-ons' recall line), `busy` (interrupted, redirected, steered, queued, compressing, iteration budget), `lifecycle` (Hermes restarting / back online, MCP or skills reloaded), `background` (background task started / finished / still running), `progress` (stray tool activity), `important` (failures, and what needs the user's decision). System lines without `notice` (answers to the user's own commands) always show.
- Messages saved before they were recognised are re-tagged once by the plugin (role `system`, `notice` set, `was_role` kept in the store, new `rev`), so phones that hold them receive them again.
- `hello.ack` adds `status_updates` `{<chat key>: "minimal"|"all"}` for every agent and group chat.
- `status_updates.set` (`profile_id`: an agent or a group's chat key) `{value: "minimal"|"all"}` → `status_updates.set.result` `{value}`; the other phones get `status_updates.changed` `{value}` with the same `profile_id`. Errors `INVALID_SETTING`, `UNKNOWN_PROFILE`.

## 30. Chats everywhere (spec: `continuity.md`)
A chat summary: `{instance_id, profile_id, session_id, title?, preview? (last user or agent words, up to 160 characters), source (Hermes' sessions.source), source_label ("Lekora", "Desktop", "Terminal", "Telegram", …), automated: bool, started_at, last_at (Unix seconds), messages, current: bool (this agent's Lekora chat is on it), active: bool (a turn is running or the conversation is open in another app right now, when Hermes knows), cost? (USD: Hermes' own figure, the provider's `actual_cost_usd` when it gave one, else its `estimated_cost_usd`; left out when Hermes has none)}`. Newest `last_at` first; empty conversations left out.
- `chats.overview` `{include_automated?: bool}` (no `profile_id`) → `chats.overview.result` `{agents: [{profile_id, latest?: chat, recent: [chat] (up to 3 after latest)}]}`, every agent the phone may see.
- `chats.list` `{query?, include_automated?: bool, before?: last_at, limit? (default 50, max 200), sort?: "recent"|"messages"|"cost", offset?}` (with `profile_id`) → `chats.list.result` `{current, chats: [chat (+ match when query)], more: bool}`. Now every app's conversations, not only Lekora's; `before` pages back. `sort` (2026-12-23): `recent` (default, newest first, paged with `before`), `messages` (most user and agent messages first) or `cost` (highest cost first), each with newest first on a tie and paged with `offset` (how many already shown); an unknown sort is `recent`; with `query` the order is always newest first. Existing callers without the new fields keep working. The app no longer offers Show Automated (automated runs stay hidden); `include_automated` keeps working, default false.
- `chats.search` `{query, include_automated?: bool, limit? (default 30)}` (no `profile_id`) → `chats.search.result` `{results: [chat + {match}]}`, across every agent, through Hermes' message search (titles too).
- `chat.history` `{session_id}` → as §19; for a conversation from another app, its user and agent messages from Hermes' records as `chat.message` data with `from_app: source_label` (tool calls and tool results left out), read-only. Those messages aren't saved in Lekora: each has `seq` = Hermes' message id − 10¹² (negative, unique, in order) and `rev: 0`. (A Lekora chat Lekora saved nothing of is read the same way.) A chat begun in another app and continued in Lekora: Lekora's saved messages, plus what was said before that in this form.
- `chat.resume` `{session_id}`: a conversation from another app needs continuity allowed; otherwise error `NEEDS_PERMISSION` (with the plain reason; the app then sends `continuity.allow` and tries again, without asking). Allowed, the plugin sends Hermes' `/resume <id> --all`; Hermes' own refusal comes back as `RESUME_REFUSED` with its words.
- `continuity.allow` `{}` → `continuity.allow.result` `{allowed: true, changed: "<plain words of what was written, and the backup path>"}`; writes the setting in `continuity.md` (backup first). `hello.ack` adds `continuity_allowed: bool`.
- Turns taken in another app on a Lekora chat's current conversation are added to that chat (once each) as `chat.message` with `from_app` (and `session`): Hermes doesn't record which app took a turn, so `from_app` is the conversation's own app when it started elsewhere (e.g. "Desktop" after Continue Here), else "Another app". They are saved like any message (real `seq`).
- `chat.delete` `{session_id}` (with `profile_id`; owner, 2026-12-23) → `chat.delete.result` `{session_id}`: deletes one of this agent's conversations, from any app, with Hermes' own delete (its dashboard's: `SessionDB.delete_session(id, exclude_active_write_guards=True, include_compression_chain=True)`, so the whole compression chain and the conversation's transcript files go too). First a copy of it (Hermes' user and agent messages, and Lekora's own saved messages of it) is written to `<Hermes>/lekora-backups/chats/<profile_id>/<session_id>-<UTC time>.json`; then Lekora's own saved messages of it (`session` = it) are removed. The conversation this agent's Lekora chat is on gets a fresh one first (Hermes' own `/new`). Every other phone gets `chat.deleted` `{session_id}` (same `profile_id`) and drops it from its lists and chat. Errors: `UNKNOWN_CHAT` (not this agent's, or gone), `CHAT_ACTIVE` ("<Agent> is still replying in this chat. Try again when it's done.": a turn holds it, Hermes refused; nothing deleted), `NEW_CHAT_PENDING` (Hermes didn't start the fresh conversation yet, e.g. it asks to confirm /new; nothing deleted), `UNAVAILABLE`.
- `chat.rename` `{session_id, title}` (with `profile_id`; owner, 2026-12-24) → `chat.rename.result` `{session_id, title}` (the name as Hermes stored it): renames one of this agent's conversations, from any app, with Hermes' own title setter (its `/title` command's and its API server's: `SessionDB.sanitize_title`, then `SessionDB.set_session_title`, a `user` title Hermes' automatic titles never overwrite), so the desktop app and every other app show the new name. Hermes' rules hold: invisible and control characters dropped, spaces collapsed, at most 100 characters, unique within the agent. No copy is kept; the old title goes to the plugin's log. Then every phone (the asking one too) gets `chat.renamed` `{session_id, title}` (same `profile_id`, and `instance_id` as every message) and shows the new name in every list and the chat. Errors: `INVALID_TITLE` with a plain reason ("Give the chat a name.", "That name is too long (N characters). Keep it to 100 characters or fewer.", "Another chat is already called “…”. Pick a different name.", or Hermes' own words), `UNKNOWN_CHAT` (not this agent's, or gone), `CHAT_BUSY` (another write changed it at the same moment; try again), `UNAVAILABLE`.
- `active` (plugin, 2026-12-23): Hermes labels a conversation's activity while a turn runs and clears the label when it ends; a conversation is active while it has a label stamped under three minutes ago. Hermes doesn't record whether a conversation is merely open in another app, so that isn't reported.

## 31. Vault (spec: `vault.md`)
Requests carry no `profile_id`; each login names its agents. Replies reuse the request's `id`. `hello.ack` adds `vault: true`
when this Hermes has a vault.

A **login** (no secrets): `{kind: "login"|"payment"|"address", label, website? (origin, "https://host[:port]"), username?,
refs: [{profile_id, handle}], agents: [profile_id], check?}`. Logins with the same website and username are one entry across
agents; cards and addresses are one entry per saved item. Every website the plugin sends (here, `check`, the login card)
has its host in ASCII (punycode); what a phone sends may be Unicode and is converted.

`check: {status, website?, entered?}` (logins only; on `vault.list` items and the `vault.save.result` item) says where the
sign-in page is (spec: `vault.md`, "Finding the sign-in page"):
- `checking`: being looked at.
- `found`: the saved website was already moved to the sign-in page; `entered` is what it was before (an origin).
- `confirmed`: the saved website is right.
- `ask`: `website` is a suggested different site; nothing was changed.
- `not_found`: kept as typed.

No `check`: not looked at (or forgotten on a Hermes restart). Held in memory only.

- `vault.list` `{}` → `vault.list.result` `{items: [login], unreadable: [profile_id]}` (agents whose vault couldn't be read).
- `vault.reveal` `{refs}` → `vault.reveal.result` `{password, differs: bool}` (`differs`: agents hold different passwords;
  the first ref's is shown; an agent holding the login twice counts its newest). Logins only.
- `vault.save` `{refs?, website, username, password?, label?, agents: [profile_id] (at least one)}` →
  `vault.save.result` `{item: login}`. `refs`: the entry being changed. `password` left out keeps the saved one
  (needs `refs`). A website without a scheme gets `https://`. Agents not listed lose it. Changing it to a website and
  username already saved is refused (`INVALID_REQUEST`). Send `website` as typed: its origin is what's saved, and a
  path in it is the exact page to look at. Every login saved is checked (the result says `checking`). Adding (no `refs`)
  a username under a website its login was moved from saves it where the login is now (`item.website` says where).
- `vault.check.dismiss` `{refs}` → `vault.check.dismiss.result` `{}`: keep the website as it is; its `check` goes.
  Taking a suggestion is an ordinary `vault.save` `{refs, website: check.website, username, agents}` with no password.
- Event `vault.changed` `{}`: a check finished or was dismissed (the saved website, and its refs, may have changed).
  Connected phones read `vault.list` again.
- `vault.remove` `{refs}` → `vault.remove.result` `{removed: n}`. A login goes from every agent that has it, also a copy
  made since the list. A vault that can't be opened doesn't stop the others: `VAULT_FAILED` says it may still be there.

Errors: `VAULT_UNAVAILABLE`, `INVALID_REQUEST` (plain reason), `NOT_FOUND`, `UNKNOWN_PROFILE`, `VAULT_FAILED`. No error
text ever contains a password.

### The login card: an agent needs a login (spec: `vault.md`)
A card like those in §6: a `chat.message` with `role` `login` and a `card` object. Status changes resend the same `seq`
with a new `rev`. In a group chat it has the member as `speaker`.
```json
{ "seq": 231, "role": "login", "rev": 451, "at": "2026-12-27T18:00:00Z",
  "text": "Needs your login for shop.example.com",
  "card": { "kind": "login", "id": "c_9d04e1", "status": "pending",
            "site": "shop.example.com", "website": "https://shop.example.com", "agent": "bruce",
            "choices": ["not_now"], "expires_at": "2026-12-27T18:05:00Z" } }
```
- `website`: the origin the login is saved for and filled into. `site`: the same without the scheme (show this; flag
  `http://`). `agent`: the `profile_id` whose vault gets it (usually the chat's agent).
- `status`: `pending`, `saved` (it's in the vault), `not_now`, `timed_out` (5 minutes), `closed` (the turn was stopped,
  or a new message took its place), `failed` (nothing to show for it: check the Vault screen), `expired` (Hermes
  restarted).
- The card never carries the username or password, at any status.

Answers are `prompt.respond`, with `profile_id` of the chat:
```json
{ "type": "prompt.respond", "profile_id": "bruce",
  "data": { "card_id": "c_9d04e1", "username": "dana@example.com", "password": "made-up" } }
{ "type": "prompt.respond", "profile_id": "bruce", "data": { "card_id": "c_9d04e1", "choice": "not_now" } }
```
- `username` (trimmed, 1–200 characters) and `password` (as typed, 1–4096) are both required to save.
- `prompt.respond.ack` `{card_id, status}`. After a login it comes once the save is known (usually within a second, so
  show "Saving…"): `saved` or `failed`; `pending` if it still isn't known, and the card's next update says.
- A card no longer pending is not an error: the ack has its current `status`, and what was sent is thrown away.
- Errors: `INVALID_ANSWER` (`reason`: "Enter a username or email", "Enter a password", "That username is too long",
  "That password is too long"; the card stays pending), `UNKNOWN_CARD`, `UNAVAILABLE`.

## 32. Backup models (spec: `backup-models.md`)
The models an agent tries, in order, when its main model fails: Hermes' own `fallback_providers`. Each request names one agent in the envelope's `profile_id`.

- `models.backups.get` `{}` → `{main, backups, same_for_all, agents}`.
  - `main`: `{provider, model}`, the agent's main model, or `null`.
  - `backups`: `[{ref, provider, model}]` in the order Hermes tries them (entries from the older `fallback_model` key included). `ref` is an opaque id of one saved entry. No key, address or other setting of an entry is ever sent.
  - `agents`: how many agents there are. `same_for_all`: every agent has this same list.
- `models.backups.set` `{backups, all}` → the same shape as `get`, plus `failed`: the `profile_id`s that couldn't be written (only with `all`).
  - `backups`: the whole new list, at most 10. An entry is `{ref}` (keep that saved entry, with whatever else it holds) or `{provider, model}` (a new one). `[]` removes all backups.
  - `all: true` writes the same list to every agent. `false` or absent: only this one.
- Errors: `UNKNOWN_PROFILE` (a group too), `INVALID_REQUEST` (not a model or provider name, or more than 10), `CHANGED` (a `ref` is no longer there: get the list again), `UNAVAILABLE`.
- A change applies from the next message; no restart. An older plugin doesn't know these messages and answers as for any unknown one.

## 33. Projects (spec: `projects.md`)
No `profile_id` in the envelope: a project spans agents. Where a message means one agent's chat, its data carries `profile_id`.

A **project summary** is `{instance_id, profile_id, project_id, name, icon, goal, created_at, updated_at, agents: [profile_id], chats: [{profile_id, session_id}], tasks_done, tasks_total, needs_you, working}`. Times are Unix seconds. `icon` is one emoji (`📁` if none). `goal` may be `""`. `chats` is what the phone uses to mark chat rows. `needs_you` counts waiting cards and blocked tasks; `working` counts busy chats and running tasks.

- `projects.list` `{}` → `projects.list.result` `{projects: [summary]}`, the one changed last first.
- `projects.get` `{project_id}` → `projects.get.result` `{project: summary, chats: [chat], tasks: [task], files: [file], needs: [need]}`.
  - `chat`: a chat summary as in §30, newest first.
  - `task`: `{board, task_id, title, profile_id?, status, detail?, added: "board"|"handoff"}`; `status` is `waiting`, `working`, `blocked` or `done`. A task that no longer exists is left out.
  - `file`: a file descriptor as in §11 (`file_id, name, mime, size`), plus `profile_id`, `session_id`, `at`; newest first. `by_user: true` (else left out): the user sent it, so it isn't the agent's work.
  - `need`: `{kind: "card"|"task", profile_id, session_id?, board?, task_id?, title, detail?}`.
- `projects.create` `{name, icon?, goal?, chat?: {profile_id, session_id}}` → `{project: summary}`.
- `projects.update` `{project_id, name?, icon?, goal?}` → `{project: summary}`.
- `projects.delete` `{project_id}` → `{project_id}`.
- `projects.assign` `{profile_id, session_id, project_id}` → `{profile_id, session_id, project_id}`. `project_id: null` takes the chat out. `session_id: "current"` means the chat that agent's Lekora chat is on now (New Chat in This Project: start the new chat the usual way, then this). A chat in a project has the project's name and goal passed to its agent (`projects.md`). A chat already in another project moves.
- `projects.task` `{project_id, board, task_id, on}` → `{project: summary}`: add (`on: true`) or remove a Board task. A hand-off can't be removed.
- `projects.changed` `{}` (no `id` of a request): something about the projects changed; ask again. Sent to every connected phone.
- **Files added by the user** (`projects.md`). `projects.get.result` also carries `can_add_files: true` (an older plugin leaves it out), and each of its `files` has `added` (bool). An added file is `{file_id, name, mime, size, kind, added: true, at}` with no `profile_id` or `session_id`; a chat's file has `added: false`. All newest first, one entry per `file_id` (an added one wins).
  - `projects.get.result` also carries `documents`: the artifacts (§18) an agent made or changed with its tools in the project's chats (the user's own edits and changes made outside the tools don't move a document into a project), `[{artifact_id, title, kind, language?, version, updated_at, excerpt?, profile_id, session_id}]` (`updated_at` as in §18), one per artifact, the one changed last first, always the latest version. `profile_id` is the agent that made it: open it with §18's messages under that id.
  - `projects.files.add` `{project_id, file_id, replaces?}` → `{project_id, file}`. The file was uploaded (§11) to the agent `default`, which can't be deleted. `replaces`: a file added to this project, swapped out for this one (an edited text file). Adding one already there answers the same.
  - `projects.files.remove` `{project_id, file_id}` → `{project_id, file_id}`: only an added one; the file itself stays on the Hermes machine. It's off the project's list even if it was sent in one of its chats, until added again (the same for a file swapped out with `replaces`).
  - `chat.send` `files` may also name any file a project lists (added to it, or sent in one of its chats), so nothing is uploaded again; it goes to whichever agent the message is for.
  - Errors: `UNKNOWN_PROJECT`, `UNKNOWN_FILE` (not a finished upload, or not added to this project), `INVALID_REQUEST` (more than 200 files, or not uploaded to `default`).
- Errors: `UNKNOWN_PROJECT`, `UNKNOWN_CHAT` (not this agent's conversation), `UNKNOWN_PROFILE`, `UNKNOWN_TASK`, `INVALID_REQUEST` (name empty or over 60 characters, goal over 200, more than 100 projects), `UNAVAILABLE`. An older plugin doesn't know these messages; the app then shows nothing about projects.

## 34. Keys (spec: `keys.md`)
The API keys in each agent's Hermes `.env`. Requests carry no `profile_id` in the envelope; the data names the agents
(as the Vault, §31). Replies reuse the request's `id`. `hello.ack` adds `keys: true`; an older plugin leaves it out and
the app shows no Keys.

A **key** (never its value):
```json
{ "name": "OPENROUTER_API_KEY", "label": "OpenRouter", "group": "models", "url": "https://openrouter.ai/keys",
  "one_agent": false, "same": true,
  "agents": [ { "profile_id": "default", "last4": "0000" },
              { "profile_id": "scout", "from": "outside" },
              { "profile_id": "bruce", "signed_in": true, "set": false } ] }
```
- `group`: `models`, `voice`, `tools`, `skills`, `chat_apps` or `own`: where it is listed. `url`: optional.
- `own: true`: a key of the user's own (a name Hermes doesn't list), whatever `group` it is listed under (left out
  otherwise). Its `label` is what the user calls it (the name itself when none was given).
- `one_agent`: may only be saved for one agent at a time (chat app tokens).
- `agents`: only agents with something to say; one left out has no key. Each: `profile_id`; `set` (left out = true);
  `last4` (only for a key in `.env` of 12 characters or more); `from`: `outside` (in the running Hermes' surroundings,
  not in `.env`), `password_manager` or `administrator` (can't be changed); `signed_in: true` (Hermes also has another
  way in for this service).
- `same: false`: the agents that have it hold different keys. No other comparison or fingerprint is sent.

Messages:
- `keys.list` `{}` → `keys.list.result` `{keys: [key], unreadable: [profile_id]}`. Every listed name, set or not, plus
  secret-looking names found in an agent's `.env`. Creates nothing.
- `keys.check` `{label}` → `keys.check.result` `{label, title, name, group, match?: {name, label}}`: what a key the
  user calls `label` (1–60 printable characters, any words) is for, before saving it. `title`: the service's proper
  name, or the words themselves when unsure; `name`: the variable to save it under; `group`: `models`, `voice`,
  `tools` or `own`; `match`: the listed service it is, only when sure (then `name` and `title` are the listed ones).
  Words that look like a key are refused and are neither logged nor sent to the model (`keys.md`, "A key of your
  own"). May take 10 seconds; other messages are answered meanwhile. Nothing is written.
- `keys.set` `{name, value, agents: [profile_id], label?, group?}` → `keys.set.result` `{key, changed: [profile_id], failed: [{profile_id,
  reason}], restart: [profile_id]}`. Adds or replaces; a new own name is added the same way. `label` (as for
  `keys.check`) and `group` (`models`, `voice`, `tools`, `own`) are for own keys only, kept by Lekora and ignored for
  listed ones; left out, the ones already kept stay. `reason` is a fixed
  sentence. `restart`: agents for which Hermes must be restarted before the change holds (`keys.md`, "When a change
  takes effect").
- `keys.share` `{name, agents: [profile_id]}` → `keys.share.result`, as `keys.set.result`: copies the key some agent
  has in its `.env` to the named agents; the value never leaves the computer. Own, `models`, `voice` and `tools` keys.
  Agents that already have it are left alone (`changed` is empty when they all do). Refused when the agents that have
  it hold different values, or none has it.
- `keys.remove` `{name, agents: [profile_id]}` → `keys.remove.result` `{key, removed: [profile_id], failed, restart}`.
  Removes the `.env` line and, as Hermes does, its copies in `config.yaml` and `auth.json`. The app asks first. `key` is
  what is left (an own name no agent has any more comes back with no agents).
- Event `keys.changed` `{}`: to the other connected phones after a change (`set`, `share`, `remove`); they read
  `keys.list` again.

Limits:
- `name`: 3–64 characters, `A–Z`, `0–9`, `_`, starting with a letter. A name Hermes doesn't list must end in `_KEY`,
  `_KEY_ID`, `_TOKEN`, `_SECRET` or `_PASSWORD` (a number may follow: `_KEY_2`), and is refused for the prefixes in
  `keys.md`.
- `value`: trimmed, 1–4096 printable ASCII characters. Spaces inside only for names ending `_PASSWORD`. No `${`.
  Refused before Hermes sees it (Hermes would silently drop other characters and print them).
- `agents`: at least one, each known; exactly one for a `one_agent` name.

Errors:
| Code | When |
|---|---|
| `KEYS_UNAVAILABLE` | This Hermes has no key writer Lekora can use |
| `INVALID_REQUEST` | A missing or malformed name, value, agent list, `label` or `group`; a `label` that looks like a key; `keys.share` of a chat app or skill key, or when the agents hold different keys (plain reason) |
| `KEY_REFUSED` | A name Lekora never writes |
| `KEY_LOCKED` | Every agent asked for has it from a password manager or an administrator, or Hermes is read-only there |
| `UNKNOWN_PROFILE` | An agent that doesn't exist (a group too) |
| `NOT_FOUND` | Removing a key none of the named agents has in `.env`; sharing one no agent has |
| `KEYS_FAILED` | Nothing was changed (backup or write failed), or Hermes didn't keep it: read the list again |

- When some agents succeed and others don't, the answer is the result with `failed`, not an error.
- No error, reason or log line ever contains a value, or a name that failed the checks.

## 35. Restarting Hermes (spec: `restart.md`)

- `hello.ack`: `restart: true` and `boot: "<id>"` when this Hermes can be restarted from the app, with
  `restarting: true` while a restart is waiting. Without `restart`, the app shows no button and no question.
- `hermes.restart.status` `{}` → `hermes.restart.status.result` `{busy, background, restarting}`. `busy`: agents and
  scheduled jobs working now. `background`: helpers and commands running in the background (0 when Hermes can't say).
  `restarting`: a restart is waiting.
- `hermes.restart` `{boot, now?: true}` → `hermes.restart.result` `{restarting, busy}`. Without `now`, Hermes waits
  for `busy` work; with it, it doesn't, also when a restart is already waiting. Asking the same again changes nothing.
  `boot` is required, the one from `hello.ack`: if Hermes has restarted since, the answer is `restarting: false`,
  so a request sent again after a reconnect can't restart it twice.
- Errors: `RESTART_UNAVAILABLE`, `INVALID_REQUEST` (no `boot`), `HERMES_STOPPING` (it is already shutting down),
  `RESTART_FAILED`.

## 36. Private projects (spec: `private.md`)

Private projects, their chats, files, jobs and calls live only in an encrypted store on the Hermes computer and
use their own messages, `private.*`. Nothing else in this document carries them: the older requests don't know
private ids, and no private words appear in lists, search, history, pushes, analytics or replay.

**The full contract is `private-chats-wire.md`.** In short:

- `hello.ack.private` = `{pin_set, rev: 0, can_reset}`. Absent: not offered (an older plugin, or a Hermes that
  can't run private chats).
- Every request is `private.<...>`, answered `<type>.result` or `error`, on the asking connection only.
- Everything but the PIN requests needs the connection unlocked (`PRIVATE_LOCKED`). Unlocking belongs to one
  connection; a new one, or a Hermes restart, is locked.
- `private.pin.set`, `.unlock`, `.pin.change` and `.pin.reset` also carry `phone_key` (standard base64 of 32
  random bytes the app keeps in iCloud Keychain). Opening takes the PIN **and** the phone key, and the plugin
  never stores it: **losing the key loses the private content** (only erasing goes on). A phone with the wrong
  one gets `PRIVATE_PHONE_KEY`, which is not counted as a PIN try.
- Pushes go only to unlocked connections and have no `seq`: after unlocking, the app asks again.
- Ids: chat `<agent>.p-<32 hex>`, project `pp_<32 hex>`. No other message accepts them.
- With `hermes.restart.status` (§35), `busy` also counts private replies and running private jobs, only on a
  connection that has Private unlocked.

## 37. Several chats per agent (spec: `multiple-chats.md`)
Each agent has its existing ("main") chat and any number of others, all live at once. Optional fields and new types only: an app and a plugin from before this work together as they did.

### The chat in an envelope
`chat_id` sits beside `profile_id`: `{…, "profile_id": "ted", "chat_id": "ted.c-3f0c…", …}`. **Absent: the main chat** (as before; `""` or the `profile_id` mean the same). Another chat's id is `<profile_id>.c-<uid>`, `uid` 8 to 32 lowercase hex characters; the app makes new ones (a UUID without dashes, lowercased). Never with a `group:` profile. The whole string is the chat's **key** (the main chat's key is the `profile_id`, a group's `group:<id>`); where `data` names a chat, it holds the key. A `chat_id` that isn't of that agent's form: `INVALID_REQUEST`. A well-formed one that doesn't exist, on anything but `chat.send`: `UNKNOWN_CHAT`.

### `hello`, `hello.ack`
- `hello` adds `multi_chat: true`: this app keeps several chats. **Without it the phone gets nothing of the other chats** (no messages, replay, drafts, typing, voice, cards, read markers, `chat.updated`, or keys in `status_updates`).
- `hello.ack` adds `chats: [live chat]`: every offered agent's main chat and its 20 other chats with the newest messages. Present (also empty) only when the plugin keeps several chats; without it the app behaves as before and never sends a `chat_id`.
- **Live chat:** `{profile_id, chat_id? (left out: the main chat), session_id?, title?, preview?, last_at? (Unix seconds), read, working, needs_you, project_id?}`. `read`: that chat's read marker (`hello.ack.read` stays for main chats and groups).
- Replay: `"recent"` is the newest 50 messages of each chat listed (and each group); `"changes"` covers every chat. A `chat.message` with a `seq` the phone has under another chat **moves** it: the newest version's chat is where it is.

### `chat_id` on messages
| Carry it (absent: main) | Don't: per agent |
|---|---|
| `chat.send`, `chat.message`, `chat.received`, `chat.draft`, `chat.typing`, `chat.read`, `history.fetch`, `history.page`, `prompt.respond`, `delegation.stop`, `settings.*`, `model.picker`, `status_updates.*`, `voice.reply`, `voice.segment`, `voice.stream`, `call.state`, `voice.log`, `voice.timing`, `live.*`, `voice.settings.*` | `profile.*`, `commands.list`, `models.*`, `voice.direct.*`, `voice.call_model.*`, `voice.speak`, `agent.tools.*`, `artifact*`, `file.*`, `schedule*`, `kanban.*`, `skill*`, `mcp.*`, `keys.*`, `vault.*`, `chats.*`, `chat.history`, `chat.delete`, `chat.rename`, `analytics.get` |

A reply carries its request's `chat_id`. A call belongs to the chat it was started in.

### New chats
There is no "new chat" request and no `/new`. The app makes an id and sends `chat.send` with it; the plugin makes the chat and its Hermes conversation before saving. `chat.send` adds `project_id?` (only with a chat's first message): the chat starts in that project.

### `chat.open` (with `profile_id`)
`{session_id}` → `chat.open.result` `{chat_id? (left out: the main chat), session_id, created}`: a past conversation as a live chat. When a chat is already on it, that one (`created: false`). Else a new chat is made and bound to it (never Hermes' `/resume`). Its saved messages move there, are sent again as `chat.message` with the `chat_id` and a new `rev`, and count as read. Errors: `UNKNOWN_CHAT`, `NEEDS_PERMISSION` (another app's conversation: as `chat.resume`, then `continuity.allow` and again), `CHAT_ACTIVE` (a turn is running in it), `RESUME_REFUSED`, `UNAVAILABLE`.

### `chat.updated` (Host -> Client)
A live chat as above (envelope `profile_id` and `chat_id` too), sent when a chat is made or anything in it but the messages changes. `removed: true`: it's gone (its conversation was deleted and nothing is left in it).

### Changed elsewhere
- A chat summary (§30) adds `chat_id?`: the key of the live chat on that conversation. `current` still means the main chat is on it.
- One conversation is never on two chats. `chat.resume`, or a typed `/resume`, of a conversation another chat is on: refused (`RESUME_REFUSED`, "That chat is already open. Find it in All Chats.").
- `chat.delete` of a conversation on another chat: no `/new`; the chat is removed (`chat.updated` `removed`) unless older messages are still in it.
- `projects.assign` with `session_id: "current"` may carry `chat_id` in `data`: that chat's conversation.

## 38. Setup (spec: `setup-wizard.md`)
Offered when `hello.ack` carries `setup: true`. Requests go without a `profile_id`; each is answered `<type>.result` or `error` on the asking connection. `setup.key` carries a key and `setup.address` may: nothing of their `data` is logged, stored or repeated.

- **Agent:** `{profile_id, name, state, provider, provider_name, model}`. `state`: `ready` (a model is chosen and Hermes has what its provider needs), `no_key` (a model is chosen, but its provider isn't set up) or `none`. `provider`, `provider_name` and `model` are `""` when unknown. `ready` is not proof: `setup.test` is.
- **Provider:** `{id, name, how, key_name?, url?, popular, ready}`. `how`: `key` (paste a key), `sign_in` (a code on the provider's page), `address` (a server without a key) or `terminal` (only `hermes model` can). `key_name`: the variable Keys lists it under. `url`: where to get a key, `https` only. `ready`: at least one agent can use it now.

| Request | Answer |
|---|---|
| `setup.status` `{}` | `{hermes, plugin, agents: [agent], extras: [{id, on, by}]}`. `hermes`, `plugin`: versions. `id`: `voices`, `live_calls`, `pictures`; `by`: the services that turn it on now, as names |
| `setup.providers` `{}` | `{providers: [provider]}`, popular first, then by name |
| `setup.key` `{provider, value, agents}` | `{checked, failed: [profile_id], restart: [profile_id]}`. Tried with the provider first: refused is `SETUP_KEY_REFUSED` and nothing is saved. `checked: false`: the provider couldn't be asked, and it's saved |
| `setup.sign_in.start` `{provider, agents}` | `{session, code, url, expires_in}` |
| `setup.sign_in.status` `{session}` | `{state, reason?}`: `waiting`, `done`, `failed` or `expired` |
| `setup.sign_in.cancel` `{session}` | `{}` |
| `setup.address` `{address}` | `{address, models: [model]}`: the address as it answered (often with `/v1`) |
| `setup.models` `{provider, profile_id}` | `{models: [{id, name, recommended}]}`, recommended first |
| `setup.choose` `{provider, model, agents, address?}` | `{agents: [agent], failed: [{profile_id, reason}]}`. `address` only with the provider whose `how` is `address` |
| `setup.test` `{profile_id}` | `{ok, seconds, problem?, reason?}`. `problem`: `key`, `credit`, `model`, `busy`, `unreachable` or `other`; `reason`: a plain sentence |

`agents` is a list of `profile_id`s, at least one. `setup.choose` and `setup.key` send `keys.changed` to the other phones when a key changed.

Errors: `SETUP_UNAVAILABLE`, `SETUP_KEY_REFUSED`, `SETUP_UNREACHABLE` (an address or sign-in page didn't answer), `SETUP_SESSION_GONE`, `UNKNOWN_PROVIDER`, `UNKNOWN_MODEL`, `UNKNOWN_PROFILE`, `INVALID_REQUEST`, `SETUP_FAILED`. Reasons are Lekora's own sentences, never Hermes' or the provider's words where those could quote a key.
