# Short replies (owner, 2026-12-22)

Replies in Lekora were far too long for a phone: long explanations, recaps and step-by-step accounts, also when spoken.

## What happens
- **Short by default.** Agents answer first, in one to four sentences or a few bullets, with no preamble, recap or running commentary.
- **Long only when asked.** If your latest message asks for detail ("give me the full breakdown"), that reply can be long; the next one is short again.
- **Long things go in an artifact or file** where the agent can, with a one-line summary in the chat.
- **Spoken replies too.** Voice replies and Personality Voice keep to a few sentences (about 20 seconds) unless you ask for more. Calls were already one to three sentences (`docs/voice.md` §3).

## How
Hermes lets every messaging platform describe itself to the agent once, in the system prompt (its "platform hint", as it does for Telegram and iMessage). Lekora now has one (`PLATFORM_HINT` in `plugin/lekora/hermes_adapter.py`), registered with the platform. Nothing is added to your messages and nothing is written to Hermes config. Personality Voice's existing per-turn note (AGENTS.md rule 7 exception) now also says to keep it short.

Scheduled jobs that deliver to a Lekora chat get the same hint (Hermes gives a cron run its destination's hint); a job whose instruction asks for a report still writes the report.

## Changing it
In an agent's Hermes `config.yaml`, `platform_hints.lekora.append: "…"` adds to it and `platform_hints.lekora.replace: "…"` replaces it (Hermes' own setting).

## Note
A chat already open keeps the system prompt it started with until Hermes rebuilds it (a new chat, `/new`, or context compression).
