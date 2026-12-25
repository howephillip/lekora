# Design system

Code: `app/Lekora/DesignSystem/`. Targets iOS 26 minimum (Liquid Glass), built with the iOS 27 SDK.

## Principle
Following Apple's guidance, **Liquid Glass is for the control layer** that floats above content: the message bar, buttons, status badges, toolbars, blocking progress. **Content uses solid surfaces**: message bubbles, cards, notices. This keeps chats calm and legible and the glass meaningful.

## Tokens (`LKTheme.swift`, namespace `LK`)
| Group | Values |
|---|---|
| `LK.Palette` | `accent` (the icon's teal, adaptive; also the app's tint), `onAccent` (white / ink navy), `warm` (apricot), `success`, `warning`, `danger`. `LK.Brand`, `LK.Canvas` and values: [home-feed.md](home-feed.md) |
| `LK.Motion` | `appear`, `snap`, `panel` springs; `respecting(reduceMotion, _)` |
| `LK.Surface` | `base` (screen), `raised` (cards, notices), `inset` (agent bubbles, form fields), `accent` (user bubbles, solid). All adapt to dark mode. |
| `LK.Glass` | `bar` (badges, overlays), `control` (interactive, e.g. the composer field) |
| `LK.Typography` | `largeTitle`, `title`, `headline`, `body`, `callout`, `caption`, `captionStrong`, `footnote`, `code`. All Dynamic Type text styles. |
| `LK.Spacing` | 2, 4, 8, 12, 16, 24, 32 (`xxs` … `xxl`) |
| `LK.Radius` | `small` 10, `bubble` 20, `card` 22, `field` 22 |

## Components
| Component | Use |
|---|---|
| `LK.Canvas.page` (through `LKPage`) | Every page's background. `lkScreenBackground()` (the teal wash) stays only on setup and the screens not moved yet (look-rollout.md) |
| `LKCard`, `LKNotice` (progress / warning / info) | Grouped content and connection messages |
| `LKPrimaryButton` (glass prominent, accent), `LKSecondaryButton` (glass, optional destructive role) | Actions |
| `LKTextField` (`.surface` in forms, `.glass` in bars) | Text input |
| `LKStatusBadge` (connected / connecting / offline / problem) | Connection state on the Reconnecting screen. Not used in chat: "connected" is the normal state and needs no badge. |
| `LKMessageBubble` (user / agent, sending / failed) | Chat content |
| `LKPromptCard`, `LKDelegationCard` (heading `LKCardHead`, trouble `LKCardProblem`) | Cards in the chat: approvals, questions, choices, delegated work |
| `LKComposer` | Message bar: glass field + send button in one `GlassEffectContainer`, placed with `safeAreaBar` so messages scroll under it with the system edge blur |
| `LKBlockingProgress` | "Forgetting host…" style overlays |

## Pages (`LKPage.swift`, `LKAgentPieces.swift`)
Every page looks like Home and the Board: soft cards on the plain canvas, what matters first, plain words.

| Piece | Use |
|---|---|
| `LKPage` | A scrolling page of cards on the canvas (`bottom: 96` under a floating button) |
| `LKSearchField` | Search, above the page, always visible (not `.searchable`) |
| `LKStatGrid`, `LKStatTile` | Numbers at a glance; tap one to show only those |
| `LKAgentFilter` | Agents as circles; tap one to see only its own |
| `LKChip` | Choose one of a few (a period, a status, a kind) |
| `LKSectionTitle`, `LKDayHeader`, `LKSectionNote` | A part of the page, a small group, small words under a card |
| `.lkSoftCard()`, `LKRowsCard` | One thing; or several rows in one card with a thin line between |
| `LKFactRow`, `LKMenuRow`, `LKToggleRow`, `LKFactLabel` | Rows in an `LKRowsCard`: say a thing and change it |
| `LKAgentsLine`, `LKAgentAccessRow`, `LKAgentPicker` | Which agents have it; one agent with a switch or Add; choose agents |
| `LKTag` | A small word in its colour ("Paused", "Not vetted") |
| `LKPillButton`, `LKComposeButton`, `.lkBottomBar { }` | An action on a card; the page's floating main button; a main button always in reach |
| `LKToast` with `.lkToast($toast)` | What just happened, with Undo when there's a way back (20 seconds instead of 5 with VoiceOver, which says where Undo is) |
| `LKLoading`, `LKEmpty` (`.notConnected`, `.failed`) | Waiting, nothing there, something wrong |
| `LKFlow`, `LKHeadRow` | Small things that wrap; a heading with its button beside or under it |

Rules: a form's main button is pinned at the bottom (`.lkBottomBar`), once; Done is at the top right, Cancel at the top left; "Delete…" (with the dots) when a question follows; no "are you sure" for harmless things, always one before a delete; swipe actions get a visible or press-and-hold twin when a list becomes cards; everything tappable is at least 44 points; nothing is cut off at the largest text; colours come from the icon's family.

Previews of the components above, plus the setup screen, are in `LKPreviews.swift` (checked in light, dark, and AX3 text size).

## Applied to
Setup wizard, Reconnecting screen, Chat (profile name as title, host as subtitle, a "…" menu with Forget Host in the toolbar; no connection badge, since any problem switches to the Reconnecting screen). The chat's debug "Seq #" counter is no longer shown.
