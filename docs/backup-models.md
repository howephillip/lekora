# Backup models

Owner's request (2026-12-27; go-ahead to build 2026-12-28): see and change, per agent, the models it falls back to when its main model fails. It must fit the current screens without clutter.

## Screens
- **Chat Settings:** one new row, **Backups**, right under **Model**, in the same card. Value: "2 models" / "None". Under it, one line: "If the model fails: <first>, then <second>". Nothing else on the screen moves. Not shown in a group chat.
- **Backup Models** (pushed from that row; subtitle: the agent's name):
  - A line: "When the main model fails, the agent tries these in order."
  - The main model in a quiet, dashed card (not editable here).
  - The backups, numbered, each with its model name and provider. Drag to reorder, swipe to remove.
  - **+ Add Backup** opens the model picker the app already has, to pick a model only (the chat's model doesn't change).
  - **Same for all agents** (only with more than one agent): "Copy this list to every agent". On when every agent already has this list and it isn't empty. With it on, saving replaces every agent's list, and a line under it says so.
  - ✓ saves. Leaving without it changes nothing.
  - With no backups: the list is just **+ Add Backup**, and the line says the reply fails if the main model does.

## Hermes side
- Hermes' own `fallback_providers` in the agent's `config.yaml`, written through Hermes' config writer after a backup to `<Hermes>/lekora-backups/config/<agent>/` (the original kept forever plus the 10 newest). Saving also removes the older `fallback_model` key, as `hermes fallback` does, so a removed entry can't come back.
- A kept entry keeps everything it held (address, key variable, API mode). An entry with its own address or key is never copied to an agent that doesn't already have it (Hermes would send that agent's key to the address): that agent is left as it was and named in `failed`.\n- What is written is read back; if it differs from what was meant, the file is put back from the backup.\n- Errors never quote the settings file (a broken line can hold a key).\n- An entry keeps everything it held. A new AIML entry also gets `api_mode: chat_completions` (else Hermes sends an AIML GPT-5 model to OpenAI's Responses API).
- Hermes re-reads the list before each message, so no restart is needed.

## Protocol
`protocol.md` §32.

## Tests
Plugin: `tests/test_backup_models.py` (fake Hermes) and `tests/test_backup_models_hermes.py` (real Hermes, throwaway home). App: `LekoraTests/BackupModelsTests.swift` against the fake host.
