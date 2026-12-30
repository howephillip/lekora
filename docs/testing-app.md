# Lekora Testing

A second copy of the app, and a clean Hermes for it, to go through Lekora as a new user without touching the real ones.

## The app
The same code as Lekora, built with two settings: `LEKORA_EDITION=Testing` and `LEKORA_NAME="Lekora Testing"`. Both are empty/plain otherwise, so Lekora itself is built exactly as before.

What differs, so the two share nothing on the phone:

| | Lekora | Lekora Testing |
|---|---|---|
| App | `app.lekora.Lekora` | `app.lekora.LekoraTesting` |
| Icon | the bird | the bird over an orange TESTING band |
| Private chats' keys (Keychain group) | `lekora.private-keys` | `lekora.private-keysTesting` |
| Pairing links | `lekora-pair://` | none of its own |

A tapped pairing link always opens Lekora, so in Lekora Testing scan the code from inside the app, or use Paste Code.

`tools/refresh_phone.sh --testing` builds what's on `main` and installs it. Like Lekora, it opens for 7 days; the twice-weekly refresh only covers Lekora.

## The testing Hermes (Mac only)
`tools/testing_hermes.sh` opens a terminal on a pretend new computer: Hermes just installed by its own installer, nothing set up, no Lekora. Paste the line the app gives you and carry on from there.

- `new`: as new again, in about a minute. Everything done on it is deleted, keys included. It asks first.
- `update`: the same, with the newest Hermes.
- `stop`: turns it off. Closing the window does that too.

It lives in `~/.lekora-testing` (4 GB) and is sealed there with macOS' sandbox: it can't read the user's files, write outside its folder or stop other programs. There's no background service in it, so its Hermes runs only while the window is open.

The phone reaches it over the same Wi-Fi or Tailscale, like any Hermes on a Mac.

## To start over
1. `tools/testing_hermes.sh new`, then `tools/testing_hermes.sh`.
2. In Lekora Testing: Start Over if setup wasn't finished, or remove the Hermes under Settings.
