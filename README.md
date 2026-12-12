# Lekora

**A native iPhone app for your [Hermes](https://github.com/NousResearch/hermes-agent) agents.**

Lekora gives the agents you already run on Hermes a proper home on your phone. Chat with them like you would in Messages, approve what they want to do, send them off on errands, hear them talk back, and keep an eye on what it all costs. It sits on top of your existing Hermes: nothing about your setup has to change, and Hermes is never made to open an API.

> **Status: alpha.** Lekora isn't on the App Store yet; for now you build the app yourself in Xcode ([steps below](#getting-started)). Everything described here works and is in daily use; the project is now in fine-tuning. See [STATUS.md](STATUS.md) for exactly what's confirmed.

<p align="center">
  <img src="docs/screenshots/agents-list.png" width="23%" alt="The Agents list, with a group chat on top">
  <img src="docs/screenshots/chat-approval.png" width="23%" alt="An agent asking permission to run a command">
  <img src="docs/screenshots/delegation.png" width="23%" alt="An agent sending three helpers off at once">
  <img src="docs/screenshots/analytics.png" width="23%" alt="A week of spend, by day">
</p>

<sub>All screenshots in this README use a demo host with made-up agents and conversations (see <code>tools/demo_host.py</code>), so no real chats or accounts appear.</sub>

## Contents

- [How it works](#how-it-works)
- [Getting started](#getting-started)
- [What you can do with it](#what-you-can-do-with-it)
  1. [Start the day with a brief you didn't have to ask for](#1-start-the-day-with-a-brief-you-didnt-have-to-ask-for)
  2. [Let an agent do real work, with you in control](#2-let-an-agent-do-real-work-with-you-in-control)
  3. [Plan something together, with a little team](#3-plan-something-together-with-a-little-team)
  4. [Send helpers off while you get on with your day](#4-send-helpers-off-while-you-get-on-with-your-day)
  5. [Talk instead of type](#5-talk-instead-of-type)
  6. [Keep an eye on what it costs](#6-keep-an-eye-on-what-it-costs)
  7. [Teach your agents new tricks](#7-teach-your-agents-new-tricks)
  8. [Stay connected wherever you are](#8-stay-connected-wherever-you-are)
- [Everyday details](#everyday-details)
- [Works anywhere Hermes does](#works-anywhere-hermes-does)
- [Repository](#repository)
- [License](#license)
- [Security and privacy](#security-and-privacy)

## How it works

Two pieces:

| Piece | Where | What it does |
|---|---|---|
| **Lekora plugin** | Your Hermes machine | Connects to Hermes natively, as a messaging platform (like Telegram or Slack). No dependencies. |
| **Lekora app** | Your iPhone | The interface. Requires iOS 26 or newer. |

The plugin install is the only technical step. Everything else happens in the app, once, in its setup screens. Your chats, files, artifacts and settings are kept on your Hermes machine, so a new phone picks up where the old one left off.

## Getting started

You need Hermes 0.22 or newer (below 1.0), and your phone and Hermes machine on the same Wi-Fi or the same Tailscale network.

**1. Install the plugin** on the machine that runs Hermes:

```bash
cp ~/.hermes/config.yaml ~/.hermes/config.yaml.pre-lekora && \
hermes plugins install howephillip/lekora#plugin/lekora --enable && \
hermes config set platforms.lekora.enabled true && \
hermes gateway restart && \
hermes lekora pair
```

This backs up your config first, changes only two clearly labelled settings, and prints a pairing QR code.

**2. Build the app** (alpha only; an App Store release will replace this). You need a Mac with Xcode 27 and an iPhone on iOS 26 or newer:

```bash
git clone https://github.com/howephillip/lekora.git
open lekora/app/Lekora.xcodeproj
```

In Xcode, select the Lekora target, set your own team under Signing & Capabilities, choose your iPhone, and press Run.

**3. Pair.** Open the app and scan the code (or tap the pairing link). Then tell Lekora what your agents should call you, and pick which agents to show.

<p align="center">
  <img src="docs/screenshots/pair.png" width="30%" alt="The pairing screen">
  <img src="docs/screenshots/setup-agents.png" width="30%" alt="Choosing your name and your agents">
</p>

Full details, including removing phones and undoing the install, are in [docs/install.md](docs/install.md).

## What you can do with it

### 1. Start the day with a brief you didn't have to ask for

*Scenario: you want a short summary of your day waiting for you every weekday morning, and a wrap-up on Fridays.*

Hermes has its own scheduler. Lekora's **Cron Jobs** page (menu › Cron Jobs) shows every agent's scheduled jobs in plain words, so you never touch a cron expression. Results arrive in the agent's chat like any other message.

<p align="center">
  <img src="docs/screenshots/morning-brief.png" width="23%" alt="A scheduled morning brief in the chat">
  <img src="docs/screenshots/cron-list.png" width="23%" alt="Cron Jobs, grouped by agent">
  <img src="docs/screenshots/cron-detail.png" width="23%" alt="A job's schedule, next runs and what it asks">
  <img src="docs/screenshots/cron-drafted.png" width="23%" alt="A job drafted from a sentence">
</p>

- Each job shows when it runs ("Weekdays at 8:00 AM"), the next few runs, the last run and whether it worked, and where results go.
- **Swipe** a job to Run Now or Delete (swipe all the way to delete at once), or open it to pause it, edit it, or read the output of past runs.
- **Describe It:** type "Every Friday afternoon, remind me to send the weekly update to the team and list what I got done", tap **Draft It for Me**, and Hermes' model drafts the name, the instruction and the schedule. You check it, change anything, then tap Add. Nothing is made until you do.
- A simple picker covers the common cases (days of the week, a time); **Advanced** gives you the rest.

### 2. Let an agent do real work, with you in control

*Scenario: your laptop is almost full. You ask your agent to clear out old installers, and you stay in charge of what it actually runs.*

When Hermes pauses an agent to ask before doing something risky, a card appears in the conversation instead of a wall of text. You see exactly what it wants to run, why it's asking, and a countdown. **Deny** (optionally with a reason the agent sees) or **Allow**. The "…" button offers **Allow for This Chat** and **Always Allow** (which asks you to confirm first). Afterwards the card shows the outcome, and the agent carries on.

<p align="center">
  <img src="docs/screenshots/chat-approval.png" width="23%" alt="The agent asks to delete a folder, with the command and why">
  <img src="docs/screenshots/approval-options.png" width="23%" alt="More ways to allow">
  <img src="docs/screenshots/chat-approved.png" width="23%" alt="After allowing: the agent reports 2.3 GB freed">
</p>

You decide how much to be asked. In Chat Settings, **Approvals** can be Ask Me, Smart or Never Ask for an agent, and **Auto-Approve** lets one chat run risky commands without asking (it asks you to confirm first, and a small amber **Auto** badge shows in the chat while it's on).

<p align="center">
  <img src="docs/screenshots/settings-top.png" width="23%" alt="Chat Settings: model, memory use and cost">
  <img src="docs/screenshots/settings-agent.png" width="23%" alt="Personality, approvals and voice settings">
  <img src="docs/screenshots/settings-personality.png" width="23%" alt="Choosing a personality">
  <img src="docs/screenshots/settings-actions.png" width="23%" alt="New Chat, Compress, Retry and Undo">
</p>

### 3. Plan something together, with a little team

*Scenario: you're planning a slow weekend by the coast and want a few agents to help.*

**One agent, with decisions on cards.** Ask for a plan and the agent can stop and ask you a real question. Questions show as cards with a button per option (or ticks, if you can pick several), **Other…** for your own answer, or an answer box. Tap once and the agent carries on. Here it then builds the finished itinerary as an **artifact**: a web page, document, diagram, code or interactive component that opens in the app as its own page, with a preview right in the chat.

<p align="center">
  <img src="docs/screenshots/chat-question.png" width="23%" alt="The agent asks which day you want the kayak outing">
  <img src="docs/screenshots/chat-artifact.png" width="23%" alt="You answered, and the itinerary arrives as a page">
  <img src="docs/screenshots/artifact-viewer.png" width="23%" alt="The itinerary open as a page">
  <img src="docs/screenshots/artifact-change-menu.png" width="23%" alt="Edit it yourself or ask the agent">
</p>

Every change to an artifact is a **new version**; earlier ones are kept (use the version arrows, and **Show Changes** to see what was removed and added). **Edit it yourself** in a real code editor, or **ask the agent**. In code and text you can tap a line (or a range) to add a **comment**, then **Review & Send** all your comments at once. Share an artifact as the file itself or as a PDF.

<p align="center">
  <img src="docs/screenshots/artifact-editor.png" width="23%" alt="Editing the page's code yourself">
</p>

**Several agents at once.** Make a **group** (the **+** button › New Group), pick two or more agents, and talk to them together. Everyone answers when you don't @mention anyone; **@name** talks to one or a few, and a reply from an agent shows who said it. Agents can bring each other in too: here Juniper asks Atlas to check the cliff walk, and Atlas answers.

<p align="center">
  <img src="docs/screenshots/group-new.png" width="23%" alt="Making a group from three agents">
  <img src="docs/screenshots/group-chat.png" width="23%" alt="Scout, Juniper and Atlas answer together">
  <img src="docs/screenshots/group-mention.png" width="23%" alt="Typing @ suggests who to talk to">
  <img src="docs/screenshots/group-settings.png" width="23%" alt="Group settings, with each agent's model and cost">
</p>

Each agent sees what the others said since its last turn, and one with nothing to add stays quiet. Everything a one-to-one chat can do works in a group: streaming, approval and question cards, artifacts and files. In an agent's own chat, typing "@" and another agent's name offers to start a group from that conversation. Group settings let you add or remove agents and show each one's model, context, tokens and cost.

### 4. Send helpers off while you get on with your day

*Scenario: you need three coffee suppliers compared for the office. That's three jobs that can happen at the same time.*

When an agent delegates, a **Delegated** card appears in the chat showing who has what, live: waiting, working (and what it's doing now), blocked (with the reason), finished. Helpers can be copies of the agent working in parallel, or other agents it hands a task to through Hermes' board. The agent stays free to talk while they work, and tells you in the chat when they're back.

<p align="center">
  <img src="docs/screenshots/delegation.png" width="23%" alt="Three helpers working at once, with Stop All">
  <img src="docs/screenshots/delegation-detail.png" width="23%" alt="One helper's task, with Stop">
  <img src="docs/screenshots/delegation-done.png" width="23%" alt="All finished, and the agent's comparison">
</p>

Tap a helper to see its whole task and result, **Stop** one, or **Stop All**. The **Board** (menu › Board) is Hermes' own kanban board, with every task, who's working on what, and its run history. Create, edit, comment, move, assign, archive and stop tasks from the phone; it refreshes by itself as agents work.

<p align="center">
  <img src="docs/screenshots/board.png" width="23%" alt="The board, grouped by status">
  <img src="docs/screenshots/board-task.png" width="23%" alt="A running task, with Stop">
</p>

### 5. Talk instead of type

*Scenario: you're cooking, walking, or driving, and want to hand something over without looking at a screen.*

- **Voice notes.** With nothing typed, the message bar shows a waveform button. Hold it for half a second (a ring fills, so a stray tap does nothing), then talk. Let go to review: play it back, add more, send or discard. Your note shows as a voice bubble with what Hermes heard in small print underneath.
- **Hear replies.** Tap the speaker under any reply to hear it. Or turn on **voice replies** (the waveform button at the top of a chat): replies then arrive as streamed voice notes in the agent's own Hermes voice, with the text underneath. Choose plain **Voice** or **Personality Voice**, where the agent writes the way it talks. Agents without a Hermes voice use your iPhone's voices, which you pick in Chat Settings.
- **Calls.** Tap the **headphones** button for a hands-free conversation, full screen like a phone call. Just talk: when you stop, your words go to the agent (recognised on your iPhone, so there's no upload) and it answers out loud. Talk over it to interrupt. It keeps going with the screen locked, and the agent knows it's a live call, so it keeps replies short and hands longer work to a background task while you keep talking.

<p align="center">
  <img src="docs/screenshots/voice-note.png" width="23%" alt="Recording a voice note">
  <img src="docs/screenshots/voice-note-review.png" width="23%" alt="Review a voice note before sending">
  <img src="docs/screenshots/settings-voice.png" width="23%" alt="Voice replies: off, to my voice notes, always">
  <img src="docs/screenshots/call-listening.png" width="23%" alt="A hands-free call with Juniper">
</p>

Calls can also use a live voice engine (GPT-Live or Fish Live 3) for near-instant replies, if you've set one up on your Hermes instance; you can switch engine mid-call.

### 6. Keep an eye on what it costs

*Scenario: you've got several agents, several models and a few scheduled jobs. Where is the money going, and can it go further?*

**Analytics** (menu › Analytics) shows spend and tokens for today, 7 or 30 days: a daily chart, then breakdowns **by agent**, **by model**, and **by where it came from** (your chats, scheduled jobs, board workers, helpers, background tasks). Under **Accounts** it also shows what your providers themselves report (balance, key limits, spend), the same figures as Hermes' own `/usage`. Everything is read from Hermes; Lekora stores nothing.

<p align="center">
  <img src="docs/screenshots/analytics.png" width="23%" alt="Seven days of spend">
  <img src="docs/screenshots/analytics-breakdown.png" width="23%" alt="Spend by where it came from and by model">
  <img src="docs/screenshots/analytics-accounts.png" width="23%" alt="Your provider account's real figures">
</p>

**Choose the right model for the job.** Tap the **chip** button in a chat (or type `/model`). **Choose a Model…** opens a searchable list of every model your Hermes can use, grouped by provider, each with its **price** per million tokens, context size, and badges for reasoning and image reading. If Hermes flags a model (for example, an expensive one), the app asks "Switch anyway?" first.

<p align="center">
  <img src="docs/screenshots/model-card.png" width="30%" alt="The model card in the chat">
  <img src="docs/screenshots/model-picker.png" width="30%" alt="The searchable model list with prices">
</p>

**OpenRouter, in depth.** If you use OpenRouter, the picker can **browse its whole catalogue** of tool-capable models with live prices: search, sort (by maker, cheapest, newest, largest context) and filter (free, reasoning, reads images). Tap a model to use it for this session only, always for this agent, or open **Advanced…**.

<p align="center">
  <img src="docs/screenshots/openrouter-browse.png" width="23%" alt="Browsing OpenRouter models">
  <img src="docs/screenshots/openrouter-filters.png" width="23%" alt="Sort and filter">
  <img src="docs/screenshots/openrouter-search.png" width="23%" alt="Searching the catalogue">
  <img src="docs/screenshots/openrouter-choose.png" width="23%" alt="Session only, always, or Advanced">
</p>

Advanced shows **every company hosting the model**, cheapest first, with prices, uptime, region and setup. You choose which hosts OpenRouter may use for it: **Balanced**, **Cheapest**, **Fastest**, **One Host**, **Prefer These** or **Only These**, with an optional **No training on my data**. Saving changes only that model's routing in that agent's Hermes settings; the app asks you to confirm and a backup is kept first.

<p align="center">
  <img src="docs/screenshots/openrouter-advanced.png" width="23%" alt="A model's details and routing">
  <img src="docs/screenshots/openrouter-routing.png" width="23%" alt="Routing choices">
  <img src="docs/screenshots/openrouter-hosts.png" width="23%" alt="Hosts for a model, cheapest first">
  <img src="docs/screenshots/openrouter-confirm.png" width="23%" alt="Confirming a routing change">
</p>

### 7. Teach your agents new tricks

*Scenario: you want an agent that can read PDFs, or one that can see your issue tracker.*

**Skills** (menu › Skills) lists every skill once, with the agents that have it. Turn one off or on, open it to read or edit its instructions, add it to another agent, or remove it. **Find in Catalog** searches Hermes' skills catalog; before anything is installed, Lekora shows who made it (official, trusted, community) and **Hermes' safety scan** of it, and you choose which agents get it. **New Skill** lets you describe one in a sentence and have Hermes' model draft it, or write it yourself.

<p align="center">
  <img src="docs/screenshots/skills.png" width="23%" alt="Skills, with the agents that have each">
  <img src="docs/screenshots/skills-catalog.png" width="23%" alt="Searching the catalog">
  <img src="docs/screenshots/skills-scan.png" width="23%" alt="Hermes' safety scan before installing">
</p>

**MCP servers** (menu › MCP Servers) give agents extra tools: an issue tracker, a design tool, your notes, your own services. One page shows every agent's servers once. Switch one on or off per agent, add it to another agent (keys and sign-in are shared on your instance), test the connection, or remove it. Add servers from Hermes' catalog, the public MCP registry (not vetted, and marked so), or your own address, and sign in to accounts right on the phone.

<p align="center">
  <img src="docs/screenshots/mcp.png" width="23%" alt="MCP servers across your agents">
  <img src="docs/screenshots/mcp-server.png" width="23%" alt="One server: which agents have it, and Test Connection">
  <img src="docs/screenshots/settings-tools.png" width="23%" alt="Tools in Lekora Chats">
</p>

Under **Chat Settings › Tools in Lekora Chats** you choose which of Hermes' built-in toolsets (the task board, web search, files, terminal…) an agent has in Lekora chats, or copy what it has on Telegram. Every agent can also make artifacts and send files through a small `lekora` command Lekora gives it.

### 8. Stay connected wherever you are

*Scenario: you leave the house, the Wi-Fi drops, or Hermes restarts mid-conversation.*

- **Offline mode.** You stay in your chats with everything kept on the phone, and the header says "Offline". Messages you write show "sends when connected", survive quitting the app, and go out by themselves, once. Lekora retries every few seconds and is back moments after Hermes is.
- **Tailscale.** The instance sends its current addresses every time you connect, so turning Tailscale on later, or a new home IP, never needs re-pairing. If you can't connect and your instance is on Tailscale but your phone isn't, Lekora says so and opens the Tailscale app for you.
- **Several Hermes instances.** Pair more than one (say, one on a Raspberry Pi and one on a Mac). Each connects on its own, so one being off doesn't affect the others. The Agents list shows every instance's agents, by recent conversation or grouped by instance.
- **Past chats.** An agent can have many conversations. The chat shows only the current one (so long-used agents stay fast), earlier ones fold away into **Past Chats** where you can search every message, read them, or continue one.

<p align="center">
  <img src="docs/screenshots/offline.png" width="23%" alt="Writing a message while offline">
  <img src="docs/screenshots/instances.png" width="23%" alt="Hermes Instances">
  <img src="docs/screenshots/manage-agents.png" width="23%" alt="Choosing which agents show on this phone">
  <img src="docs/screenshots/menu.png" width="23%" alt="The menu: Board, Cron Jobs, Skills, MCP, Analytics">
</p>

## Everyday details

- **Slash commands that suggest themselves.** Type `/` and the agent's real commands appear above the message bar with their descriptions: Hermes' built-ins, your skills, plugin commands and your own `quick_commands`. Keep typing to narrow the list; commands with fixed options offer them next.

  <p align="center">
    <img src="docs/screenshots/slash-commands.png" width="30%" alt="Slash command suggestions">
    <img src="docs/screenshots/slash-options.png" width="30%" alt="Options for /reasoning">
  </p>

- **Streaming chat.** Replies stream in word by word, with a live "thinking" line ("Searching the web…") showing what the agent is doing. Drag the chat left to see the time of every message.
- **Files both ways.** The **+** next to the message box attaches photos, a new photo, or files (up to 100 MB each); you can also paste photos and files into the bar. Photos show as pictures and other files as rows that open in Apple's preview. Agents send files back too. Files are kept on your Hermes instance.
- **Copy and share.** Long-press a message or voice note to Copy, Select Text or Share.
- **Your agents, your way.** Each agent has its own animated avatar. Add and delete agents from the phone (it asks first, keeps a backup, and never deletes `default`). **Your Name** (menu) is what your agents call you instead of "Lekora".

  <p align="center">
    <img src="docs/screenshots/your-name.png" width="23%" alt="Telling agents what to call you">
    <img src="docs/screenshots/settings-newchat.png" width="23%" alt="Starting a new chat asks first">
  </p>

## Works anywhere Hermes does

Linux, macOS, Windows/WSL, Raspberry Pi or a VPS. The plugin uses only the Python standard library, picks its own free port, and keeps its data in Hermes's own folder.

## Repository

- `app/`: the SwiftUI iPhone app
- `plugin/`: the Hermes plugin (Python) and its tests
- `docs/`: specs, protocol, data model, decisions
- `tools/demo_host.py`: a pretend Hermes with made-up agents, used to make the screenshots above
- `STATUS.md`: live progress

## License

Lekora is source-available under the [PolyForm Noncommercial License 1.0.0](LICENSE). You're free to use, run and modify it for personal, hobby, research and other noncommercial purposes. Commercial use needs written permission from the author.

## Security and privacy

- Every connection is encrypted with a certificate your machine creates itself. The pairing code carries its fingerprint, and the phone accepts only that certificate; plain connections are refused.
- Pairing codes work once and expire in 30 minutes. Phones can be listed and revoked with `hermes lekora devices`.
- Lekora never writes to Hermes config outside its own labelled sections, backs up before any change, and confirms before deleting anything.
- Your chats, files and settings stay on your Hermes machine; the phone is a cache. Nothing goes to a Lekora server, because there isn't one.

More in [docs/encryption.md](docs/encryption.md).
