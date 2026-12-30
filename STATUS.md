# STATUS

_Last updated: 2026-12-30_

README rewritten in plain words (2026-12-29), with 29 dark-mode screenshots of the current app. They come from `tools/readme_demo.py`, a made-up household on top of `tools/demo_host.py`, so no real chats appear.

Health check (2026-12-22): plugin 502 tests pass; the app builds; your instance runs the latest plugin; real-Hermes tests pass there (20) on its updated Hermes (0.22.5 plus 13 local changes, mostly the Board, from 2026-12-21); scheduled jobs still reach your Lekora chats. App icon: two rounds of concepts (`docs/designs/icon/`, uncommitted) didn't land; parked at your call.

## Where this is
**Phase 1 (Foundation) is complete** (confirmed on your iPhone and Hermes machine 2026-11-08). Pair by QR or link over encrypted, certificate-pinned connections; chat; auto-reconnect; device management; iOS 26 design system; choosing, switching, creating and deleting your real Hermes agents. 152 plugin tests and 69 app tests passed at the end of Phase 1.

**Phase 2 (complete chat) is complete** (all seven features confirmed on your iPhone, 2026-11-10). **Phase 3 (files both ways) is complete** (confirmed on your iPhone 2026-11-11). **Phase 4 (voice) is complete** (confirmed on your iPhone 2026-11-15): voice notes, hearing replies (with direct streaming voice), hands-free calls, your name for agents, and the fixes from your list. **Phase 5 (artifacts) is complete** (confirmed 2026-11-15), with past chats, offline mode and the fixes from your notes. **Phase 6 (kanban and scheduler) is complete**: the Board (confirmed 2026-11-17) and Cron Jobs (confirmed 2026-11-18).

**Phase 7 (delegation and group chats) is complete** (your go-ahead 2026-11-21): delegation cards confirmed 2026-11-19; group chats tested by you (with @mentions, starting groups from a one-to-one chat, swipe to delete, group details). The limit you parked (only the default agent had Lekora's artifact and file tools) is fixed (below).

**Phase 8 (analytics, skills, MCP library, Tailscale polish, live calling) is built and confirmed on your phone (2026-12-04)**, apart from two checks: GPT-Live (needs an OpenAI API key on the instance) and live calling part 1 (calls with your agent's own voice: call model, thinking sound, pause and resume). **Now: fine-tuning** (round 1 below).

> **Handoff (2026-12-24):** `docs/HANDOFF.md` has what's next, what's waiting for your phone, your decisions, and every recipe. Everything is merged and pushed; nothing is half-built.
>
> **Handoff checked (2026-12-24, new session):** plugin 596 pass, app 306 pass; your instance is up and its plugin files match `main` exactly. Real-Hermes tests: 45 pass. The five approved exceptions that were missing from AGENTS.md (short replies; call model; skills switch; MCP servers; continuing chats) are now in it, at your OK.

**Weekly phone refresh (2026-12-25):** Lekora stops opening on your phone 7 days after it was signed. It's now signed again and installed by itself every Monday and Thursday at 8 PM (Claude's Scheduled list, "Refresh Lekora on my iPhone"; it runs `tools/refresh_phone.sh`, which builds what's on `main`). The Mac has to be awake with the Claude app open, and the iPhone near it. Twice a week, so one missed run doesn't lock you out. If it ever says there's no account while Xcode shows you signed in: quit Xcode, open it again, then sign out and back in (Xcode › Settings › Apple Accounts). That fixed it on 2026-12-27.

## Setting up from nothing (your request, 2026-12-30; specs: `docs/setup-wizard.md`, `docs/install.md`)
A new person can now go from an empty Hermes to a chat. **Waiting for your phone check.**

**On the Hermes computer: one line, about 20 seconds.** It adds Lekora, backs up the settings, turns it on, starts Hermes and shows the code. Before, that line could hang, and a new Hermes refused Lekora or asked about a false alarm.

**In the app: a step-by-step wizard.**
- How to connect: Tailscale (recommended, with links), only on your Wi-Fi, or your own address.
- After pairing it checks everything before the app opens: connection, versions, agents, and whether there's an AI model.
- No model: pick a provider (about 50), add a key or sign in, pick a model, and it sends one short test message.
- A model is there already: it says which one and asks you to confirm.
- Last page: what works now, and what each extra key would add.

**What it writes to Hermes:** only the agent's `model` setting, after a backup (AGENTS.md, rule 8). Keys go through Keys, sign-ins through Hermes' own sign-in.

**Lekora works with Hermes 1.1.2 and still with your 0.22.5.** What was broken on 1.1.2 is in `docs/fresh-install.md`.

**Also fixed:** results of scheduled jobs from agents other than Default on Hermes 1.x; the "home channel" notice in new chats; a Fish key saved in Keys works for live calls.

**Fixed earlier today, also waiting for your phone check:** Diane and Ted have the usual tools; Approvals shows what Hermes really does; photos in private chats don't carry their location; phones can connect to Hermes on a Mac.

**Not tried:** a real provider key, or finishing a real sign-in (Nous' does start and gives its code).

**To see it on your phone:** use Lekora Testing (below). Your real Lekora is already set up, so it opens as before.

**Lekora Testing (your request, 2026-12-30; spec: `docs/testing-app.md`):** a second app with an orange TESTING icon, to go through setup as a new user. It shares nothing with your real Lekora. Its clean Hermes is on this Mac: `tools/testing_hermes.sh` opens it, `tools/testing_hermes.sh new` wipes it. Scan the code from inside Lekora Testing; a tapped link opens the real Lekora. **Waiting for your phone check.**

**Next:** the simpler Settings (mockups made, waiting for your look).

**Feature list, not started:** temporary chats (your idea, 2026-12-30); choosing a voice from a list instead of pasting its ID.

## Waiting for your phone check: private projects (your request, 2026-12-28; spec: `docs/private.md`)
Your two rounds of feedback are fixed and tested here (2026-12-29).

**Changed after your second try:**
- A **voice memo** stays a voice note, with no transcript under it, and still plays after you leave. The recording is kept encrypted with the chat on your Hermes computer; agents get only the words. Memos sent before this stay as text.
- **3D files open** in Private like in normal chats, **STEP and IGES** too (see below).
- The private projects screen uses **normal project cards**, each with its own emoji, saying what's working or waiting for you. Under them, **Now** lists only chats that are working or need you. No lock icons or Lock button (Back locks); **Change Private PIN** is under **…**.
- **Swipe from the left edge** on any first page, Private's included, and the menu follows your thumb. Picking a page from Private locks it. In chats and project pages the same swipe is still Back.

**Changed after your first try:**
- Switch to another app and back: it asks for your private PIN, then puts you where you were.
- Project pages match normal ones: **Chats, Jobs and Files** are tabs with the same **Add** menu, including **New Text File**.
- Chats have the normal message box, voice memo, voice replies (speaker button) and call.
- Agents can **make and send files** there. You approved telling them so (`AGENTS.md`, rule 7).

**Different from normal chats:**
- Voice is the iPhone's own: no agent voice, Personality Voice or live voice, and you can't talk over a reply (tap **Skip**). A voice memo sends the agent only its words.
- Agents **can't run code**: they can write an app but not test it. They make text files only (no Word, PDF, Excel or pictures). No commands, the computer's files, other agents, Board or Hermes cron; no slash command except `/stop`.
- Pages and apps they make run with no internet. Diagrams and React components show as their code.
- Jobs are Lekora's own, and a project can't be changed between private and ordinary.

**How it works and what it protects:**
- **The way in:** in the side menu, **press and hold Projects** (about a second and a half), then tap **Private**. Nothing on screen says it's there.
- **The lock:** a 6-digit private PIN (not your iPhone's code; Face ID never opens it) plus a key your iPhones keep for you, through iCloud Keychain. It locks when you leave the app.
- **Protected from:** Lekora's other screens and search, Hermes' own chats and logs, and someone holding your phone. On your Hermes computer it is stored encrypted.
- **Not protected from:** anyone who controls your Hermes computer; the AI model company, the web search, and for calls the calling service and phone company (they receive what's said); your agents' memory service (it receives what you ask, to look things up); someone who has both the stored file and the phone key and tries every PIN. The files still show how much is kept and when it changed.
- **Know before you use it:** if no iPhone of yours has the key any more, what's private is gone. If you forget the PIN, pairing again with a new code lets you start over, which **erases everything private**. After Hermes restarts, private jobs wait until you open Private. Calls cost money on your Fish Audio account (`docs/private-calls.md`). Replies read aloud play even with the ringer on silent.
- **Known issue, not fixed:** on a Hermes that runs on a Mac, if Lekora starts listening again without Hermes itself restarting, phones are refused until Hermes is restarted fully.

**STEP and IGES files, everywhere** (your yes, 2026-12-29): a free reader (occt-import-js 0.0.23, LGPL) is inside the app. It runs on your phone with no internet, up to 30 MB, and not with the iPhone's Lockdown Mode on. Your private agents still can't convert files.

**Checked (2026-12-29):** plugin tests 2129 pass (129 skipped); app tests 1041 pass; Hermes' security check says safe; the private checks against your server's Hermes code pass (one failed only when run in a certain order, and passes alone). On this Mac's own Hermes, one end-to-end test can't run (its certificate check refuses the test connection), as before this update. In the simulator with a stand-in AI: the swipe menu on Home and Private, the new project card, and a STEP file opened with colors and size. The voice memo was not tried on screen.
**Not tried:** these fixes on a phone (the swipe, a memo in your voice, a large STEP file).

**To check on your phone, once installed:**
1. Record a voice memo in a private chat, leave the chat, come back: it's still a voice note with no transcript.
2. Open your STEP file in the private project.
3. Look at the private projects screen: do the cards tell you what you want at a glance?
4. Drag from the left edge on Home and on Private, then back again.

## Waiting for your phone check: voice replies are per chat (your report, 2026-12-28)
- **What was wrong:** turning voice on in one chat also made the agent's other chats answer out loud.
- **Now:** each chat has its own voice switch and plain/personality style. A new chat starts with voice off; the agent's main chat keeps what it had. The voice itself is still the agent's.
- **To check:** turn voice on in one chat, send a voice memo in another: the second answers in text.

## Done, confirmed on your phone 2026-12-28: several chats per agent (your request, 2026-12-28; spec: `docs/multiple-chats.md`)
- **Where it is:** your Hermes and your phone both have it (2026-12-28).
- **What it is:** each agent can have any number of chats, all live at once. One can work while you talk in another. **New Chat** is instant and stops nothing. A past chat you open again is its own live chat. Today's chat stays as the agent's main one.
- **Needs both updates:** the app on your phone and the plugin on your Hermes. With only one of them, it behaves as before.
- **Know this:** when you use a conversation in Lekora that Telegram or another app was also on, Lekora takes it over. That app starts a new chat with its next message; nothing is lost.
- **Also:** an older app sees only each agent's main chat. A new chat starts with your agent's own voice in calls; live voice works after its first message.
- **Checked:** plugin tests 1528 pass; app tests 903 pass; the real-Hermes checks pass on this Mac (throwaway home), except one older Board check (a due date on a task is refused by this Mac's older Hermes; your server's accepts it); Hermes' security check says safe. Agents that didn't write it tried to break it and what they found is fixed. Not tried yet: your own chats on your phone.
- **To check on your phone:** tap New Chat while an agent is working, and talk in the new one; go back and see the first one finish. Open an old chat from All Chats. Type something in a new chat, leave, and find it marked **Draft**. Send a photo in a second chat. Ask a second chat to do something that needs your approval. Start a call in a second chat.

**Your old "Hermes App" add-on (2026-12-28):** removed from your Hermes at your request and Hermes restarted. A copy is kept on the server under `lekora-backups/removed/`; say so to have it deleted for good.

## Done, confirmed on your phone 2026-12-27: your voice messages came back as text "in another app" (your report, 2026-12-26)
- **What was wrong:** when a chat gets long, Hermes shortens it and saves your recent messages again. Lekora took those copies for messages typed in another app and added them to the chat.
- **Now:** Lekora recognises a copy by the message it repeats. Only the plugin changed; it's on your Hermes.
- **Already in your chats:** you asked for the doubles to be removed (2026-12-27). 17 were taken out of Lauren's chat: 13 repeated voice messages and 4 of Hermes' own Board wake-up notes that had shown up the same way. A full copy of the chat store was saved first (`lekora-before-removing-copies-…` in Hermes' `lekora-backups`). Ted's 3 turned out to be the only copy of those messages, so they stayed.
- **You checked (2026-12-27):** the doubles are gone.

## Built, waiting for your phone check: the Vault (your request, 2026-12-27; spec: `docs/vault.md`)
- **What it is:** a locked screen in the side menu (Face ID or iPhone passcode) to add, show, copy, change and remove the logins your agents sign in with, and choose which agents can use each. It is Hermes' own vault; agents never see the passwords (they do see usernames).
- **Sign-in page check** (your request): type a plain address like google.com and Hermes finds where you actually sign in, in the background, every time you save. It changes the address only within the same site; anywhere else it asks you. Some sites block it (Reddit, X, PayPal, Apple tried) and keep what you typed.
- **Password card in chat:** when an agent needs a login it doesn't have, a secure card asks for it and saves it to the vault. You have 5 minutes. In a hands-free call, a full spoken sentence closes the card.
- **Where it is:** on your iPhone and Hermes (2026-12-27), the sign-in page check and password card included; already saved there, 15 logins for Lauren, 1 for Ashlyn. Hermes' security check had refused the first update (hidden characters written in one line of new code); fixed, and it passes.
- **Checked:** plugin tests 995 pass; app tests 783, each passing on a rerun when the Mac was busy; on your Hermes machine (throwaway home) 140, plus google.com, github.com, microsoft.com, amazon.com and linkedin.com found. Agents that didn't write it reviewed it and the problems they found are fixed. Not tried: a real agent signing in with the card, or any of this on your phone.
- **To check on your phone:** open Vault; show one password; add a login as just google.com and watch the address; ask an agent to sign in somewhere it has no login for.

## Done, confirmed on your phone 2026-12-28: backup models (your request, 2026-12-27; spec: `docs/backup-models.md`)
- **What it is:** tap an agent's name in a chat; under the model there's now **Backups**. Add, drag to reorder, swipe to remove, then ✓. "Same for all agents" gives every agent the same list.
- **Two safety choices:** a backup with its own server address or key isn't copied to other agents (it could send their key there); "Same for all agents" starts off when there are no backups yet.
- **Where it is:** on your iPhone and Hermes (2026-12-28).
- **Checked:** plugin tests 1020 pass; app tests 793 (one test updated and rerun); real-Hermes test on your machine in a throwaway home; reorder, remove, add and save tried in the simulator against a pretend Hermes. A second agent reviewed the Hermes side and the four problems it found are fixed.
- **You checked (2026-12-28):** you changed the list for all agents with no errors. On Hermes all seven now have the same one: DeepSeek V4.1 Flash (OpenRouter).

## Built, waiting for your phone check: your own files in projects (your request, 2026-12-28; spec: `docs/projects.md`)
- **What it is:** a project's Files tab has **Add**: Choose Files (your iPhone's Files picker, which reaches Google Drive, Dropbox and Box once their apps are installed and switched on in Files), Photo Library, Take Photo, New Text File. In a chat in the project, **+** › **From Project** attaches them.
- **Documents:** document cards made in any of the project's chats show in the Files tab, and every agent in the project can read them.
- **Your choice:** agents in the project are told the names of your files and the documents, so they look without being reminded.
- **On a weak signal:** uploads wait and resume, can be cancelled, and survive the app being closed; typed notes are kept.
- **Good to know:** a copy is taken (later changes in Drive don't follow); Google's own Docs and Sheets may need saving as PDF or Word first (not tried).
- **Your report (2026-12-28), the file picker opened on On My iPhone:** Apple gives no way to open it on the list of places. Instead, Choose Files now says "Google Drive, Dropbox" under it, and the first time a short note says how to get there. On your iPhone (2026-12-28).
- **To check on your phone:** add a file from Drive or Dropbox; make a text file; ask an agent about it; ask a second agent about the first one's document card; From Project in a chat.
- **Where it is:** on your iPhone and Hermes (2026-12-28). Plugin tests 1453 pass, app tests 864; real-Hermes tests pass on your machine for files and Keys (throwaway copy).

## Built, waiting for your phone check: Keys (your request, 2026-12-28; spec: `docs/keys.md`)
- **What it is:** **Keys** in the side menu, locked like the Vault (Face ID or iPhone passcode). Which of Hermes' keys are set; add, replace, remove, and your own. A saved key is never shown again, only its last 4 characters.
- **Your choices:** every agent gets a key unless you untick some; **Give to All Agents** shares one you typed in by hand; call your own key anything and the name and category are suggested for you.
- **Agents can use your own keys** from their command line, on any agent that has the key (Hermes alone would not allow this for your other agents). Nothing is written to settings. An agent that can use a key can also read it.
- **What it changes on Hermes** (your OK): that key in the agent's `.env`, and Hermes' own copies in `auth.json` and `config.yaml`, using Hermes' own writer, backed up first.
- **Good to know:** old and removed keys stay in those backups on your Hermes computer, so if one has leaked, cancel it at its provider. Keys that open a whole password manager are never listed or shared.
- **To check on your phone:** open Keys; add a made-up one (say `test thing`), ask two agents whether they can see it from their command line, then remove it.
- **Where it is:** on your iPhone and Hermes (2026-12-28). Plugin tests 1453 pass, app tests 864; real-Hermes tests pass on your machine for files and Keys (throwaway copy).

## Built, waiting for your phone check: Restart Hermes from the app (your request, 2026-12-28; spec: `docs/restart.md`)
- **What it is:** **Menu › Hermes Instances › your instance › Restart Hermes**, and asked once when you leave Keys if a change needs it. It shows what's running; **Restart Now**, or **Wait for Them**.
- **Good to know:** cut-off replies carry on afterwards; background helpers and commands are stopped; messages sent during the restart need sending again.
- **Checked:** tests with Hermes' own restart code (stubbed). No real restart has been made with it yet.
- **Where it is:** on your iPhone and Hermes (2026-12-28). Plugin tests 1453 pass, app tests 864; real-Hermes tests pass on your machine for files and Keys (throwaway copy).

## Built, waiting for your phone check: App Lock (your request, 2026-12-28; spec: `docs/app-lock.md`)
- **What it is:** **Menu › Settings › App Lock**. Lekora opens with your iPhone's Face ID or passcode, straight away or after 1 or 15 minutes away. The app switcher shows a plain card with a lock.
- **Good to know:** a call, and anything already playing, carries on behind the lock, as with the screen off. The lock screen then has End Call or Stop buttons that need no Face ID.
- **Checked:** app tests and on screen in the simulator against a pretend Hermes. "Use Passcode" can only be checked on a real iPhone. On your iPhone (2026-12-28).
- **To check on your phone:** turn it on; leave and come back; try Use Passcode; look at the app switcher.

## Built, waiting for your phone check: Projects (your request, 2026-12-27; drawing approved 2026-12-28; spec: `docs/projects.md`)
- **What it is:** press and hold a chat › **Add to Project**. Home then shows project cards; each project has its chats, tasks and files, a Needs You card, New Chat in This Project, and Send Project (Mail, Notes, Drive). For Notion or Google Sheets, ask an agent that has them connected.
- **Your choice:** agents are told the project's name and goal in any chat that's in a project (only for messages sent from Lekora, not from other apps).
- **Fixed (your report, 2026-12-28):** the side menu now has **Projects**, listing them all, with + to start an empty one. App only.
- **Where it is:** on your iPhone and Hermes (2026-12-28).
- **Checked:** plugin tests 1051 pass; app tests 806 pass; real-Hermes tests on your machine in a throwaway home; tapped through in the simulator against a pretend Hermes. Agents that didn't write it reviewed both halves and the nine problems they found are fixed.
- **To check on your phone:** add a chat to a new project; open it from Home; New Chat in This Project and ask "what project is this?"; Send Project to Notes.

## Asked for, not started (2026-12-27)
- **Dropped:** group voice. **GPT-Live is hidden** unless the instance has an OpenAI key (your OK, 2026-12-27).

## Built, partly checked on your phone: AIML API as a model provider (your ask, 2026-12-26; spec: `docs/model-picker.md`)
- **OpenRouter:** it can't take an AIML key, so AIML is added to Hermes directly, by Lekora's own plugin. AIML's own add-on couldn't load their full model list, would need installing once per agent, and ignored your choice of company.
- **Models:** only ones that can use tools and that an agent can run (298 when built). The same screens as OpenRouter: browse, search and filter, prices, a model's page, Who Runs It (Automatic or one company; OpenTree adds Cheapest, Fastest and No Training on My Data), and calls.
- **Your key:** saved for all seven agents (2026-12-26) with `hermes lekora aimlapi-key`; Hermes was restarted and the new app is on your phone. A new agent added later needs that command again. It also put a small AIML file, marked as Lekora's, into each agent's Hermes folder, which `hermes chat` and Board tasks need.
- **Saved choices** go in each agent's settings under Lekora's own section (`lekora.aimlapi_routing`), backed up first.
- **Checked with your key in AIML's free test mode:** every company choice for a model that has several (a made-up one is refused), OpenTree's Cheapest with No Training, the reasoning level, and tool calls; and every agent sees the 298 models. Test mode calls no real model, so a real reply and real tool use are still your check.
- **You tried it (2026-12-27):** a real AIML model worked, but it often fell back to the agent's backup models; why wasn't known then.
- **Fixed (2026-12-28), waiting for your check:** AIML refused a picture inside a tool's result on every model (a browser screenshot, say), so the reply switched to the backup model; DeepSeek also refused the form Hermes uses to name a chat. Both are on your Hermes, and AIML's test mode accepts the new requests. Seen in real use the same day: two browser screenshots reached an AIML model and the reply stayed on it. To check: on an AIML model, ask an agent to look at a web page and see that the reply doesn't switch models.
- **Still to check:** Model button › AIML API › All Models; open one; Use This Model; ask the agent to do something that needs a tool.
- **Not offered by AIML:** "prefer these" or "only these" lists of companies.

## Done, confirmed on your phone 2026-12-27: files open in Lekora, 3D models included (your report, 2026-12-25; spec: `docs/file-viewer.md`)
- **What was wrong:** the Board handed every file to the iPhone's own preview, and that can't show STL files. The 3D page you once saw in a chat was a web page your agent had written itself.
- **Now:** one viewer everywhere (Board, chats, past chats). Photos, PDFs, Office files, video and audio still open in the iPhone's preview, which does those well. 3D models (STL, 3MF, OBJ, PLY, GLB), code, notes, web pages, drawings (SVG) and CSV tables open in Lekora. A file nobody can show says what it is and what to ask your agent for. Never a blank screen.
- **3D models:** turn, zoom, move; see it from any side; See Inside cuts it open; Measure between two points; its real size, details, color, and See It in Your Room (AR).
- **Also:** the rows show a small picture of the model and what the file is, and ‹ 1 of 2 › goes to the task's other files.
- **You checked (2026-12-27):** the water bottle opens and looks fine. Not mentioned: AR. To try any time: open the water bottle on its Board task; turn and pinch it; See Inside; Measure; See It in Your Room (that one can't be tried without a phone).
- **Known limits:** STEP and IGES open since 2026-12-29; other CAD files can't be shown (ask for an STL or 3MF copy). Colors picked only inside Bambu Studio or OrcaSlicer show as gray.
- **On Hermes, with the next plugin update (not urgent):** very long file names in a chat keep their ending, so they open. The Board already did.
- **Checked:** by three reviewers and a tester who didn't write it (a small file that could use up the phone's memory was the worst find; fixed), and in the simulator with 17 kinds of files.
- **Phone builds are now optimized** (also the Monday and Thursday refresh), so big models open quickly.

## Built, waiting for your phone check: smooth calls, and the agent knows what you heard (your report, 2026-12-25; spec: `docs/voice.md` §3 and §4)
- **Why it was choppy:** the agent's voice was sent uncompressed. It needed 64 KB a second; your Hermes machine managed 47 that evening, with pauses of 1 to 2 seconds. The voice service wasn't the problem.
- **Now:** the voice is compressed (about 7 KB a second) and goes only to the phone in the call. If the connection still stalls, the pause falls between sentences.
- **Cutting in:** it stops there, and nothing more of that reply is made or sent. The agent is told exactly what you heard, and that you don't know the rest. That stays with the conversation, so it still holds many turns later. Before, it was told for one turn only.
- **Also:** after hanging up in the middle of a reply, the chat no longer starts reading that reply out from the beginning. After an incoming phone call or a change of headphones, the call hears you again by itself.
- **Checked:** all app and plugin tests, the real-Hermes tests, and two reviews by agents that hadn't written it (what they found is fixed). Your first call with it (2026-12-25, 8:37 PM): four replies, 58 seconds of talking, not one break and no silence in between; 3.4 to 5.2 seconds from your last word to the first sound (most of it the agent thinking). Not checked yet: cutting in on a real call.
- **You tried cutting in (2026-12-27):** Hermes' records show the agent was told, all three times, where you stopped hearing it. It talks on for about two words first, by design. Still open: Bluetooth headphones.
- **How it was to be checked:** cut in early on a longer answer and ask about something it hadn't said yet. And when it's handy: whether the call still hears you after connecting Bluetooth headphones.
- **Known limits:** if you send a picture in the same turn, or once Hermes shortens a long chat, the agent can lose the note about what you didn't hear.

## Built, waiting for your phone check: fast calls again after sending a photo (your report, 2026-12-25; specs: `docs/files.md`, `docs/voice.md`)
- **What was wrong:** your agent took 31 to 51 seconds to start answering on a call. Hermes sends a chat's newest photos to the AI again with every reply, and that chat had a full-size 7.8 MB photo in it. Hearing you (1 s) and making the voice (0.5 s) were fine.
- **Now:** agents get a small copy of each photo (that one: 180 KB), as Telegram does, in every chat and for every agent. Your chat keeps the original. The small copy also doesn't say where the photo was taken.
- **Checked:** plugin 691 tests pass, real-Hermes tests 49 pass, and that photo made small on the instance itself. Only the plugin changed; the app stays as it is. It's on your instance, and Hermes' copy of the big photo was moved to its backups folder, so that chat is quick again too. **Try:** call your agent in the same chat; the call itself hasn't been timed since the fix.

## Built, waiting for your phone check: nothing you send gets lost, and safer links (2026-12-24, second update; specs: `docs/message-delivery.md`, `docs/kanban.md`)
- **Messages, photos and voice notes** count as sent only once your Hermes instance has them. Until then they stay on the phone, also after quitting, and go out by themselves in order. If Lekora can't be sure one arrived, it says so, with Try Again and Delete. Nothing is sent twice by itself.
- **Approvals:** your answer goes to the command on the card you tapped, also with several waiting (also in the plugin).
- **The Board** asks before moving or archiving a task stops an agent at work; a cron job keeps its provider when its model isn't changed; your own save is no longer shown as someone else's change.
- **Smoother and cooler:** less work while a reply comes in or a voice note plays; faces rest when the app isn't in front. A call closed while it starts stays closed (it could mute voice notes, or keep a paid voice running).
- **Looks:** very large text and light mode tidied; a failed call has Call Again.
- **Pairing links ask first.** Tapping a pairing link asks before connecting and says where it leads. If it would take the place of an instance you already have, it says so by name. Scanning and pasting in Lekora work as before.
- **Links from agents:** only web, mail and phone links can be tapped in what an agent writes. Other links show as plain text.
- **Forget** now also deletes this phone's copies of that instance's photos, files, voice notes and artifact pictures. Your other instances' stay, and so does everything on the instance itself.
- **Artifacts stay on their own page.** Links still open in Safari, but a page can't swap itself for another website. A button that sends you elsewhere by script now does nothing.
- **Left as it is:** an artifact's small picture still loads the page's online parts when its card comes into sight, before you open it. Limiting that would leave online images and fonts out of the pictures.
- **Checked:** all app tests, plugin tests (684) and 49 tests against real Hermes on your instance; two agents read the lost messages fix for mistakes. **Not checked on a phone:** all of the above; losing the connection for real; calls that lose the connection.
- **Confirmed on your phone (2026-12-25):** a photo sent on its own and "What is this?" right after it reached the agent in that order, and both replies were about the photo. Two messages get two replies; a photo with its question in one message gets one.
- **Installed (2026-12-24):** on your iPhone at 22:30 (`eda3d3d`) and again about 22:40 with the line above (552 app tests pass). Your Hermes instance runs the plugin with the stress test's fixes (`59b8da4`, restarted 22:54 after a copy of the store and the old plugin). Lekora connected after 41 seconds, all agents offered, no new kinds of errors in the log.
- **Found by a stress test (370 rounds of cut connections and restarts: nothing lost, doubled or misdelivered), fixed in the plugin:** a phone that lost its network while photos loaded could freeze every chat; a text sent right after a photo or voice note reached the agent first; two voice notes in a row could get each other's words.
- **Known:** if Hermes is killed or the power fails just after a message is saved, the agent may not get it (6 of 5,334 in the stress test, never at a normal restart). Chosen photos and an unsent recording are kept only while the app runs. If the agent is deleted from another phone, messages waiting for it stay hidden here.
- **Added in the last install of the evening:** a text stays above the photo you sent after it while the photo uploads; after a time offline, messages not delivered are shown below the ones you missed, not far above them; reconnecting during a call pauses between tries, and gives up on a try nobody answers.

## Built, waiting for your phone check: the new look on every screen (your request, 2026-12-24; list: `docs/look-rollout.md`)
- **New look:** the side menu, Hermes Instances, Artifacts, Choose a Model, group chats, Manage Agents, calls, setup and pairing, Reconnecting, approval cards and the small pop-ups. With the parts below, every screen now matches Home.
- **Calls:** the agent's face reacts, the state is in big words, Mute and End are large. Approvals and questions can be answered during the call.
- **Safer approvals:** if two approvals wait at once, a call shows the one your answer goes to. Before this was fixed (never on your phone), the call screen could have shown one command and allowed another. In chats, the plugin fix above does the same.
- **Fixed along the way:** a chat opened from search for an agent that's off on this phone could write to another agent; tasks, comments and cron jobs added twice after a lost connection; your edits saved over someone's newer ones (it asks now); an open group closing on a reconnect; muting during "Connecting…" with Fish Live 3 not holding; the pairing code written to the phone's log.
- **Checked:** app tests, plugin tests, and 45 tests against real Hermes on your instance; nine agents read the changes for mistakes. The side menu and instances were tried on screen in the simulator, and the other new pages were looked at in pictures. **Not checked:** pop-ups on screen, real sound, the camera, VoiceOver by ear.

## Built, waiting for your phone check: Chat Settings, the chat's top bar, All Chats, Tools and voice (your request, 2026-12-24; specs: `docs/chat-settings.md`, `docs/chat-screen.md`, `docs/chats.md`, `docs/agent-tools.md`, `docs/voice.md`)
- **Top of the chat:** Call, voice replies (one tap) and "…" side by side. "…" has the model, Voice Style, New Chat, All Chats and Chat Settings. Tapping the agent opens Chat Settings.
- **Chat Settings:** four big buttons, the model with how full the chat is and what it cost, short rows, fixes at the end. The voice settings used less often are under More Voice Options.
- **All Chats:** cards by day, search, and the order always in sight. Continue Here is the big button on a past chat, and goes straight into it.
- **Tools:** plain words, grouped, with Undo.
- **New Chat** is one tap everywhere, but asks when the agent is working or waiting for your answer: Hermes would stop the work at once without asking. Before this, New Chat from Home could do that.
- **Also fixed:** tapping the voice button right after opening a chat could wipe that agent's voice settings; voice turned off could come back during the same reply; the old chat's voice talked on after New Chat; a voice service address without "http://" sent your key to OpenAI; Undo asked twice; VoiceOver now reads the short messages at the bottom.
- **One name per thing, and small annoyances:** "All Chats" everywhere; "Hermes instance" in setup and connection messages; Reasoning and Fast Mode say what they do, also in tasks. Artifacts, files and voice notes open in old chats. Done is always top right; Add Task, Save and Make Board stay at the bottom, in reach. "Delete…" wherever a question follows. Not tried on screen.
- **Easier with VoiceOver, Voice Control, large text and Reduce Motion:** in a call, VoiceOver goes to an approval or question when it appears, and says when the call is reconnecting or failed and when that's over; it says why an answer didn't go through; Undo stays 20 seconds and it says where; small voice buttons are easier to hit and look the same. Not tried by ear.
- **Checked (before the two lines above):** app tests 400 pass; three agents looked for mistakes; on screen against a stand-in Hermes: the top bar, New Chat while working (both answers), Chat Settings, Continue Here from there. Not checked: your real instance, real sound, VoiceOver by ear.
- **App only:** no Hermes update needed. **Being fixed next:** some older chats can be missing when scrolling far down All Chats (search finds them); the full fix is in the plugin and needs an update at your OK.

## Cron Jobs, Skills, MCP and Analytics, rebuilt: you said they look good (2026-12-24; specs: `docs/scheduler.md`, `docs/skills.md`, `docs/mcp.md`, `docs/analytics.md`)
- **Cron Jobs:** what needs a look comes first, then what's coming up by day with the time large, then paused and finished. Each job has a page with its next run, what the agent is asked, and its history. New Cron Job starts with "Describe It". Pause has Undo; swiping still gives Run Now and Delete.
- **Skills:** search and tap an agent to see theirs; each skill says in plain words what it's for, who has it and what the safety check found. Add, turn off or remove it for one agent or everyone. Remove moved from a swipe to the "…" menu.
- **MCP:** Needs You, Ready to Use, Off. Adding starts with three clear choices (Hermes Catalog, Public Registry, Add Your Own). Remove is in the "…" menu.
- **Analytics:** what you spent, large, with a sentence about it; a chart you tap or drag to read a day; who, where and which model it went on; provider limits as meters.
- **Also fixed:** a monthly cron job on the 29th to 31st moved itself to the 28th when edited; a one-time job changed to a repeating one stopped after one run; finished jobs looked paused. And the flaws the two agents found on other screens (call, approval cards, Reconnecting, Chat Settings, All Chats at large text).
- **Checked:** app tests 380 pass; on screen in the simulator against a stand-in Hermes, in dark mode: all four pages, swiping, deleting (asks first), Pause and Undo, reading the chart. Not checked: the phone against your real instance, a real MCP sign-in, VoiceOver, "Describe It" against a real model.
- **Known:** a cron job's model is typed by name; "9:00" in a schedule is the instance's clock, while "next run" is your phone's; unusual schedules show as written.
- **App only:** no Hermes update needed.
- **Next:** the same look on the remaining screens: `docs/look-rollout.md`.

## Done, confirmed on your phone 2026-12-27: the Board, rebuilt (your request, 2026-12-24; spec: `docs/kanban.md`)
- **At a glance:** four numbers at the top (Needs You, Working, Up Next, Done Today), your agents' faces with how much each has, then cards in Home's look. A blocked card says what the agent needs, with an **Answer** button right on it; answering lets the task go on.
- **Search** finds any task, finished ones too, by title, description, result or comment.
- **Everything Hermes' board does:** due dates, importance, files, steps, a model and thinking level per task, skills, time limits, "keep going until it's done", worker log, history, several boards (make, edit, archive), archived tasks, many tasks at once, columns with drag and drop, Undo. Writing up, splitting and sizing a task use a little AI and run only when tapped.
- **Deleting** always asks, and a copy of the task is kept on the instance first.
- **Also fixed:** the top row of pages opened from the menu didn't react to taps when Home was at its top; swiping a Cron Job all the way deleted it without asking (it asks now).
- **After your first look (2026-12-24):** "Add Files" hung out of its card (it was measured on one line and placed on two; now a test keeps those the same). Two agents then read every screen for the same kind of flaw. Fixed on the Board: a crash when removing a file while a new task was sending, files now go up one at a time and say when they're being fetched, big numbers and buttons no longer break or get cut off at larger text, unavailable buttons look unavailable, small buttons are easier to hit, and the keyboard no longer covers files you just chose. The flaws on other screens are fixed too (above).
- **Left out:** Hermes' settings for automatic work (they'd write to Hermes' config: needs your OK, rule 8), board export/import, workspace folders.
- **Checked:** plugin 607 pass, app 328 pass, real Hermes on your instance 53 pass; on screen in the simulator against a stand-in Hermes (light, dark, very large text): list, search, columns and dragging, answering, choosing several, a new task, the task page. Since then also tried: adding photos to a task and to a new task. Not tried on screen: the AI helpers, making a board (covered by tests only; the AI helpers were never run against a real model).
- **Installed** on your iPhone, and your Hermes instance runs the matching plugin (updated and restarted 2026-12-24 15:40, after a copy of the store). Lekora connected again with no errors of its own. Not yet seen: the new Board on the phone against the real instance.
- **Seen in Hermes' log, not looked into:** after every restart since at least 2026-12-22, Hermes' "Local" connection drops a message about 15 seconds in. Where it comes from isn't known.
- **Next:** the same look on every other screen, one at a time: `docs/look-rollout.md`.

## Built, waiting for your phone check: a quicker New Chat (your request, 2026-12-24)
- **Easy to read:** the New Chat button now shows a list, one wide row per agent with a large name, most recent on top. Under each name: what the agent is for, or your last chat with it.
- **One tap:** picking an agent opens the fresh chat straight away. Hermes' "/new" approval card no longer comes up after it, except while that agent is working (a new chat would cut its work off).
- **Checked:** app tests 309 pass; on screen in the simulator in dark, light and very large text. App only: no Hermes update needed.
- **Known:** a few older app tests can fail when the Mac is busy and running slowly; they passed three out of three on both the old and new version afterwards.

## Built, waiting for your phone check: Continue Here keeps the conversation (your report, 2026-12-24)
- **What was wrong:** after Continue Here, a desktop chat showed only "Resumed session". Hermes hands a continued chat over to Lekora, and Lekora then showed only what it had saved itself. Nothing was lost.
- **Fixed:** the earlier messages show above it, marked "on Desktop". Chats you already continued get theirs back too.
- **No question any more:** Continue Here goes straight in.
- **Why the check missed it:** the stand-in Hermes didn't hand chats over as the real one does. It does now, and a test runs against real Hermes.
- **Checked:** plugin 598 pass, app 307 pass, real Hermes on your instance 46 pass; the same steps on screen in the simulator.

## Built, waiting for your phone check: fixes from a full check in the simulator (2026-12-24)
- **Checked against a stand-in Hermes, all working:** Home, agent pages, search, compose, rename, delete, sorting, reading other apps' chats, Continue Here, desktop turns arriving, the left-edge swipe, the model button, the call icon, Status Updates.
- **Fixed:** Home froze with many saved instances (about 17; the work doubled with each one); the keyboard came back up after returning from a search; search results showed the same words twice; saving an empty chat name did nothing and didn't say why; some Desktop chats had a blank icon; "on Another app" now reads "in another app"; VoiceOver's unread count left out other instances; setup's wording pointed at the old Agents screen.
- **Your instance** runs the plugin half too (updated and restarted 2026-12-24 14:02 CST, Lekora's store backed up first).
- **Home shows up to four chats per agent;** the rest are on the agent's page and in All Chats.

## Built, waiting for your phone check: Home redesign, brand colours, rename, polish (your asks, 2026-12-24; specs: `docs/home-feed.md`, `docs/continuity.md`)
- **Home is the Feed you picked:** search at the top, your agents as circles (a ring only when something's new or they're working; it turns slowly while they work), then every agent's chats as soft cards, newest first, by Today / Yesterday / This Week / Earlier. A floating compose button starts a new chat with whichever agent you pick.
- **Agent page:** tap a circle and it zooms into that agent's page: big bot, **Continue** and **New Chat**, search of just their chats, their chats by day, All Chats.
- **What Continue opens:** that chat's card carries a small "Current" tag in the agent's colour, on Home and on the agent page.
- **Brand colours from the icon:** teal is the main colour, apricot the warm accent; dark mode has a subtle ink-navy cast. The bots now come in eight colours of the same tone (teal, apricot, ocean, sage, terracotta, sand, dusk plum, slate sky): no hot pink.
- **Rename any chat** (any app, any agent): swipe right in All Chats (pencil), … › Rename when reading one, or press and hold a card on Home or an agent page. Uses Hermes' own title setter (as its `/title` does), so the desktop app shows the new name too, and every phone updates.
- **Polish:** zooms into agent pages and chats from other apps, cards that press in and slide in, messages that rise in, a springier side menu, haptics on send / new chat / delete / Continue, rolling numbers. All of it calms down with Reduce Motion.
- **Checked:** plugin 596 pass, app 306 pass; real Hermes on your instance 10 pass (rename lands as your title, Hermes' auto-titles can't overwrite it, duplicate/too-long names refused). Simulator, dark and light and large text.

## Built, waiting for your phone check: chats everywhere, round 2 (your feedback, 2026-12-23)
- **Ted's missing desktop replies:** they came before the new plugin first looked at that chat, and it only watched from then on. Now a first look catches up on the whole conversation (skipping Lekora's own turns and anything already shown), so Ted's 8:52–8:57 PM replies arrive. Board pings handed to the agent show as notice lines.
- **Delete any chat** (any app, any agent): swipe left in All Chats, … › Delete when reading one, or press and hold a recent chat on Home. Always asked first. Uses Hermes' own delete (as its dashboard does), so it's gone from the desktop app too; it refuses while the agent is still replying. A copy is kept on the instance in `lekora-backups/chats/` in case of a mistake. Deleting the chat Lekora is on starts a fresh one first.
- **Show Automated is gone;** All Chats' menu now sorts: Newest, Most Messages, Highest Cost (cost shown in that sort).
- **App icon:** your bird (`Downloads/Lekora_iOS_AppIcon_Package`), with dark and tinted versions for iOS; also on the setup screen and the side menu.
- **Checked:** plugin 588 pass, app 296 pass; real Hermes on your instance 8 pass (its delete removes a chat and its messages, refuses one mid-reply; sorts). Icon checked on a simulator home screen.
- **Next:** Home's look (you: "too corporate, too spreadsheet"): mockups first.

## Built, waiting for your phone check: chats everywhere (your ask, 2026-12-23; spec: `docs/continuity.md`)
- **Home, redesigned around chats:** a search field at the top searches every agent's chats at once (titles and messages, through Hermes' own search). Under each agent: its recent chats from every app, each tagged where it happened (Desktop, Terminal, Telegram, …), and **All Chats ›**.
- **All Chats** (also Chat Settings › Past Chats): Today / Yesterday / This Week / Earlier, its own search, and **Show Automated** for cron jobs, Board work and helpers (hidden by default; Default alone has ~7,300 cron runs).
- **Read any chat** from another app straight away; it refreshes while open. **Continue Here** moves it to your phone with Hermes' own `/resume`; the agent keeps the whole conversation.
- **Parity:** when a Lekora chat's conversation gets turns on the desktop (your report: you continued a phone chat on the desktop and its replies never reached the phone), they now appear in the Lekora chat within a few seconds, marked "on Desktop" (or "in another app" when Hermes doesn't say which; it doesn't for chats that began in Lekora).
- **Your choice (rule 8 exception, 2026-12-23):** the first time you continue a chat from another app, Lekora asks, then adds its one user (`lekora-owner`) to Hermes' admin list for Lekora (`platforms.lekora.extra.allow_admin_from` and `group_allow_admin_from` in Default's config.yaml), through Hermes' config writer, backed up first (original + 10 newest). No restart needed. The line for AGENTS.md is in my message.
- **Also:** swiping in from the left edge on any top-level page (Home, Board, Cron Jobs, Analytics, Skills, MCP) opens the menu; inside a chat it stays Back.
- **Checked:** plugin 577 pass (18 new), app 287 pass (10 new); real Hermes on your instance 6 new tests pass (its session store read without changing it; its own permission check reads the setting as admin; its own `/resume` check refuses a desktop chat before Allow and allows it after). On your real data (read-only): overview 0.2 s (1.2 s the first time), search 0.2 s. Simulator, against the stand-in Hermes, two rounds: search, All Chats, Show Automated, reading, Allow, Continue Here (desktop turns in order), live desktop turns, edge swipe, dark mode. Fixed from those rounds: desktop turns arrived in reverse order; clipped message counts; raw `**` in snippets; preview shown twice; search moved to the top; plainer wording.
- **Not yet checked live:** a real Continue Here and real desktop turns arriving, on your phone.

## Built, waiting for your phone check: fine-tuning, round 1 (your asks, 2026-12-22)
- **Short replies** (spec: `docs/reply-length.md`): agents now answer first, in a few sentences, with no recaps or step-by-step accounts. They go long only when your latest message asks for detail, then back to short. Spoken replies keep to about 20 seconds. It uses Hermes' own way for a messaging app to describe itself to agents (as Telegram and iMessage do); nothing is added to your messages. Open chats pick it up when Hermes starts their instructions afresh (a new chat, `/new`, or after compression).
- **Status Updates: Minimal** (spec: `docs/status-updates.md`): a new setting in Chat Settings (and group settings), **Minimal** by default. It hides Board pings ("✔ @ashlyn Kanban … done"), "Hindsight — recalled N memories", interrupt/steer/queued lines, background-task-finished lines, restart lines and stray "📄 Reading…" lines. It still shows failures (a cron job failing, a background task failing) and Board tasks that need your decision. Nothing is deleted: **All** shows them again. Your older chats tidy up too: on first start the plugin tags the ~1,050 such lines already saved (about 170 Board pings among them).
- **Model button:** the chip button (top right) and Chat Settings › Model open the model list straight away. No "/model" line and no card in the chat; Hermes still makes the switch and adds its one-line confirmation.
- **Call button:** the headphones are now a phone.
- **Checked:** plugin 559 pass (57 new), app 277 pass (9 new); against real Hermes on your instance 21 pass (Hermes puts Lekora's hint in the agent's instructions); the notice matcher against Hermes' real message catalogue, and read-only over your saved chats (no agent words caught); in the simulator: the model list opening directly, the phone icon, Minimal and All.
- **Closed (you, 2026-12-24):** "⚠️ Couldn't deliver the audio attachment." in your history is old; no action.
- **To do on the instance:** `hermes plugins update lekora`, then restart Hermes.

## Done, confirmed on your phone 2026-12-04 (Fish Live 3; GPT-Live not tried yet, it needs an OpenAI key): live calling, part 2 (GPT-Live and Fish Live 3; spec: `docs/live-calls.md`)
- **Where:** the call screen's **Engine** menu: Your agent / GPT-Live / Fish Live 3. Kept per agent until changed; switch mid-call.
- **How they work:** a real-time voice talks with you instantly and asks your agent for anything real. Its turn shows in the chat as usual.
- **GPT-Live:** your sound goes through your Hermes instance, which holds the OpenAI key. Needs an OpenAI API key on the instance (`OPENAI_API_KEY` in the agent's `.env`); about $0.05/min plus the agent's usage.
- **Fish Live 3:** uses your existing Fish key. On first use, Lekora creates a Fish agent named "Lekora" in your Fish account. $0.035/min this year, then $0.07. Answers that take over 2 minutes come back in the chat. English only.
- **New app part:** LiveKit's iPhone package (for Fish).
- **Checked:** plugin 502 pass, app 268 pass. On your instance: GPT-Live is greyed out with a plain reason until a key is added; with a fake key the call is built right and OpenAI's live server answers (refusing the fake key); your Fish key reaches Fish's agent service (read only).
- **Not yet heard on a real call:** add an OpenAI key for GPT-Live; for Fish, just pick it.

## Built, waiting for your phone check: live calling, part 1 (polished calls; Phase 8, feature 5; spec: `docs/voice.md` §3)
- **Speed:** the call screen has **Call model**, a faster model your agent answers calls with (typed chats keep the main one). It's Hermes' own voice-chat setting; only that setting changes, after a backup. Your logs showed the wait is the agent's first words (4.5–13 s), not the voice (0.5 s).
- **No dead air:** a soft sound while the agent works, and its live status ("Searching the web…") on the call screen.
- **Short replies:** one to three sentences, the headline first, then an offer to go on.
- **Pauses, then goes on:** talking over the agent pauses it. If that wasn't you (a noise, its own echo, "mm-hm"), it picks up where it was.
- **Words meant for it:** "wait", "stop", "hold on" pause it at once. Otherwise it takes two real words. "Yeah", "okay", "mm-hm" never interrupt.
- **What you heard:** when you cut in, the agent is told exactly what of its reply you heard, and that you missed the rest.
- **Rule 8 exception you chose (2026-11-22):** the call model writes only `auxiliary.voice_chat`. The line for AGENTS.md is in my message.
- **Checked:** plugin 496 pass, app 266 pass (including real audio: what was heard is tracked, and a pause holds the rest). On a copy of Bruce's settings on your instance, Hermes reads the call model and would route call turns to it.
- **Part 2, live voice engines:** built, see the next section.

## Done, confirmed on your phone 2026-11-22: Tailscale polish (Phase 8, feature 4; with Tailscale off, the app took you to Tailscale to turn it back on; spec: `docs/tailscale.md`)
- **Addresses stay current:** every connection, the instance sends its current addresses; the phone saves them. Turning Tailscale on later or a new home IP needs no re-pairing.
- **Can't-connect help:** when the app can't reach the instance, it checks whether this phone is on Tailscale. If not, it shows **Turn On Tailscale**, which opens the Tailscale app (or the App Store). If the instance has no Tailscale address, it explains how to add it.
- **Route in use:** Hermes Instances shows "Connected through Home network / Tailscale" and every address the phone knows, with the one in use ticked.
- **Setup:** if pairing can't reach the instance, a short guide (same Wi-Fi, or Tailscale on both). `hermes lekora pair` says how to add Tailscale when the machine isn't on it.
- **Checked:** plugin 493 pass (3 new), app 262 pass (2 new). The Tailscale check spotted this Mac's Tailscale address through the simulator. Your instance's address lookup returns its home and Tailscale addresses. I also made a flaky prompt-card test reliable (its card expired after 1 second).
- **To check (after updating the plugin and app):** open Hermes Instances to see the route; turn Tailscale off on your phone while away from home and check the "Turn On Tailscale" help.

## Done, confirmed on your phone 2026-11-22: connecting on slow Wi-Fi (your report; `docs/auto-reconnect.md`)
- **What was wrong:** on the Delta flight your phone could reach the instance through Tailscale, but slowly: about a second per round trip (checked from the instance). Opening the encrypted connection takes about four round trips, and the app gave up after 3 seconds, so it never connected.
- **Fix:** each route now gets 15 seconds. All routes are still tried at once, so home and office connections are as fast as before.
- **Checked:** a new test relays the connection through an artificially slow link; the old limit failed and the new one connects. App 260 pass.
- **To check:** on your next slow Wi-Fi, open the app and give it up to about 15 seconds.

## Done, confirmed on your phone 2026-11-22: MCP servers (Phase 8, feature 3; spec: `docs/mcp.md`)
- **Where (your choice, 2026-11-22):** left menu › **MCP Servers**, one page for all agents. Each server appears once with the agents that have it (faded where it's off), grouped as Hermes Catalog / Public Registry / Added by You, with **Sign in needed** where an agent still has to sign in.
- **A server's page:**
  - each agent with on/off;
  - **Add** to agents that don't have it (its keys and sign-in are shared on your Hermes instance, never through the phone);
  - swipe to **Remove** (confirmed);
  - **Sign In** per agent;
  - **Test Connection**, which shows whether it answers and its tools.
- **+ › Hermes Catalog:** Hermes' own 66 Nous-checked servers. **+ › Public Registry:** the official MCP registry, every result marked **Not vetted**; those that can't run on your machine say why. **+ › Add Your Own:** an address (optional token, or account sign-in) or a command.
- **Adding:** pick the agents (all by default), fill in any keys, then Lekora adds it and tests it. If it needs an account, you sign in once on the phone and every agent you picked uses that sign-in.
- **Sign-ins (your choice):** done in the app with Apple's sign-in sheet. Hermes checks them and keeps the tokens on your instance. Keys go into each agent's `.env` through Hermes and are never shown again.
- **Rule 8 exception you chose (2026-11-22):** adding, removing and on/off change only that server's entry in the agent's `mcp_servers`, through Hermes' own MCP helpers (with its safety check), after a backup (original + 10 newest). I can't edit AGENTS.md myself; the line to add is in my message.
- **Checked:**
  - Plugin 488 pass (12 new), app 258 pass.
  - In a throwaway agent folder on your instance (your agents were only read):
    - added DeepWiki from Hermes' catalog, tested it (it listed its tools), turned it off, saved a key and removed it;
    - Hermes' safety check refused a risky command;
    - keys stay as placeholders in config.yaml;
    - Linear accepted the app's sign-in return address (this registered an anonymous sign-in client with Linear; no account was used);
    - a live registry search worked.
  - Checked in the simulator.
- **Your first test (2026-11-22), PayPal:** the sign-in on the phone worked. The connection afterwards failed with "Not Found", because PayPal uses the older SSE style and Hermes' catalog entry doesn't say so. Fixed: Lekora now marks such servers. Your next two tries still failed, because that fix only applied to newly added servers and PayPal was already set up for Lauren. Lekora now also repairs an existing entry when you sign in, test or add it again (config backed up first). Checked on a throwaway copy of the broken entry on your instance: it was repaired and reached PayPal's sign-in page.
- **To check on your phone (after updating the plugin and app):** add a server from Hermes' catalog for one or two agents, try one that needs a sign-in (e.g. Linear or Notion), and ask an agent to use it.

## Done, confirmed on your phone 2026-11-22: cards remember their changes (your ask; spec: `docs/artifacts.md`)
- **What changes:** what you do inside a card's page (tick items, count, type, change settings) is still there when you close it and open it again. It's saved on your Hermes instance, so it also survives a new phone or a re-setup. One copy per card, shared by all its versions.
- **How:** the page's own browser storage (`localStorage`) is saved shortly after each change and when the card closes, then put back the next time it opens. Edits you save with Edit already became new versions; that part was fine.
- **Agents are told:** Lekora's artifact tool and the lekora-tools skill now say to keep anything a page should remember in that storage. Cards made before this, if they only hold state in their scripts, still start fresh; ask the agent to update them.
- **Checked:** a real web page got back what it kept and reported its change (app test); plugin 476 pass and app 257 pass; the artifact and command tests also pass on your instance with Hermes' own Python.
- **To check on your phone (after updating the plugin and app):** ask an agent for a checklist or counter card, change it, close, reopen.

## Done, confirmed on your phone 2026-11-22: Lekora's tools for every agent ( spec: `docs/agent-command.md`)
- **What changes:** every agent, not only the default, can make artifact cards, change and read them, and send you files, in one-to-one and group chats. In a group, every member can work on the same cards.
- **How:** Hermes only hands a plugin's tools to the agent the plugin runs in, so Lekora gives every agent a `lekora` command that it runs with the terminal tool it already has. Hermes tells each command which chat it came from, so the card lands in the right chat.
- **How agents know:** Lekora adds its own skill, **lekora-tools**, to every agent (in Skills, "From Lekora"). Nothing is added to your messages, and no agent settings are written. You can turn it off per agent in Skills, or in Chat Settings › Tools › **Artifacts and Files**. It can't be edited or removed, because Lekora keeps it up to date.
- **Checked on your instance:** Hermes' own terminal, run as Bruce, passes the right chat to the command, in a one-to-one chat and in a group chat; outside Lekora it refuses. Hermes lists the skill and shows it in the agent's skill index. **You confirmed it works on your phone (2026-11-22).** These checks used a throwaway copy; your live setup wasn't touched. Plugin 475 pass (7 new), app 256 pass.
- **To check on your phone (after updating the plugin):** ask Bruce or Carl for an artifact, in their own chat and in a group.
- **Rule 7 note:** the skill is Hermes' own way of telling agents about a capability, and agents load it when they need it. If you want it written into AGENTS.md as an exception, the line is in my message.

## Done, confirmed on your phone 2026-12-04 (add, remove, edit): Skills (Phase 8, feature 2; spec: `docs/skills.md`)
- **Where (your change, 2026-11-22: not per agent):** left menu › **Skills**, one page for all agents. Each skill appears once, grouped by category, with the bots of the agents that have it (faded where it's off), or "All agents".
- **Open a skill:** every agent is listed: an on/off switch for those that have it (off = everywhere; `hermes-agent` stays on), **Add** for those that don't (catalog skills installed by Hermes, others copied), swipe to **Remove** (confirmed: catalog ones uninstalled by Hermes, others moved to a backup on the instance). **Edit** changes every agent's own copy.
- **+ › Find in Catalog:** search Hermes' catalog; each result shows who made it (Official / Trusted / Community); tap for **Hermes' safety scan** (verdict and findings) before **Install** for the agents you pick (all by default; confirmed; Hermes blocks what it finds dangerous).
- **+ › New Skill:** describe it and Hermes' model drafts it (edit before saving), or write it yourself; then pick which agents get it (all by default).
- **Rule 8 exception you chose (2026-11-22):** the switch changes only `skills.disabled` in the agent's config.yaml, after a backup (original + 10 newest). I can't edit AGENTS.md myself; the line to add is in my last message.
- **Checked on your instance (read-only):** default 107 skills, Ashlyn 79, Brenda 74; a real catalog search and Hermes' scan (Anthropic's PDF skill: trusted, safe); a real unattended install in a throwaway folder; the on/off switch on a throwaway copy of Brenda's settings (Hermes reads it as off; nothing else in the file changed). The one-page list on your instance: 113 skills across your agents, each shown once. Plugin 468 pass, app 255 pass; checked in the simulator (list, add to an agent, off stays off, catalog scan with the agent picker, New Skill's agent picker).

## Done, confirmed on your phone 2026-12-04: Home in the side menu (your ask, 2026-11-22)
- **Home** is now the first item in the left menu. Home, Board, Cron Jobs and Analytics are pages you switch between from the menu; each keeps the menu button top left instead of Back, and the menu marks the page you're on. Chats opened from Home keep Back (and swipe back). Checked in the simulator; app 250 pass.

## Done: Analytics (Phase 8, feature 1; confirmed by you 2026-11-22; spec: `docs/analytics.md`)
- **Where:** left menu › **Analytics**. Today / 7 Days / 30 Days.
- **What:** spend and tokens (Hermes' estimate, labelled as one), a daily spend chart (tap a day to read it), and breakdowns by agent (tap one for just its numbers), by model, and by where (Lekora chats, Telegram, scheduled jobs, helpers, Board workers, background tasks).
- **Real spend (your ask):** an Accounts section with what each provider your agents use reports, through Hermes' own account checks: OpenRouter (today / week / month, credit balance, key limit), Nous Portal credits, Claude and OpenAI Codex plan limits. Providers that don't report (Google, plain API keys, local models) say so.
- **Checked against your real instance (read-only, 2026-11-21):** last 7 days $35.94 estimated across 669 conversations (Ashlyn $29.40, mostly Board work on Claude Sonnet); OpenRouter itself reports $3.24 this week, $17.13 this month, $8.81 credit, $82.87 of $100 key limit left. Plugin 453 pass (9 new), app 250 pass (4 new); checked in the simulator.

## Done, confirmed on your phone 2026-12-04 (works in principle; fine-tuning later): group chats (Phase 7, feature 2; spec: `docs/group-chats.md`)
- **What you get:** **+ › New Group** on the Agents screen: a name and two or more agents. Groups sit at the top of the list with their members' bots together. In a group, **@name** talks to one or a few agents (suggestions appear as you type "@", Everyone first); **no @mention means everyone answers**. Each reply shows who said it; agents answer at the same time; typing shows who's working. Tap the group's name to rename it, change its agents or delete it.
- **Shared conversation:** each agent gets what you and the others said since its last turn, then your message. A reply of "(pass)" is never shown, and an agent @mentioning another brings it in (at most 3 rounds and 10 agent messages per message of yours, so they can't loop).
- **Works in groups:** streaming replies, approval and question cards, artifacts, files both ways, Delegated cards. **Not yet:** voice notes, hearing replies and calls (hidden in groups).
- **Your feedback (2026-11-20), done:** agents now get a group instruction (your OK, recorded in AGENTS.md rule 7) so they "(pass)" when they have nothing to add and @mention each other. **Artifacts:** Ashlyn, Brenda and Carl had no Lekora tools at all (their saved tool lists lacked Lekora's set), so they couldn't make artifacts or send files in any Lekora chat. Lekora's tools now join Hermes' Lekora platform set, which every agent's Lekora chats include (checked against Hermes' code on your instance).
- **Built (your asks, 2026-11-20, second round):** **swipe to delete** on the Agents screen (groups and agents, always confirmed; the default agent can't be). **Group details** in the group's settings: each agent's Hermes title, model, context used, tokens and cost, plus totals. **Shared artifacts:** the real cause was that Hermes gives a plugin's tools only to agents whose own config enables the plugin (only your default agent's does), so Ashlyn wrote her artifact straight into Lekora's database. Lekora's tools now also sit in Hermes' shared tool slot, so every agent has them (nothing written to their config), and members get each artifact's id to read and change it. Plugin 445 pass; real-Hermes checks on your instance 11 pass; app 246; checked in the simulator.
- **Built (your ask, 2026-11-20): @mention in a one-to-one chat.** Typing "@" suggests your other agents; sending a message that mentions one asks "Start a group with Scout and Juniper?" (Start Group / Send to Scout Only). Start Group reuses the group with exactly those agents or makes one, brings the one-to-one's last 5 messages (with their times) under "From your chat with Scout", opens it and sends your message there. Checked in the simulator end to end. Plugin 443 pass, app 244.
- **Tests:** plugin 438 pass (24 new); real Hermes routing for members' chats, on this Mac and your instance (23 pass); app 242 pass (9 new). Checked in the simulator against the demo host: groups list, New Group, @ suggestions, replies with names, group settings.
- **Also fixed:** older messages loaded by scrolling up kept no Delegated cards; a reply re-using an id could replace an earlier one on the phone.

## Delegation shown as a tree (Phase 7, feature 1; spec: `docs/delegation.md`): cards confirmed working on your iPhone 2026-11-19; the follow-up fixes confirmed 2026-12-04
- **Reworked after your first try (2026-11-19).** The first version only watched sub-agent copies, which your agents almost never use, so nothing showed. Your agents delegate by giving Board tasks to each other (Lauren → Ashlyn), so that's what the card follows now. The extra "ask another agent" tool is gone.
- **What you'll see:** when an agent hands work to another agent, its chat shows a **"Lauren delegated"** card. Each task shows who has it, what it is, and where it's at: waiting, working (what's happening), blocked (with the reason), done, or stopped. If Ashlyn hands part on to Carl, it branches under her. Sub-agent copies show in the same card as "Sub-agent". Tap a row for the whole task and what came back, Open in Board, or Stop.
- **Fixed: agents never got their delegated results back (your report, 2026-11-19).** Hermes refused to hand finished work back to a Lekora chat because the chat's saved sender ("Lekora", from before you set your name) didn't match your messages ("Phillip"). Every delegation from Lekora hit this, results were dropped, so agents went quiet. Lekora now keeps that saved sender in step. Checked against Hermes' real session code on this Mac and your instance (9 pass).
- **Files that should be artifacts now are (your report, 2026-11-19).** Your agent sent the calculator, the pint counter and the brief with Lekora's send-file tool, because the helpers had built them as files, and Lekora showed them as plain files. Now any web page, document, diagram, code or text file an agent sends opens as an artifact (with its caption), and the agent is told the artifact's id so later changes become new versions. Audio files from agents play in the chat (converted for iPhone when the Hermes machine has ffmpeg). Plugin tests 414 pass (9 new), app 233.
- **Never blocks the chat (your ask):** the card only shows. You keep talking to Lauren while the work runs, and when results come back she tells you in the chat, as Hermes already does. Nothing is written to your Hermes settings and no tools are added.
- **Tests:** plugin 405 pass (fake Hermes and a fake Board). Real Hermes code, on this Mac and on your instance: 10 pass (the Board records which chat a task came from and which task made it; the hooks match). App 233 pass.
- **To check on your phone** (after `hermes plugins update lekora` and restarting Hermes): in Lauren's chat ask her to get Ashlyn (or Carl) on something. The card appears within a few seconds; keep chatting while it runs; tap the task, try Open in Board.

## Done, confirmed on your phone 2026-12-04: paste and copy in chats (your report, 2026-11-18; spec: `docs/files.md`, `docs/chat-screen.md`)
- **Paste photos and files:** the message bar is now the standard iPhone text view (as in Messages), whose Paste takes photos and files as well as text. A pasted photo or file becomes an attachment above the bar, like one chosen with +; text pastes as text. Offline, it says photos and files go once connected.
- **Copy from messages:** long-press any message for **Copy**, **Select Text…** (pick any part, or Copy All) and **Share…**. Voice notes: **Copy Transcript**; spoken replies: **Copy Text**. Agents' replies copy without the ** and ` marks.
- **Also fixed on the way:** the commands list ("/") could run behind the message bar when there were many commands; it now stops above the bar and scrolls.
- **Checked:** app 226 tests (new: pasted photos and files become attachments with their own names and kinds; text and links paste as text; copied text has no Markdown marks). In the simulator: typing (long messages, every character kept), the bar growing to five lines, Send keeping the keyboard up, the "/" list; previews of the bar and list. Not checked in the simulator: pasting a photo and the long-press menu (another session kept closing the simulator sessions); please try those first.
- **Needs from you:** nothing on Hermes; the app is on your phone.

## Done: Cron Jobs (Phase 6, feature 2; confirmed on your iPhone 2026-11-18; spec: `docs/scheduler.md`)
- **Where:** the left menu › **Schedules** (every agent's, grouped by agent), or Chat Settings › Schedules (that agent's). Every Hermes cron job shows, including ones made elsewhere (your 30 on the owner's server, e.g. "Morning Q", with where each sends its results: Telegram, kept on the instance, or a Lekora chat).
- **New / Edit:** what the agent should do, and when, either with **simple pickers** (at an interval, every day, weekdays, chosen days, monthly, once) or **in plain words** ("every 2h", "weekdays at 9am", "every monday 8am", "in 30m"). Hermes reads it as you go and the screen shows what it understood and the next three times; if it can't, a short hint. **Advanced:** a cron expression, run a set number of times, where results go, the model, skills.
- **Results** of a new schedule come to that agent's Lekora chat (Hermes delivers them there).
- **Each schedule:** when, the next runs, where results go, the instruction, the last problem if any; **Run Now** (Hermes runs it within a minute), **Pause / Resume**, **Delete** (asks first), and **History**: every run, open one to read what it produced. Cron codes like "0 6 * * *" read as "Every day at 6:00 AM".
- **How it works:** through Hermes' own cron code (the same its dashboard uses), so Hermes' scheduler runs everything as before. Lekora stores nothing about schedules. Changes made elsewhere (a run finishing, an agent adding one) reach the phone within seconds.
- **Checked:** plugin 381 tests, plus 7 against Hermes' real board and scheduler code, on this Mac and on the owner's server (throwaway Hermes homes, not yours), and a read of your real jobs and their history on the owner's server; app 222 tests; in the simulator with Hermes' real scheduler over three rounds, fixing what they found (next times for "every 2h" counted from the wrong moment; "Next … ago" for a run waiting to start; "every 2h" read back as "every 120m"; Hermes' long technical hint; small layout things).
- **Fixed (2026-11-17, your report "lekora is not a known delivery target"):** Hermes' scheduler only delivers to an add-on platform that says it takes scheduled results; Lekora didn't, so Hermes blocked every job sending to a Lekora chat before it ran. Lekora now tells Hermes it does, and that `lekora:<agent>` means that agent's chat. Checked with Hermes' own scheduler checks on this Mac and on the owner's server (new test). Note: 15 of your jobs on the owner's server now deliver to Default's Lekora chat (they used to go to Telegram); they need this fix to run.
- **Your improvements (2026-11-17):** renamed **Cron Jobs** everywhere; Back from Cron Jobs (and Board) returns to the open menu; swipe a job left for Run Now and Delete, all the way to delete it at once; **Describe It** in New Cron Job: Hermes' model drafts the name, instruction and when from your words, checked with Hermes' scheduler, and you review it before Add (one small request to your active model each time). Checked: plugin 382 tests plus 9 against Hermes' real code on this Mac and the owner's server (drafting through Hermes' own model access, with the model itself stood in so nothing was spent); app 222; simulator: all four.
- **Your Hermes moved:** the Pi is offline; Hermes now lives on the new server, which is what I tested against.
- **Needs from you:** on the owner's server, `hermes plugins update lekora`, then restart Hermes. Then menu (top left) › Schedules.

## Done: the Board (Phase 6, feature 1; confirmed on your iPhone 2026-11-17; spec: `docs/kanban.md`)
- **The menu:** a new button at the top left of Agents slides in a pane with **Board** (one per Hermes instance) and **Settings** (Your Name, Hermes Instances, Manage Agents; moved here from the "…" menu). Later features will go here too.
- **The board:** Hermes' own kanban board on that instance, shared by every agent. Lists by default (one section per status, Done folded to its newest 10); **Columns** side by side as an option (Options menu, remembered). Filter by agent, show archived tasks, switch board when there's more than one (your Pi has Default and Profit Engine).
- **Every action:** New Task (title, description, agent, priority, what it waits on, start in Triage); Edit; Comment (signed with your name); Move (only where Hermes allows; if it refuses, you see Hermes' reason); Assign; Waits On (add or remove); Archive and Restore; **Stop** a running task (Hermes stops the agent; the task waits as Blocked). Long-press a card for quick moves.
- **Watching:** each task shows its newest summary, every run (agent, outcome, time, summary), comments, what it waits on and what waits on it, and its history. The board refreshes by itself within a few seconds of any change (an agent, Hermes, another phone).
- **How it works:** the plugin goes through Hermes' own kanban code, and status moves use the same handlers as Hermes' dashboard, so Hermes' rules and history stay right. Lekora stores nothing about the board.
- **Checked:** plugin 373 tests plus 3 against Hermes' real kanban code on your Pi (a throwaway board, not yours), and a read of your real board (115 open and recent tasks in about a second); app 215 tests; in the simulator over three rounds, fixing what they found (Move To on a task did nothing; Stop's question pointed at the wrong place; cards losing their background; a timer on stopped tasks; the menu scrolling under the clock).
- **Needs from you:** `hermes plugins update lekora`, restart Hermes. Then open the menu (top left) › Board.

## Done: offline mode (your request, 2026-11-15; spec: `docs/auto-reconnect.md`, "Offline")
- **No more being thrown out:** when the gateway restarts (or there's no network), you stay in your chats and the agents list with everything kept on the phone; the header says "Offline". Only a truly lost pairing shows the reconnect screen.
- **Write while offline:** messages show at once with "Offline · sends when connected", survive quitting the app, and go out by themselves once (voice notes and files wait for the connection).
- **Back in seconds:** retries every 5 s for the first two minutes, so after a gateway restart the app is back ~3–4 s after Hermes is.
- **Checked:** app 210 tests; in the simulator by stopping and starting the stand-in Hermes mid-chat: all of the above.

## Done: artifacts as good as Claude's (your request, 2026-11-15; spec: `docs/artifacts.md`)
- **Previews in cards:** a picture of web pages, images, diagrams and components; the first lines of code and documents, coloured. Clean layout: the picture on top, the title below it.
- **Claude's other kinds:** diagrams (Mermaid: flowcharts, timelines…) and interactive components (React, e.g. a calculator or dashboard) open and run in the app.
- **In the viewer:** ‹ v2 of 3 › arrows; View › Show Changes (removed red, added green); Share › Copy; if a page hits an error, the real error and **Ask Carl to Fix**.
- **Left out:** showing an artifact while it's still being written (Hermes doesn't share that); public share links (would need an outside service: your call).
- **Checked:** plugin 365 tests, app 209; in the simulator, every check passed after fixing what the first rounds found (title over the picture, pictures cut from the middle, diagrams showing text, error text hidden).
- **Needs from you:** `hermes plugins update lekora`, restart Hermes. Ask an agent for "a flowchart of …", "an interactive … calculator", or a page; look at the cards.

## Done: past chats, artifact cards, times (your notes, 2026-11-15; spec: `docs/chats.md`)
- **Past chats:** the chat shows only the current conversation (as Hermes counts them: New Chat, `/new`, or Hermes' own daily reset). Earlier ones fold into an **Earlier chats** pill at the top, and aren't loaded as you scroll, so long-used agents stay quick. Tap it (or Chat Settings › Past Chats) to see every conversation with its Hermes title, date and size; open one to read it, or **Continue This Chat** to pick it up again (Hermes' own /resume).
- **Artifacts at the newest message:** only an artifact's newest card is a full card; older ones become a quiet line that opens the newest.
- **Times on voice notes:** dragging left now shows times beside voice notes, files and artifact cards too.
- **Checked:** plugin 361 tests, app 206; in the simulator with the real plugin: only today's chat shown, cards folded to the newest, Past Chats list, read, continue, New Chat starting clean (found and fixed there: New Chat didn't move the chat on). The drag-to-see-times gesture needs your finger.
- **Second round (2026-11-15, your screenshot):** (1) continuing an old chat left the current chat's messages on screen and the old one's didn't come back: the phone had guessed conversations by date. Now it only shows what the instance says belongs to the conversation, and loads it when you open or continue a chat. (2) **Search** in Past Chats (titles and every message, with the matching words). (3) Voice notes and files are now kept permanently on the phone, so they aren't fetched again. (4) The missing artifact cards weren't a voice bug: your agent changed the Dockerfile and YAML cards by editing Lekora's database with its own code, so no card was ever posted. New: an edit tool for line changes and find/replace (what reviews need), clearer tool wording, and a backstop that posts a card for any change made another way. Checked in the simulator: continuing an old chat shows only it, search, a directly-written change getting its card in ~8 s, switching back. Plugin 364 tests, app 206.
- **Needs from you:** `hermes plugins update lekora`, restart Hermes. Your existing messages are placed into their conversations by time, so your default agent's chat should shrink to today's conversation straight away.

## Done: artifacts (Phase 5; spec: `docs/artifacts.md`)
- **What it does:** agents make web pages, documents, code and images with real tools (create, change, read, list). Each one shows as a **card** in the chat; tap it to open full screen. Web pages run their scripts and load online libraries (your choice), sealed off from the app and your data. Documents are laid out (headings, lists, tables, quotes, code). From the viewer: **Versions** (every one kept; open any, "Restore This Version"), **Change** › Ask the agent (your message goes to it, with a chip showing which artifact) or Edit Myself (a new version by you; never overwrites a newer one), **Share** › the file itself or a PDF. Chat Settings › **Artifacts** lists everything that agent made.
- **Your choices (2026-11-15):** online content allowed; edit yourself and ask the agent; card in the chat plus a per-agent list; share as a file or a PDF.
- **Kept on your Hermes instance** with every version; deleting an agent puts them in its backup.
- **Checked:** plugin 356 tests, app 188; in the iOS 27.0 simulator with the real plugin and a scripted agent, all 8 steps passed: card in the chat, the chart page loading its online library and running its script, Edit Myself ("Saved as version 2"), Versions and back to v1 and Latest, Ask Carl… (your message with a chip, then "Updated to v3"), a document laid out properly, Share as PDF, the Artifacts list. Fixed from that check: a spinner instead of a blank page while it opens, real buttons in the version bar, normal list rows with a chevron, list spacing, the title shown straight away. Not yet checked with real Hermes: your agents using the tools.
- **Your code test (2026-11-15):** JSON, YAML, Bash, SQL, TypeScript, JavaScript, C, Lua, Dockerfile and diff cards opened but had no colours, and files with long lines had uneven, enlarged text. Now: syntax colours for all of them (and more), even text, line numbers that stay put while scrolling sideways, a View menu (wrap long lines, text size), and **Edit Myself** opens a real code editor (colours as you type, a row of coding keys above the keyboard, no autocorrect). Checked in the simulator with your agent's own 11 test cards: all pass. App 200 tests.
- **Comments on lines (your request, 2026-11-15):** in code and text (and any artifact's source, View › Show Source), tap a line (and another for a range), Comment; comments show under their lines and wait as drafts on your phone; **Review & Send** sends them all at once, with an optional note, as one structured message (each comment with its line numbers and the lines it's about). Checked in the simulator end to end, including exactly what the agent receives. Plugin 357 tests, app 203.
- **Needs from you:** `hermes plugins update lekora`, restart Hermes. Then ask an agent for something like "make me a page with a bar chart of my week" or "write the trip plan as a document". Open the card, try Versions, Ask to Change, Edit Myself, and Share (file and PDF). If an agent says it has no artifact tool, check Chat Settings › Tools in Lekora Chats has "Lekora" switched on.

## Done: fixes from your list (2026-11-13; confirmed 2026-11-15)
- **Tools for agents other than default:** fixed. Hermes' tools command only knows Lekora in the default profile (it said "Unknown platform 'lekora'" for Carl and the others), so the plugin now saves the choice with Hermes' own tools code, for any agent. Checked on your Pi against a copy of Carl's settings. Your "Hermes didn't apply" came from the old plugin: the update was installed at 18:24 but Hermes was last restarted at 17:31, so the old way was still running. Needs a Hermes restart.
- **"Newest message" button often not moving:** it now stops the list coasting first and keeps jumping to the end until it really is at the bottom (a long chat could stop short). Needs your eyes on the phone.
- **The agent not knowing it's in a call:** words said in a call now reach Hermes as a voice message (Hermes' own idea of a spoken turn); Hermes can then use a faster "voice chat" model for calls if one is set in the agent's Hermes settings. Your decision (2026-11-13): yes. In a call, agents now also get a short instruction that it's a live voice call: answer briefly in spoken sentences, and hand longer work to a background helper (Hermes' delegation tool) while the conversation goes on. Only in calls (rule 7 exception added to AGENTS.md).

## Done: hands-free conversation (Phase 4, feature 3; spec: `docs/voice.md` §3)
✅ Confirmed on your iPhone with real Hermes 2026-11-15.
- **What it does:** the **headphones** button at the top of a chat opens a full-screen conversation, like a call: the agent's animated face, Listening / Thinking / Speaking, what was last said, a **Voice | Personality** switch, Mute and End. Just talk; when you stop, your words go to the agent and its reply plays in its Hermes voice (or the iPhone voice). Talk over it to interrupt. It keeps going with the screen locked. Everything lands in the chat.
- **Your choices (2026-11-12):** full screen, interrupting, background audio; plus the Voice/Personality switch and, for speed, the iPhone's own speech recognition: your words are sent the moment you stop talking, instead of uploading a recording for Hermes to transcribe.
- **Safety from noise:** only recognised words make a turn, so background noise, coughs or the agent's own voice never get sent or cut it off. (Found in the simulator: at first, noise alone kept sending empty voice notes; fixed and rechecked with 110 s of silence.)
- **Checked:** plugin 335 tests, app 173 (5 new for the speech detector); in the simulator: call screen, mute, switch, end, silence sends nothing, a spoken phrase (the Mac talking) goes through and is answered. The simulator has no on-device recognition, so the fast word path and interrupting need your iPhone.
- **Your first try (2026-11-12): "working amazing", 8/10.** Your four notes, all built:
  1. **No transcript on the call screen** (it's in the chat).
  2. **Speed:** couldn't measure your instance from here, so every hands-free turn now writes one timing line to the Hermes log (`Lekora hands-free timing`), splitting the wait into: waiting for you to stop, recognition, the agent's first words, its first sentence, making the voice, getting it to the phone, starting playback. Quick wins already in: your turn ends after 0.9 s of quiet (was 1.2), the first sentence is voiced right away however short, and the first voice part comes with its notice so the phone doesn't fetch it.
  3. **Your name:** agents no longer see you as "Lekora". Setup asks "What should your agents call you?"; change it any time at Agents › "…" › Your Name. Kept on the Hermes instance (spec: `docs/your-name.md`).
  4. **Laughter and vibe:** the iPhone's own sound recognition (free, on the phone; no Fish costs) notices laughs, sighs, gasps, whispering, shouting, singing etc. and writes them into your words where they happened, like "[laughs]".
- **Second round (2026-11-13): your timings, read from the Pi's log.** At home 5–8 s from your last word to the first sound: about 1 s is the phone noticing you stopped, **2–5 s is the agent writing its first words** (Hermes and its model; the biggest part), **1–2.3 s is Fish making the first sentence's voice**, and getting it to the phone is 0.1–0.2 s. Away from home the internet trip between phone and Pi added 0.7–1.4 s (once almost 10 s); that's the network, so the improvement felt "only local". Lekora's own steps are now a fraction of a second.
- **Third round (2026-11-13): "the call isn't recognising my speech".** Undoing the second round's microphone change wasn't enough ("still not working"). The other change to the microphone was direct voice: the agent's streamed voice was wired into the microphone's own audio engine. It now has its own player, and the microphone is set up exactly as in the version that heard you (checked line by line). Your next call heard you again. **Fourth round:** sometimes the iPhone voice and the agent's voice played on top of each other: the phone saw a reply's first words a moment before learning it would be spoken, and started the iPhone voice to fill the gap. Now the plugin says "this one will be spoken" before the first words, and in a call the iPhone voice never starts for an agent that has its own voice. Plugin 348 tests, app 180. **Fifth round:** random noises interrupted the agent. The call log showed the agent's own voice coming back into the microphone and being heard as words. Now talking over the agent must be clearly louder than its voice, and needs two words that aren't the agent's own; a turn of only its words is dropped. App 181 tests. **Sixth round:** the reply stuttered, and once the rest of an earlier reply played into a new turn. The phone now keeps half a second of sound in hand before playing, and ignores leftovers of a reply once you've spoken. Your question ("is it internet related?") was right: when the sound ran dry for a moment, a backup check wrongly decided the agent was done and gave the turn back to you; the rest of the reply was then dropped. That check is gone: the turn ends only when the whole reply has been heard (or nothing arrives for 20 s). **Seventh round:** a voice note playing when you started a call kept going under it (it had been loading when the call opened). Now a call silences every other player in the app until it ends. App 182 tests. Direct voice itself was working: Fish's first sound came 0.42 s after the sentence was ready (was 1–2.3 s). New: the phone now writes short call diagnostics into the Hermes log (`Lekora phone call`), never your words, so a misbehaving call can be read afterwards.
- **Laughs and shouts (your bug, second round; the microphone part was undone in the third round):** the iPhone's call-style sound processing was flattening loud sounds and filtering out laughter. Now its volume levelling is off, its processing only runs while the agent may be talking (to keep the agent's own voice out), and laughs/shouts need less certainty. Each call turn's log line now also says which sounds the iPhone noticed and how sure it was, so we can tune it from your real calls.
- **Fish Live 3 (your idea):** you're thinking it over; not built.
- **Direct voice (your choice, 2026-11-13; spec: `docs/voice.md` §4):** Lekora now talks to the voice service itself and streams the sound to your phone while it's made, instead of waiting for each sentence's whole file. Chat Settings › Voice › **Direct Voice**: Automatic (Hermes' own streaming voices: ElevenLabs, OpenAI-compatible, Gemini, xAI), or Fish Audio / ElevenLabs / OpenAI-compatible with a voice ID; it uses the key already on the Hermes instance, or one you paste (kept there). If the service fails, the agent's usual Hermes voice takes over. **Hear a Sample** checks it. Checked: plugin 346 tests, app 180; on your Pi: your Fish voice is a custom script Hermes itself can't stream (so pick Fish Audio here), and your Fish key is found.
- **Checked:** plugin 338 tests, app 179.
- **Needs from you:** `hermes plugins update lekora`, restart Hermes. For each agent: Chat Settings › Voice › Direct Voice › Voice From **Fish Audio**, its Voice ID (Carl's script uses `956470eec1f84a96a09c8989b869c927`), model `drama-3` (or `s2.1-pro`), Save, **Hear a Sample**. Then a call (laugh and raise your voice too); I'll read the timing lines again.

## Done: hearing replies (Phase 4, feature 2; spec: `docs/voice.md` §2)
✅ Confirmed on your iPhone with real Hermes 2026-11-12 (after five rounds of your feedback). Last change: a custom or Hermes voice personality now takes priority over the agent's usual tone in voice chats.
- **What it does:** the **waveform button** at the top of a chat: tap for voice replies on/off, hold to choose **Voice** or **Personality Voice**. Replies then arrive as voice notes in the agent's own Hermes voice (any voice Hermes can use, including custom and plugin ones), streamed and playing as they arrive, the text in small print under them. Personality Voice first rewrites the reply as natural, characterful speech and shows as a **burnt orange** voice note. Chat Settings › Voice › **Voice Personality**: the agent's own Hermes personality, one of Hermes' personalities (catgirl, helpful, hype…), or **My Own**; plus **Cadence**: filler words ("uh", "um", "like"), pauses and pace. Off: existing voice notes stay, new replies are text with a speaker to listen (iPhone voice with your choice of voice and speed, or Hermes' voice).
- **Fixed from your feedback (2026-11-12):** (1) a reply is a voice note from its first word, never text that's then swapped; (2) silent "playing" voice notes: Hermes voices can make Ogg/Opus audio that iPhone can't play; the plugin now converts it with ffmpeg if the Hermes machine has it, and otherwise says plainly what to change, and the phone says when it can't play a file; parts are fetched and played strictly in order; (4) a long reply that stayed text and stopped mid-way: the iPhone voice now only reads replies of agents with no Hermes voice, and once started reads them to the end.
- **Tools (your agent's write-up, 2026-11-12):** Lekora never wrote the `api_server` toolset keys (it isn't connected through the API server, and its one config write only touches OpenRouter routing; details and how to check: `docs/agent-tools.md`). The real gap: Lekora chats are their own Hermes platform, so they got Hermes' default tools without the task board. New: Chat Settings › **Tools in Lekora Chats**, on/off per tool or "Same as Telegram", applied with Hermes' own tools command for Lekora only, after a backup.
- **Checked:** plugin 332 tests, app 168; in the simulator with the real plugin, a streamed long reply and a stand-in voice: voice note from the first moment, played in order to the end, replay and skip, personality voice in burnt orange, settings, off back to text.
- **Not yet checked with real Hermes:** your Fish Audio voice through the new conversion (if it makes Ogg, the Pi needs ffmpeg: `sudo apt install ffmpeg`), the personality rewrite with your model, and the Tools screen with Hermes' tools command.

## Done: voice notes (Phase 4, feature 1; spec: `docs/voice.md`)
✅ Confirmed on your iPhone with real Hermes 2026-11-11.
- **What it does (as in Messages, your request 2026-11-11):** a waveform button inside the message bar while nothing is typed (typing turns it into Send). Hold it for half a second (a red ring fills, so a stray tap does nothing), then let go and talk; a haptic marks the start; the bar becomes a red live waveform with the time and a stop button. After stopping: × on the far left throws it away; play it back, "+ 0:07" records more onto the end, and Send. Your note shows as a voice bubble (play/pause, waveform you drag to skip, length) and what Hermes heard appears under it in small grey print. The agent then answers the words.
- **Your first try (2026-11-11):** worked; changed to the Messages-style recording above (review before sending, record more, × to discard, record button inside the bar). **Second look:** hold to start (now half a second, your call), haptics back (start, stop), and the bar now springs between idle, recording and review instead of popping. Checked in the simulator with the real plugin (the animations need your eyes on the phone).
- **Your choices (2026-11-11):** transcript in small print under the bubble; for Phase 4 overall, iPhone voices by default with a per-agent Hermes voice option, and hands-free built in this phase.
- **How:** the recording is sent like a file, marked as a voice note, so Hermes transcribes it with its own speech-to-text (a free one on your Pi by default; the first note may take a minute while Hermes sets it up). Hermes' "🎙️ …" line is put under your bubble instead of showing on its own.
- **Checked:** plugin 314 tests (5 new), app 162 (3 new); in the simulator with the real plugin: record, transcript under the bubble with no extra line, play, skip, slide to cancel, quick taps. Fixed from that: the mic could keep recording after a quick tap or while iPhone asked for microphone permission.

## Done: files both ways (spec: `docs/files.md`)
✅ Confirmed on your iPhone with real Hermes 2026-11-11.
- **What it does:** a **+** next to the message box: Photo Library (up to 10), Take Photo, Choose Files. Attachments show as small previews (× to remove) and upload with a progress ring; then the message is sent. Photos show as pictures in the chat, other files as a row with icon, name and size; tap any to open Apple's preview (zoom, read, play, share or save). Agents send files back two ways: Hermes' own file sending (e.g. generated images) and a real `lekora_send_file` tool offered only in Lekora chats. The instance page shows "Files: 11.2 MB · 5 files".
- **Your choices (2026-11-10):** files kept forever on the instance (`<Hermes>/lekora-files/`), 100 MB per file, voice notes in Phase 4. Deleting an agent moves its files into that agent's backup, next to its chats.
- **How:** files go to Hermes the way Telegram's do (Hermes' own media cache), so Hermes handles photos (vision), small text files (read directly) and other documents as usual. iPhone HEIC photos are sent as JPEG.
- **Checked:** plugin 309 tests (14 new), app 159 (6 new); in the simulator with the real plugin and a stand-in Hermes: photo with text and back, PDF from the agent opened in the preview, two photos with one removed, photo-only messages, agents list preview, storage line. Fixed from that: photos ran a few points off the screen edge.

## Done: multiple Hermes instances (spec: `docs/multiple-instances.md`)
✅ Confirmed on your iPhone 2026-11-10 with the Pi and omacron (you'll do deeper testing later; anything found gets fixed as a follow-up). Since then the app says "Hermes instance" instead of "computer" everywhere in this feature (your request).
- **What it does:** pair more than one Hermes instance. "…" → **Hermes Instances…** lists them (connected or not), with **Add Hermes Instance**, **Rename…** and **Forget This Instance** for each. The agents list shows every instance's agents: **Sort by Recent** (default, with a small grey instance name after each agent once you have two) or **Group by Instance** (a section per instance), switchable in the "…" menu. + asks which instance to add an agent on; the chat header shows the instance's name.
- **Your choices (2026-11-10):** both layouts, recent first by default; instances can be renamed, and the name is saved on the instance so every phone sees it.
- **Also:** an instance without a name now shows its own network name (e.g. "omacron") instead of "Hermes". Your current Pi pairing moves over by itself; nothing to redo. One instance being off doesn't affect the others.
- **Checked:** plugin 295 tests (4 new), app 153 (11 new); in the simulator with the real plugin and two stand-in instances (adding, renaming, both layouts, chats kept apart, relaunch).
- **Fixed 2026-11-10 (your first try):** when an instance dropped (e.g. Hermes restarting), the app retried it many times a second, flooding it and making the phone sluggish. Cause: the every-20-seconds retry also fired the moment the agents list closed, which (with one instance) reopened it. Fixed, plus a safety net: after a failed attempt an instance is retried at most once every 2 seconds. Checked in the simulator: one or two attempts in 40 s instead of thousands.

## Done: per-chat settings (spec: `docs/chat-settings.md`)
✅ Confirmed on your iPhone with real Hermes 2026-11-10.
- **What it does:** tap the agent at the top of a chat to open **Chat Settings**: chat name (tap to rename), model, how full the chat's memory is, cost so far; this session's Reasoning, Fast Mode and **Auto-Approve**; the agent's Personality, Approvals and Show Reasoning; and New Chat / Compress / Retry / Undo. The model now shows under the agent's name in the chat header.
- **Auto-Approve (your Option A):** asks before turning on, and while it's on (or Approvals is "Never Ask") a small amber **Auto** badge sits in the chat header.
- **How:** every change is Hermes' own command (`/reasoning high`, `/yolo`…), so Hermes applies and saves it and replies in the chat. Nothing in Hermes' config is written by the plugin for this.
- **Checked:** plugin 291 tests (new ones for settings), app 142 (5 new); in the simulator against the real plugin with a stand-in Hermes: the sheet, the warning, the badge appearing and disappearing, reasoning/fast changes, compress. The simulator found the header badge staying after Auto-Approve was turned off; fixed and rechecked.

## Done: model picker (spec: `docs/model-picker.md`)
✅ Confirmed on your iPhone with real Hermes 2026-11-09 (after four rounds of your feedback).
- **What it does:** a Model button in each chat (or typing `/model`) shows a card with the agent's current model and **Choose a Model…**: a searchable list of every model your Hermes computer can use, by provider. Tap one and Hermes switches and confirms. A model Hermes flags (e.g. expensive) asks "Switch anyway?" first. `/reasoning` and `/fast` get a card with one button per option.
- **How:** Hermes' own picker hooks (the ones Telegram, Discord and Slack use); Hermes does the switching and decides whether it's saved.
- **Checked:** plugin 256 tests (6 new), app 132 (4 new); every Hermes hook checked against Hermes 0.22.5's source; in the simulator against the real plugin: the Model button, the searchable list, switching, the "Switch anyway?" check, and the /reasoning card.
- **Your first look (2026-11-09): prices, all OpenRouter models, and their hosts.** Every model now shows its price, context size and badges (reasoning, images, free). "Browse all OpenRouter models" opens OpenRouter's whole tool-capable catalog (~400) with search, sorting and filters. The (i) on a model shows every company hosting it (prices, uptime, setup) and lets you choose Balanced / Cheapest / Fastest / Prefer these / Only these. That's saved in Hermes' own routing setting for that model (the rule-8 exception you agreed: one setting, backed up first to `lekora-backups/config/`, original kept forever plus the 10 newest). Plugin 270 tests (14 new), app 136 (4 new); checked in the simulator with OpenRouter's real catalog and the DeepSeek host list from your screenshot.
- **Your second look (2026-11-09):**
  - Tapping a model now asks Use This Model / Advanced… / Cancel (no more (i) button).
  - The model page starts with a designed summary card.
  - Routing adds "One Host" (just the host you tap) and "No training on my data". OpenRouter's public data doesn't say which hosts train on prompts, so this tells OpenRouter to skip any that do (Hermes' `data_collection: deny`).
  - Hosts show where they're based, with their privacy policy and terms on a long press.
  - Search matches every word.
  - Plugin 270 tests, app 136; checked in the simulator with OpenRouter's real data.
- **Your third look (2026-11-09):**
  - Switches said "session only".
  - Picking a model now asks **Use in This Chat** or **Use in All Chats**. These use Hermes' own `--session` / `--global`; "All Chats" makes Hermes save it as that agent's default.
  - Plugin 271 tests, app 137; checked in the simulator.
- **Your fourth look (2026-11-09):** the buttons now say it plainly: **This Session Only** / **Always Use for <agent>**, and the card afterwards matches. App-only change.

## Done: slash commands (spec: `docs/slash-commands.md`)
✅ Confirmed on your iPhone with real Hermes 2026-11-08.
- **What it does:** typing `/` shows the agent's commands just above the message bar, each with a short description, narrowing as you type. Commands with fixed options (e.g. `/approvals` manual · smart · off) offer them next. Tapping fills the bar; you send.
- **Where the list comes from:** Hermes' own lists, the same ones its Telegram and Discord menus use: built-in commands (with Hermes' own descriptions, in your language), your plugins' and skills' commands, and your `quick_commands`. Read for each agent separately (skills and plugins can differ per agent), every time its chat opens, so new skills appear without an app update.
- **Checked:** plugin 250 tests (6 new, including reading Hermes' sources with stand-ins), app 128 (6 new); every Hermes name used checked against Hermes 0.22.5's source; in the simulator against the real plugin: the list, narrowing, aliases, options, inserting, sending.

## Done: permission pop-ups and question cards (spec: `docs/prompts.md`)
✅ Confirmed on your iPhone with real Hermes 2026-11-08.
- **Approvals:** when Hermes pauses an agent to ask permission (a risky command), the chat shows a card with the command, why it asks, a countdown, and Deny / Allow / "…" (Allow for this chat, Always allow, which asks you to confirm first). Deny takes an optional reason the agent sees. Afterwards the card shows the outcome ("Allowed once", "Denied — not now", "Timed out — nothing ran").
- **Questions:** when an agent asks you to choose, a card with a button per option (or ticks for several), "Other…" for your own answer, or an answer box for open questions.
- **Everywhere:** an agent waiting on you shows "Needs your approval" / "Has a question" in orange on the agents list; cards count as unread; they're saved with the chat on the Hermes computer, so every phone sees them and answering on one updates the others. Cards that can't be answered any more say why.
- **How:** uses Hermes' own button hooks (the ones Telegram/Slack use) and its own answer functions; nothing in Hermes' config is touched by Lekora. "Always allow" is Hermes' own setting, saved by Hermes when you choose it.
- **Checked:** plugin 239 tests (20 new), app 121 (10 new); every Hermes function and field the plugin uses checked against Hermes 0.22.5's source; in the simulator against the real plugin: allow, deny with reason, always allow with confirmation, question choice, "Other…", list labels, and the card staying still under your finger. Not yet: the real Hermes pass (your Hermes machine).
- **First real test (2026-11-08):** `/new` showed Hermes' plain-text confirmation ("reply /approve, /always, or /cancel"). That's a third kind of Hermes prompt (slash-command confirmations) I hadn't covered; now a confirmation card too: Cancel / Approve / "…" Always approve (asks first), then Hermes' result as a small line. Plugin 244 tests, app 122.

## Done: agents home (spec: `docs/agents-home.md`)
✅ Confirmed on your iPhone and Hermes machine 2026-11-08 (after two rounds of your feedback).
- **Home:** the app opens on a Messages-style list of your agents. Each has its own playful avatar (a critter on a colour gradient; no two of your agents share colours), the last message, its time ("3:31 PM", "Yesterday", "Wednesday"), and a blue dot for unread replies. While an agent works, its row shows the moving dots and what it's doing. The most recent conversation is at the top. "+" adds an agent; "…" has Manage Agents and Forget Host.
- **Chat:** unchanged iMessage look. The title shows the agent's avatar and name; time lines appear between messages more than 15 minutes apart; the back button shows how many other agents have unread replies ("‹ 2"); "## headings" show as bold lines; an unsent message stays in its chat while you switch.
- **Plugin:** messages carry the time they were saved; messages already cached on your phone are fetched again once to pick up their times.
- **Checked:** plugin 219 tests, app 110 tests (11 new); three rounds in the simulator against the real plugin over the encrypted connection (order, avatars, previews, working line, unread dots, back-button count, drafts, newest message fully visible on opening).
- **Your first look (2026-11-08), fixed:** sent text stayed in the message bar; no swipe to go back; "Hermes" shown under the titles; avatars now gently animated (float, sway, drifting light; livelier while working); drag the chat left to see every message's time, as in Messages. Times on messages need the plugin update (the phone only learns them from the updated plugin). Checked in the simulator: bar clears after sending, swipe back from the edge and mid-screen, time reveal, no "Hermes", avatars moving.
- **Your second look (2026-11-08), fixed:** the sent text still stayed in the bar (now a fresh text box after each send, keyboard kept up); times disappeared after reopening (the app no longer throws away its saved messages to refetch times; your own messages keep their time; agents' times arrive once the plugin is updated); new jump-to-newest ⌄ button; avatars are now little visor bots that blink, glance around, bob and wobble their antennas. Checked in the simulator; app 111 tests, plugin 219.

## Done: chat history on the phone, and unread dots (spec: `docs/chat-history.md`)
✅ Confirmed on your iPhone and Hermes machine 2026-11-08: the dots appear and clear.
- **On the phone:** chats are kept between launches, so the app opens straight to your conversation ("Connecting…" under the name until the host answers); on reconnecting it fetches only what changed, including corrections an agent made while the app was closed. A new phone (or a long absence) gets each agent's newest 50 messages; older ones load 100 at a time as you scroll up, without losing your place.
- **Unread dots:** a blue dot next to the agent's name in the title when another agent has replies waiting, and a blue dot plus "New messages" under that agent in the switcher. Opening the chat clears it, on every phone (read state is kept on the Hermes machine). Everything already in your chats counts as read after the update.
- **Also fixed:** the app could wrongly say "the computer that answered isn't the Hermes computer this iPhone was paired with" when a connection attempt was simply cut short or the computer was off.
- **Checked:** plugin 219 tests (15 new), app 99 tests (15 new); the app against the real plugin code (recent replay, older pages, own messages, read state, cache after relaunch, a correction made while away); and in the simulator over the encrypted connection: dots, menu, switching, reconnecting, and scrolling up through 160 messages with two page loads and no jumps.

## Done: streaming replies (spec: `docs/streaming.md`)
✅ Confirmed on your iPhone and Hermes machine 2026-11-08 (after five rounds of your feedback). Built: replies appear word by word, with a "thinking…" line showing what the agent is doing ("Searching the web…"). Streaming is switched on for Lekora only, in memory (no Hermes config change, no command for you; other messaging apps keep their own setting); if a Hermes update breaks that, replies arrive whole as before. Finished replies are saved as normal messages, so history and replay are unchanged. Plugin 176 tests, app 79; real app checked against the real plugin over the encrypted connection. First phone test (2026-11-08): streaming works with your real Hermes. Your feedback fixed: blank lines around agent text trimmed and Markdown rendered (bold, links…); Hermes' own notices (restart, gateway online, background task) shown as small system lines instead of bubbles; the "Working — N min" heartbeat removed from the chat (the thinking line now shows "· 12 min"); status reads "Default is using…"; smooth iMessage-style dots. Second look (2026-11-08): two more fixed in the plugin. Tool-activity bubbles ("⚙️ tool_search…", Hindsight's memory tool) still showed for agents whose own Hermes settings ask for them; now hidden (the thinking line shows the same live). The "↪ Redirected current run" notice and its siblings are now system lines. Third look (2026-11-08): the Hindsight "recalled N memories" line is now a system line (plugin), and the empty gap that could appear above the message bar after a reply is fixed (app: the chat stays pinned to the bottom when content shrinks; checked in the simulator against the real plugin). Fourth look (2026-11-08): the chat still sometimes drifted up after a reply, and some new replies stayed out of view until you scrolled. Fixed in the app: the chat now follows the very bottom instead of jumping to a message, and only while you're at the bottom (reading older messages is never interrupted; sending always shows your message and the reply). Checked in the simulator with a keyboard-sized space under the message bar, over 7 messages of different lengths: no gap, no drift, every reply in view. Plugin 204 tests, app 84. Fifth look (2026-11-08): confirmed fixed.

## Done: create and delete agents from the phone (spec: `docs/agent-lifecycle.md`)
✅ Confirmed on your iPhone and Hermes machine 2026-11-08: created an agent from the phone, chatted with it, deleted it (backup kept in `~/.hermes/lekora-backups/profiles/`), and `default` offers no delete. "Manage Agents…" in the chat's agent menu → Add Agent (clones your default agent's settings) and swipe-left / long-press → Delete with confirmation. The host runs Hermes' own `hermes profile` commands, refuses to delete `default`, needs explicit confirmation, and backs up first; if the backup fails, nothing is deleted. Other phones update live.

## Done: choosing and switching agents (spec: `docs/agents.md`)
✅ Confirmed on your iPhone and Hermes machine 2026-11-08: named agents (e.g. Bruce) answer as themselves, Default still works, each keeps its own chat. Built: the plugin now offers your real Hermes profiles and sends each message to the agent you chose (no Hermes config changes); the app adds a Choose Agents step and an agent switcher (tap the agent name at the top of the chat). Plugin 105 tests, app 47 tests; real app checked against the real plugin with three profiles. Also fixed a pre-existing flaky WebSocket test (1009 close frame could be lost). First phone test (2026-11-08): your agents all appeared and the switcher worked, but named agents (e.g. Bruce) answered `profile_mismatch`: Hermes refuses a profile chosen by an add-on unless its own routing table agrees. Fixed in the plugin with in-memory routes (no Hermes config written; self-check falls back to Default-only if a Hermes update breaks it). Plugin 116 tests.

## Done: iOS 26 target + design system (spec: `docs/design-system.md`)
✅ Approved by you on your iPhone 2026-11-07. App now requires iOS 26 (Xcode project and `Package.swift`). Liquid Glass for controls (message bar, buttons, badges), solid surfaces for content (bubbles, cards). Setup, Reconnecting and Chat restyled; checked in previews (light, dark, large text). 33 app tests pass. Your feedback applied (2026-11-07): iMessage blue instead of indigo; the unclear "● C" connection badge removed from the chat.

## Done: auto-reconnect (spec: `docs/auto-reconnect.md`)
✅ Confirmed on your iPhone on 2026-11-07: after pairing, closing and reopening Lekora goes straight to the chat with earlier messages restored from the host; coming back from the home screen keeps chat working; Forget Host returns to the setup screen. The "device revoked" and "host unreachable" paths are covered by automated tests against a fake host only (13 new tests, 29 total, stable over repeated runs).

## Done: chat screen (spec: `docs/chat-screen.md`)
✅ Confirmed on your iPhone on 2026-11-07: typed a message, the real agent's reply came back as a left-hand bubble. Text bar, chat bubbles, auto-scroll and delivery status. Duplicate-free replay after a reconnect is covered by automated tests. 8 new app tests (16 total) pass with `swift test`.

## Host plugin build order
1. ✅ `store.py` — database, one-time invites (30 min, single use), device tokens (hashed), event numbering, saved port.
2. ✅ `routes.py` — find phone-reachable addresses (LAN + Tailscale), skipping Docker/virtual adapters. 10 tests; also smoke-run on this Mac.
3. ✅ `gateway.py` — WebSocket server: pairing, reconnect, replay, Ping → Pong. 17 tests against a real socket (40 plugin tests total).
4. ✅ `plugin.py` — version check, service wiring, clean Hermes bridge. `hermes_adapter.py` is the real Hermes platform adapter, written from Hermes' own docs and IRC example on this Mac (Hermes 0.22.5) now confirmed running inside real Hermes.
5. ✅ `pairing.py` + `qr.py` — `hermes lekora pair` with QR code, link and token. The QR codes were decoded back correctly by Apple's own QR reader, so they scan.
5b. ✅ `ws.py` — plugin now has **zero third-party dependencies** (own WebSocket server; `websockets` is test-only). 14 protocol tests.
6. ✅ Fake-Hermes end-to-end test passes (`tests/e2e/test_walking_skeleton.py`): pair → hello → Ping/Pong → restart → same port → catch-up. 81 tests total.
7. ✅ **Real-Hermes pass (walking skeleton)** — plugin installed from GitHub on your Hermes test machine via `docs/install.md`; pair → hello → Ping/Pong worked from your iPhone (2026-11-07). A real chat message to the agent and its reply also worked (2026-11-07).
8. ✅ Owner confirmed on a real iPhone (2026-11-07): QR scan, pairing and Ping/Pong against the real host.

### Resolved: this Mac's `~/.hermes` is back to its original state
The plugin had been installed here by mistake (Hermes runs on a separate Tailscale machine). It was fully removed on 2026-11-07: plugin deleted, `config.yaml` restored byte-for-byte from `~/.hermes/backups/config/config.yaml.pre-lekora.20261107-162316` (kept), gateway restarted, `lekora.db` deleted, nothing listening on the Lekora port.
## Follow-ups found in live test
- ✅ "No home channel" notice: the plugin sets a home channel in memory only (first profile); nothing is written to your Hermes config. Confirmed on real Hermes 2026-11-07: the notice only appeared on the very first Ping (before the fix was installed) and not on later messages.
- ✅ QR scanning works on your iPhone (confirmed 2026-11-07): scanned, paired over the real host, Ping → Pong. The "black camera" was not a Lekora bug: iOS blanks the camera while Xcode is screen-sharing the phone (Apple's Camera app went black too). Avoid screen sharing when testing the scanner.
- ✅ Scanning up close fixed, in two parts. App: uses the multi-lens camera (switches to macro up close) with near-focus. Plugin: the terminal QR now draws black squares only as cell background; macOS Terminal drew the old half-block characters slightly low, cutting white lines through the QR's corner squares. Confirmed on your phone against a test QR in Terminal: scans quickly up close. 82 plugin tests pass.
- ✅ Fix pushed to GitHub and reinstalled on your Hermes machine; re-paired successfully with the new QR (2026-11-07).
- ✅ Chat view complete: text input bar, auto-scroll, message bubbles, and real agent replies verified on your iPhone (2026-11-07).
- ✅ Auto-reconnect on app launch: app reuses saved credentials from Keychain, skips setup, and restores chat history. Confirmed on iPhone 2026-11-07.
- ✅ `hermes lekora devices` lists paired phones; `--revoke <ID>` removes one. A phone revoked while connected is cut off at its next message. 13 new tests (95 plugin tests). Installed on your Hermes machine and used to revoke the leftovers (2026-11-08).
- ✅ Forget Host removes the phone from the host (`device.unpair`); pairings get a descriptive name; `devices` shows when each was paired. Confirmed on your phone and Hermes machine 2026-11-08: after Forget Host and re-pairing, exactly one active device (`iPhone19,2 · iOS 27.0.1`); leftovers revoked. Plugin 98 tests, app 33.
- ✅ Signing team is now set in the project settings (your Personal Team), so it no longer gets lost when the project is regenerated. A command-line build for iPhone succeeds.

Done since: tapping a `lekora-pair://` link now starts pairing (bad links show a clear error); Keychain errors are readable; route-probe crash fixed. Event 1/2 gap is expected (ping and pong are stored on the host).

## Xcode issues cleared (2026-12-11)
- The QR scanner's deprecated camera-orientation calls use the current API (video rotation angle).
- Project settings updated to Xcode's recommendations (no old-style header search; upgrade check current).
- "Missing package product 'LiveKit'" in Xcode: LiveKit is downloaded and command-line builds work; the open Xcode window needs **File › Packages › Resolve Package Versions** once (or reopening the project) to see it.

## Open / known limits
- 🐞 **Fixed, needs your update (2026-11-08): pairing codes pointed at a dead port.** Creating an agent from the phone started a second copy of Lekora inside that agent's profile. That copy moved to port 40225 and saved it over the real port (45733), so every new code advertised a port nothing listened on. Your existing pairing kept working; only new codes broke. Fix: Lekora runs only from the default profile (other copies stay idle), one copy per machine (lock), and `hermes lekora pair` refuses to print a code for a port nothing answers on. Plugin 144 tests.
- ✅ Pairing by link (copied to the phone) confirmed on your iPhone 2026-11-08, after the dead-port fix.
- ✅ Encrypted connections (spec: `docs/encryption.md`): plugin-made certificate, fingerprint in the pairing code, phone accepts only that certificate, plain `ws://` refused on both sides. Confirmed on your iPhone and Hermes machine 2026-11-08.
- Known limits (by design, documented in the specs): agent routing uses Hermes internals (re-check after Hermes upgrades; the plugin falls back to Default-only if they change); agent display names come from their IDs.
