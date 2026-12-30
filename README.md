<p align="center">
  <img src="app/Lekora/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="96" alt="">
</p>

<h1 align="center">Lekora</h1>

<p align="center">An iPhone app for <a href="https://github.com/NousResearch/hermes-agent">Hermes Agent</a>.</p>

<p align="center">
  <img src="docs/screenshots/home.png" width="24%" alt="Home: your agents, projects and recent chats">
  <img src="docs/screenshots/chat-brief.png" width="24%" alt="A morning brief, then asking the agent to reply to a friend">
  <img src="docs/screenshots/approval.png" width="24%" alt="An agent asking before it restarts the movie server">
  <img src="docs/screenshots/call.png" width="24%" alt="A hands-free call with an agent">
</p>

Text your Hermes agents like you'd text anyone else. They keep running on your own machine, and the app talks to them through a small plugin. There's no server in the middle and you don't need to turn on Hermes' API.

This is a personal project. It's still alpha, it isn't on the App Store, and it's not affiliated with Nous Research.

## Features

### Chats

Each agent can have a bunch of chats going at once. The ones you started on your computer or on Telegram show up too, and you can pick them up from your phone.

<p align="center">
  <img src="docs/screenshots/agent-page.png" width="24%" alt="An agent's page with its chats">
  <img src="docs/screenshots/desktop-chat.png" width="24%" alt="A chat started in the terminal, with a Continue Here button">
  <img src="docs/screenshots/slash.png" width="24%" alt="Slash commands">
</p>

### When an agent needs you

You get a card. Allow or deny a command, pick an answer, or type a login that goes straight into Hermes' vault. The agent never sees the password.

<p align="center">
  <img src="docs/screenshots/approval.png" width="24%" alt="Allow or deny a command">
  <img src="docs/screenshots/question.png" width="24%" alt="Picking a campsite pitch">
  <img src="docs/screenshots/login.png" width="24%" alt="A login card">
</p>

### Files and pages

Send photos and files both ways. Agents can also build things for you: web pages, documents, code, diagrams. Most of it opens in the app, including 3D models and CAD files.

<p align="center">
  <img src="docs/screenshots/file-chat.png" width="24%" alt="An agent sends an STL file">
  <img src="docs/screenshots/file-3d.png" width="24%" alt="The 3D model open in the app">
  <img src="docs/screenshots/artifact.png" width="24%" alt="A battery calculator an agent made">
</p>

### Voice

Send voice notes, have replies read back in your agent's Hermes voice, or call it and just talk. Calls use your iPhone's speech recognition and keep going with the screen locked. If you have an OpenAI or Fish Audio key, you can use their live voices instead.

### Groups and helpers

Put a few agents in one chat and @ the one you mean. When an agent splits a job up, you can watch the helpers work and stop any of them.

<p align="center">
  <img src="docs/screenshots/group.png" width="24%" alt="Three agents planning a dinner">
  <img src="docs/screenshots/helpers.png" width="24%" alt="Three helpers comparing internet plans">
</p>

### Projects, board and cron jobs

A project keeps its chats, tasks and files in one place. Hermes' kanban board and cron jobs are here too, and you can describe a new job in a sentence.

<p align="center">
  <img src="docs/screenshots/project.png" width="24%" alt="A camping trip project">
  <img src="docs/screenshots/project-files.png" width="24%" alt="The project's files">
  <img src="docs/screenshots/board.png" width="24%" alt="The kanban board">
  <img src="docs/screenshots/cron.png" width="24%" alt="Upcoming cron jobs">
</p>

### Settings you'd normally edit by hand

Switch models and set backups for when one fails. Choose who hosts your OpenRouter models. See what you're spending. Manage skills, MCP servers, logins and API keys.

<p align="center">
  <img src="docs/screenshots/settings.png" width="24%" alt="Chat settings">
  <img src="docs/screenshots/models.png" width="24%" alt="Choosing a model">
  <img src="docs/screenshots/model-hosts.png" width="24%" alt="Choosing who hosts a model">
  <img src="docs/screenshots/analytics.png" width="24%" alt="A week of spending">
</p>
<p align="center">
  <img src="docs/screenshots/vault.png" width="24%" alt="Saved logins">
  <img src="docs/screenshots/keys.png" width="24%" alt="API keys">
  <img src="docs/screenshots/skills.png" width="24%" alt="Skills">
  <img src="docs/screenshots/mcp.png" width="24%" alt="MCP servers">
</p>

### Also

- More than one Hermes machine in the same app
- Works offline. Messages you write with no signal go out when you're back
- Face ID lock, and [private chats](docs/private.md) behind a PIN
- Restart Hermes from your phone

## Install

You'll need:

- Hermes 0.22 or newer (below 1.0)
- A Mac with Xcode 27
- An iPhone on iOS 26 or newer
- The phone and the Hermes machine on the same Wi-Fi, or both on Tailscale

### 1. Add the plugin

On the machine that runs Hermes:

```bash
cp ~/.hermes/config.yaml ~/.hermes/config.yaml.pre-lekora && \
hermes plugins install howephillip/lekora#plugin/lekora --enable && \
hermes config set platforms.lekora.enabled true && \
hermes gateway restart && \
hermes lekora pair
```

This backs up your config, turns the plugin on and prints a QR code. It works on Linux, macOS, Windows (WSL) and a Raspberry Pi.

### 2. Build the app

```bash
git clone https://github.com/howephillip/lekora.git
open lekora/app/Lekora.xcodeproj
```

In Xcode, open the Lekora target's **Signing & Capabilities**, pick your team and change the bundle identifier to something of your own. Then select your iPhone and hit Run.

A free Apple ID works, but the app stops opening after 7 days and you have to run it again.

### 3. Pair

Open the app, scan the QR code and pick your agents. That's it.

<p align="center">
  <img src="docs/screenshots/welcome.png" width="24%" alt="The welcome screen">
  <img src="docs/screenshots/choose-agents.png" width="24%" alt="Picking your agents">
  <img src="docs/screenshots/menu.png" width="24%" alt="The side menu">
</p>

To remove a phone or uninstall, see [docs/install.md](docs/install.md).

## Not there yet

- No push notifications. New replies show up when you open the app.
- No iPad layout or Apple Watch app.

## How it works

The plugin connects to Hermes as a messaging platform, the same way Telegram or Slack do. The app connects to the plugin over an encrypted connection, using a certificate your machine makes itself, and it won't accept any other. Your chats and files are stored on your Hermes machine, and the phone keeps a copy. More in [docs/encryption.md](docs/encryption.md).

## Development

```
app/      SwiftUI app
plugin/   Hermes plugin (Python)
docs/     specs and protocol
tools/    demo host and scripts
```

Plugin tests:

```bash
cd plugin
python3 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
.venv/bin/python -m pytest
```

To try the app without Hermes, run `plugin/.venv/bin/python tools/readme_demo.py` and pair with the link it prints. All the screenshots here come from it, so the people and chats in them are made up.

## License

[PolyForm Noncommercial 1.0.0](LICENSE). Use it, change it and run it for yourself. Ask me first if you want to use it commercially.
