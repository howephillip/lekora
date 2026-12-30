# A brand-new Hermes, with no keys

What a new user gets, tested 2026-12-30 on a clean Hermes 1.1.2 (Mac, a pretend AI model, no keys), with the app in the simulator or a stand-in phone. "Fixed" means on `main`; the rest is open.

## Stops a new user
| What | State |
|---|---|
| Phones can't connect to Hermes on a Mac | Fixed |
| Agents have only Lekora's own tools | Fixed |
| Install refused: Lekora asks for Hermes below 1.0 | Fixed |
| Install blocked: Hermes' safety scan mistakes the Vault's list of tunnel sites for a tunnel | Fixed: the list no longer names them; a site name made up by a machine is never taken for the owner's |
| The install line hangs at `hermes gateway restart` when Hermes isn't a background service | Fixed: `hermes lekora pair` turns Lekora on and starts Hermes. One line, 18 seconds, no questions |
| No AI model: the first reply is terminal instructions, and Change fails | Open: point to Keys |

## Was broken on Hermes 1.1.2, now fixed
- One chat per agent; rename, delete and Hermes' search. Analytics. MCP Servers.
- Another plugin that holds replies back could read a private reply.
- The live call list, login cards, streaming for agents other than Default, message order.
- Results of cron jobs of agents other than Default. The "home channel" notice in new chats.

## Rough edges on every version
- Tables and code blocks aren't laid out in chats. Hermes' error texts name screens Lekora doesn't have.
- Hear a Sample does nothing on Automatic.
- A good voice memo right after a silent one puts its words under the silent one.
- No way to add a model running on the user's own computer.

## Works with no keys (once there's an AI model)
Chat, files, 3D models, artifacts, projects, private projects, groups, the Board, cron jobs for Default, skills, Vault, Keys, approvals, web search, voice memos (the first takes about a minute, English only), spoken replies and calls with the free voice.

## What a key adds
- **An AI key:** replies at all; choosing models; costs.
- **ElevenLabs, Fish Audio or OpenAI:** more voices that start sooner. **Fish or OpenAI:** live voice calls.
- **An image service:** making pictures.
- **Fish Audio, a voice agent and a phone number:** private phone calls.
