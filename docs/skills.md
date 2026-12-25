# Skills (Phase 8, feature 2)

## What the user sees
*(Rebuilt in Home's look, 2026-12-24: the goal is finding a skill and seeing what's on, at a glance.)*

- **Skills in the left menu** (owner, 2026-11-22: one page, not per agent). Hermes keeps skills per agent; the page shows every skill once, with the agents that have it.
- **Finding one:** search is always at the top (name, what it's for, category, or an agent's name). Nothing found: one tap looks for the same words in the catalog. Under it, chips with counts narrow the list (**All, Made Here, Catalog, Built In, Off**, only those that exist), and with several agents, their circles show one agent's skills.
- **The list:** what you made or added comes first (**Made Here**, **From the Catalog**, **From Lekora**: its lekora-tools skill, which gives every agent Lekora's artifacts and files, docs/agent-command.md), then what's **Built In** (ships with Hermes) by category. Long categories show the first few and **Show All**. Each row has a readable name ("Apple Notes" for `apple-notes`), what it's for and who has it; **Off** or **Off for Ted** when it's off. A built-in skill given to another agent still counts as built in.
- **A skill's page:** what it's for, where it came from, and the name agents know it by. Every agent has a switch, or **Add** when it doesn't have the skill (a catalog skill is installed for them by Hermes; any other is copied). The **…** next to an agent removes it from that agent; the **…** at the top adds it to everyone, turns it on or off for everyone, or removes it from everyone.
- **Off means off everywhere** (owner, 2026-11-22): the agent doesn't use it in any app (Lekora, Telegram…). Hermes' own `hermes-agent` skill can't be turned off or removed; Lekora's own is on/off only.
- **Instructions** are shown as readable text (headings, lists, tables, code), folded when long. Skills made here, and built-in ones, can be **edited**.
- **Adding:** the **+** button offers **Find in Catalog** and **New Skill**.
- **Find in Catalog:** search Hermes' skills catalog (official skills and community sources); official results come first, and ones you have say so. Before adding, Lekora shows **who made it** (official / trusted / community, in plain words) and **Hermes' safety scan** (owner, 2026-11-22): the verdict large, what it found (most serious first), and whether Hermes allows it. Hermes blocks what it finds dangerous; the user confirms the rest. Every agent gets it unless you choose otherwise; agents that have a skill by that name already are left alone.
- **New Skill:** **describe it**; Hermes' model drafts the skill, which the user can edit before saving, or **write it yourself** (owner, 2026-11-22). Name, what it's for (up to 60 characters) and instructions are separate fields; Lekora writes the file's header. Editing changes only what you changed; other lines in the header stay as they were. **Save** is always in reach.
- **Remove** (always confirmed): a catalog skill is uninstalled by Hermes; any other is moved to a backup on the Hermes instance (`<Hermes>/lekora-backups/skills/<agent>/`), never deleted outright. A built-in skill removed this way stays away (Hermes doesn't bring it back); turning it off is usually better.
- Changes reach the agent from its next message.

## How it works (plugin)
- **Reading** is read-only from the agent's own skills folder (`<agent home>/skills/**/SKILL.md`): name, description and category from each skill's header; where it came from from Hermes' own records (`.hub/lock.json` for the catalog, `.bundled_manifest` for built-in).
- **On/off (owner's rule 8 exception, 2026-11-22):** only `skills.disabled` in the agent's `config.yaml` is changed, through Hermes' own config writer, after a backup to `<Hermes>/lekora-backups/config/<agent>/` (the original copy kept forever plus the 10 newest), as for OpenRouter routing. Nothing else in the config is touched.
- **Catalog:** Hermes' own `skills search --json`; the pre-install scan is Hermes' own (`quarantine_bundle`, `scan_skill`, `should_allow_install`, as its dashboard does); install and uninstall are Hermes' own `hermes -p <agent> skills install <id> --yes` / `skills uninstall <name> --yes`, after the user's confirmation in the app.
- **New and edited skills** are written as `<agent home>/skills/[<category>/]<name>/SKILL.md`, checked against Hermes' rules (name: lowercase letters, digits, `-`, `_`, `.`, up to 64; description up to 60 characters; a header with both). An edited file's previous version is kept in the Lekora backup folder.

## Editing without surprises (2026-12-24)
- Saving looks at every agent's copy first. One that isn't the version you opened is shown next to yours, and you choose which stays. The updated plugin also refuses a save based on an older version (`SKILL_CHANGED`). The version before a save is kept as before.
- A new skill whose reply was lost is recognised when you tap Save again, instead of being refused as a double.
- The page loads again when the connection returns; an open editor stays as it is. Cancel asks before it drops what you typed.

## Protocol
See docs/protocol.md §25.

## Limits
- A skill's extra files (scripts, references) are kept but not shown or edited in the app.
- Edit saves one version for every agent with its own copy. When their copies differed, the one shown wins; each earlier version is kept in the backup folder.
