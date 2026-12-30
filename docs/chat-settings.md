# Per-chat settings (Phase 2, feature 6)

Tap the agent (avatar and name) at the top of a chat to open **Chat Settings**. It shows what the chat is running on and lets you change it without typing commands.

## What's on the screen (2026-12-24, in Home's look; mockup OK'd by the owner)
- **Top:** the agent, big; the chat's name with a pencil (tap to rename); the amber **Auto-approve** badge when it applies.
- **Four big buttons:** New Chat, All Chats, Artifacts, Cron Jobs. Two by two at large text sizes.
  - New Chat is one tap, with no question (owner, 2026-12-24); the old chat stays in All Chats. If the agent is working or waiting for your answer, Lekora asks first ("Stop and Start New" / "Keep Working"): Hermes itself would stop the work at once without asking.
- **Model:** its name, whether it's the default or for this chat only, **Change** (the model list), a bar with "This chat is 18% full" and the cost so far. What Hermes can't report shows "—", with no bar.
- **This Chat:** Reasoning (Off … Extra High) and Fast Mode, each with a line saying what it does, **Auto-Approve**, Status Updates (Minimal or All, `status-updates.md`; saved on the Hermes instance, Lekora's own setting). A note says what Minimal and All mean, and that Reasoning and Fast Mode go back to the default when Hermes restarts.
- **All of <agent>'s Chats:** Personality, Approvals (Ask Me / Smart / Never Ask), Show Reasoning, Tools. Saved for that agent only.
- **Voice** (`voice.md`):
  - Voice Replies: Off / To My Voice Notes / Always.
  - Voice: the voice replies are spoken in. With a Hermes voice that's its service (or the one chosen on the Voice page), and a tap opens the Voice page, the only way in. Without one it's the iPhone voice, and a tap opens the iPhone voices. A note says when the speaker under a text reply uses another voice.
  - More Voice Options: everything else (style, voice personality, the speaker's voice, the iPhone voice and its speed).
- **Fix This Chat:** Retry Last Message, Undo Last Turn (asks first), Compress. The sheet closes and Hermes answers in the chat.
- **When something's off:** a change that didn't work goes back and a short message at the bottom says why. A value Hermes can't report shows "Unknown" ("…" while it's being asked); the rest keep working. Not connected: a line at the top says so, and what needs Hermes is dimmed.

## Auto-Approve (owner's decision, 2026-11-09: Option A)
- Turning it on asks first: "<agent> will run risky commands in this chat without asking you first…". Turning it off doesn't ask.
- Approvals → Never Ask asks first too.
- While either is on, the chat header shows a small amber **Auto** badge next to the model, the top of Chat Settings shows an amber **Auto-approve** badge, and the setting itself turns amber.

## How it works
- **Changes are Hermes' own commands**, handed to the agent's chat as if typed (`/reasoning high`, `/fast fast`, `/yolo`, `/personality pirate`, `/approvals smart`, `/reasoning show`, `/title …`, `/new`, `/compress`, `/undo`, `/retry`). Hermes applies and saves them its own way and replies in the chat (small grey line). The plugin never writes Hermes config for this (rule 8 untouched).
- `/yolo` is a toggle in Hermes, so the host only sends it when the state really changes.
- **Reading** uses Hermes internals (checked against Hermes 0.22.5; `plugin/lekora/hermes_settings.py`): the session's model override, reasoning and service-tier resolution, YOLO state, the profile's effective config (approvals, personality, display), the resident agent's usage stats and the session database row (title, cost). Each value is read on its own and becomes `null` if it fails.
- The app shows a change straight away, then re-reads the settings 1.5 s later (and whenever Hermes posts a system line in a chat whose settings are loaded). A refused change goes back to the old value and says "Couldn't change that: …" at the bottom.
- Reasoning and fast mode for a session reset when Hermes restarts (Hermes' rule); the screen says so.

## Protocol
`protocol.md` §9: `settings.get`, `settings.set`, `settings.action`.

## Tests
- **Plugin** (`tests/test_chat_settings.py`): every change → command, YOLO only toggled on a real change, bad values refused (incl. unsafe personality names), gateway requests, reading every setting from stand-ins for Hermes, and one broken part reading as unknown while the rest still read.
- **App** (`ChatSettingsTests`): load from the fake host, Auto-Approve shows at once (and Approvals off also counts), a refused change keeps the old value, actions reach the host, New Chat answers Hermes' question itself and never stops a working agent unasked, Undo asks once, all-unknown settings decode, and what the page says: how full, cost, model, choices the app doesn't know, which voice is heard and where its row leads, Status Updates saved the same way here and in a group.
- **Simulator** against the real plugin with a stand-in Hermes: header model line, sheet contents, Auto-Approve warning, amber badges appear and disappear, reasoning/fast changes, compress.

## Fix (2026-12-30): Approvals shows what Hermes really does
An agent that never chose a mode showed "Ask Me", but Hermes' own default is `smart` (an AI judges each risky command and lets through what it finds safe). `off` written bare in the file was shown as "Ask Me" too. Lekora now shows the mode Hermes uses. It doesn't change any agent's mode.
