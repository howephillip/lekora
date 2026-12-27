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

## Finding the sign-in page
Owner, 2026-12-27: "if I put google.com as a URL ... in the background an agent should go and check for that website what
the login page is and find out what the exact URL should be ... If the user puts the exact URL, great. It should still be
checked every single time."

Why: Hermes fills a password only on the exact website it was saved for, so a login saved as google.com never fills on
accounts.google.com. Every `vault.save` looks up the website where the password is really typed:

| Found | What happens | `check.status` |
|---|---|---|
| What was typed has the sign-in field | nothing | `confirmed` |
| The same host (with or without www) or a subdomain of it, over https | the login is moved there | `found` |
| Anywhere else (another domain, a sign-in company, http, another port, a lookalike name) | only suggested | `ask` |
| Elsewhere than an exact page you typed, which couldn't be confirmed | only suggested | `ask` |
| Nothing | kept as typed | `not_found` |

- **Looking** (`login_page.py`, `chrome.py`, `hermes_login_page.py`): a new headless browser each time (Hermes' own
  Chromium) with a throwaway profile: no cookies or saved logins, never an agent's browser or the user's Chrome, closed
  and deleted afterwards. If Hermes is killed in the middle of a check, the browser still ends but its throwaway folder
  (`lk-find-…` in the temporary folder) stays. It is driven through a private pipe, not a port that other users of the
  computer could connect to; that needs Mac or Linux, and on Windows no check is made. It gets the website only, never
  a username or password, and types nothing. It follows "Sign in" links and buttons that stay on the website, then
  tries `/login` and `/signin`, then
  links to subdomains and other sites. Only if that finds nothing is the model (the default agent's) asked to pick one
  of the links on the page; it can't supply an address. A page counts only if it has a password field, or asks for the
  username first on a page that says it is for signing in.
- **Names:** every website is stored, compared and shown in its ASCII (punycode) form, so a name that only looks like
  another (a Cyrillic letter, `faß.de` and `fass.de`) stays different and visibly so. A punycode name that isn't what
  was typed is never moved to, only suggested.
- **Safety:** everything on a page is untrusted. It is read from a separate script world the page can't tamper with,
  and the address comes from the browser, not the page. All the browser's web traffic goes through a small filter on the
  same computer (`egress.py`), and WebRTC (browser calls), which would go round it, is held to it too. The filter lets
  through public addresses and the one host you typed, so a redirect or a script can't reach that computer (its own
  public addresses included) or its network (for IPv6, the rest of its /64); cloud "metadata" addresses and sites
  blocked in Hermes' settings are never opened. A subdomain of a shared host (github.io, s3.amazonaws.com,
  atlassian.net and the like) is not the same owner; that list is kept by hand, so it can't be complete.
- **Moving** changes only the address: each agent keeps its own password and verification-code key (also when you take
  a suggestion: a key is only passed on to an agent that didn't have the login). The vault is backed
  up first. It isn't done if a login is already saved there (it's suggested instead) or if this one changed or was
  removed meanwhile.
- **Correcting a move:** change the website back (or to anything else) and it stays; the other address is only
  suggested from then on. Adding the same username under the website you first typed changes the moved login rather
  than leaving its old password behind. A Remove sent while it was moving still removes it. To remember this, Lekora's
  store keeps scrambled fingerprints (hashes) of the moved logins, no website or username.
- **Taking a suggestion** is an ordinary save. It's looked at again but not moved or suggested again.
- One website at a time, 60 seconds at most; 100 can wait. Results are held in memory: after a Hermes restart a login
  shows none until it's saved again.

Limits: sites that turn away automated browsers can't be checked, and nothing is done to get past that. Where the
username is asked first, the password step is taken to be on the same website (Microsoft accounts, or a company
sign-in, can differ: the card in the chat then asks on the right one). A sign-in form inside a frame from another
address (Apple) isn't seen. Only English and a few other languages' "Sign in" are recognised. On a home network, only
the exact host you typed is visited (a sign-in page on a second local name isn't followed). Network tools that answer
every name with a made-up private address stop the check (`not_found`).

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
Finding the sign-in page: `tests/test_login_page.py` (fake browser and model), `tests/test_vault_checks.py` (fake finder
and store), `tests/test_egress.py` (the filter, real sockets), `tests/test_login_page_hermes.py` (Hermes' real browser
against pretend websites on the same computer, including pages that lie and pages that try to reach private addresses).

Plugin: `tests/test_vault.py` (fake store) and `tests/test_vault_hermes.py` (real Hermes `VaultStore`, throwaway home);
the card: `tests/test_logins.py` (fake Hermes) and `tests/test_logins_hermes.py` (Hermes' own tool, vault and worker
threads, no browser; throwaway home).
App: `LekoraTests/VaultTests.swift` against the fake host.
