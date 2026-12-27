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
- Changing a login adds the new one before removing the old, so a failure never loses it.

## Protocol
See `protocol.md` §31.

## Later
A card in the chat when an agent needs a login it doesn't have (Hermes' own secure prompt exists only in its
desktop app and terminal). Verification codes; adding cards and addresses.

## Tests
Plugin: `tests/test_vault.py` (fake store) and `tests/test_vault_hermes.py` (real Hermes `VaultStore`, throwaway home).
App: `LekoraTests/VaultTests.swift` against the fake host.
