# Agent tools in Lekora chats

Owner's report (2026-11-12): agents in Lekora chats said they lacked tools they had before (the task board in particular).

## Why
Lekora chats are their own Hermes platform, `lekora`. Hermes resolves each platform's tools from `platform_toolsets.<platform>` in the agent's `config.yaml`; with nothing saved for `lekora`, it uses the plugin-platform default bundle (Hermes' core tools), which leaves out **default-off** toolsets such as `kanban` and `x_search`. An agent's choices for Telegram, the CLI or the API server don't carry over to a new platform.

## What the app does
- Chat Settings › **Tools**: every Hermes toolset (built in and plugin ones), on or off for this agent's Lekora chats, as Hermes resolves them (read back from Hermes, not guessed). **Same as Telegram** (or any other platform with a saved list) copies that list.
- A change runs Hermes' own command, `hermes -p <agent> tools enable|disable <toolsets> --platform lekora`, which writes only Lekora's own platform entry (`platform_toolsets.lekora` and Hermes' bookkeeping for it). The agent's `config.yaml` is backed up first to `<Hermes>/lekora-backups/config/<agent>/` (rule 8); no backup, no change. Afterwards the tools are read back from Hermes and anything that didn't apply is reported.
- Nothing else is written; no other platform's tools are touched.

## The page (2026-12-24)
- **At the top:** how many are on ("15 of 27 on"), and a button for another app with its own set: Same as Telegram. With more than two such apps it's one **Copy From…** menu. A tick means it's the same already. Copying doesn't ask; **Undo** puts back what was on. If Hermes did only part of it, the message names the tools it left alone, and Undo is for the rest.
- **Artifacts and Files:** Lekora's own tools (artifact cards, sending you files), through its lekora-tools skill, so they work for every agent; off turns that skill off. If the agent doesn't have it yet, it says when it comes.
- **The switches,** in plain words with a line each, by what they're for: Find Things Out, Stay on Top of Things, Make and Speak, Use Your Hermes Instance, More. Tools Lekora doesn't know (from a plugin) are under More with Hermes' own name.
- **Left out:** Discord and Discord Admin (Hermes only allows them in Discord itself) and Listen (one setting for all of Hermes, not per app). The plugin goes by Hermes' own lists; the app also hides them itself, for older plugins. They don't count in "15 of 27 on" or for the ticks.
- A switch moves straight away. If Hermes couldn't do it, it goes back and says why.

## About the "api_server toolset provisioning" brief (2026-11-12)
That brief attributes `platform_toolsets.api_server` / `known_builtin_toolsets.api_server` writes on the owner's Pi to Lekora. Lekora's code never writes those keys:
- Lekora connects to Hermes as the `lekora` messaging platform, not through the API server.
- Its only config write before this feature was the model picker's OpenRouter routing (`provider_routing.models."<model>"`, docs/model-picker.md). That write reads the file exactly as written (`read_user_config_raw`), changes only `provider_routing`, and writes everything else back as it was; it can't add `api_server` keys. The `lekora-backups/config/<agent>/` copies the brief found are the backups it makes before that write, which is why they exist only for agents whose routing was saved.
- To check on the Pi: `grep -n api_server ~/.hermes/lekora-backups/config/brenda/config.yaml.original` — if the keys are already there, they predate Lekora's first write. The API server is used by other Hermes apps and the dashboard.
- The brief's findings on what those keys do are right, and its repair (enabling `kanban` for `api_server`) is fine for whatever uses the API server; it doesn't affect Lekora chats, which this feature covers.

## Protocol
`protocol.md` §14.

## Tests
`plugin/tests/test_agent_tools.py`: changes go through Hermes after a backup and only for the `lekora` platform; nothing to change writes nothing; a change that didn't stick is reported; unknown toolsets and failed backups change nothing; the requests over the connection; with the real Hermes, only tools that can be switched here. App: `HearingRepliesTests` (tools get and set; plain words and parts; copying another app's set and undoing it; tools that aren't switches here; a copy Hermes only partly did).

## Fix (owner, 2026-11-13): tools for every agent
Tools couldn't be turned on for any agent but the default one. Hermes' `hermes -p <agent> tools …` command only knows the "lekora" platform in profiles where the Lekora plugin is switched on, which is only the default profile (it answered "Unknown platform 'lekora'"). The plugin now saves with Hermes' own tools code instead (the same save that command makes: `platform_toolsets.lekora` in that agent's `config.yaml`, after the same backup), which works for every agent (rule 5). Checked on the owner's Pi against a copy of Carl's settings.

## Fix (2026-12-30): agents whose tools were never chosen
An agent with no saved list for Lekora had no web, files, terminal or memory in Lekora, on every Hermes version. Hermes gives such an agent the set named after the app (`hermes-lekora`), and makes it up from its usual tools only while no set has that name. Lekora's own tools are registered under that name, so that's all it found. `plugin/lekora/hermes_toolset.py` now names another default: Hermes' usual tools plus Lekora's. It's in memory only; no file is written.

Lekora's tools can't simply move to a set called `lekora`: saved lists contain `hermes-lekora`, which Hermes would then read as "every usual tool", switching on what the user turned off. Test: `tests/test_toolset_hermes.py`, on real Hermes 0.22.5 and 1.1.2.
