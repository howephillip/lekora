# Private projects

Keep a whole project out of sight: the surprise you're planning, on a phone someone else picks up. Design and
messages: `private-chats-wire.md` (`protocol.md` §36).
(App Lock is a separate feature.)

## What it is
- A project is private only if it's **created** private. There is no Make Private or Stop Being Private.
- Its chats, files, jobs and calls exist only inside Private, behind a **private PIN** (6 digits, not the
  iPhone's code; Face ID never opens it) and a **phone key** your iPhones keep (below).
- Nothing private shows on Home, in lists or in search, locked or not. There is nothing to hide afterwards,
  because it never went where those look.
- You talk to your own agents, with their personality and memory. They can search and read the web.
- They can **make files and send them**: a document, a web page, a small app as one HTML file, code, a table.
- An ordinary chat can be **copied in** as a file. The original stays where it was.

## The Private page
- Projects look and work like ordinary ones: a card with its emoji (chosen when it's made, changed in Rename and
  Goal), name and one status line: "1 needs you" (a call waiting for your OK), else who is working ("Ted is working",
  "2 working"), else how many chats and files and when it was last used.
- Under the cards, **Now**: only the chats that are working or waiting for you, each saying which project it's in.
  Nothing there when all is quiet; every chat is inside its project.
- Back locks (there is no Lock button). **Change Private PIN** is in the "…" menu.

## Files the agent makes
- The same tools, by name, as in a normal chat (`private_files.py`): send a file, make, change and rewrite a
  document or app, read and list them, and the project's files. Every agent has them, whatever plugins it has.
- A made file is attached to the reply that made it and listed with the project's files, marked with the agent
  that made it. It is erased with its chat, or removed from the project's files.
- As in normal projects, files **you attach in a project's chats** are in the project's files too, and its agents
  can open them (they aren't sent to other chats unasked). They go when their chat is deleted.
- It is kept **only** in the encrypted store: never a plain file, Lekora's normal files or artifacts, Hermes'
  caches, logs or memory. No tool takes a path, so nothing on the computer can be read this way.
- Only **text**: nothing runs, so there are no PDFs, pictures or Office files. At most 50 MB a file and 10 files
  a reply.
- An agent changes only files agents of its name made in this private project; the earlier content isn't kept.
  Files you added are read-only to agents. A new agent with a deleted one's name can't change the old one's.
- A stopped or failed reply still shows what was already made. Private locking doesn't stop it. A job can make
  files too (on its report); while phones are locked it reads only what was there when Private was last open,
  up to 4 MB of text. Helpers have no file tools.
- **You can edit** a text file you added (`private.file.begin` with `replaces`): the same file, swapped whole or
  not at all. Agents read the new content from then on.

## Opening a file
- As in a normal chat where Lekora draws it itself, from memory: 3D models and STEP/IGES in the 3D viewer (without
  See It in Your Room, which writes a copy), code, text, tables, documents, drawings and web pages in a sealed page
  with no network; a Mermaid diagram as its text. A link in a document asks first. Nothing is shared or selected.
- Photos and PDFs too. Office files, video, audio, USDZ and other CAD files say they can't be shown yet: the
  iPhone would need a copy.

## What a private chat can't do
- The agent has no other tools there: no terminal or running code, the computer's files, memory writing, other
  agents, Board or Hermes cron. It can write an app, but can't run or try it.
- No slash commands except `/stop`.
- Jobs are Lekora's own (run now, or on a schedule). After Hermes restarts they wait until you open Private.
- A deleted agent's private chats stay, to read or delete. A new agent with the same name doesn't take them
  over: they can't be carried on, its scheduled jobs are removed and its waiting call cards dropped. (An agent
  deleted **and** made again outside Lekora, with Hermes' own commands, isn't noticed.)
- Calls: the agent can only propose one; nothing is dialled until you tap the card. You set up your calling
  account inside Private.
- Some memory services can't be read from a private chat; the app says so (`private.agent`).

## The PIN and the phone key
- It takes **both** to open Private. The phone key is made by the app and kept on your iPhones (through iCloud
  Keychain it reaches your other ones). It is sent with each PIN entry, used, and never stored on the computer,
  so a copy of the files can't be used to guess the PIN.
- **A new key waits on the one iPhone** that made it ("pending") until Hermes has taken it, and only then goes
  into iCloud Keychain. So a reply that never arrives, or two iPhones setting up at once, can't lose the real
  key or write over it.
- The app keeps it in a **Keychain group of its own** (`lekora.private-keys`, in `Lekora.entitlements`), apart
  from pairing details and everything else it saves, so it can stay readable if the app is renamed (under the
  same Apple developer team).
- **Lose the phone key and you lose what's private.** An iPhone without it is told so, and that isn't counted
  as a wrong PIN. Without another iPhone that has it, the only way on is to erase everything and start again.
- **Changing the PIN doesn't change the key your things are locked with**, and nothing is re-encrypted. Someone
  who already had a copy of the file, the old PIN and the phone key can still open everything, including what
  you add afterwards. Only erasing and starting again makes a new key.

## What it can't promise
- It is private **from Lekora's other screens, Hermes' own chats and logs, and someone holding the phone**. It
  is not private from someone who controls the Hermes computer.
- The **AI model provider** receives what you say, as with any chat, and so do the web search service and, for
  a call, the calling service and phone company. An agent's **memory service**, if it has one, receives what you
  ask so it can look things up; it isn't asked to keep any of it.
- **Forgot the PIN, or lost the phone key:** a phone just paired with a new code from the computer may choose
  a new PIN (30 minutes, once). That **erases everything private**; it can't be read without the old ones.
- A 6-digit PIN doesn't withstand someone who has both the store file and the phone key, or who watches the
  computer while you use Private, and tries every number.
- The files still show how much is kept, how big it is and when the files changed. They don't show which agent
  anything is about (records saved before this was so keep their old mark until deleted).
- "Restart when finished" counts private work (only on a phone that has Private open) but Hermes doesn't wait
  for it: a reply cut off says so, and a job cut off is reported.

## On the Hermes computer
- `<Hermes>/lekora-private/history.db`: everything private, encrypted (X25519 and AES-GCM). Lekora can add to it
  without the PIN; reading takes the PIN and the phone key. Outside the plugin folder and `lekora.db`, and never backed up or
  synced by Lekora.
- `lekora.db` keeps only the wrong-try count, the wait and the reset grant (`app_settings`, `_private`): never
  the PIN or anything made from it, and no time of when Private was opened.
- No Hermes settings are written.

| Part (`plugin/lekora/`) | Does |
|---|---|
| `private_history.py` | the encrypted store; **the only PIN check** |
| `private_pin.py` | counting wrong tries, waits, who may reset |
| `private_gateway.py` | every `private.*` request and push |
| `private_room.py`, `private_tools.py` | the sealed room an agent answers in |
| `private_files.py` | the file tools an agent has there |
| `private_memory.py` | reading the agent's memory without writing to it |
| `private_jobs.py` | background and scheduled jobs |
| `private_calls.py`, `private_actions.py` | call cards, calls and the calling setup |

The gateway hands every `private.*` message to `private_gateway.py` and nothing else sees it.

## When it isn't there
Before offering anything, the plugin checks the parts of Hermes the sealed room relies on, and checks again
before every reply. If Hermes changed (or is too old), Lekora works as before: a phone with nothing private
sees no Private at all; one with private projects can still read them, and is told replies are paused.

## Tests
`plugin/tests/test_private_*.py`. `test_private_wiring.py` is the connected plugin with a stand-in model;
`test_private_wiring_hermes.py`, `test_private_files_hermes.py`, `test_private_room*.py` use real Hermes in a throwaway home
(`LEKORA_TEST_ALONE=1`), with no network and nothing paid for.

## Photos (2026-12-30)
A photo added in Private leaves its details behind on the phone: where and when it was taken, and the camera. Only which way up it is goes along. The picture isn't changed, except a kind that can't be copied without its details, which is drawn anew as a JPEG. If they can't be removed, the photo isn't added. Videos and ordinary chats are not covered. Code: `PrivatePicked.withoutDetails`.
