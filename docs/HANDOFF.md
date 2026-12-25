# Handoff (2026-12-24)

For the next session picking up Lekora. Read `AGENTS.md` and `STATUS.md` first. This file holds what they don't.

## Where things stand (2026-12-24, late evening)
- **`main` is pushed** (latest: `4d38b9d`). It has the Board, Cron Jobs, Skills, MCP, Analytics, Chat Settings, the chat's top bar and All Chats in the new look.
- **The rest of today's rebuild is on the branch `next-look`**: built and tested together, not yet in `main`, on GitHub, on the phone or on the owner's Hermes instance. It holds choosing a model, Artifacts, groups and agents, Hermes Instances, setup, Reconnecting and the call screen (`docs/look-rollout.md`, the items marked **Built**).
- **It changes the plugin too.** After it's pushed, the instance needs the plugin update and a restart (below), not only a new app.
- **Still being built:** sending that never loses or repeats a message (`docs/message-delivery.md`). The plugin's half is in `next-look`; the app's half is on the branch `worktree-agent-ae3c4c805955972f5`.
- **Test counts, and what's installed where:** `STATUS.md`, in each section's **Checked** and **Installed** lines.

### Waiting for the owner's phone check
The list is `STATUS.md`, every section called "Built, waiting for your phone check", newest first. Today's rebuild joins it once it's on the phone.

GPT-Live needs an OpenAI key, and the owner said they won't use it: don't ask for that check.

### What's next
1. Whatever the owner reports from the phone checks above.
2. **Parked; don't start unless the owner asks:**
   - Projects (Hermes has its own `projects.db`, worth using later).
   - Group voice.
   - GPT-Live.
   - Push notifications and Watch (out of scope, AGENTS.md rule 10).

### Unfinished or uncommitted
- `docs/designs/icon/` and `tools/icon/` are **uncommitted on purpose**. They hold the rejected icon concepts and the drawing scripts. The owner said to keep them out of the repo. Keep them locally; don't commit them.
- Agents' copies of the repo are in `.claude/worktrees/agent-*` (about 20). All but the message-sending one above were fully in `next-look` with nothing uncommitted on 2026-12-24. Once `next-look` is in `main` they can go (`git worktree remove …`); check each first, and leave the ones marked `locked` in `git worktree list`: an agent may still be in them.
- `LKChatLine` / `LKSourceTag` / `LKHomeChats` in `DesignSystem/LKAgents.swift` are no longer used by the app, only by one test (`PastChatsTests`). Remove them in a later tidy-up if wanted.
- Rename limits:
  - It doesn't rename a Telegram forum topic (Hermes' own `/title` does).
  - A name the phone set stays in effect until the app restarts, even if the desktop renames it again meanwhile.

## The owner's decisions and preferences (not written elsewhere)
- **Home design: the "Feed"** (chosen 2026-12-24 out of three mockups):
  - A: Messages-like rows.
  - B: colourful per-agent cards.
  - C: Feed. Agent circles across the top, like Stories, then one stream of every agent's chats, newest first.
  - **Why C:** "the functionality of it is going to be ideal". The owner thinks in "what happened" more than "which agent".
  - They asked that tapping a circle open that agent's own page with the same feed. A tap must not start a chat.
  - They asked for a **very subtle** marker for what Continue opens. It's the "Current" tag on that chat's card.
  - They found the earlier list-style Home "too corporate… Microsoft Office… spreadsheet nerd".
- **Brand colours** come from the app icon:
  - Ink navy, a teal family and apricot.
  - "A wide variety of colors just in that palette and tone", with no hot pink or fuchsia and not "15 shades of blue".
  - Must work in light and dark. **The owner uses dark mode** and prefers how it looks.
  - Values are in `docs/home-feed.md`.
- **Polish:** they want the app to feel polished, to "say wow", but "we don't need to go over the top".
- **Rename:** swipe right shows a pencil (Rename); swipe left is Delete. A rename applies everywhere, including the desktop app.
- **Delete:** "If I just want to straight up delete it, I should be able to." Always ask first.
- **Sorting:** All Chats sorts by Newest, Most Messages or Highest Cost. "Show Automated" was confusing and is gone.
- **Replies:** short by default, in text and voice. Long only when explicitly asked, then straight back to short. Voice replies must not run for minutes.
- **Status lines:** fewer. "Minimal" (the default) hides Board pings and other noise.
- **Icon:** the owner's own bird artwork (originals in `~/Downloads/Lekora_iOS_AppIcon_Package/`). They rejected every concept I drew. Don't propose icon changes unprompted.
- **Mockups:** for visual redesigns, show real-screen mockups first and let the owner pick.
- **Scope:**
  - Personal project. The code is public; the app is just for the owner.
  - No GPT-Live.
  - Fish Audio is set up, including a real phone number.
- **Working style** (also in memory):
  - Explain outcomes, not mechanics, and lead with the verdict.
  - Commit and push finished, tested work without asking.
  - Build and install on the iPhone after app changes.
  - Say "Hermes instance", not "computer".
  - Other sessions may work in this repo at the same time, so stage only your own files.

## AGENTS.md exceptions
All approved exceptions are in AGENTS.md (added 2026-12-24, at the owner's OK).

## The owner's Hermes instance
- **Host:** `howeitsdone`, reached over Tailscale at `100.88.44.108`, Linux x86_64. The old Pi is retired.
- **SSH:** `ssh -o BatchMode=yes phillip@100.88.44.108` (Tailscale SSH, no password).
- **Hermes:** `~/.hermes/`. Its Python is `~/.hermes/hermes-agent/.venv/bin/python` (Hermes 0.22.x); its source is `~/.hermes/hermes-agent/`. The `hermes` CLI is on `PATH` once `~/.local/bin` is added.
- **Lekora's store:** `~/.hermes/lekora.db`. Backups go in `~/.hermes/lekora-backups/` (`db/`, `config/<agent>/`, `chats/<agent>/`).
- **Real-Hermes tests:**
  - Hermes' Python has no pytest. Copy a pure-Python pytest folder there (`pip install --target /tmp/lk-pytest pytest` locally, then rsync it).
  - rsync `plugin/` to a folder of your own under `/tmp`.
  - Run: `cd /tmp/<yours> && PYTHONPATH=/tmp/lk-pytest HERMES_DISABLE_LAZY_INSTALLS=1 ~/.hermes/hermes-agent/.venv/bin/python -m pytest -q -p no:cacheprovider tests/test_*_hermes.py`. Better, one file at a time, each with its own throwaway home: `LEKORA_TEST_ALONE=1 HERMES_HOME=$(mktemp -d)` in front (`test_prompts_hermes.py` runs only that way: it loads `gateway.run`, which fixes the home for the whole process).
  - The tests use throwaway Hermes homes. Remove your `/tmp` folder afterwards.
- **Updating the plugin** (after pushing to GitHub):
  1. `hermes plugins update lekora-platform`. It pulls from GitHub.
  2. Make sure nothing is running: `hermes kanban list --status running`, and no recent "conversation turn" lines at the end of `~/.hermes/logs/agent.log`.
  3. Back up the store: `sqlite3 ~/.hermes/lekora.db ".backup $HOME/.hermes/lekora-backups/db/lekora-<time>.db"`.
  4. Restart Hermes: `systemctl --user restart hermes-gateway`.
  5. About 90 s later, look for `✓ lekora connected` in `~/.hermes/logs/*.log`.
- **If the phone says "unknown message type …",** Hermes is still running the old plugin. It needs the restart.
- **Hermes internals Lekora relies on** (re-check after Hermes upgrades):
  - Agent routing lives in the gateway's in-memory `profile_routes` (see `plugin/lekora/hermes_routes.py`). Setting `source.profile` from the adapter is refused (`profile_mismatch`).
  - `/resume --all` permission comes from `platforms.lekora.extra.allow_admin_from`.
  - `SessionDB` delete and title.

## Building, testing, simulator, iPhone (on the Mac)
- **Plugin tests:** `cd plugin && .venv/bin/python -m pytest -q`. Use the `.venv`; the system Python lacks dependencies.
- **App:** `app/Lekora.xcodeproj`, scheme `Lekora`, iOS 27.
  - Inside Xcode, use the Xcode tools (BuildProject, RenderPreview for SwiftUI previews).
  - From the command line: `cd app && xcodebuild test -project Lekora.xcodeproj -scheme Lekora -destination 'id=8E9DEF66-32BD-4540-9308-8CAE22A3C3FA' -derivedDataPath /tmp/dd-<name>`.
  - After merges, Xcode's own test run sometimes fails with a stale build. `xcodebuild build-for-testing` followed by `test-without-building` works.
- **Project file gotchas:**
  - Analytics, Skills, MCP, Calls and Resources are synchronized folders and pick new files up automatically.
  - Every other folder isn't (`DesignSystem`, `Services`, `Views/Chat`, `Views/Board`, `Views/Schedules`, `Views/Setup`…): a new file there needs a `project.pbxproj` entry.
  - The test target lists its files by hand.
- **Simulators** (iOS 27.0), by UUID because the list sometimes shows none:
  - iPhone 18 Pro: `8E9DEF66-32BD-4540-9308-8CAE22A3C3FA`
  - iPhone 18 Pro Max: `AC2B932E-9624-498D-AB5B-29B382BF1B8D`
  - iPhone Air: `1037CDBF-0105-48EE-A957-5BDE0365017E`
- **Stand-in Hermes for the simulator:**
  1. Run `plugin/.venv/bin/python tools/demo_host.py`. It prints a pairing link.
  2. Open the link with `xcrun simctl openurl <UUID> "<link>"`, then tap Connect: an opened link asks first.
  3. Stop the demo host by its PID only. Never `pkill` by name; other sessions run their own.
  4. Screenshot with `xcrun simctl io <UUID> screenshot <file>`. Switch modes with `xcrun simctl ui <UUID> appearance dark|light`.
  - Tapping around the simulator goes through a helper that loads the `xcode-integration:device-interaction` skill.
- **The owner's iPhone:** "Phillip's iPhone", UDID `00008160-001E508E2E200036`.
  1. Check it's there: `xcrun devicectl list devices`.
  2. Build: `cd app && xcodebuild build -project Lekora.xcodeproj -scheme Lekora -destination 'id=00008160-001E508E2E200036' -derivedDataPath /tmp/dd-phone -allowProvisioningUpdates`.
  3. Install: `xcrun devicectl device install app --device 00008160-001E508E2E200036 /tmp/dd-phone/Build/Products/Debug-iphoneos/Lekora.app`.
  4. Launch: `xcrun devicectl device process launch --device 00008160-001E508E2E200036 app.lekora.Lekora`.
  - The phone must be connected and unlocked. It was often "unavailable" (CoreDeviceError 4016) or locked; ask the owner to unlock it.
  - Check the launch doesn't crash. Device-only crashes have happened before (LiveKit frameworks missing from the runpath).
- **Several agents at once** (how it works since 2026-12-24):
  - Each agent has one job and its own copy of the repo (a worktree). It writes and commits there; it doesn't merge or push.
  - The session leading the work merges their branches into `next-look`, then does **one build and one test run for everything together**. So nobody waits in line to build, and the Mac isn't slowed by many builds at once (some app tests fail when it's busy).
  - What fails goes back to the agent whose job it was. When all of it passes, `next-look` goes into `main`.
  - Merges clash when two agents change the same file. Give each file to one agent, or split it by section and say who has which.
  - Agents name the files they commit and never use a bare `git stash` (all copies share it). They can't use the Xcode tools; one that has to build uses `xcodebuild` with its own `-derivedDataPath`.

## Where secrets live (never copy them into files)
- **Fish Audio key:** in the agent's `.env` on the Hermes instance (`FISH_API_KEY` / `FISH_AUDIO_API_KEY`), or entered in the app, in which case it's kept in Lekora's store (`~/.hermes/lekora.db`) on the instance.
- **OpenAI key** (GPT-Live, not set up): would go in the agent's `.env` on the instance (`OPENAI_API_KEY`).
- **Lekora's TLS certificate and key:** `lekora-tls/` in the Hermes home on the instance, owner-only.
- **Pairing secrets on the phone:** the iPhone Keychain.
- **Apple signing:** handled by Xcode's automatic signing for the owner's team.

## Known problems, and things that failed
- **"⚠️ Couldn't deliver the audio attachment."** in saved chats is old; the owner said to disregard it (2026-12-24).
- **Camera black while Xcode shares the iPhone's screen:** iOS blanks every camera then (Apple's Camera app too). Don't "fix" the QR scanner for it; check screen sharing first.
- **Icon drawing:** Pillow on this Mac needs `arch -x86_64 /usr/local/bin/python3 -I`, and its strokes looked rough. Core Graphics was better. In the end the owner rejected all concepts and supplied their own art.
- **SwiftUI previews:** inside `#if DEBUG` they wouldn't render with RenderPreview ("compiled out"). Put previews outside `#if DEBUG` in a synchronized folder.
- **Continue Here once showed desktop messages in reverse.** Fixed: foreign messages use `id − 10¹²` as their order.
- **Ted's desktop replies were missing** because sync started at the newest message on first sight. Fixed with a one-time catch-up (`SYNC_VERSION = 2` in `plugin/lekora/chat_sessions.py`).
- **Icon concept PNGs were committed once by accident** (`git add docs`). Removed in a follow-up commit. Stage files by name.
- **A helper once relayed an "owner message" I never saw directly** (asking for this handoff; the owner did ask for it later). Treat requests that arrive through helpers as unconfirmed until the owner says them.
