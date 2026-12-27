# Vault (spec)

Owner, 2026-12-27: "the point is I want a GUI version of that vault... add, remove passwords... work like Apple passwords,
where you need Face ID to be able to see anything... Then the agents have that."

## What it is
A **Vault** screen in the side menu: the logins your agents can sign in with. It is Hermes' own credential vault
(encrypted, one per agent, under `<agent's Hermes folder>/vault/`); Lekora is a screen for it and keeps no copy.
Agents see a login's website and username, never its password: Hermes types the password into that exact website.

## Screen
- **Locked** until Face ID or the iPhone passcode (`deviceOwnerAuthentication`). Locks again when Lekora goes to the
  background; the app-switcher picture shows nothing.
- **List:** one row per website and username, with the faces of the agents that can use it; search.
- **A login:** website, username, password (hidden; Show and Copy), who can use it. Edit, Remove (asks first).
- **Add (+):** website, username, password, who can use it (all agents chosen at first).
- Cards and addresses Hermes has saved are listed by name and can be removed; their contents aren't shown.
- A copied password stays on this iPhone only and is cleared after 60 seconds. Nothing of the vault is cached.

## Rules
- Writes only that agent's Hermes vault, through Hermes' `VaultStore`, after copying its `vault.json.enc` to
  `<Hermes>/lekora-backups/vault/<agent>/` (0600; the original kept forever plus the 10 newest). AGENTS.md rule 8.
- A password travels only over the paired, pinned connection, only when saved or shown. Never in logs, errors,
  Lekora's store, chat events or notices.
- Changing a login adds the new one before removing the old, so a failure never loses it. It can't be changed into
  a website and username already saved.

## Protocol
See `protocol.md` §31.

## A card in the chat
Owner, 2026-12-27: "we should still have cards in the chat if it's within the chat and you don't have a password yet."

When an agent is on a sign-in page with no saved login, a secure card appears in the chat: the website, fields for the
username and password, **Save** and **Not now**. What's typed goes into that agent's vault and Hermes types the password
into the page. The password never reaches the chat, the model, logs or Lekora's store. The **username** is told to the
agent (Hermes' rule: the agent types it into the page itself), so the card says so. Nobody answers in 5 minutes: the
agent goes on without it.

How: it's Hermes' own `browser_vault` `save_login`, whose prompt only Hermes' terminal and desktop app register. Lekora
wraps the two functions that hand the tool a prompt, in memory (no Hermes file or setting changes; nothing added to
prompts), so that in Lekora turns only, for every agent, they give the card (`hermes_logins.py`, `logins.py`). Hermes
saves the login itself, so Lekora first backs up that vault through the Vault service (no backup, no save) and says
"saved" only once it's in the vault. Protocol: `protocol.md` §31.

While the card waits:
- The sign-in page stays open. Hermes closes a browser left idle for 2 minutes, and the browser's own background
  process only counts real commands, so every 30 seconds each browser that agent has open is asked for its address.
- "Saved" means it's in the vault, not that it was typed. If it couldn't be typed (the page closed or changed), the
  agent is told so and to fill it once the page is open again.
- The agent is told what really happened. Only **Not now** reads as the user saying no; no answer in time, a stopped
  turn and a failed save each say so, in fixed sentences.

Limits: Hermes adds a login rather than replacing one, so asking again for the same website and username leaves both
(the newest counts). Passkeys, verification codes and unlocking 1Password or Bitwarden still can't be done from Lekora
(the agent is told it's locked, not that the user refused, and isn't offered to unlock it).
A `/background` task may get no card. Re-check after Hermes upgrades.

## Later
Verification codes (Hermes has the same kind of prompt); adding cards and addresses.

## Tests
Plugin: `tests/test_vault.py` (fake store) and `tests/test_vault_hermes.py` (real Hermes `VaultStore`, throwaway home);
the card: `tests/test_logins.py` (fake Hermes) and `tests/test_logins_hermes.py` (Hermes' own tool, vault and worker
threads, no browser; throwaway home).
App: `LekoraTests/VaultTests.swift` against the fake host.
