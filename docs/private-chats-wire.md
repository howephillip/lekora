# Private chats: wire messages (`private.*`)

The contract between the app and `plugin/lekora/private_gateway.py`; `protocol.md` §36 points here.
Additions must be optional fields or new types.

## Model
- A **private project** (`pp_<32 hex>`) has a name, an emoji, a goal, chats and files, all only in the encrypted store.
  A project is private only if created private. There is no Make Private, Move In or Stop Being Private.
- A **private chat** (`<agent>.p-<32 hex>`, lowercase) always belongs to one private project. The **app** makes
  the id and creates the chat with its first `private.send`, `private.file.begin` or `private.job.create`.
- An ordinary chat can be copied into a private project as a read-only file. The original stays where it was.
- An agent can make and change files there (`private.md`, "Files the agent makes").
- Nothing here is ever cached, saved or put in a draft on the phone. No replay cursor: after connecting and
  unlocking, the app asks again (`private.list`, `private.history`).

## Envelope and answers
The usual envelope (`v, id, type, instance_id, ts, data`). Everything is in `data`; the envelope's `profile_id`
is optional on requests and, on pushes about a chat, is the chat's agent. A request is answered with the same
`id`: `<type>.result`, or `error`.

**Error:** `{code, reason, recoverable: true, wait_seconds?, tries_left?}`. `reason` is plain words to show.

| Code | When |
|---|---|
| `PRIVATE_LOCKED` | anything but the PIN requests, on a connection that isn't unlocked. Also in place of the answer when it was locked while the request was being worked on (what was asked may have been done) |
| `PIN_FORMAT`, `PIN_NOT_SET`, `PIN_ALREADY_SET`, `PIN_NO_RESET` | the PIN requests |
| `PIN_WRONG` (`tries_left`, `wait_seconds`), `PIN_WAIT` (`wait_seconds`) | wrong PIN, too many tries |
| `PRIVATE_PHONE_KEY` | the phone key isn't the one the history was made with: "This iPhone doesn't have the key for your private chats. Turn on iCloud Keychain, or use the iPhone that made them." Not a PIN try: the PIN isn't looked at, so no `tries_left` or `wait_seconds` |
| `PRIVATE_DAMAGED` | the private store is damaged or gone; nothing was changed |
| `PRIVATE_UNAVAILABLE` | private chats can't run or store here now (`reason` says why) |
| `UNKNOWN_CHAT`, `UNKNOWN_PROJECT`, `UNKNOWN_FILE`, `UNKNOWN_PROFILE` | not there. `UNKNOWN_PROFILE` also when a chat's agent was deleted (even if one of that name exists again) |
| `INVALID_REQUEST` | a missing or badly formed field, including a missing or bad `phone_key` |
| `INVALID_FILE`, `FILE_TOO_LARGE` | uploads; a private file is at most 50 MB |
| `NOT_SUPPORTED` | a slash command other than `/stop`: "I can't do that from a private chat yet." |
| `UNKNOWN_JOB`, `INVALID_SCHEDULE`, `TOO_MANY` | private jobs |
| `CALL_*` | private calls (`private-calls.md`; `reason` says why) |

`private.list.result`, `private.project.get.result` and `private.history.result` may add `damaged: true`:
part of the store can't be read and what could be is shown.

## Objects
- **project:** `{project_id, name, goal, icon?, created_at, updated_at, chats: int, files: int}`. `icon`: one emoji,
  "📁" when none was chosen (an older plugin sends none; the app shows the folder).
- **chat:** `{chat_id, profile_id, project_id, title, preview, created_at, updated_at, working: bool}`
  `title` is the user's name for it, else the first words said. `preview`: last words, up to 160 characters.
  `agent_deleted?: true`: the agent it was with has been deleted (`private.history.result` carries it too).
  It can be read, renamed and deleted; sending, uploading to it and new jobs answer `UNKNOWN_PROFILE`.
  `waiting?: int` with `waiting_until?` (seconds since 1970): call cards not yet answered, and when the last of them
  runs out. `calling?: true`: a call is being made. Left out when there is nothing.
- **file:** `{file_id, name, mime, size, kind: "image"|"video"|"audio"|"document", source: "upload"|"chat_copy"|"agent",
  created_at, made_by?, updated_at?}`
  - `source: "agent"` with `made_by: <profile_id>`: a file an agent made. Always text.
  - `added?: false`: only in `private.project.get`, on a file you attached in one of the project's chats (not added
    to the project itself), as normal projects mark them: show it and open it; no Remove or Edit.
  - `updated_at?`: its content was replaced since `created_at` (same `file_id`): read it again, and drop any copy
    held in memory.
- **message:** `{seq: int, chat_id, profile_id, role: "user"|"assistant"|"notice", text, at, client_id?, reply_to?: int,
  files?: [file], voice?: {file_id, duration, waveform: [0..1]}, notice?: "interrupted"|"failed"|"stopped",
  code?: string, draft_id?: string, job_id?: string}`
  - `voice`: said as a voice memo, and `text` is its words. Read the recording with `private.file.read`. It is
    not a file of the chat or project: never in `files`, a project's list or an agent's reach, and erased with
    its chat.
  - `seq` only goes up. A reply has `reply_to` = its question's `seq`.
  - `role: "notice"`: show `text` as a system line. `interrupted` ("That reply was interrupted. Send it
    again.") has the same `seq` as its question; key rows by `(seq, role)`. `failed` carries `code`.
  - A job's report is an `assistant` message with `job_id` (and no `reply_to`). A call's report is an
    `assistant` message too.
  - `files` on an `assistant` message (job reports too): what the agent made, changed or sent with it, at most 10.
    `text` may be "" when the reply failed after making a file; the `notice` follows as its own message.
    A file since removed is simply absent. The `.draft` pushes carry no files: they come with the saved message.
  - Dates are ISO 8601 UTC.

## PIN (allowed while locked)
| Request | `data` | `.result` `data` |
|---|---|---|
| `private.status` | `{}` | `{pin_set, unlocked, wait_seconds, can_reset}` |
| `private.pin.set` | `{pin, phone_key}` | `{}`. The first PIN; unlocks |
| `private.unlock` | `{pin, phone_key}` | `{}` |
| `private.pin.change` | `{old, new, phone_key}` | `{}`. The same `phone_key`: it doesn't change. Unlocks this connection; every other one is locked |
| `private.pin.reset` | `{new, erase: true, phone_key}` (a new `phone_key` is fine) | `{}`. **Erases every private project, chat and file, for good.** Only from a freshly paired phone (`can_reset`). Without `erase: true`: `INVALID_REQUEST` |
| `private.lock` | `{}` | `{}` |

`pin`, `old`, `new`: 6 digits. `phone_key`: standard base64 of 32 random bytes, made and kept by the app (iCloud
Keychain). It takes both to open the history; the plugin never stores, logs or echoes `phone_key`. **Losing it
loses the private content**: only `private.pin.reset` (which erases) goes on. A PIN change does not change the
key the records are sealed to. `hello.ack.private` = `{pin_set, rev: 0, can_reset}`.
**No `private` in `hello.ack` means this Hermes can't run private chats and nothing private is kept:** show no
way in. If something is already kept but Hermes changed, `private` is still there, reading works, and replies,
jobs and a first PIN answer `PRIVATE_UNAVAILABLE`.
Unlocking belongs to the one connection; a new connection or a Hermes restart is locked.

## Lists (unlocked)
| Request | `data` | `.result` `data` |
|---|---|---|
| `private.list` | `{}` | `{projects: [project], chats: [chat], capabilities: ["talk","lookup","memos","jobs","calls"]}`, newest changed first. Offer jobs or calls, and upload a memo's recording, only if listed |
| `private.agent` | `{profile_id}` | `{profile_id, available: bool, reason, lookup: bool, lookup_reason, memory_readable: bool, memory_note}`. `reason`/`lookup_reason` "" when fine. `memory_note`: plain words on what a private chat can't recall, "" when nothing is lost |

## Projects (unlocked)
| Request | `data` | `.result` `data` |
|---|---|---|
| `private.project.create` | `{name, goal?, icon?}` | `{project}`. `name` 1 to 80 characters, `goal` up to 2000. `icon`: one emoji; anything else is "📁" |
| `private.project.get` | `{project_id}` | `{project, chats: [chat], files: [file]}` (oldest first: the project's files, what was sent in its chats and what agents made in them) |
| `private.project.update` | `{project_id, name?, goal?, icon?}` | `{project}` |
| `private.project.delete` | `{project_id}` | `{project_id}`. Its chats and files are erased; running replies are stopped |
| `private.project.chat.copy` | `{project_id, profile_id, session_id}` | `{file}` (`source: "chat_copy"`). `session_id`: an ordinary conversation, as in `chats.list`. `UNKNOWN_CHAT` |
| `private.project.file.remove` | `{project_id, file_id}` | `{project_id, file_id}`. A project file, or one an agent made (which also leaves its message). One you sent in a chat (`added: false`) is `UNKNOWN_FILE`: it goes with its chat |

## Chats (unlocked)
| Request | `data` | `.result` `data` |
|---|---|---|
| `private.history` | `{chat_id, before?: seq, limit?: 1..200 (default 50)}` | `{chat_id, messages: [message] (oldest first, show in this order), more: bool, working: bool, draft?: {draft_id, text}}` |
| `private.send` | `{chat_id, client_id, text, project_id?, files?: [file_id], voice?: {upload_id, duration, waveform}}` | `{chat_id, message}` (the saved user message) |
| `private.stop` | `{chat_id}` | `{chat_id, stopped: bool}`. The partial reply is kept |
| `private.rename` | `{chat_id, title}` | `{chat_id, title}`. 1 to 100 characters |
| `private.delete` | `{chat_id}` | `{chat_id}`. Stops a running reply, erases the chat and its files |

- `project_id` is required when `chat_id` is new (else `UNKNOWN_CHAT`); ignored afterwards.
- `client_id`: made by the app, one per message. Sending it again (after a reconnect) returns the saved
  message and does not ask the agent twice.
- `text` may be "" when `files` isn't. `files`: ids uploaded to this chat, at most 10.
- A second message while the agent is working is saved and waits its turn.
- `private.send` with text `/stop` does what `private.stop` does and saves nothing: `{chat_id, stopped}`.

## Files (unlocked)
| Request | `data` | `.result` `data` |
|---|---|---|
| `private.file.begin` | `{chat_id? , project_id?, name, mime?, size, replaces?: file_id, voice_for?: client_id}` | `{upload_id, chunk_size}` |
| `private.file.chunk` | `{upload_id, offset, data: base64}` | `{upload_id, received}`. In order, at most `chunk_size` bytes each |
| `private.file.end` | `{upload_id}` | `{file}` |
| `private.file.read` | `{file_id, offset}` | `{file_id, offset, data: base64, size, done}` |

- A chat attachment: `chat_id` (plus `project_id` if the chat is new). A project file: `project_id` alone.
- `replaces`: new content (and `name`, `mime`) for a file **the user added**, under the same `file_id`, swapped on
  `.end`, all or nothing. `chat_id`/`project_id` may be left out; if sent they must be the file's. `UNKNOWN_FILE`:
  not there (also if it went before `.end`). `INVALID_FILE`: not one the user added (`chat_copy` and `agent`
  files can't be replaced). `.end` answers the file with `updated_at`; other phones get `private.changed`.
- A voice memo's recording (only when `capabilities` has `memos`; an older plugin is sent just the words):
  `begin` with `chat_id` and `voice_for` (the message's `client_id`), the chunks, **no `end`**, then
  `private.send` with `voice.upload_id`. The words and the recording are saved together. `.end` on it is
  `INVALID_FILE`. A new `begin` for the same `voice_for` drops the earlier one; a `send` already saved returns
  the saved message and drops the upload, so trying again keeps one recording. `duration`: seconds;
  `waveform`: at most 200 numbers from 0 to 1.
- An unfinished upload is lost when the connection ends or locks: start again.
- The app keeps no plain temporary copy of a private file.

## Jobs (unlocked)
Lekora runs these itself; Hermes' Cron Jobs, Board and background tasks never hear of them.

- **job:** `{id, instance_id, profile_id, chat_id, name: string|null, prompt, schedule: {kind, display, expr?,
  minutes?, run_at?}, state: "scheduled"|"paused"|"completed", enabled, running: bool, next_run_at, last_run_at,
  last_status, last_error, repeat: {times, completed}}`. `schedule.kind: "background"`: runs once, now.

| Request | `data` | `.result` `data` |
|---|---|---|
| `private.job.list` | `{chat_id?}` | `{jobs: [job]}` |
| `private.job.create` | `{chat_id, project_id?, prompt, schedule?, name?, times?}` | `{job}`. No `schedule`: a background job. `schedule`: what Hermes' cron takes ("every 2h", "in 30m", "0 9 * * 1-5"). `times`: stop a repeating one after that many |
| `private.job.run` | `{job_id}` | `{job}`. One run now, on top of the schedule |
| `private.job.stop` | `{job_id}` | `{job_id, stopped: bool}`. The run under way |
| `private.job.pause`, `private.job.resume` | `{job_id}` | `{job}` |
| `private.job.delete` | `{job_id}` | `{job_id}`. Reports already in the chat stay |

A job belongs to a chat. As with `private.send`, `project_id` is required when `chat_id` is new (the app makes
the id), and ignored afterwards; a chat started by a job is listed at once, named after the job. It runs while
phones are locked. After Hermes restarts, jobs wait
until Private is opened; what was due then runs once, marked late. Deleting its chat, project or agent ends it.

## Calls (unlocked)
The agent can only propose a call, as a card; nothing is dialled until the user taps it. **`private-calls.md`
has the `private.call.*` and `private.card.*` requests, the card, the setup, their pushes and errors.** They use
this envelope; they may wait for the calling service, and other requests are answered meanwhile. The report is
saved as a message in the chat: on `private.call.changed`, ask `private.history` again.

## Pushes (only to unlocked connections)
| Type | `data` |
|---|---|
| `private.message` | `{message}`. A user message goes to the other phones (the sender has its `.result`); replies and notices go to all. A reply's `draft_id` names the draft it replaces |
| `private.draft` | `{chat_id, draft_id, text}`: the whole reply so far |
| `private.typing` | `{chat_id, active: bool}` |
| `private.changed` | `{what: "projects"|"chats", project_id?, chat_id?}`: ask `private.list` again (and drop an open chat that is gone). Not sent to the phone that asked for the change. When a project's files change through a chat (an agent made or changed one, a message with files was sent, a chat with files was deleted), `what: "projects"` with `project_id` goes to all, the sender too: ask an open project's `private.project.get` again |
| `private.locked` | `{}`: another phone's PIN change or reset just locked this one |
| `private.job.changed` | `{job}` |
| `private.job.delta` | `{job_id, chat_id, profile_id, text}`: the run's whole report so far |
| `private.job.deleted` | `{job_id, chat_id, profile_id}` |
| `private.card`, `private.call.changed` | calls: `private-calls.md` |

The app keeps the lists current from these: `working` from `private.typing`, a running job from
`private.job.changed`, and on `private.card` or `private.call.changed` it asks `private.list` again.

Locking or disconnecting doesn't stop a reply: it finishes and is saved; the phone just hears nothing.
