# Auto-reconnect (Phase 1)

After pairing once, the app reconnects to the host by itself: on launch and when returning from the background.

## What you see (new look 2026-12-24)
**Setup** (first run, and Add an Instance as a sheet with Cancel):
- Lekora's bird, "Welcome to Lekora", and two cards: **Get a Code** (`hermes lekora pair`, with Copy; "First time? Add the plugin" opens the install command of `install.md`, with Copy) and **Scan It** (Paste Code, or Type It for a field with Connect).
- **Scan the Code** is the main button, always at the bottom.
- While it connects, the cards make way for what's happening: looking, pairing, connecting.
- If it doesn't work, a card at the top says why and what to try: not a Lekora code, part of the link missing, expired, already used, an older plugin (with the update command), another certificate, or can't be reached (same Wi-Fi or Tailscale, and **Try Again** with the same code).
- When setup is showing again, the same card says why: no longer paired, paired before connections were encrypted, or forgotten here while the instance couldn't be reached (with the command to remove the phone there).

**The camera page:** a clear square to aim with, Close, and **Paste Code** always at the bottom. With camera access off it says so and has **Open Settings**; without a camera, Paste Code is the main button.

**Reconnecting:** the instance's name and what's happening. After 5 seconds it says that slow Wi-Fi can take up to 15. If it fails: why, in plain words, that you're still paired, the Tailscale help (only when another network could be the answer), **Try Again** at the bottom, and Forget This Instance, which always asks first (it shows once a try fails or takes more than 5 seconds, not during a normal quick reconnect).

## Saved host (Keychain, this device only)
`instance_id`, `instance_name`, `device_id`, `device_token`, `endpoints`. Endpoints are the route that won the probe first, then the host's `pair.response.endpoints`, then the invite's list, without duplicates. Pairings made before endpoints were saved count as "not paired" and show the wizard once.

## Behaviour
| Situation | What the app does |
|---|---|
| No saved host | Setup wizard |
| Saved host, launch or app comes back to the foreground | "Reconnecting…" screen; probe saved endpoints, send `hello` |
| `hello.ack` ok | Chat screen with the first profile |
| Host returns `error` `AUTH_FAILED` (revoked / unknown token) | Forget the saved host; setup wizard with "This phone is no longer paired…" |
| No endpoint reachable, or other failure | Keep the pairing; show the reason with Try Again and Forget This Instance |
| Already connected or connecting | Nothing (repeat calls are ignored) |

- `last_seq` in `hello`: 0 on a fresh launch, so the host replays the conversation (the host's store is the source of truth; the phone keeps no chat history on disk yet). After a dropped connection within a session it's the last seq seen, so only new messages arrive.
- A socket that dies after a newer one has connected is ignored, so it can't knock the new connection offline.

## Forget Host
In the chat screen's toolbar and on the Reconnecting screen, with a confirmation. The question says how many messages haven't been sent yet; they're deleted with it. Sends `device.unpair` on its own short-lived socket (10 s probe, 3 s reply timeout) so the host revokes this phone, then deletes the Keychain items, clears the screen and shows the wizard. If the host can't be reached it still forgets locally and the setup screen explains how to revoke the phone with `hermes lekora devices`.

Pairing sends a descriptive `device_name` (hardware model and OS version, e.g. "iPhone19,2 · iOS 27.0.1"); iOS hides the user's own device name from apps.

## Protocol
Uses `pair.request`/`pair.response`, `hello`/`hello.ack`, `error`, and `device.unpair`/`device.unpair.ack` (added for Forget Host), all in `protocol.md`.

## Tests
`app/LekoraTests/AutoReconnectTests.swift` runs against `FakeHost.swift`, a local WebSocket server that answers like the plugin: launch reconnect and history replay, chat after reconnect, what setup and Reconnecting say for each reason (`SetupWordsTests`), `last_seq` after a drop, repeated resume ignored, revoked token, unreachable host, pairing saves the host, invalid pairing code, Forget Host (connected, not connected, host unreachable, already revoked), descriptive device name, and old pairings without endpoints.

## Offline (owner, 2026-11-15: "each time the gateway restarts, the app kicks me out completely")
- **Never thrown out for being offline.** Whether the instance is restarting, the network is gone, or the app was relaunched without a connection, the agents list and every chat stay on screen from what's kept on the phone (messages, voice notes, files, artifacts' previews). The header says **Offline**; things that need the instance (model, starting a call) wait.
- Only a **lost pairing** shows the reconnect screen: the instance's certificate changed, or it refused this phone (`pairingProblem`). A phone the instance no longer knows is forgotten, as before.
- **Writing offline:** a message (text, photos, files, a voice note, an "ask to change" or a review) shows straight away with "Offline · sends when connected", is kept on the phone (it survives quitting the app), and goes out by itself, once, when the connection is back. How that's made sure, and what happens when it can't be: `message-delivery.md`.
- **Back quickly:** every 5 s for the first two minutes offline (a gateway restart takes seconds), then every 30 s. The same pause follows a try that finds the instance but fails, or gets no answer within 30 s, when it says hello.
- Tests: `OfflineTests` (written offline, kept through a relaunch, sent once on connecting). Simulator (iOS 27.0, real plugin, the instance stopped and started): stayed in the chat and the list, offline message shown and kept through a force-quit, sent exactly once on reconnecting, back about 3–4 s after the instance came back, "Offline" fits the header.

## Slow links (owner's report, 2026-11-22)
- On in-flight Wi-Fi each round trip took about a second, and opening the encrypted connection takes about four. The app used to give each route 3 seconds, so it never connected, even though Tailscale worked.
- Each route now gets 15 seconds. All routes are still tried at once and the first to answer wins, so good networks connect as fast as before.
