# Home's look on every screen (owner's request, 2026-12-24)

"Needs to follow the design elements we've begun to implement. This also goes for all functions of the app." Home, the agent page, New Chat and the Board have it. This is the order for the rest, from reading the code (2026-12-24). The last five were built side by side on 2026-12-24, then put together and tested as one. **Done** = built, tested and on the iPhone; **Built** = built and tested together, not on the phone yet. The owner's check is tracked in `STATUS.md`.

1. **Done (2026-12-24). Shared pieces:** listed in `design-system.md` under "Pages". Use them for every screen below.
2. **Done (2026-12-24). All Chats** and the reader
3. **Done (2026-12-24). Chat Settings**, with its Tools and voice pages
4. **Built (2026-12-24). Choose a Model**, OpenRouter, model details
5. **Done (2026-12-24). Chat:** the top bar
6. **Done (2026-12-24). Cron Jobs:** list, detail, editor
7. **Done (2026-12-24). Skills** and **MCP**
8. **Built (2026-12-24). Artifacts:** list and viewer
9. **Built (2026-12-24). Groups, Your Agents, Add Agent**
10. **Done (2026-12-24). Analytics**
11. **Built (2026-12-24). Instances, Your Name, side menu** (with several instances, the menu now shows one at a time; you choose which at the top)
12. **Built (2026-12-24). Setup** and its camera page, **Reconnecting, small sheets, Call** (the call screen: `live-calls.md`)

## To settle on the way
- **Background:** the plain canvas (`LK.Canvas.page`), not the teal wash; `LKPage` brings it.
- **Swipe actions** need something visible in their place when a list becomes cards (press and hold, or a button).
- **Colours:** only the icon's family (`home-feed.md`).

## Flaws found by reading the code (2026-12-24): fixed the same day
Call (what it's doing, Mute and End always on screen), approval cards (buttons go under each other), Reconnecting (scrolls), Chat Settings (Auto-approve and the three tiles), All Chats' details, times in a chat, the "Tap a line" hint over code, numbers and icons in small circles. Seen on a small iPhone size at the normal and the largest text, except the hint, the times and the small circles (code only). Analytics' spinner and the cron job days: fixed with those pages.
