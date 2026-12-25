# Home: the Feed, agent pages, brand colours (2026-12-24)

Owner's request: Home felt "too corporate, too spreadsheet", and "the pink is throwing me off… establish brand colors like the Lekora icon". The owner chose mockup **C2 · Feed, polished** and the **agent page** mockup. No protocol changes: everything uses data the app already loads (chats everywhere, `chats.overview`, `chats.list`, `chats.search`, chat settings).

## What you get

**Home** (title "Lekora")
- **Search every chat** at the top (every agent, every instance, every app; results as cards with the matching words picked out).
- **Your agents as circles** along the top, most recent first, then your group chats. A ring only when there's something new, something needs you (a small orange badge) or the agent is working; while it works the ring slowly turns. Tap a circle: that agent's page. Press and hold: **Continue**, **New Chat**, **All Chats**, **Delete** (not the default agent; asks first). A group circle opens the group chat; press and hold to delete the group.
- **One feed** of every agent's latest chats from every app (up to four per agent; the rest are on its page and in All Chats), newest first, grouped **Today / Yesterday / This Week / Earlier** (or by instance with "Group by Instance"). Each is a soft card: avatar, title, last words, agent name, the app's glyph and name, time. Unread: bold title and a teal dot. Working: the thinking dots and what it's doing. Group chats appear as cards too.
- **Current**: the card for the chat **Continue** opens (the agent's current Lekora chat) has a small quiet "Current" tag in the agent's colour.
- Tap a card: a Lekora chat opens the chat; another app's chat opens to read, with Continue Here. Press and hold: Continue or Read, **Delete** (asks first). A marked spot is left for **Rename** (`RENAME:` in the code), wired in once chat renaming lands.
- **Compose** (bottom right, teal glass): pick an agent from a list (one full-width row each, large name, most recent on top; under it what the agent is for, or the name of your last chat with it), then Hermes' own New Chat (`/new`) and the fresh chat opens. One tap (owner, 2026-12-24): choosing the agent is the go-ahead, so the app answers Hermes' "Confirm /new" itself, for that once; Hermes' setting is untouched and a typed /new still asks. If the agent is working or waiting for an answer, Lekora asks first ("Stop and Start New" / "Keep Working"), because Hermes would stop the work at once without asking. The old chat stays in All Chats. New Chat in Chat Settings and in the chat's menu works the same.
- Unchanged: the menu button and left-edge swipe for the side menu, + (Add Agent, New Group), Arrange with several instances, pull to refresh, offline with the last known chats.

**Agent page** (tap a circle; it zooms out of the circle)
- Big bot, name, model (e.g. "claude-sonnet-5-5") and the instance when there are several, its description.
- **Continue** (its current Lekora chat, what tapping the agent used to do) in the agent's colours, **New Chat** on glass.
- **Search <Name>'s chats**; its newest 40 chats from every app as the same cards, grouped by day, "Current" marked; **All Chats** (button in the bar and at the end) for older ones, sorting and the rest.
- A soft wash of the agent's colour at the top fading into the page.

**Motion** (all respect Reduce Motion: fades instead)
- Circle zooms into its agent page; other apps' chat cards zoom into the reader.
- Cards and circles press in gently; feed cards settle in as they scroll; new cards slide in with a spring.
- Chat: new messages rise in from their side; the thinking bubble springs in; Send hops with a light tap of haptics; the unread count rolls (numeric text).
- Side menu opens and closes on a spring, its shade lightening as it's swiped away; it springs back if let go.
- Haptics: send, new chat started, chat deleted, Continue.

## Brand palette (from the app icon)

Measured from `AppIcon.png`: ink navy background (0.10, 0.17, 0.20); teals light (0.45, 0.79, 0.79), head (0.39, 0.77, 0.74), mid (0.18, 0.64, 0.69), deep (0.15, 0.57, 0.63); apricot (0.97, 0.67, 0.35), beak (0.98, 0.72, 0.43). Matte, paper-cut, slightly muted. In `LK.Brand`.

| Token | Light mode | Dark mode | Contrast |
|---|---|---|---|
| `LK.Palette.accent` (also the app's tint, `AccentColor`) | teal (0.08, 0.47, 0.52) | teal (0.30, 0.70, 0.72) | light: white text on it 5.2:1, as text on white 5.2:1; dark: as text on black 8.4:1 |
| `LK.Palette.onAccent` (text on accent) | white | ink (0.05, 0.11, 0.14) | dark: 6.8:1 on the teal |
| `LK.Palette.warm` (secondary highlights, not text) | apricot (0.93, 0.58, 0.28) | apricot (0.97, 0.67, 0.35) | |
| `LK.Canvas.page` (Home, agent page) | (0.949, 0.949, 0.969) | ink-tinted (0.035, 0.055, 0.067) | |
| `LK.Canvas.card` | white | (0.095, 0.125, 0.145) | |
| Screen background (`lkScreenBackground`) | white + teal wash | ink-tinted (0.035, 0.055, 0.067) + teal wash | |

System prominent buttons use `.lkProminent` so their text is `onAccent` (white on deep teal, ink on bright teal). The agent page's Continue button uses ink text (0.06, 0.10, 0.13) on the agent's colours: at least 3.2:1 on every palette's darker end (large bold text), 7:1+ on the light end.

**Agents' colours** (`LKAgentLook.palette`, top to bottom of the gradient; order and count fixed, agents keep their index):
0 teal (0.45, 0.80, 0.78) → (0.16, 0.58, 0.64) · 1 apricot (0.99, 0.76, 0.48) → (0.93, 0.55, 0.30) · 2 ocean (0.47, 0.67, 0.86) → (0.24, 0.41, 0.66) · 3 sage (0.64, 0.80, 0.56) → (0.33, 0.58, 0.42) · 4 terracotta (0.96, 0.60, 0.50) → (0.78, 0.36, 0.33) · 5 sand (0.96, 0.84, 0.54) → (0.83, 0.63, 0.29) · 6 dusk plum (0.71, 0.62, 0.83) → (0.45, 0.37, 0.62) · 7 slate sky (0.56, 0.79, 0.90) → (0.27, 0.55, 0.73). Eye glows are soft lights of the same hues.

Board statuses follow the family: running teal (accent), review dusk plum, ready ocean, scheduled slate sky, Triage sand (`KanbanBoard.tint`). Semantic colours stay: success green, warning orange, danger red; personality voice keeps the owner's burnt orange.

## Tests
- App: `AgentsHomeTests` (feed newest first and by day, app glyphs, eight colours, model name), `ContinuityTests.testHomeFeedCardsMarkTheChatContinueOpens` (fake Hermes: overview chats become cards, only the chat Continue opens is "Current", an agent with nothing has no card).
- Simulator (iOS 27, demo host, light and dark, large text): Home, agent page, Continue, compose → New Chat, send.
- Waiting: owner's check on a real phone.
