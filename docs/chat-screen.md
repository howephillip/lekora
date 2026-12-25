# Chat screen

A chat with one agent, or a group.

## The top bar (2026-12-24, Home's look)
Owner: "I would rather see the voice mode on the main chat view for ease of access, but I also want the phone call mode, so find a way to have them both with the dropdown."

- **Call** (phone): a hands-free call (`voice.md` §3).
- **Voice replies** (speaker): tap for on or off. Off is a crossed-out speaker; on is a filled teal circle (burnt orange with Personality Voice). Hold to choose Off, Plain Voice or Personality Voice; choosing a voice here turns replies on. The bar stays the same width.
- **"…"**:
  - **Model**, with its name under it: straight to the model list (`model-picker.md`). The chip button that did this is gone from the bar.
  - **Voice Style**: Plain Voice or Personality Voice, a tick on the current one. It changes only the style, as in Chat Settings: if voice replies are off they stay off, and a short message says so. Not shown for an agent without a Hermes voice.
  - **New Chat**: straight away, no question (owner's decision). The old chat stays in All Chats. Only while the agent is working it asks first (**Stop and Start New** / **Keep Working**), because Hermes stops that work at once. If it can't start, a message says why.
  - **All Chats** and **Chat Settings**.
- **The agent** (tap: Chat Settings): its bot, its name, and under it the model. The name is always whole. When there's little room (a long name, unread count, small iPhone, large text), the real width decides, in this order: the model is shortened or left out (it's in "…"), the name goes on two lines, then smaller. **Offline**, the amber **Auto** badge (at its smallest just the amber symbol) and the instance's name (with several) stay.
- **Unread count** (other agents with new replies): a small number between the back button and the agent. It used to be a button-sized circle of its own, which on a small iPhone (375 points wide) left no room for the agent: iOS then hid its name.
- **Offline:** Call, voice, Model, Voice Style, New Chat and All Chats are dimmed; Chat Settings opens.
- **Groups:** just the group; tapping it opens its name and members.
- **Background:** the plain canvas of every other page, not the teal wash.

## Phase 1 (what the screen started with)

Replaced the walking-skeleton "Send Ping" button.

### Behaviour
- Messages for the active profile in arrival order. The user's on the right (blue), the agent's on the left. The list follows the newest message, including when the keyboard opens.
- Bottom bar: multi-line text field (up to 5 lines) and a Send button. Empty or whitespace-only text can't be sent.
- A sent message appears immediately, dimmed with "Sending…" until the instance confirms it (`message-delivery.md`). If sending fails, or the host returns an `error` with that message's `id` (e.g. `UNKNOWN_PROFILE`, `AGENT_ERROR`), it shows "Not delivered: <reason>" with Try Again.

### Protocol
No new messages. Uses `chat.send` and `chat.message` from `protocol.md`, plus `error` matched by envelope `id`.
- The host doesn't echo a `chat.send` to the phone that sent it, so the app adds it locally.
- On replay the host may resend that message as `chat.message` with `role: "user"`. The app matches it to the local copy (same profile and text, no seq yet) instead of showing it twice, and ignores any seq it already has.

## Tests
`app/LekoraTests/ChatTimelineTests.swift`: ordering, replay de-duplication, repeated seq, messages from other devices, failure marking, per-profile separation, `chat.send` wire format, and host-frame handling.
`AgentSwitchingTests`: what the top bar says and what gives way first, breaking a long name, voice on/off/style.
