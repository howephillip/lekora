# Analytics (Phase 8, feature 1)

## What the user sees (rebuilt 2026-12-24)
In Home's look: what the agents cost and who or what is spending it, in five seconds.

- **Analytics** in the left menu. Three chips: **Today / 7 Days / 30 Days** (calendar days on the Hermes instance's clock). While another period loads, the old numbers stay, faded, with "Updating…" in the top card. If it can't load, the old period comes back and a short message says why.
- **The top card:** the spend, big; one plain sentence (the average per day and the busiest day); who has the biggest part ("Coder spent the most: 62%"); the **daily chart**. Tap or drag along the chart to read a day: its date, spend and tokens show above the bars and stay until you pick another day or tap ✕. Today has no chart (it would be one bar). Always said there: **it's Hermes' estimate, and the real bill can be higher**.
- **Three tiles:** tokens, conversations, and the average each.
- **By Agent, By Where, By Model:** ranked, each with its value, its part of the whole as a bar and in percent, and its tokens. Tap an agent for only its numbers (its bot and name at the top, same period). The top five show; **Show All** opens the rest, so nothing is left out silently. With one agent there's no By Agent.
  - **Where** is: Lekora chats, Telegram and other apps, cron jobs, helpers (sub-agents), Board workers, the terminal, and background tasks (titles, compression, image reading and the like).
- **When nothing cost anything** (free or local models, or ones Hermes has no price for) the page says so, and the chart and bars compare tokens. In a period that did cost something, a row without a cost says "No cost counted".
- **Accounts (real spend)** (owner, 2026-11-21): a card for each provider with what it reports itself, through Hermes' own account checks (the same as Hermes' `/usage`): limits as meters with when they reset, then balances and spend, with the agents that use it. A meter gets a colour and words from 80% ("Getting close to the limit"), 95% ("Nearly used up") and 100% ("Used up"); accounts near a limit come first.
  - **OpenRouter:** spend today, this week and this month, total, credit balance and key limit.
  - **Nous Portal:** credits and plan usage.
  - **Claude (subscription sign-in)** and **OpenAI Codex:** plan usage limits and when they reset.
  - Provider plugins that report account usage to Hermes.
  - Others (Google, OpenAI or Anthropic API keys, local models) are named together in one quiet line at the end; for them the estimate stands.
- **VoiceOver:** the chart is described in words, and swiping up or down reads one day after another.

## How it works (plugin)
- **Usage** is read from each agent's own Hermes session database (`<agent home>/state.db`, read-only through Hermes' `SessionDB(read_only=True)`), never written:
  - sessions started in the window: `sessions` (main conversation: estimated cost, tokens) plus `session_model_usage` rows with a `task` (background tasks, which Hermes keeps out of the session totals);
  - by model from `session_model_usage`; by where from `sessions.source` (`lekora`, `telegram`, `cron`, `subagent`, `kanban`, `cli`…), background tasks as their own line;
  - cost = `actual_cost_usd` when Hermes has it, else `estimated_cost_usd` (in practice Hermes only estimates). Tokens = input + output + cache read + cache write.
- **Accounts:** the providers in the window's usage (and each agent's configured provider), each checked once per credential with Hermes' `agent.account_usage.fetch_account_usage` (Nous: Hermes' Portal account check), inside that agent's profile so its own keys are used. Results are kept 5 minutes. Nothing is sent anywhere else.

## Protocol
See docs/protocol.md §24.

## Limits
- Spend is counted by when a conversation started (Hermes' own grouping), so a long conversation counts on its first day.
- Hermes' estimates miss spend Hermes never saw (other apps using the same key); the provider's own figures don't.
