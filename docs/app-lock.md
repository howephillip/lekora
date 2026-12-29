# App Lock

Like a banking app: the iPhone's own Face ID (or Touch ID) or passcode in front of Lekora. No Lekora PIN.
Drawing: `designs/next/app-lock.png`. Phone only: no protocol messages and no plugin half.

## What it does

- Side menu, Settings, "App Lock" (says Off or On). Off until turned on. Turning it on or off asks for Face ID
  or the passcode first.
- "Lock after you leave the app": Immediately (the default), After 1 minute, After 15 minutes. Leaving means the
  app goes to the background, the iPhone's own lock included. Opening Lekora after it was closed always locks.
  Choosing a longer wait asks for Face ID or the passcode; a shorter one doesn't.
- The lock screen asks by itself once each time you come to it; "Unlock with Face ID" tries again, "Use Passcode"
  goes to the iPhone's passcode.
- In the app switcher: a plain solid card with the bird and a lock, nothing showing through. The keyboard is put
  away for that picture.
- The setting is this iPhone's alone, in its Keychain (`...ThisDeviceOnly`). If it can't be read, Lekora stays
  locked. A save changes the item in place, so a failed one can't remove it. With the iPhone's passcode removed,
  it stays locked until one is set.
- Lekora has one window scene (`UIApplicationSupportsMultipleScenes` is off); if iOS makes it anew, the lock
  screen is made anew with it.

## While locked

- The lock screen and the cover have windows of their own, above sheets, full-screen covers, alerts and calls.
  VoiceOver and Voice Control find nothing behind the lock screen.
- A pairing link that was opened waits, and asks after unlocking.
- A chat isn't marked read until it's unlocked.
- A call carries on, and so does a voice note or reply you were already playing, as with the screen off. The lock
  screen then shows End Call, Stop Playing or Stop Recording; they need no Face ID. A stopped recording is kept
  to review after unlocking.
- No new reply starts being read aloud. One that arrives while locked is read from its start after unlocking.
- Not covered: sound from inside a file preview or an artifact has no Stop button.
- The Vault's and Keys' own Face ID question comes after App Lock's, not at the same time.

It guards the app on this iPhone only: not Telegram, the desktop app, or the files on the Hermes computer.
Anyone who knows the iPhone's passcode can open it.

## Code and tests

`app/Lekora/Views/Security/`: `AppLock.swift` (the rules), `AppLockScreens.swift` (lock screen, cover, windows),
`AppLockSettingsView.swift`, `AppLockStops.swift` (the lock screen's Stop buttons). Tests: `LekoraTests/AppLockTests.swift`. A simulator can enrol and match a fake
Face ID but has no passcode screen: "Use Passcode" needs a real iPhone to check.
