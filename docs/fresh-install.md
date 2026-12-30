# A brand-new Hermes, with no keys

What a new user gets, tested 2026-12-30 on a clean Hermes 1.1.2 (Mac, a pretend AI model, no keys), with the app in the simulator or a stand-in phone. "Fixed" means on `main`; the rest is open.

## Stops a new user
| What | State |
|---|---|
| Phones can't connect to Hermes on a Mac | Fixed |
| Agents have only Lekora's own tools | Fixed |
| Install refused: Lekora asks for Hermes below 1.0 | Open, patch tested |
| Install blocked: Hermes' safety scan mistakes the Vault's list of tunnel sites for a tunnel | Open |
| The install line hangs at `hermes gateway restart` when Hermes isn't a background service | Open: use `hermes gateway ensure` |
| No AI model: the first reply is terminal instructions, and Change fails | Open: point to Keys |

## Broken on Hermes 1.1.2
- One chat per agent; rename, delete and Hermes' search fail and can drop the connection.
- Analytics shows zero. MCP Servers doesn't open (Hermes removed its list of suggestions).
- Another plugin that holds replies back can read a private reply. Patch tested.
- The live call list, login cards, streaming for agents other than Default, message order. Patches tested.
- Results of cron jobs of agents other than Default don't arrive.
- New chats start with Hermes' "home channel" notice.

## Rough edges on every version
- Tables and code blocks aren't laid out in chats. Hermes' error texts name screens Lekora doesn't have.
- The app's update command fails: use `hermes plugins update lekora-platform`.
- A Fish key saved in Keys doesn't switch on Fish Live. Hear a Sample does nothing on Automatic.
- A good voice memo right after a silent one puts its words under the silent one.
- No way to add a model running on the user's own computer.

## Works with no keys (once there's an AI model)
Chat, files, 3D models, artifacts, projects, private projects, groups, the Board, cron jobs for Default, skills, Vault, Keys, approvals, web search, voice memos (the first takes about a minute, English only), spoken replies and calls with the free voice.

## What a key adds
- **An AI key:** replies at all; choosing models; costs.
- **ElevenLabs, Fish Audio or OpenAI:** more voices that start sooner. **Fish or OpenAI:** live voice calls.
- **An image service:** making pictures.
- **Fish Audio, a voice agent and a phone number:** private phone calls.
