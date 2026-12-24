# Home's look on every screen (owner's request, 2026-12-24)

"Needs to follow the design elements we've begun to implement. This also goes for all functions of the app." Home, the agent page, New Chat and the Board have it. This is the order for the rest, from reading the code (2026-12-24). One screen at a time, each finished and checked before the next (`AGENTS.md`).

1. **Shared pieces first:** a page wrapper, a settings card with rows (the Board's `TaskFactRow`), a bottom bar, one look for loading / empty / error, the message bubble with Undo (`BoardToast`), the agent picker sheet; `LKCard` and `LKNotice` on `LK.Canvas.card`.
2. **All Chats**
3. **Chat Settings**, with its Tools and voice pages
4. **Choose a Model**, OpenRouter, model details
5. **Chat:** top bar and the reader for other apps' chats
6. **Cron Jobs:** list, detail, editor
7. **Skills**, then **MCP**
8. **Artifacts:** list and viewer
9. **Groups, Your Agents, Add Agent**
10. **Analytics**
11. **Instances, Your Name, side menu** (the menu repeats five rows per instance, so it gets long with several)
12. **Setup, Reconnecting, small sheets, Call**

## To settle on the way
- **Background:** `design-system.md` says the teal wash (`lkScreenBackground`) everywhere; Home and the Board use the plain canvas (`LK.Canvas.page`). Use the canvas, and update that line.
- **Swipe actions** need something visible in their place when a list becomes cards (press and hold, or a button).
- **Colours:** only the icon's family (`home-feed.md`).

## Flaws found by reading the code (2026-12-24): fixed the same day
Call (what it's doing, Mute and End always on screen), approval cards (buttons go under each other), Reconnecting (scrolls), Chat Settings (Auto-approve and the three tiles), All Chats' details, times in a chat, the "Tap a line" hint over code, numbers and icons in small circles. Seen on a small iPhone size at the normal and the largest text, except the hint, the times and the small circles (code only). Analytics' spinner and the cron job days: fixed with those pages.
