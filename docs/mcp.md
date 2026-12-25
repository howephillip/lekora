# MCP servers (Phase 8, feature 3)

MCP servers give agents extra tools: Linear, Figma, Notion, your own services. Hermes keeps them per
agent, in each agent's `config.yaml` (`mcp_servers`).

## Owner's choices (2026-11-22)
- **One page for all agents**, in the left menu, like Skills.
- **Changes are allowed** (rule 8 exception, like skills on/off). Adding, removing and on/off go
  through Hermes' own MCP helpers. The agent's `config.yaml` is backed up first, and only that
  server's entry is touched. Removing is always confirmed.
- **Library:** Hermes' own catalog (Nous-approved), plus the **official public MCP registry**,
  clearly labelled **Not vetted**, plus **Add your own** (by URL or command).
- **Sign-ins happen in the app** and are stored on the Hermes instance:
  - API keys go into the agent's own `.env` through Hermes, and are never sent back to the phone.
  - Account sign-ins (OAuth) open on the phone. The tokens are saved by Hermes on the instance.

## What the user sees (rebuilt in Home's look, 2026-12-24)
- **Left menu › MCP Servers.** One line says what they are: extra tools your agents can use. Then each
  server once, as a card:
  - **Needs You** first: an agent uses it but still has to sign in. **Sign In** is on the card; you sign
    in once for every agent that's waiting.
  - **Ready to Use**, then **Off** (no agent has it on; faded, with an "Off" tag). A server that's off
    for an agent never asks that agent to sign in.
  - On the card: a tile with its first letter in a colour of its own, its name as people write it ("PayPal"),
    what it is, where it came from (**Hermes Catalog** / **Public Registry** and **Not vetted** / **Added by you**),
    and the bots of the agents that have it (faded where it's off).
  - **Search** from 6 servers; the agents as circles (tap one to see only its servers) from 3.
- **Open a server.** From the top:
  - **How it's doing**: Sign In Needed, On, or Off, in words, with **Sign In** when needed and
    **Test Connection**. The test says "It works" with its tools a tap away, or why it failed in plain
    words, with Hermes' own text a tap away ("What Hermes said").
  - **Not Vetted**, in a warning card, for one from the public registry.
  - **Agents**: every agent, with a switch, or **Add** for those without it (any keys and sign-in are
    shared from an agent that has it). **Remove** is in the agent's "…" menu and always asks first. What
    goes wrong for an agent is said in its row. When several agents wait, each also has its own Sign In.
  - **Details** at the end: where it's from, its name in Hermes, how it's let in, its address or command.
- **+ (bottom right) › three ways to add**, each with what it is:
  - **Hermes Catalog** (vetted by Nous): search; each says what it takes (a sign-in, a key, nothing) and who has it.
  - **Public Registry** (Not vetted: said on the way in, on every result and before adding): searches when you
    stop typing or tap Search; what can't run here comes last, with the reason.
  - **Add Your Own**: **Web Address** or **Command**. A command says plainly that it starts a program on the
    Hermes instance that can do what Hermes can. Settings are a name and a hidden value; several can be
    pasted at once, one `NAME=value` on each line.
- **Adding.** Any keys it needs (what each is for; saved on the Hermes instance, never shown again), and which
  agents get it (all by default). The Add button stays at the bottom. A registry server shows its exact name,
  version and maker's page first, and says so when it runs a program.
- **Then what happened**: ready with its tools; or **One More Step** with a big **Sign In** (once, shared with
  the other agents you picked) and Later; or which agents it couldn't be added for, and why.
- A catalog server that can only be set up on the Hermes instance shows the command to run there instead of Add.
- **When changes take effect.** Hermes connects new servers within a minute. Open chats get the new
  tools on their next message.
- **Code:** `Views/MCP/`: `McpView` (list), `McpDetailView`, `McpAddSheet` (the three ways), `McpAddView`,
  `McpSignIn`, `McpPieces` (looks), `McpText` (order and words; tested in `McpTests`).

## How it works (plugin)
- `mcp.py` holds the logic; `hermes_mcp.py` holds the Hermes glue. Every call runs inside the agent's
  own profile (`_profile_runtime_scope`), so config, `.env` and sign-in tokens are that agent's.
- **Listing** reads each agent's `mcp_servers` with Hermes' own reader. Secrets are never sent to the
  phone: values are shown as "set" or "missing".
- **Hermes catalog:**
  - read with `list_catalog()`;
  - secret values are saved with `save_env_value` before the install;
  - the install is Hermes' own `install_entry(entry, preloaded_env=…)`, which keeps secrets as
    `${VAR}` in `config.yaml`.
- **Registry:**
  - `GET https://registry.modelcontextprotocol.io/v0/servers?search=…&version=latest`.
  - A remote (`streamable-http` / `sse`) becomes a `url` server, with any headers it needs.
  - A package becomes a command server:
    - npm becomes `npx -y <package>@<version>`;
    - PyPI becomes `uvx <package>==<version>`;
    - OCI becomes `docker run -i --rm <image>`.
  - A package is offered only when that runner exists on the Hermes machine.
  - Required settings become fields in the app. Secret ones are stored in `.env` as `${VAR}`.
- **Your own:** a URL (optional bearer token, stored by Hermes as `MCP_<NAME>_API_KEY`), or a command
  with arguments and settings.
- An address that serves the older SSE style (registry type `sse`, or a path ending in `/sse`) is saved with `transport: sse`. Without it Hermes speaks the newer style and the server answers "Not Found". Hermes' own catalog entry for PayPal lacks this (owner's test, 2026-11-22). An entry saved without it is repaired when it's signed in, tested or added again, after a backup.
- Every save goes through Hermes' `_save_mcp_server`, which applies Hermes' own safety check
  (`validate_mcp_server_entry`). A rejected server is not saved.
- **On/off** sets `enabled`. **Remove** uses Hermes' `_remove_mcp_server`.
- **Before every change** the agent's `config.yaml` is backed up to
  `<Hermes>/lekora-backups/config/<agent>/`. The original is kept forever, plus the 10 newest.
- **Test** uses Hermes' own probe, `_probe_single_server`, which returns the tools or the reason it failed.
- **Sign-in:** Hermes' own OAuth worker runs with a Lekora flow.
  1. The plugin gives the phone the authorization address.
  2. The phone opens it, with `lekora://mcp-oauth` as the return address, in the system sign-in sheet.
  3. If the service refuses that address, the phone retries with `http://127.0.0.1:53682/callback`
     in an in-app browser that catches the return.
  4. The code and state go back to the plugin. Hermes checks the state, exchanges the code and saves
     the tokens in that agent's `mcp-tokens/`.
- **Sharing.** Giving a server to another agent copies its entry, and copies the secret values it
  refers to and its sign-in files on the instance, from the agent that has it. Nothing passes through
  the phone.
- **After a change**, Lekora asks Hermes to reconnect that agent's servers and refresh its open chats
  (Hermes' own MCP reload).

## Coming back from the sign-in page (2026-12-24)
If the connection is down when the sign-in page returns, the button says "Reconnecting…", Lekora connects again (for up to 2 minutes) and hands over the same sign-in. The plugin keeps a finished sign-in's outcome for 10 minutes, never its code, so a second try gets the same answer. With an older plugin, Lekora looks at the server list to see whether it worked; when the agent was signed in before, or that isn't known, it says it can't tell. A server's page loads again when the connection returns.

## Protocol
See docs/protocol.md §26.

## Limits
- A registry package needs its runner (`npx`, `uvx` or `docker`) on the Hermes machine. Otherwise
  the app says what's missing.
- Servers that only work with a sign-in client registered in advance (e.g. Asana) finish their
  sign-in on the Hermes machine. The app says so.
- Servers that other Hermes plugins provide are not in the agent's config, so they aren't listed.
