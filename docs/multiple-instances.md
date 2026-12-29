# Multiple Hermes instances (Phase 2, feature 7)

One app, several Hermes instances (e.g. one on a Pi, one on a Mac). The app calls them Hermes instances, not computers (owner, 2026-11-10). Each instance runs the plugin and is paired once; the app keeps a separate, encrypted connection to each, so one being off doesn't affect the others.

## What you see
- **Hermes Instances** (left menu › Hermes Instances; new look 2026-12-24): a card for each instance: its name, "Connected through home Wi-Fi" / "Tailscale", and its number of agents. One that isn't connected comes first, says why, and has **Try Again**. **Add an Instance** is the big button at the bottom; it opens the usual pairing (QR or link) as a sheet with Cancel, then Choose Agents if the instance has more than one.
- **An instance's page** (tap its card): its name and connection at the top; if it's not connected, why, **Try Again** and the Tailscale help; **Name** (tap to rename, only while connected); the space its files take; its addresses (home network, Tailscale, internet, or this device), the one in use ticked; and **Forget This Instance** (always asks first; removes only that instance from the phone, after asking it to remove this phone from its device list; its chats and files stay on the instance). This phone's copies of its files, and its artifacts' small pictures and first lines, are deleted with it; other instances' are never touched.
- **Opening a pairing link** (tapping it anywhere, or scanning it with the Camera app) asks first, over whatever is open: anyone can make such a link. It says where the link leads; the link doesn't carry the instance's name, so that shows once it's connected. If the link has the id of an instance you already have, it asks **Replace <name>?** and says that what you write to it would then go to the new address. Without a yes nothing is connected. Scanning or pasting in Lekora itself doesn't ask.
- **While Lekora tries again by itself**, "Not connected" and the reason stay as they are, here, in the left menu and on Home; only the button changes to "Trying…". "Connecting…" is only for the first try after opening the app.
- **Deleting an agent or a group** from Home says which instance it's on.
- **When an instance couldn't be told it was forgotten**, or no longer knows this phone, Hermes Instances says so at the top until you tap OK.
- **Agents list:** every agent from every instance.
  - **Sort by Recent** (default): one list, newest conversation first. Once there are two or more instances, each row shows the instance's name in small grey text after the agent's name ("Default · omacron").
  - **Group by Instance**: one section per instance, headed by its name and (when not connected) its status; no grey names on the rows.
  - The choice is in the "…" menu, shown once there are two or more instances. It's kept on the phone.
- **Add Agent (+)**: with several instances, asks which instance ("Add an Agent On").
- **Manage Agents** (left menu): for the instance chosen there.
- **Chat header**: with several instances, the instance's name sits under the agent's name. The back button's unread count includes the other instances' agents.
- **Avatars**: agents keep their look; colours on a later instance avoid the ones already used, so two "Default" agents differ.

## The side menu (2026-12-24)
- **Dragged out under the finger** (owner, 2026-12-29): on a first page (Home, Projects, Board, Cron Jobs, Analytics, Skills, MCP Servers, Vault, Keys, and Private's first page) a drag in from the left edge draws the menu out, the shade darkening with it; drag back to the left and it goes. Let go and it settles by where it is, or by the direction of a quick flick. Dragging the open menu left closes it the same way. Up-and-down scrolling and leftward row swipes are untouched. With Reduce Motion it still follows the finger, but doesn't slide by itself.
- On pages pushed deeper (a chat, a project, a detail page, in Private too) the same drag is **Back**, as before.
- **Over Private:** the same menu, only on Private's first page, never on the PIN screen. Choosing anything leaves Private (locking it, as Back does) and opens it; closing the menu leaves you in Private. No page is marked. Leaving Lekora takes the menu away with the rest.
- Each page is there **once**: Home, Board, Cron Jobs, Skills, MCP Servers, Analytics; then Settings: Your Name, Hermes Instances, Manage Agents.
- With several instances, the **instance those pages are for** is at the top, with its name and whether it's connected. Tap it to choose another. Choosing changes nothing on screen until you open a page. Home always shows every instance.
- The choice is remembered on the phone. If the page on screen belongs to another instance, the menu starts on that one. The page on screen is marked.
- With one instance there's nothing to choose, so nothing about it shows.
- Renaming an instance changes nothing about the choice. Forgetting the chosen one moves it to the first of the others; if its Board (or another of its pages) was open, Lekora goes Home.
- Under Hermes Instances it says when one isn't connected; under Your Name, the name.
- VoiceOver stays inside the menu while it's open (two-finger scrub closes it).

## The instance's name (owner's decision 2026-11-10: renamable)
- Shown name: the one chosen in the app, else the plugin setting `instance_name`, else its machine's network name (e.g. "omacron"; before, unnamed instances were all "Hermes").
- Renaming saves it **on the instance** (plugin store), so every phone and a new phone see it. Other connected phones update straight away.

## How it works
- **Phone:** one `GatewayClient` per instance (its own connection, cache file `chat-<instance id>.json`, unread, drafts, settings), held by `HostsModel`. Agents are identified by `(instance_id, profile_id)`.
- **Saved pairings:** keychain keys `host.<instance id>.<field>`, plus `hosts` listing them in pairing order. A pairing from before (plain keys) moves over automatically on first launch; nothing to redo.
- **Pairing an instance that's already paired** replaces its old pairing. A page or sheet of that instance that's open goes on with the new one (Board, Cron Jobs, Skills, MCP Servers and Analytics load again; what you typed in Add an Agent or New Group stays).
- **Messages for another instance** (wrong `instance_id`) are ignored.
- **Reconnects:** each instance on its own, 1.5 s after a dropped connection; an unreachable one is retried every 20 s while the agents list is showing, and all of them when the app comes back to the front.
- Across instances the list is ordered by message time (each instance's change numbers are its own).

## Protocol
`protocol.md` §10: `instance.rename`, `instance.changed`.

## Tests
- **Plugin** (`tests/test_instances.py`): default name is the machine's name; the app's name wins over the plugin setting across restarts; rename reaches every phone; bad names refused; new phones get the name.
- **App** (`MultipleComputersTests`): old pairing moves over; forgetting one keeps the other; both connect with two "default" agents kept apart (messages, colours, sending); newest first across instances; one offline doesn't stop the other; other instances' messages ignored; pairing a second keeps the first; re-pairing replaces; rename and rename from another phone; the instance's name wins on connect; forgetting one instance. An opened link connects only after a yes, warns before replacing, and an answer to an older link's question does nothing; a broken link asks nothing. Forgetting deletes only that instance's files (`FilesTests`) and pictures (`ArtifactKeepingTests`). The question itself hasn't been tried on screen yet.
- **App, menu and words** (`MultipleComputersTests`): how far the menu shows under a finger, where it settles, and which drags are its own (the gesture itself needs a try on screen); the chosen instance is kept while it exists and never points at nothing; the menu starts on the page's instance; a forgotten instance's page is left; what an instance says; not connected ones first; where Your Name isn't saved; the reason stays while it's tried again; an instance paired again is found by its id; the delete question names the instance; an address of this device.
- **Simulator** with the real plugin, two stand-in instances: migration from the old pairing, Add Hermes Instance (with and without choosing agents), rename, both layouts, instance tags and headers, sending to one instance only, Add Agent menu, relaunch reconnecting both.
