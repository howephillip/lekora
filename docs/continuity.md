# Chats everywhere (continuity)

Owner (2026-12-23): "I'd like access to all of the chats from that agent, not just from the app, like Claude Code's remote sessions: as long as my computer is on, I can pick up on my phone what I started on the desktop, and the other way round." And a search across every agent, for when you don't remember who you talked to.

## What you get
- **Home (the Agents screen) is redesigned around chats.**
  - **Search** at the top: every agent's chats at once, by any words (titles and messages), through Hermes' own message search. Each result shows the agent, the chat's title, where it happened and the matching words.
  - **Each agent** shows its latest chat from any app: a preview line, a small tag for where it happened (Lekora, Desktop, Terminal, Telegram, …) and when. Under it, its next two or three recent chats. Tapping the agent opens its Lekora chat as today.
  - **All Chats** (per agent): every conversation, grouped Today / Yesterday / This Week / Earlier, with its own search. Groups stay at the top of Home as today.
- **Automated runs are hidden:** cron jobs, Board work, helpers (sub-agents) and one-off runs. Your Default agent has about 7,300 cron runs against ~300 real conversations, so this matters. (Owner, 2026-12-23: the Show Automated filter is gone; All Chats' menu sorts instead.)
- **Sort (under All Chats' search):** Newest (default), Most Messages, Highest Cost (Hermes' own cost figure for the conversation). The choice is remembered. Rows stay calm: the message count shows only in Most Messages, the cost (e.g. "$0.42") only in Highest Cost.
- **Delete any chat** (owner, 2026-12-23: "If I just want to straight up delete it, I should be able to."): any conversation from any app, for any agent. Swipe left on it in All Chats, Delete in a chat's ••• menu while reading it, or press and hold it on Home. Lekora always asks first: "Delete this chat? It's removed from Hermes everywhere, including the desktop app. A copy is kept on your Hermes instance." It disappears from Home, All Chats and search straight away, on every phone.
- **Rename any chat** (owner, 2026-12-24: "slide your thumb left to delete, slide your thumb right [and] there's a little fat pencil icon… and that should apply globally when it's renamed."): any conversation from any app, for any agent. Swipe right on it in All Chats (the pencil), or Rename in a chat's ••• menu while reading it (Home's own rename comes with its redesign). Lekora asks for the new name, filled in with the current one: Cancel or Save. The new name is written into Hermes' own record of the conversation, so the desktop app and every other app show it too; every list and the chat itself show it straight away, on every phone.
- **Open any chat to read it** straight away: the user's and the agent's words (tool chatter left out). While it's open, new messages from the other app show up within a few seconds.
- **Continue Here** moves the chat to your phone: Hermes' own `/resume` switches this agent's Lekora chat to it, and Hermes tells the agent it's now answering on a different screen (its own "surface switch"). The agent keeps everything from that conversation. If you then type on the desktop again, Hermes makes the two take turns.
- **Back on the desktop:** the desktop app reads the same Hermes records, so a chat started or continued on the phone is already there.
- **A Lekora chat stays complete:** if the conversation in a Lekora chat also gets turns in another app, those turns appear in the Lekora chat too (once each, tagged with the app).

## Continuing a chat from another app (owner's choice, 2026-12-23)
Hermes refuses `/resume` of a conversation that started in a different app (its guard for shared platforms, so one Telegram user can't take over another's chat). Lekora always talks to Hermes as one user, `lekora-owner` (you, on your paired phones). The owner chose to make that user a Hermes admin for Lekora chats, so Hermes' own `/resume <id> --all` allows it.

- **The setting:** `platforms.lekora.extra.allow_admin_from: [lekora-owner]` and `group_allow_admin_from: [lekora-owner]` in the Default agent's `config.yaml` (Lekora's messages always arrive through Default; Hermes reads command permission from there). Written through Hermes' own config writer, after a backup to `<Hermes>/lekora-backups/config/default/` (the original kept forever, plus the 10 newest). Nothing else is touched.
- **What it changes:** until an admin list exists, Hermes lets every caller run every command. With `lekora-owner` on the list, Lekora chats keep every command, and admin-only options (`/resume --all`, `/sessions --all`) now work. Nobody else can use Lekora: phones still have to be paired.
- **When it's written:** the first time you tap Continue Here on a chat from another app. The tap is the go-ahead: no question (owner, 2026-12-24: "just should continue the chat"). The app then says for a moment what changed; after that it goes straight in.
- **What was said before stays:** Hermes makes a continued chat Lekora's (its `source` changes; `created_source` still says where it began), so `chat.history` adds the words from before Lekora had it to Lekora's own saved messages.
- **AGENTS.md rule 8:** this is a new exception, recorded by the owner.

## Deleting a chat
- **Hermes' own delete**, the one its dashboard uses (`SessionDB.delete_session` with `exclude_active_write_guards` and `include_compression_chain`): the conversation, its earlier compressed parts, its helper runs and its transcript files are removed from Hermes, so the desktop app and every other app no longer show it. Inside the running Hermes it goes through Hermes' own session store for that agent; the gateway then drops its routes to it, as Hermes' own API delete does.
- **A copy first:** `<Hermes>/lekora-backups/chats/<agent>/<chat id>-<UTC time>.json`, with the chat's summary, its user and agent messages from Hermes and Lekora's own saved messages of it. Kept until you remove it; a mistaken delete can be put back by hand from it. Then Lekora's own saved messages of it are removed.
- **The chat you're in:** if it's the conversation the agent's Lekora chat is on, Lekora starts a fresh one first (Hermes' own `/new`, as New Chat does), then deletes the old one.
- **While the agent is replying in it**, Hermes refuses: "Ted is still replying in this chat. Try again when it's done." Nothing is deleted.
- Protocol: `chat.delete` / `chat.deleted` in `protocol.md` §30.

## Renaming a chat
- **Hermes' own rename**, the one its `/title` command and its API server use (`SessionDB.sanitize_title`, then `SessionDB.set_session_title`): the name is a "user" title in Hermes' record of the conversation, so the desktop app and every other app show it, and Hermes' automatic titles never replace it. Inside the running Hermes it goes through Hermes' own session store for that agent, as deleting does.
- **Hermes' rules hold**, said plainly: invisible and control characters are dropped and spaces collapsed; an empty name is refused ("Give the chat a name."); at most 100 characters ("That name is too long (130 characters). Keep it to 100 characters or fewer."); no two chats of an agent share a name ("Another chat is already called “Golf trip”. Pick a different name."). Nothing changes when a name is refused.
- **No copy needed:** a title is all that changes. The old title is written to the plugin's log.
- **The chat you're in** keeps going: renaming doesn't switch or restart anything.
- **Not done:** Hermes' own `/title` also renames a Telegram forum topic for that chat; Lekora's rename doesn't (Hermes' record and every app's list do change).
- Protocol: `chat.rename` / `chat.renamed` in `protocol.md` §30.

## Which chats are "automated"
By where Hermes says the conversation came from (`sessions.source`): `cron`, `kanban`, `subagent`, `oneshot`, `batch`, `webhook`, `api_server` runs without a person. Everything else (`lekora`, `desktop`, `hermes_app`, `tui`, `cli`, `local`, `telegram`, `signal`, `discord`, `slack`, `whatsapp`, `imessage`, `bluebubbles`, `matrix`, …) is a conversation with you. Unknown sources count as conversations. Labels: Lekora, Desktop, Terminal (tui/cli/local), Telegram, … (capitalised source otherwise).

## How
- The plugin reads each agent's Hermes session records and message search (`state.db`: `sessions`, `messages`, `messages_fts`), read-only, through Hermes' own session database code where it exists. It never writes there, except when you delete or rename a chat (Hermes' own delete and rename, above).
- Continue uses Hermes' `/resume <id> --all`, as Past Chats already uses `/resume <id>`.
- Every chat summary carries `instance_id` and `profile_id` (rule 6); all agents are equal (rule 5).
- Protocol: `protocol.md` §30.

## Plugin notes (2026-12-23)
- **Reading:** `plugin/lekora/hermes_chats.py` opens each agent's `state.db` with Hermes' own `SessionDB(read_only=True)` and uses its own listing (`list_sessions_rich`, automated sources filtered in its SQL) and message search (`search_messages`); search hits that only matched tool calls are dropped. Busy database: retried, reopened if Hermes replaced it.
- **No restart needed after that:** the running Hermes reads command permissions from the settings it loaded at start and has no in-process reload, so after writing the file the plugin copies just the two admin lists (parsed by Hermes' own `PlatformConfig`) into the running gateway's Lekora settings. If that ever fails, the answer says "Restart Hermes for it to take effect."
- **Keeping a Lekora chat complete without doubles:** every message that came in through Lekora carries Lekora's own message id in Hermes' records (`platform_message_id`); the agent's words after it are the reply Lekora already showed. A message typed in the desktop or terminal app has none, so it and the reply to it are added. Where each agent's chat stands is kept in Lekora's store; checked every 3 seconds while a phone is connected.
- **When Hermes shortens a long chat** (compaction) it saves the recent messages again under new ids, without the platform's message id. Such a copy has the same role, time and `message_uid` as the message it repeats, in this conversation or the one it came from: it keeps that message's origin, and one already looked at is left out. (2026-12-26: without this, voice messages sent in Lekora came back as text "in another app".)
- **Tests:** `plugin/tests/test_continuity.py`, `test_chat_delete.py` and `test_chat_rename.py` (stand-in Hermes) and `test_continuity_hermes.py` (real Hermes: its session store, its permission code reading the setting, its own `/resume --all` check, its own delete removing a chat and refusing one a turn holds, its own rename with its rules, through the gateway's own store, the message and cost orders). Real data (Default ~8,350 conversations, 7 agents): overview ~0.2 s (1.2 s on the very first call), search ~0.2 s; Most Messages ~1.3 s, Highest Cost ~0.2 s (first page; the order is kept 30 s so scrolling on is quick).

## Not in this feature
Push notifications (out of scope). Projects (parked; Hermes has its own `projects.db`, worth using later).
