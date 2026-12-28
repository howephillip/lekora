# Model picker (Phase 2, feature 5)

Change an agent's AI model from the phone. Tap the **Model** button (chip icon) in a chat, or the Model row in Chat Settings, and the model list opens straight away; nothing appears in the chat (owner's request, 2026-12-22). Typing `/model` instead shows a card with the current model, and its **Choose a Model…** opens the same list. It is a searchable list of every model your Hermes instance can use, grouped by provider. Tap one and Hermes switches; its confirmation (context size, capabilities) appears as a small line. If Hermes has a question first (an expensive model, one that trains on your data, a long chat it would have to read again), the list asks it, once: "Switch anyway?". `/reasoning` and `/fast` get a card with one button per option, with the current one ticked.

## What you see (Home's look, 2026-12-24)
- **Choose a Model:** search at the top, always there. Under it, chips to show only **Free**, **Reasoning** or **Reads Images** (only those that some model has).
  - **In Use Now** comes first, big: the model, where it comes from, its price and what it can do. For an OpenRouter model, **Hosts and Privacy** goes straight to its own page. Tap the card to keep it for this chat or always.
  - Then a part per provider, the one in use first, with its first five models and **Show All**. Each model is a card: name, price, context, what it can do, and **Use**. The model in use says **In Use**.
  - OpenRouter's part starts with **All … OpenRouter Models**, then Hermes' picks.
  - Searching or a chip looks in every provider and in OpenRouter's whole list (**More on OpenRouter**).
  - Small words at the end say what "in", "out" and "context" mean.
- **Use** (or the card) asks **This Chat Only / Always Use for <agent> / Advanced… / Cancel**, as before.
- **OpenRouter:** the same cards by maker (the makers with the most models first, each one's newest first, five and **Show All**), or in one list by Cheapest, Newest or Largest Context. The order and the filters are always in sight. Finding and sorting happen away from the screen's own work, so typing stays smooth.
- **A model's page:** price in, price out and context big, with what they mean in words; what it can do; **Use This Model**; then **Who Runs It**: how OpenRouter chooses a host, each way explained when you tap it, No Training on My Data, and the hosts, cheapest first. When you pick hosts, each has a circle to tick (or its number in your order). Privacy policy and terms are behind the **…** on a host, and in press and hold.
- **Leaving a model's page with routing you haven't saved** asks first. **Use This Model**: Save and Use / Use Without Saving / Cancel. **Back**: Save / Discard / Cancel. If saving fails, nothing is switched and nothing is lost.
- **Call Model** (from the call screen) looks the same: the one in use for calls, back to the main model, quick picks, all of OpenRouter, and search.
  - It says which model answers calls only once Hermes said so; if that doesn't load, it says so with **Try Again**. **Main Model** is always offered, unless it's the one in use.
  - A quick pick is one tap. From OpenRouter's whole list or a search it asks "Use … for Calls?" first, with the price.
- **When something goes wrong:** OpenRouter's list or a model's hosts that don't load say so with **Try Again**, also in the middle of a search ("No models" is only said when everything was looked through). A switch that fails, and Hermes' "Switch anyway?", now show on whichever page you are.

## How Hermes does it (verified in Hermes 0.22.5's code)
- **`/model` with no arguments:**
  - If the platform has a `send_model_picker(chat_id, providers, current_model, current_provider, session_key, on_model_selected, metadata)` hook, Hermes calls it with the providers and models it can switch to (`list_picker_providers`) and sends no text. Telegram, Discord and Slack have this hook.
  - The platform calls `on_model_selected(chat_id, model_id, provider_slug)`. That switches inside the agent's own profile and returns the confirmation text to show.
  - Whether the switch is for this chat only or saved is Hermes' own rule (`model.persist_switch_by_default`, `--global`).
- **Hermes' question before a switch** (`hermes_cli.model_selection_guards`: price, training on your data, a long chat):
  - through the picker's callback, the platform has to run the check itself (`combined_selection_warning`), as Telegram/Discord do;
  - for `/model <id> --provider <slug> --session|--global`, Hermes runs it, and asks through `send_slash_confirm`. Its answer goes to `tools.slash_confirm.resolve`, which then switches and returns Hermes' confirmation.
- **`/reasoning`, `/fast` and the usage-limit "switch model" offer** use `send_choice_picker(chat_id, title, choices, session_key, on_choice_selected, metadata)`. Each choice is `{value, label, is_current}`, and `on_choice_selected(chat_id, value)` returns the text to show.

## Host
- The adapter implements both hooks. `Prompts.ask_model` and `Prompts.ask_choice` save a card (roles `model` / `choice`) and keep Hermes' callback in memory.
- **An answer:**
  - the host checks the model/option is one offered;
  - for a model, it runs the expensive-model check off the event loop (`needs_confirmation` plus Hermes' message, unless `confirmed`);
  - then it runs Hermes' callback once, marks the card `chosen`, and posts Hermes' reply as a system line.
- **An answer with a scope** (what the app always sends: this chat only, or always):
  - the host sends Hermes its own `/model … --session` or `--global` under a message id it knows, and waits for what Hermes says to it (up to 25 seconds);
  - Hermes switched (its own "Model switched to …"): the card is `chosen`, and Hermes' line shows in the chat. The Model button's list is answered `switched`; a card's answer is `chosen` with `switched: true`. Hermes' words count in every language it has, as an agent may speak another one than the default agent;
  - Hermes asks first: `needs_confirmation` with Hermes' own words. Nothing is answered until the user taps **Switch Anyway**; that tap (`confirmed`, for the same model and scope) answers Hermes' waiting question, so it isn't asked again. Choosing another model, putting the list away or typing in the chat answers it "cancel";
  - Hermes refuses (e.g. the agent is running, no key): an error with Hermes' words, and the list stays open;
  - nothing in time: `asked`. Whatever Hermes says later shows in the chat, a question as a card.
  - meanwhile the phone's other messages and approvals go on as usual; a chat's switches are done one at a time, in order, so a second tap doesn't switch twice.
- **Plugins before 2026-12-24** answer `chosen` as soon as they passed the switch on, and Hermes' question comes as a card in the chat. The app can't tell more from it, so it says "Asked Hermes to switch. Its answer shows in the chat."
- **When cards close:**
  - a newer picker of the same kind in that chat replaces an open one;
  - pickers don't close at turn end or on typed messages (nothing in Hermes is waiting);
  - after a restart they're expired, like other cards.

## The Model button (owner's request, 2026-12-22)
- The phone asks the host (`model.picker`). The host hands Hermes its own `/model` like a typed command, but under its own message id and without saving a "/model" line.
- Hermes answers with its picker as usual. The host gives that list only to the phone that asked: it isn't saved in the chat, other phones never see it, so there's nothing to hide after a reload.
- Choosing goes exactly the same way as from a card (Hermes' own callback or `/model … --session/--global`, its question before switching included). Hermes' short confirmation line still shows in the chat, as a record of the change.
- **Cancel** (or swiping the sheet away) tells the host, which forgets the list. Nothing in Hermes waits on a picker, so nothing is left hanging.
- If Hermes answers with words instead (e.g. "the agent is running, wait or /stop first"), those words show in the sheet with **Try Again**, not in the chat. No answer in 30 seconds: the sheet says so.
- A Model button list never replaces a `/model` card in the chat (or the other way round); a newer Model button list replaces an older one.
- After a host restart an open list can't be used any more; the sheet says the choice failed, and opening it again works.

## Protocol
Cards as in `protocol.md` §6, with kinds `model` and `choice`; see §8. The Model button: `model.picker`, also §8.

## App
- The Model button (and Chat Settings' Model row) opens the list straight away: "Getting <agent>'s models…" while Hermes answers, then the list. Hermes still decides everything.
- **Model card:** "Now: model · provider", then **Choose a Model…** and the same sheet (above). Hermes' labels (e.g. "Free") show on the models, and a note says when a provider has more models than Hermes lists.
- **Choice card:** the title (Markdown) and one button per option, the current one ticked.
- Pickers aren't "waiting on you" items: no orange label on the agents list.

## Tests
- **Plugin:**
  - the card's content;
  - switching;
  - Hermes' question: asked once, answered only by the tap for that model, dropped when put away or typing; a refusal; a slow answer; other requests answered while a switch waits; a second tap; other confirmations left alone;
  - the same against Hermes' own `/model` handler (`test_models_hermes.py`);
  - batch-only models left out; free and private (`:tee`) models' own hosts; routing made by hand; hosts that are gone;
  - unknown models refused;
  - replacement by a newer picker;
  - typing and turn end not closing it;
  - choices;
  - a failing callback;
  - the Model button: nothing saved or sent to other phones, switching both ways, cancelling, Hermes answering in words, no answer, not replacing `/model` cards.
- **App:**
  - decoding;
  - switching;
  - confirming;
  - choices;
  - the Model button: the list with nothing in the chat, cancelling, Hermes' reason when it won't open;
  - finding, sorting and grouping, the few shown first, the plain words, quick picks for calls, unsaved routing, a save that fails, which model answers calls (`ModelBrowserTests`).
- **Simulator** against the real plugin. **Real Hermes** on your machine.

## Prices, the full OpenRouter catalog, and hosts (owner's request, 2026-11-09)
- **Every model shows its price** (input · output per 1M tokens), context size, and badges for reasoning, reading images, and free.
  - OpenRouter prices come from OpenRouter.
  - Other providers' prices come from Hermes' own price table (models.dev, `agent.models_dev.get_model_info`). Unknown prices are left blank, not shown as free.
- **Browse all OpenRouter models:**
  - Hermes' own OpenRouter list is hand-picked (about 60).
  - The browser shows OpenRouter's whole catalog of models that can call tools (about 400; Hermes agents need tools, and Hermes hides tool-less models too).
  - By maker or sorted (cheapest, newest, largest context), with search and filters (free, reasoning, reads images).
  - Read from OpenRouter's public `/api/v1/models` by the plugin, cached an hour next to `lekora.db` (a stale copy is used if OpenRouter is unreachable).
  - Models OpenRouter runs only in batches (`:batch`, or an `endpoints` list without `/api/v1/chat/completions`) can't chat, so they're left out everywhere, also from an older saved list and from Hermes' picks.
  - Picking any of them switches through Hermes as usual (the plugin accepts OpenRouter models from that catalog, not only Hermes' picks).
- **A model's hosts** (Advanced…), from OpenRouter's public `/api/v1/models/<id>/endpoints`, cached ten minutes. A free (`:free`) or private (`:tee`) model is a model of its own with its own hosts, so it's asked for by its full id; endings that only choose among hosts (`:nitro`, `:floor`, `:exacto`, `:online`) are left off:
  - every company hosting it, cheapest (input + output) first, with prices, discount, uptime, context;
  - its setup (region, quantization, flex/priority tier) as small tags, so same-named hosts can be told apart.
  - OpenRouter's public data has no speed or latency figures, so none are shown.
- **Routing:** which hosts OpenRouter may use for that model, saved in Hermes' own setting `provider_routing.models."<id>"` in the agent's `config.yaml`. Hermes re-reads it on every request.

  | Choice | Saved as |
  |---|---|
  | Balanced (OpenRouter's default) | no entry |
  | Cheapest | `sort: price` |
  | Fastest | `sort: throughput` |
  | One host | `only: [tag]` |
  | Prefer these | `order: [tags…]` |
  | Only these | `only: [tags…]` |
  | + No training on my data (any of the above) | `data_collection: deny` |

  A setting written by hand that Lekora doesn't recognise shows as "Custom" and isn't changed unless you save something else. With "Custom", No Training on My Data changes only `data_collection` and keeps the rest.
  A host you chose that no longer runs the model stays in sight ("No longer runs this model"), to be taken out.
- **Backups (AGENTS.md rule 8, exception agreed 2026-11-09):**
  - Before any routing change, the agent's `config.yaml` is copied to `<Hermes>/lekora-backups/config/<agent>/`.
  - `config.yaml.original` (from before Lekora ever changed it) is kept forever, plus the ten newest dated copies.
  - Writing uses Hermes' own config writer (`hermes_cli.config.atomic_config_replace`, keeps comments). Only that model's entry changes.
  - The app asks before saving.
- **Training on your data:**
  - OpenRouter's public data doesn't say which hosts store or train on prompts (its website does), so the app can't flag them per host.
  - Instead, "No training on my data" saves `data_collection: deny`, and OpenRouter itself then only uses hosts that don't. Hermes already supports this key.
  - Each host shows where it's based (a flag, from OpenRouter's public `/api/v1/providers`, cached a day). The **…** on a host has its privacy policy and terms.
- **In the app (your second look, 2026-11-09):**
  - tapping a model asks **This Chat Only / Always Use for <agent> / Advanced… / Cancel** (button wording from your fourth look: the buttons themselves say this chat vs always ("This Chat Only" since 2026-12-24, as in Chat Settings), and name the agent so it's clearly that agent only). Advanced (OpenRouter models) opens the model's page. Its Use This Model button offers the same two choices.
    - These send Hermes' own `/model <id> --provider <slug> --session` or `--global` (your third look, 2026-11-09).
    - `--session` lasts until the chat ends: Hermes drops the choice on `/new` (New Chat) and when another conversation is opened (`/resume`), so "This Chat Only" is true. It survives a restart of Hermes.
    - `--global` makes Hermes save it as the agent's default model in its own config. That's Hermes writing at your request, like "Always allow".
    - Hermes' own question before switching, if any, is asked in the list (see Host above).
  - the page starts with a summary: name, maker, id, price and context tiles, what it can do, Use This Model;
  - search matches every word anywhere in a model's name, id or maker;
  - the host page's Save button stays at the bottom while you pick;
  - the sheet can't be swiped away with unsaved picks, and Back and Use This Model ask first;
  - switching between "Prefer" and "Only" starts the picks over.

## AIML API (owner's request, 2026-12-26)
A second "one key, many models" provider, with the same screens as OpenRouter. Only models an agent can use are offered: they call tools (agents need tools) and keep at least 64,000 tokens of a chat in mind (Hermes won't start an agent on less). The few "…-image" ids Hermes refuses to switch to are left out too.

- **Adding it:** on the Hermes machine run `hermes lekora aimlapi-key` and paste the key (it isn't shown). It saves the key for every agent through Hermes' own `.env` writer and says which agents got it. Then restart Hermes. After adding a new agent, run it again. An empty answer changes nothing.
- **In Hermes:** the plugin adds a provider called `aimlapi` (also `aiml-api`, `ai-ml-api`) unless Hermes or an add-on already has one: the model list (popular first), context lengths, prices for cost tracking, and reasoning effort (`low`, `medium`, `high`; higher settings are sent as `high`) for models that think.
- **Provider folder:** Hermes' own commands (`hermes chat`, which is also how it runs board tasks) look for a provider before plugins have loaded. So the key command also writes `plugins/model-providers/aimlapi/` for each agent. It is marked as written by Lekora, only loads Lekora's provider, and is safe to delete. A folder someone else made is left alone. Without it those commands say "Unknown provider 'aimlapi'".
- **What AIML refuses** (found 2026-12-28 in its test mode): a picture inside a tool's result, on every model, so a browser screenshot failed the reply over to the backup model. The provider moves such a picture into a message right after the results, with one line saying it is tool output and not from the user; the saved chat is unchanged. DeepSeek's models also refuse the `json_schema` reply form Hermes names chats with, so the provider tells Hermes to leave it out.\n- **Models:** AIML's public list (`/v1/models?include=capabilities,pricing,providers`; no key sent), cached an hour next to `lekora.db`, a stale copy if AIML can't be reached.
- **Who runs it:** AIML's first choice for the model, then its fallbacks, cheapest first. AIML publishes no uptime, region or policy links for them, and no list of the companies behind OpenTree.
- **Routing:** saved in Lekora's own section of the agent's `config.yaml`, `lekora.aimlapi_routing."<model id>"`, with the same backups as OpenRouter's. It applies from the next message.

  | Choice | Saved as | Sent to AIML |
  |---|---|---|
  | Automatic (AIML picks, and switches if one is down) | no entry | nothing |
  | One company (no fallback) | `provider: <key>` | `provider` |
  | OpenTree, cheapest or fastest | `+ sort: price` / `throughput` | `+ provider_options.sort` |
  | OpenTree, no training on my data | `+ data_collection: deny` | `+ provider_options.data_collection` |

  A model only OpenTree runs still offers OpenTree's two settings (saved as "one company: OpenTree"). AIML has no "prefer these" or "only these" across companies.
- **How it reaches AIML:** the provider adds it (every agent in the running Hermes), and an `llm_request` middleware covers a provider defined by someone else's add-on (agents with Lekora on). Requests to other providers are never touched.
- **Call Model:** AIML models are offered when the agent has a key. The saved slot also says `api_mode: chat_completions`: Hermes would otherwise send a GPT-5 model to OpenAI's Responses API, where the company choice doesn't apply. A `fallback_providers` entry for an AIML GPT-5 model, written by hand, needs the same line.
- **Costs** are estimates from AIML's list prices, using the company you chose (else AIML's first choice; a fallback AIML switched to isn't known).
- **Hermes setting worth knowing:** if an agent's `model.base_url` points somewhere other than AIML (a relay), Hermes trusts that server's model list instead.

## Known limits
- Until the plugin on the Hermes machine is updated (2026-12-24): a switch is only "asked", a free model's hosts say an update is needed, a private (`:tee`) model still shows the plain model's hosts, and calls can't use a "…Latest" model.
- The phone doesn't know the current model until the picker opens. Showing it in the chat header is a later polish (per-chat settings).
- OpenRouter's public data has no host speed or latency; "Fastest" still works (OpenRouter measures it).
