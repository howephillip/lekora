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

## Flaws to fix along the way (from reading the code, 2026-12-24; not yet seen on screen)
Worst first. "Larger text" means the accessibility sizes unless said otherwise.
- **Call:** on small iPhones, or with larger text, the page is taller than the screen, so End and Mute can slide off the bottom (`HandsFreeView.swift`). Pin them there.
- **Text and code artifacts:** the "Tap a line to comment on it" hint may sit on top of the code at normal text size (`ArtifactViews.swift`).
- **Approval cards:** Approve / Deny / Allow break mid-word with larger text (`LKPrompts.swift`).
- **Reconnecting:** can't scroll, so the explanation is cut off with larger text (`ReconnectingView.swift`).
- **Analytics:** the spinner may land on the "7 Days" choice while loading (`AnalyticsView.swift`).
- **Chat Settings:** the Auto-approve badge squeezes the agent's name with larger text (`ChatSettingsView.swift`).
- **All Chats:** the date runs past the edge with larger text (`LKAgents.swift`).
- **Chat:** times shown by dragging cover your own messages from the largest regular text size (`WalkingSkeletonPingView.swift`).
- **Delegated tasks, cron job days, setup steps, menu icons:** symbols or letters outgrow their fixed spots with larger text.
