# Permission pop-ups and question cards (Phase 2, feature 3)

When an agent wants to do something risky, Hermes stops and asks. When an agent needs you to choose, Hermes asks a question. Lekora shows both as cards in the chat, with buttons. Tap one and the agent carries on.

## How Hermes asks (verified in Hermes 0.22.5's code)
- **Approvals.** A risky terminal command, `execute_code`, SSH-config write, computer use, or a plugin rule makes Hermes pause the agent.
  - It calls the platform's `send_exec_approval(...)`, which renders an `ExecApprovalPrompt`: the (redacted) command, why it was flagged, and the allowed choices `once` / `session` / `always` / `deny`.
  - A platform that overrides `_send_exec_approval_prompt` gets this button hook; all others get a plain-text "reply `/approve` or `/deny`" message. Telegram, Discord and Slack use the hook.
  - The answer goes to `tools.approval.resolve_gateway_approval(session_key, choice, reason=…)`. Without a `request_id` it resolves the oldest waiting approval of that chat; with one, only that one.
  - Nobody answers within `approvals.timeout` (default 5 minutes): nothing runs. Hermes then edits the card (`edit_message`) into a "timed out" notice.
  - `always` adds the command's pattern to that agent's permanent allowlist in Hermes. That is Hermes' own setting, written by Hermes at the user's request; Lekora writes nothing.
- **Questions** (the `clarify` tool). Hermes calls `send_clarify(chat_id, question, choices, clarify_id, session_key, metadata)` once per question, with up to 4 choices, or none for an open question.
  - A button answer goes to `tools.clarify_gateway.resolve_gateway_clarify(clarify_id, text)`: the chosen option's text, a JSON list of texts for multi-select, or your own typed answer.
  - When a question ends without a button (timeout, reset, a typed reply), Hermes calls `retire_clarify_card(clarify_id, notice)`.
  - Typing an answer in the chat still works, through Hermes' own text matching.

- **Slash-command confirmations** (e.g. `/new`, `/reload-mcp`). Hermes calls `send_slash_confirm(chat_id, title, message, session_key, confirm_id, metadata)`. The answer runs through `tools.slash_confirm.resolve(session_key, confirm_id, "once"|"always"|"cancel")`, which returns the text to show (e.g. "New session started"). Hermes drops it after 5 minutes, or when the chat's next message arrives. `always` turns that confirmation off in Hermes' own config, written by Hermes.

## What you see
- **Approval card,** in the chat where the agent is working:
  - "Bruce wants to run a command" with the command in a code box, and why it was flagged.
  - **Allow** (primary, runs it once) and **Deny**.
  - **More** opens "Allow for this chat" (this command type, for the rest of this conversation) and "Always allow". Always allow first asks for confirmation, because it permanently adds the command to the agent's allowed list on your Hermes computer.
  - **Deny** lets you add an optional reason, which the agent sees.
  - A countdown ("4:32 left"). When it runs out: "Timed out — nothing ran".
  - After answering, the card shows the result ("Allowed once", "Allowed for this chat", "Always allowed", "Denied") and the buttons go away.
  - When Hermes' safety check itself advised against the command, the card says so and offers only Allow once / Deny (Hermes' rule).
- **Question card:**
  - The agent's question, with a button per option, plus **Other…** to type your own answer.
  - With several allowed, you tick options, then **Send**.
  - An open question has an answer field.
  - After answering, it shows your answer.
- **Confirmation card** (found on your first real test with `/new`):
  - "Confirm /new" and what it will do.
  - **Cancel** and **Approve**.
  - "…" for **Always approve**, which asks first.
  - Afterwards: "Approved" / "Cancelled", and Hermes' result as a small line ("New session started").
- **Elsewhere in the app:**
  - The agent's row on the home screen says **Needs your approval** (orange) or **Has a question**.
  - Cards count as unread, so they show in the dots and the back-button badge.
  - Nothing is lost if you're in another chat.
- **On every phone:** cards are saved in the chat on the Hermes computer, so they survive restarts and show on every paired phone. Answering on one phone updates the others.
- **A card that can't be answered any more** shows why instead of buttons:
  - it timed out,
  - it was answered by typing in the chat,
  - the agent's turn ended,
  - or the Hermes computer restarted.

### How the cards look (2026-12-24, in Home's look)
- Soft cards like the rest of the app: a symbol in a soft circle, then what it's about. A card that waits for you has a coloured outline (amber: something would run; teal: a question).
- **Approval and Confirm:** same choices, same order; the words say "Hermes instance" instead of "Hermes computer". Deny, Allow, Approve and "…" are still the system's buttons at the system's size: nothing that lets a command run got bigger or closer. The command always shows whole, however long, in its own box. "Hermes' safety check advised against this" now stands out in its own red box. If Hermes didn't say what it would run, the card says that instead of showing an empty box.
- **Questions and choices:** each answer is a full-width row, with a tick on what's chosen (VoiceOver says "selected").
- What went wrong shows with a warning sign, not as red text.

## Host (`lekora/prompts.py`, adapter)
- **Approvals:** the adapter overrides `_send_exec_approval_prompt`. `Prompts.ask_approval(chat_id, session_key, prompt)` saves the card as a chat event (role `approval`) and returns `card-<id>` as the message id. That is how Hermes' timeout edit reaches it.
- **Questions:** the adapter overrides `send_clarify` and `retire_clarify_card`. `Prompts.ask_question(...)` saves a card (role `question`) and remembers `clarify_id`.
- **An answer from the phone** (`prompt.respond`):
  - The host checks the card is still pending and was asked in this run of Hermes.
  - It resolves through Hermes' own functions, and updates the card (a new change number, so every phone gets it).
  - Hermes reporting nothing pending means the card is marked expired.
  - **An approval's answer only ever goes to the command on its card** (2026-12-24). Several can wait in one chat (parallel tools, subagents). Hermes doesn't give the platform the approval's `request_id`, so when a card is made the adapter finds it in `tools.approval.list_gateway_approvals(session_key)`: same (redacted) command and reason, and no card yet. The answer goes back with that id. If that approval is no longer waiting, its card is marked expired and no other is answered.
- **Closing cards:**
  - The timeout edit: the approval timed out.
  - `retire_clarify_card`: the question closed.
  - The turn ends (`on_processing_complete`): any card still pending in that chat is closed ("No longer needed").
  - A typed `/approve` or `/deny` in the chat: pending approvals are "Answered in chat".
  - Any other typed message: pending questions are "Answered in chat".
  - On startup: cards left pending from a previous run are marked expired, since Hermes forgot them.
- **Confirmations:** the adapter overrides `send_slash_confirm`. `Prompts.ask_confirm(...)` saves a card (role `confirm`) with the title and what it does: Hermes' prompt text without its "Choose:" list and "Text fallback" line. An answer runs `slash_confirm.resolve` (after checking Hermes still has that confirmation), and Hermes' result text is posted as a system line.
- **Labels:** the phone shows its own button labels. The host sends the choices Hermes allows.

## Protocol
See `protocol.md` §6.

## Tests
- **Plugin (pytest, fake Hermes resolvers):**
  - cards saved and broadcast, with the choices Hermes allows,
  - approve / deny (with reason) / session / always passed to the resolver,
  - multi-select and "Other" answers,
  - a resolver reporting nothing pending marks the card expired,
  - timeout edit, retire, turn end, typed `/approve`, typed reply,
  - startup expiry,
  - unknown card,
  - double answers,
  - two approvals waiting: the newer answered first, one denied and one allowed, one that ran out, and an older Hermes without ids,
  - other phones updated.
- **Real Hermes code (on this Mac, without touching its config):** the adapter is recognised as button-capable (`supports_exec_approval_buttons()`), and the prompt, resolve and clarify functions it calls exist with the expected signatures. `test_prompts_hermes.py`: two approvals wait in Hermes' own queue, and each card's answer reaches its own command.
- **App (`swift test`, fake host):**
  - cards decode and render state,
  - tapping sends `prompt.respond`,
  - updates from another phone,
  - countdown expiry,
  - the list row shows "Needs your approval",
  - cards survive the cache.
- **Simulator** against the real plugin. **Real Hermes pass** on your Hermes machine: ask an agent to run something risky (e.g. delete a temp folder).

## Known limits
- With an older Hermes, whose waiting approvals have no `request_id`, an answer goes to the oldest one waiting in the chat. Lekora then only lets you answer the oldest card; a newer one says "An older request is still waiting in this chat. Answer that one first. Nothing ran."
- Push notifications for approvals are out of scope (rule 10): open the app to answer.
