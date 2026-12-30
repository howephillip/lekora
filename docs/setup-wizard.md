# Setup wizard

Owner's request (2026-12-30): more hand-holding. Say plainly that Tailscale works best. Let advanced users enter their own address. Check for an AI model before anyone reaches the app, and help set one up if there isn't one. Say what works without a key and what each key adds. All checks run in the wizard, so there are no surprises afterwards.

Replaces the one-page wizard. Same look (`LKPage`, soft cards, one main button at the bottom). One job per page. Back always works until pairing.

## Before pairing
A progress line on top: "Step 1 of 6". Words are short and plain; no page needs scrolling on a normal iPhone at the default text size, except lists.

1. **Welcome.** "Your Hermes agents, on your iPhone." What you need: a computer or server with Hermes on it, and about five minutes. Buttons: **Get Started**, **I Have a Code** (straight to Scan). Small link: "Don't have Hermes yet?" (https://hermes-agent.nousresearch.com/docs).
2. **Connection.** "How should this iPhone reach Hermes?" Three choices:
   - **Anywhere, with Tailscale** (Recommended): "Works at home and away. Free for personal use."
   - **Only on My Wi-Fi**: "Nothing to install. Stops working when you leave home."
   - **My Own Setup**: "For your own network, domain or tunnel."
3. **Tailscale** (first choice only). Two rows, each with a state:
   - "On the computer Hermes runs on": tailscale.com/download, with Copy Link and Share.
   - "On this iPhone": Get Tailscale (App Store) / Open Tailscale; ticks itself when the phone is on Tailscale (`LKRoute.phoneOnTailscale`, checked again when Lekora comes back to the front).
   - "Sign in to the same account on both." **Continue** always works; if the phone isn't on Tailscale yet it says "You can do this later. Until then Lekora works on your Wi-Fi."
   - **Wi-Fi** choice: no page; the Scan page says to be on the same Wi-Fi and to tap Allow when iPhone asks about local devices.
   - **My Own Setup**: a page with **Address** (name or IP) and **Port** (optional: "Leave empty to use the one in the code"). It must reach Hermes directly over TCP. The address is tried first, together with those in the code. The certificate check is the same as always. It's kept on the phone and stays in the list when Hermes sends its own addresses (`SavedHost.ownEndpoint`).
4. **Add Lekora to Hermes.** One command with Copy and Share ("Send it to that computer"): `SetupWords.installCommand`. "Already added? Just run: `hermes lekora pair`".
5. **Scan.** As today: scan, paste, type. Problems as today (`SetupWords.problem`).

## After pairing
Pairing is step 5; the last step has these pages. They come before the app opens and only right after pairing: a phone that was already paired never sees them (`SavedHost.setupDone`: nil or true = done; false is saved at pairing). A plugin without `hello.ack.setup` skips to Choose Your Agents.

6. **Checking.** Rows tick one by one: Connected (and how: Tailscale / Wi-Fi / your own address), Encrypted, Hermes version, Lekora on Hermes, Agents found, AI model. Then:
   - **A model is set up:** "I found Claude Sonnet from Anthropic." **Use This** sends one short test message; **Use Something Else**. Agents with different models are listed by model.
   - **None:** "Your agents need an AI model to think with. Pick a provider."
7. **Provider.** Popular first (Nous Research, OpenRouter, Anthropic, OpenAI, ChatGPT subscription, xAI; only those this Hermes lists), then All Providers with search: everything `hermes model` offers. Each shows how you connect: "API key", "Sign in", "On your computer". Ones already set up say "Ready". Ones Lekora can't do itself say "Set up in the terminal" and open a card with `hermes model` and Check Again.
8. **Key** (or **Sign In**, or **Address**).
   - Key: Get a Key (the provider's page), a hidden field, Paste. "Saved on your Hermes, not on this iPhone." The key is tried before it's saved; a refused key is not saved and says so. If the provider can't be asked, it is saved with "Couldn't check it".
   - Sign In: shows a code, **Copy Code and Open** opens the provider's page in Safari, and the page moves on by itself once it's done.
   - Address (Ollama, LM Studio or any OpenAI-style server without a key): e.g. `http://localhost:11434/v1`. "Localhost means the computer Hermes runs on."
9. **Model.** The provider's recommended one first, then the rest with search. **Use This Model** saves it and sends one short test message: "Your agent answered in 2.1 s", or why not in plain words with what to do.
10. **What You Can Do.** "Works now" (ticked: chats with files, photos, projects and scheduled jobs; voice memos, spoken replies and calls) and "Add later": each with what happens without it.
    - More voices (ElevenLabs, Fish Audio, OpenAI). Without: "Replies are spoken with a free voice. It takes a little longer to start."
    - Live voice calls (OpenAI, Fish Audio). Without: "Calls still work, a bit slower: you talk, it thinks, it answers."
    - Pictures (an image service). Without: "Agents can't make pictures. They can still look at yours."
    - **Add a Key** opens Keys' own editor for that service. **Continue** always works.
11. **Your name and agents** (`ChooseProfilesView`, unchanged; skipped as today with one agent). Then the app.

**Finish Without a Model:** a quiet button on Provider. It asks once: "Your agents can't reply until you add one. You can do it any time from a chat." An agent without a model then shows a card in its chat, **Set Up a Model**, that opens the same pages 7 to 9.

If the connection drops, the page stays, says so, and carries on when it's back. Closing the app in the middle resumes at Checking. Nothing already done is asked for again.

## On the Hermes side
`setup_check.py` (logic, tested without Hermes) and `hermes_setup.py` (Hermes glue, imports inside functions, works on 0.22 to 1.1).
- **Every agent is equal.** Choosing sets the model for every agent that has none; when all have one, for the agents that shared the changed model.
- **Reads** go through Hermes: `provider_catalog`, credential status, `provider_model_ids`, its recommended default.
- **Key check:** Hermes' own check of a key with the provider (the one its dashboard uses), where it has one. The key then goes through Keys (`keys.set`): same writer, same backup.
- **Sign-in:** Hermes' own device-code sign-ins (Nous, ChatGPT, xAI, MiniMax). Tokens go in Hermes' own store and are never sent to the phone. One sign-in, kept with Default, serves every agent. Signing in to Nous can make Hermes itself move Default from Nous' free welcome model to a recommended one, so Default's settings are backed up first.
- **Saving the model** changes only `model` in each agent's `config.yaml`, checked by Hermes' `switch_model` and written by Hermes' config writer, after a backup to `<Hermes>/lekora-backups/config/<agent>/` (the original kept forever plus the 10 newest).
- **Test:** one short message through Hermes' own model client with that agent's settings, no tools, no chat, nothing saved. 60 seconds at most, and no switch to another provider if it fails.
- **Never** a key, token or address with a password in a log, an error or a reply.

## Protocol
See `protocol.md` §38. `hello.ack.setup: true` when offered.
