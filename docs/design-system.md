# Design system

Code: `app/Lekora/DesignSystem/`. Targets iOS 26 minimum (Liquid Glass), built with the iOS 27 SDK.

## Principle
Following Apple's guidance, **Liquid Glass is for the control layer** that floats above content: the message bar, buttons, toolbars, blocking progress. **Content uses solid surfaces**: message bubbles, cards, notices. This keeps chats calm and legible and the glass meaningful.

## Tokens (`LKTheme.swift`, namespace `LK`)
| Group | Values |
|---|---|
| `LK.Palette` | `accent` (the icon's teal, adaptive; also the app's tint), `onAccent` (white / ink navy), `warm` (apricot), `success`, `warning`, `danger`. `LK.Brand`, `LK.Canvas` and values: [home-feed.md](home-feed.md) |
| `LK.Motion` | `appear`, `snap`, `panel` springs; `respecting(reduceMotion, _)` |
| `LK.Surface` | `inset` (agent bubbles, form fields), `accent` (user bubbles, solid). `base` and `raised` are no longer used: pages and cards take `LK.Canvas.page` and `LK.Canvas.card`. |
| `LK.Glass` | `bar` (floating bars, overlays), `control` (interactive, e.g. the composer field) |
| `LK.Typography` | `largeTitle`, `title`, `headline`, `body`, `callout`, `caption`, `captionStrong`, `footnote`, `code`. All Dynamic Type text styles. |
| `LK.Spacing` | 2, 4, 8, 12, 16, 24, 32 (`xxs` … `xxl`) |
| `LK.Radius` | `small` 10, `bubble` 20, `card` 22, `field` 22 |

## Components
| Component | Use |
|---|---|
| `LK.Canvas.page` (mostly through `LKPage`) | Every page's plain background, setup and Reconnecting too. Two exceptions: the call screen and an agent's page add the agent's own colour from the top; the camera page is the camera. |
| `LKNotice` (progress / warning / info) | A short message inside a page: something in progress, a problem, a tip |
| `LKPrimaryButton` (glass prominent, accent), `LKSecondaryButton` (glass, optional destructive role) | Actions |
| `LKTextField` (`.surface` in forms, `.glass` in bars) | Text input |
| `InstanceStateLine` (`ComputersView.swift`) | An instance's connection in words with a small dot, on Hermes Instances, Reconnecting and the side menu. Not in a chat: "connected" is the normal state and needs no badge. |
| `LKMessageBubble` (user / agent, sending / failed) | Chat content |
| `LKPromptCard`, `LKDelegationCard` (heading `LKCardHead`, trouble `LKCardProblem`) | Cards in the chat: approvals, questions, choices, delegated work |
| `LKComposer` | Message bar: glass field + send button in one `GlassEffectContainer`, placed with `safeAreaBar` so messages scroll under it with the system edge blur |
| `LKBlockingProgress` | Covers the page while something must finish first ("Forgetting …", "Deleting …") |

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
| `.lkFadedBottom()` | A scroll with something under it: what's cut at its edge fades out |
| `LK.Palette.quietText` | Small grey words on the page and its cards (dark enough to read in light mode) |
| `LKToast` with `.lkToast($toast)` | What just happened, with Undo when there's a way back (20 seconds instead of 5 with VoiceOver, which says where Undo is) |
| `LKLoading`, `LKEmpty` (`.notConnected`, `.failed`) | Waiting, nothing there, something wrong |
| `LKFlow`, `LKHeadRow` | Small things that wrap; a heading with its button beside or under it |

Rules: a form's main button is pinned at the bottom (`.lkBottomBar`), once; Done is at the top right, Cancel at the top left; "Delete…" (with the dots) when a question follows; no "are you sure" for harmless things, always one before a delete; swipe actions get a visible or press-and-hold twin when a list becomes cards; everything tappable is at least 44 points; nothing is cut off at the largest text; colours come from the icon's family.

Previews of the basic components and the setup screen are in `LKPreviews.swift`; cards, Home's pieces, bots and the model header have theirs in their own files.

## Pieces for one part of the app
| Part | Pieces |
|---|---|
| Choosing a model (`LKModelBrowser.swift`) | `LKModelPickerSheet` (the list), `LKModelButtonSheet` (the Model button's list), `LKOpenRouterBrowser` (OpenRouter's whole list), `LKModelDetail` (one model). Made of `LKModelInUseCard`, `LKModelRow` with `LKModelFacts`, `LKModelFilterBar`, `LKModelBrowseCard`, `LKModelsNotFound` |
| A call (`LKVoice.swift`; `live-calls.md`, "The call screen") | `LKCallScreen` (the whole screen), `LKCallState` (which big words, and the line under them), `LKCallFace` (the agent's face with its state around it), `LKCallControls` made of `LKCallTile` (Engine, Voice, Call Model) |
| Can't connect (`ReconnectingView.swift`) | `LKTailscaleHelp`: what to do when the instance can't be reached. Also on Hermes Instances |

## Setup and Reconnecting (2026-12-24)
- **Setup:** two numbered cards ("Get a Code", "Scan It") and one main button at the bottom. When something goes wrong, a card says what in plain words; if the same code may still work, the main button becomes Try Again, with Scan a New Code under it.
- **The camera page:** a frame to aim with; Paste Code is always there.
- **Reconnecting:** the instance's name and state, then a card with what's wrong and what to do. Try Again stays at the bottom after a failure. Forget This Instance shows only when connecting fails or takes longer than 5 seconds, and asks first.

## No longer used
- The teal wash (`lkScreenBackground()`), `LKStatusBadge` and `LKCard`: only the previews still draw them. Don't use them on a page.
- The chat's connection badge and its debug "Seq #" counter are gone. Forget This Instance is on Hermes Instances and Reconnecting, not in the chat's "…" menu.
