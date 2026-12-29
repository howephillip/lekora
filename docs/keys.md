# Keys (spec)

Owner, 2026-12-28: the Keys area, next: "Incorporating API keys and all that jazz"; it unlocks with the iPhone's Face ID
or passcode, like the Vault (no separate PIN). Drawing: `designs/next/backups-and-keys.png`, screens 3 and 4 (screen 3's
PIN pad is replaced by the Vault's lock).

## What it is
A **Keys** screen listing the API keys Hermes knows about: set or not set, and for which agents. Add, replace,
remove, and keys of your own. Hermes keeps each agent's keys in that agent's `.env` file; Lekora is a screen for it
and keeps no copy. A saved key is never shown again, only its last 4 characters.

## Screen
- **Where:** **Keys** in the side menu next to Vault.
- **Locked** until Face ID or the iPhone passcode, exactly as the Vault. Locks again when Lekora goes to the
  background; the app-switcher picture shows nothing.
- **Search**, then groups: **Models**, **Voice and Calls**, **Tools**, **Skills**, **Chat Apps**, **Your Own**.
- **A row:** the name, who has it ("All 7 agents", "2 of 7 agents", "Not set"), and `•••• 3f2a`, "Different keys" or
  **Add**.
- **A key:** Replace, Remove (asks first; with several agents, pick from a list with all ticked), where to get one
  (Hermes' link), and each agent's state. A new key is typed or pasted into a hidden field; there is no Show.
- **Who can use it:** every agent is ticked by default (the owner's choice, 2026-12-28); one quiet row opens the list
  to untick some. Says when saving replaces different keys.
- **Chat app tokens** (Telegram and the like): one agent at a time, because two agents can't share one bot.
- **Add Your Own:** what you call it, in any words ("11 Labs", "hostinger", "garage door"), and the key. Lekora
  suggests the proper name and the group to list it under (below); nothing has to end in "key".
- **Give to All Agents:** a key some agents have (one added by hand on the computer, say) can be given to the others
  without being typed again. Not chat app tokens, and never over a different key.
- **Says when it's true:**
  - "Restart Hermes to finish" (below). The restart can be done from the app (`restart.md`).
  - "Set on the computer" (the key is in Hermes' surroundings, not in the agent's `.env`): can be replaced, not removed.
  - "From your password manager" (Bitwarden, 1Password and the like) or "Locked by an administrator": can't be changed.
  - "Also signed in another way": removing the key doesn't stop that agent using the service.

## A key of your own
Owner, 2026-12-28: "it should just be the name of the service or whatever the user wants it to be", checked so it's
titled correctly; if unsure, it stays as typed.

- **The check** (before saving): plain rules first (capitals, spaces, punctuation, "API key", "11" for "eleven",
  nicknames like "AIML") against the services Hermes lists. Only if they find none, the agent's model is asked once
  (10 seconds at most) for the service's proper name, the listed service if it clearly is one, and a group (Models,
  Voice and Calls, Tools or Your Own). It's given the typed words and Hermes' list of names, nothing else. No answer,
  a poor one or an error: the words stay as typed.
- **A listed service** is saved under the name Hermes looks for. If the words say more than the service ("OpenAI
  work", "GitHub 2") and that key is already set, it's saved as a key of your own instead, so the first isn't replaced.
- **Otherwise** the variable is made from the name ("Hostinger" is `HOSTINGER_API_KEY`), always one Lekora may write
  (a name that would be refused gets `MY_` in front).
- **What Lekora keeps:** the name you see and the group, per agent, in its own database. Never the key. Removing the
  key removes them. The key itself is written exactly as Hermes writes any key.
- **A key typed in the name box:** words that plainly are one (how it starts, or its shape) are refused. Words that
  might be one are accepted but never sent to the model. A short key that reads like a word can't be told apart: it
  is treated as a name, so it would be kept by Lekora, may go to the model, and shows as the key's name.
- **Terminal commands and scripts:** every agent that has one of your own keys can use it from them, with its own
  value. This includes terminals that run in Docker or over SSH: the key is handed to them too. Lekora tells the
  running Hermes the names (its own `register_env_passthrough`, the list skills use). Hermes empties that list at
  every new chat (`/new`, `/reset`, New Chat), so Lekora adds them again about once a second; a key added by hand on
  the computer is picked up the same way. Nothing is written to any settings file. Names Lekora never writes and keys
  Hermes keeps to itself (its providers') are never handed over. A code session that is already open sees a change
  only after it ends.

## What is listed
- Names Hermes marks as secret (`OPTIONAL_ENV_VARS`, its model providers, its chat platforms), plus the AIML API and
  Fish Audio keys Lekora uses, plus secret-looking names already in an agent's `.env` (under Your Own).
- Not listed: ordinary settings (addresses, allowed users, on/off switches). They aren't keys, and changing an address
  can send a key somewhere else.
- A second spelling of the same key (for example `ZAI_API_KEY` beside `GLM_API_KEY`) shows only when it is set.

## Names Lekora never writes
Checked before Hermes is called, for listed and own keys alike:
- Everything Hermes' own writer refuses (`PATH`, `LD_*`, `DYLD_*`, `PYTHON*` settings, `NODE_OPTIONS`, editors and
  shells, `HERMES_HOME`, Hermes' safety switches and the rest of its list).
- `SUDO_PASSWORD`, and anything starting `API_SERVER_`, `GATEWAY_`, `WEBHOOK_`, `TERMINAL_`, `LEKORA_`: these open
  doors into the computer or Hermes.
- A password manager's own token, which opens everything in it: `BWS_ACCESS_TOKEN`, `BW_SESSION_TOKEN`,
  `OP_SERVICE_ACCOUNT_TOKEN`, `OP_CONNECT_TOKEN`, and whatever name any agent's `config.yaml` gives one
  (`secrets.bitwarden.access_token_env`, `secrets.onepassword.service_account_token_env`,
  `vault.onepassword.service_account_token_env`). Not listed, copied or handed to commands by Lekora. (The one agent
  Hermes runs as was started with its whole `.env`; what its commands see is Hermes' own rule.)
- Anything that isn't secret-looking and isn't on Hermes' list of secrets.
- A number at the end doesn't change what kind of name it is (`HOSTINGER_API_KEY_2` is one; `SUDO_PASSWORD_2` and
  `LD_PRELOAD_2` are still refused).
- **Own names** also can't start with `HERMES_`, `LD_`, `DYLD_`, `GIT_`, `PYTHON`, `NODE_`, `NPM_`, `SSH_`, `BASH_`,
  `XDG_`, `SUDO_` or `IDP_`.

## Rules
- Writes go through Hermes' own key writer (the one its dashboard uses), inside that agent's profile. It saves the key
  in that agent's `.env` and, as Hermes does, keeps its other copies in step: the same key written in `config.yaml`, and
  Hermes' list of usable keys in `auth.json`. Lekora edits none of these files itself. Needs an AGENTS.md rule 8
  exception.
- Before every change, that agent's `.env`, `auth.json` and `config.yaml` are copied to
  `<Hermes>/lekora-backups/keys/<agent>/`: `original/` (made at the first change, kept forever) and the 10 newest dated
  folders. Folders 0700, files 0600. A failed copy means no change. Copies keep their file names, so Hermes' block on
  agents reading `.env` files covers them.
- If an agent's `config.yaml` has a formatting error, nothing is changed for that agent: Hermes would skip the copy
  there and say it saved, and the old key would win once the file was fixed.
- A key value goes one way, phone to computer, over the paired, pinned connection. It is never sent back, logged, put in
  an error, a notice or a chat event, or stored by Lekora. Errors are fixed sentences; what Hermes raises is logged as
  its kind and place only. A name that fails the checks is never logged (it may be a key pasted in the wrong box).
- Test keys are obviously fake (`not-a-real-key-0000`).

## When a change takes effect
Replies started after the save use it, with no restart, except as below. Only the agent Hermes itself runs as
(normally Default) ever needs one for a model or tool key: it was started with that agent's `.env` in memory.

| Case | What the app says |
|---|---|
| That agent: you **removed** a key Hermes started with. Its replies keep using it, and its row reads "Set on the computer" | Restart Hermes to finish |
| That agent: you **replaced** a key its terminal commands are handed from what Hermes started with (AIML API, Fish Audio, Notion, Linear, Airtable, Tenor, the Claude Code token). Replies use the new one; commands and scripts can still get the old one | Restart Hermes to finish |
| That agent: you **added** a skill key (Notion, Linear, Airtable, Tenor). Its commands and scripts don't have it yet | Restart Hermes to finish |
| Your own keys, added or replaced | Nothing: the next reply and command have it |
| That agent: you added or replaced any other key (model and tool keys Hermes keeps from commands) | Nothing: the next reply has it |
| Chat app tokens (read when Hermes connects) | Restart Hermes to finish |
| A chat where you picked a model keeps the old key in memory | Start a new chat, or restart Hermes |
| A tool that appears because of a new key may be missing from an open chat | Start a new chat |

A Hermes that can't serve every agent from one process drops a removed key at once, with no restart.

## Limits
- A command an agent runs can read the keys it is handed, so the agent can see them if it looks. That includes any
  other key-like name you put in its `.env` yourself.
- Only the running Hermes that Lekora is part of is told your own keys' names: `hermes` run in a terminal, or work
  Hermes starts as a separate program, may not get them. Right after a new chat there is up to a second before they
  are back.
- Keys Hermes lists (not your own): agents other than the one Hermes runs as get them in terminal commands only if a
  skill asks for them or Hermes' `terminal.env_passthrough` lists them, which Lekora doesn't write. An AIML API or
  Fish Audio key added to that one agent reaches its scripts after a restart (replies have it at once).
- A different key written directly into `config.yaml` still wins over the one saved here.
- Voice keys typed into Lekora's Voice settings are separate, and Direct voice uses those first.
- Sign-ins (ChatGPT, Claude, Nous and the like) aren't keys: they're noted, not managed here.
- The backups keep old and removed keys on the Hermes computer. The `auth.json` and `config.yaml` copies don't have
  Hermes' read block. Copying Default with everything (`hermes profile create --clone-all`) copies these backups into the
  new agent. If a key has leaked, cancel it at its provider.
- While a `config.yaml` can't be parsed, Hermes' own warning in its log quotes the broken line, which may hold a key
  written there.

## Protocol
See `protocol.md` §34.

## Tests
- Plugin, hard cases for the name check (`tests/test_key_names.py`): odd typing, pasted keys, a wrong or steered
  model, two keys of one service.
- Plugin, fake Hermes (`tests/test_keys.py`): names refused, values refused, backups made first and pruned, partial
  failures, and no key value in any log line, printed output, error, reply or database.
- Plugin, real Hermes in a throwaway home (`tests/test_keys_hermes.py`): one agent's save leaves the others untouched;
  remove clears the copies; a settings file with an error means no change; no key text in replies or Lekora's log; what
  replies and terminal commands read after a replace and a remove, for Default and another agent (this decides the
  restart table above); your own keys in each agent's commands with no settings written, again after a new chat; copying between agents.
- App: `LekoraTests/KeysTests.swift` against the fake host.
