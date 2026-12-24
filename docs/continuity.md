# Chats everywhere (continuity)

Owner (2026-12-23): "I'd like access to all of the chats from that agent, not just from the app, like Claude Code's remote sessions: as long as my computer is on, I can pick up on my phone what I started on the desktop, and the other way round." And a search across every agent, for when you don't remember who you talked to.

## What you get
- **Home (the Agents screen) is redesigned around chats.**
  - **Search** at the top: every agent's chats at once, by any words (titles and messages), through Hermes' own message search. Each result shows the agent, the chat's title, where it happened and the matching words.
  - **Each agent** shows its latest chat from any app: a preview line, a small tag for where it happened (Lekora, Desktop, Terminal, Telegram, …) and when. Under it, its next two or three recent chats. Tapping the agent opens its Lekora chat as today.
  - **All Chats** (per agent): every conversation, grouped Today / Yesterday / This Week / Earlier, with its own search. Groups stay at the top of Home as today.
- **Automated runs are hidden by default:** cron jobs, Board work, helpers (sub-agents) and one-off runs. A filter, **Show Automated**, brings them in. Your Default agent has about 7,300 cron runs against ~300 real conversations, so this matters.
- **Open any chat to read it** straight away: the user's and the agent's words (tool chatter left out). While it's open, new messages from the other app show up within a few seconds.
- **Continue Here** moves the chat to your phone: Hermes' own `/resume` switches this agent's Lekora chat to it, and Hermes tells the agent it's now answering on a different screen (its own "surface switch"). The agent keeps everything from that conversation. If you then type on the desktop again, Hermes makes the two take turns.
- **Back on the desktop:** the desktop app reads the same Hermes records, so a chat started or continued on the phone is already there.
- **A Lekora chat stays complete:** if the conversation in a Lekora chat also gets turns in another app, those turns appear in the Lekora chat too (once each, tagged with the app).

## Continuing a chat from another app (owner's choice, 2026-12-23)
Hermes refuses `/resume` of a conversation that started in a different app (its guard for shared platforms, so one Telegram user can't take over another's chat). Lekora always talks to Hermes as one user, `lekora-owner` (you, on your paired phones). The owner chose to make that user a Hermes admin for Lekora chats, so Hermes' own `/resume <id> --all` allows it.

- **The setting:** `platforms.lekora.extra.allow_admin_from: [lekora-owner]` and `group_allow_admin_from: [lekora-owner]` in the Default agent's `config.yaml` (Lekora's messages always arrive through Default; Hermes reads command permission from there). Written through Hermes' own config writer, after a backup to `<Hermes>/lekora-backups/config/default/` (the original kept forever, plus the 10 newest). Nothing else is touched.
- **What it changes:** until an admin list exists, Hermes lets every caller run every command. With `lekora-owner` on the list, Lekora chats keep every command, and admin-only options (`/resume --all`, `/sessions --all`) now work. Nobody else can use Lekora: phones still have to be paired.
- **When it's written:** the first time you tap Continue Here on a chat from another app, Lekora asks once ("Let Lekora continue chats from your other apps? Lekora adds itself to Hermes' admin list in Default's settings, backed up first"). After that it just works. The app tells you what changed.
- **AGENTS.md rule 8:** this is a new exception, recorded by the owner.

## Which chats are "automated"
By where Hermes says the conversation came from (`sessions.source`): `cron`, `kanban`, `subagent`, `oneshot`, `batch`, `webhook`, `api_server` runs without a person. Everything else (`lekora`, `desktop`, `hermes_app`, `tui`, `cli`, `local`, `telegram`, `signal`, `discord`, `slack`, `whatsapp`, `imessage`, `bluebubbles`, `matrix`, …) is a conversation with you. Unknown sources count as conversations. Labels: Lekora, Desktop, Terminal (tui/cli/local), Telegram, … (capitalised source otherwise).

## How
- The plugin reads each agent's Hermes session records and message search (`state.db`: `sessions`, `messages`, `messages_fts`), read-only, through Hermes' own session database code where it exists. It never writes there.
- Continue uses Hermes' `/resume <id> --all`, as Past Chats already uses `/resume <id>`.
- Every chat summary carries `instance_id` and `profile_id` (rule 6); all agents are equal (rule 5).
- Protocol: `protocol.md` §30.

## Plugin notes (2026-12-23)
- **Reading:** `plugin/lekora/hermes_chats.py` opens each agent's `state.db` with Hermes' own `SessionDB(read_only=True)` and uses its own listing (`list_sessions_rich`, automated sources filtered in its SQL) and message search (`search_messages`); search hits that only matched tool calls are dropped. Busy database: retried, reopened if Hermes replaced it.
- **No restart needed after Allow:** the running Hermes reads command permissions from the settings it loaded at start and has no in-process reload, so after writing the file the plugin copies just the two admin lists (parsed by Hermes' own `PlatformConfig`) into the running gateway's Lekora settings. If that ever fails, the answer says "Restart Hermes for it to take effect."
- **Keeping a Lekora chat complete without doubles:** every message that came in through Lekora carries Lekora's own message id in Hermes' records (`platform_message_id`); the agent's words after it are the reply Lekora already showed. A message typed in the desktop or terminal app has none, so it and the reply to it are added. Where each agent's chat stands is kept in Lekora's store; checked every 3 seconds while a phone is connected.
- **Tests:** `plugin/tests/test_continuity.py` (stand-in Hermes) and `test_continuity_hermes.py` (real Hermes: its session store, its permission code reading the setting, its own `/resume --all` check). Real data (Default ~8,350 conversations, 7 agents): overview ~0.2 s (1.2 s on the very first call), search ~0.2 s.

## Not in this feature
Push notifications (out of scope). Projects (parked; Hermes has its own `projects.db`, worth using later).
