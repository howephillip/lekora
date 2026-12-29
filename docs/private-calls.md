# Private phone calls

A private chat's agent can call someone from your own number. You allow each call first.

## How it works
1. The agent can only **propose** a call. It has no way to dial.
2. A card shows the number, the number you call from, **word for word what the calling voice is told**, and what
   the call leaves behind. **Deny** and **Allow** look and sit as on ordinary approval cards. A card lasts 15
   minutes and works once; a Hermes restart drops it. A new card for the same number in the same chat replaces
   the one waiting, so a corrected call can't be allowed as it was. Invisible characters are removed, so the card
   reads exactly as the calling voice gets it.
   The phone shows one waiting card at a time (the rest follow, and it says how many), and **Allow** can only be
   tapped once the buttons have stayed still for 1 second, so a tap meant for something else can't dial.
   "What this leaves behind" includes that Fish Audio may train its models on what is said.
3. **Allow** places the call (`plugin/lekora/private_calls.py`). What was said is saved in the private chat,
   then the calling service's copy is deleted. A call can be stopped while it is on.
4. Lekora won't call a number more than twice in a day, or again once a person has answered.

If it can't call this way it says why. It never hands a call to an ordinary agent or their call scripts.

## Setting it up (per agent)
Fish Audio is the only calling service so far. Calls cost money on your Fish account. These steps come from
Fish's documentation; none has been tried with a real call yet.

**At Fish Audio**
1. Buy a phone number. **Don't attach it to the voice agent**: it only calls out. A number bought from Fish can
   call the US, Canada and Japan.
2. Make a voice agent used for nothing else, with `{{call_brief}}` in its instructions.
3. In its settings:
   - **Record audio**: off.
   - **Hang up call**: on. Lekora won't call without it: the call would run on to Fish's time limit (30 minutes
     unless changed).
   - **Voicemail detection**: on, set to hang up.
   - **Webhooks**: empty. No other tools, no call transfers, no model server of your own.
   - **Data retention**: at least 1 hour.
4. **Publish** the agent. Changes don't count until you publish again.
5. Make Lekora its own API key: type **Scoped**, with **agents read** and **agents write** only.
6. Give your agents **speech-only** keys (text to speech, and speech to text if they use it), and replace any
   **Classic** key they have, which can see everything. A speech-only key can't see calls, so you don't need a
   second account. It also switches off **Fish Live 3** voice calls for that agent, which need more access.

**In Lekora**, chat menu, **Private Calls…**: that API key, the voice agent ID, the phone number ID, and the
switch **My agents can't use this account**. Turn it on once step 6 is done (it means they can't see its calls).

- With the switch off, every card says your agents could find the call. If it is on but one of them has the very
  key you gave Lekora (checked each time, the way Hermes reads its secrets), or that can't be checked, it counts
  as off. Another key that can see calls, or one kept somewhere other than an agent's secrets, can't be spotted.
- The key is kept only in the encrypted private history, held in memory after the PIN is entered, and never
  shown again. After Hermes restarts, calls work once Private has been opened.
- Deleting an agent erases its line and key. If Private hasn't been opened since a restart, the encrypted copy
  goes when it next is, and is never used.

## What can't be hidden
The phone company, the person called and the calling service's billing know a call happened. Fish Audio's terms
let it use your content to train its models, and deleting the transcript afterwards doesn't change that.

## Wire messages
Envelope, answers and `error` as in `private-chats-wire.md`. All need an unlocked connection. `private.list`
has the capability `calls` when the plugin can do this.

| Request | `data` | `.result` `data` |
|---|---|---|
| `private.call.setup.get` | `{profile_id}` | `line` |
| `private.call.setup.save` | `{profile_id, api_key?, agent_id, phone_number_id, own_account: bool}` | `line`. No or empty `api_key` keeps the saved one |
| `private.call.setup.remove` | `{profile_id}` | `{profile_id}`. The key is erased |
| `private.call.list` | `{chat_id}` | `{chat_id, cards: [card], calls: [{card_id, chat_id, number}]}`: cards waiting, calls being made |
| `private.card.approve` | `{card_id}` | `{card_id, state: "placed"}`. May take up to 2 minutes |
| `private.card.decline` | `{card_id}` | `{card_id, state: "declined"}` |
| `private.call.stop` | `{card_id}` | `{card_id, stopped: bool}` |

**line:** `{profile_id, configured, has_key, agent_id, phone_number_id, own_account, available, reason}`. The key is
never sent. `reason` is "" when a call could be made now. `own_account` comes back false when an agent has that key,
whatever was saved.

**card:** `{type: "private_call_card", card_id, chat_id, profile_id, number, recipient, purpose,
details: [{label, value}], may_agree, brief, from_number, stays: [string], expires_at: seconds since 1970}`

| Push | `data` |
|---|---|
| `private.card` | `{card}`: a new card |
| `private.call.changed` | `{chat_id, card_id, state}`. A card that can't be allowed any more: `declined` (on a phone) or `replaced` (by a newer one). Otherwise `placed`, then `done` (the result is in the chat: read `private.history` again), `erased`; or `not_placed`, `unsure`, `lost`, `not_erased` |

| Error | When |
|---|---|
| `CALL_CANT` | no usable calling line; `reason` says what to change |
| `CALL_LIMIT` | that number was called enough |
| `CALL_EXPIRED`, `CALL_CHANGED` | the card can no longer be used; ask the agent again |
| `CALL_NOT_PLACED` | the service refused; nothing was dialled |
| `CALL_UNSURE` | no confirmation; it may be ringing |
| `CALL_UNAVAILABLE` | the service can't be reached, or didn't hang up when asked |
| `INVALID_REQUEST` | a missing or badly formed field |

## Not yet proven
Tests use a fake calling service. No real call has been placed, and nobody has confirmed it on a phone.
