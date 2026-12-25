# Past chats (Phase 5 follow-up)

Owner's request (2026-11-15): when a new chat starts, the old one should fold away (still viewable, and restorable), so one agent can have many chats without the window filling up and slowing down.

- **What a chat is:** a Hermes conversation ("session"), as Hermes keeps them: it starts one on New Chat or `/new`, and on its own daily/idle reset, each with a title, start and end. Lekora doesn't invent its own.
- **Which chat a message belongs to:** every message saved from now on carries its Hermes conversation (`session`, read from Hermes' session store at the moment it's saved). Earlier messages are placed by time (the conversation that had started when they were saved). The phone never guesses: it learns each message's conversation from the instance, and opening a chat (or continuing one) loads that conversation's messages with it. A saved message the phone hasn't been told about yet stays out of view (owner, 2026-11-15: after continuing an old chat, messages of the current one stayed on screen, because the phone had judged by dates).
- **In the chat:** only the current conversation is shown. Earlier ones fold into an **All Chats** pill at the top; scrolling up doesn't load them. After New Chat (or Hermes' own reset), the chat starts clean.
- **All Chats** (the pill, or Chat Settings › All Chats): each conversation with its Hermes title (or its first words), when, and how many messages; the current one marked. Open one to read it (its artifacts, files and voice notes open there too); **Continue Here** makes it the chat again with Hermes' own `/resume <id>`, and its messages come into the chat. Chats with nothing but Hermes' "new session" notice aren't listed.
- **Search** (All Chats): titles and every message, on the instance; matching words shown under each chat.
- **Kept on the phone:** voice notes and files are stored in the app's own permanent storage (not a cache iOS may clear, and not in iCloud backups), so they're fetched once.
- Nothing is written to Hermes; only its own commands are used.
- **Protocol:** `protocol.md` §19.
- **Tests:** plugin `test_chat_sessions.py` (tagged with the conversation, older ones by time, list/read/continue with Hermes' /resume, only the agent's own chats, live messages carry it, empty chats left out); app `PastChatsTests` (messages know their conversation, list/read/continue, a "new session" notice moves the chat on). Simulator (iOS 27.0, real plugin, stand-in Hermes with three conversations): only today's shown, Earlier chats, Past Chats list, read and continue, New Chat starts clean.

## The pages (2026-12-24)
**All Chats** (from the chat, Chat Settings › All Chats, Home and an agent's page):
- Cards like Home's, by day: title, last words, which app, when. The chat you're in has a small "Current" tag; a green dot means it's open in another app now.
- **Search** is always at the top; matching words are picked out. **Newest, Most Messages, Highest Cost** are under it, one tap away (the choice is remembered). Sorted by messages or cost, that number stands at the end of the title. A search always lists newest first, so the choice is hidden then.
- Swipe left to delete, right to rename, or press and hold for Read, Rename and Delete. Delete always asks.
- Older chats load as you scroll; pull down to refresh. If older ones don't come, a button tries again. Coming back from a chat keeps your place; another search or order starts at the top.
- While Hermes is asked for another search or order, the list from before stays, faded. "No chats with…" only shows once Hermes has answered. If it can't answer, the page says why with **Try Again**; when the connection comes back it loads by itself.
- **Every chat is listed** (fixed 2026-12-24): a chat closed long after its last message could be missing from Newest where one page ended and the next began. The plugin now goes by the last message, as Hermes does, and keeps chats with the same time on one page. For plugins from before that, the app asks for the newest 200 in one go for its second page.
- **Names:** a new name shows everywhere at once. If the chat is renamed on the desktop after that, the next list from Hermes brings the newer name.

**Reading a chat:**
- The top bar says which chat it is, whose, and from which app. It opens at the newest message and keeps up while it's open.
- **Continue Here** is the big button at the bottom, with "Read only" under it. It goes straight in, no question (owner, 2026-12-24). If Hermes says no, its words are above the button. If you go back while it's continuing, it still becomes your chat, but you stay where you are.
- Rename and Delete are in the "…" menu. The chat you're in now has no Continue Here; it says so instead.

## Also (owner, 2026-11-15)
- **Artifacts live at the newest message:** each artifact's newest card is the full card; older cards of it shrink to a quiet line ("v1 · newer version below") that opens the newest.
- **Times on every message:** dragging the chat left shows the time beside voice notes, spoken replies, files, artifact cards and reviews too, not only text.
