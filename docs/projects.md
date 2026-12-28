# Projects

Owner's request (2026-12-27; drawing approved 2026-12-28): a project gathers what you already have (chats, tasks, files and the agents on them), in its own area, full enough to be useful without being overwhelming, and you can send it out (email, Notes, Drive).

## What it is
- A name, an emoji and an optional one-line goal. Shared by every agent on a Hermes instance; a chat belongs to at most one project.
- **Chats** are put in by you (or started in the project). Following a chat means following it when Hermes compresses or continues it under a new id.
- **Files** are not put in: they are the files sent in the project's chats.
- **Tasks** are Board tasks you add, plus the hand-offs made in the project's chats (they appear by themselves).
- Deleting a project removes only the grouping. Chats, tasks and files stay.
- **What agents are told** (owner, 2026-12-28): every chat in a project, started there or added later, has the project's name and goal passed to its agent, as Hermes' per-turn chat instruction (never in the user's message), from its next message until the chat is taken out. Chats outside a project have nothing added.

## Screens (the approved drawing)
- **Home:** a **Projects** row of cards between the agents and the chats: emoji, name, one status line ("1 needs you", else "2 working", else "6 of 10 done"), a thin progress bar. Only when there is a project: with none, Home looks as before. A chat row in a project carries a small chip (emoji and name).
- **Side menu:** **Projects**, under Home: every project as a card, and **New Project** (an empty one, filled afterwards). Not shown with a plugin from before projects.
- **Project page:** emoji, name, goal; the agents' faces; "6 of 10 tasks done"; a **Needs you** card when something waits (a permission or question card in a project chat, or a blocked task), with **Answer** going there; tabs **Chats · Tasks · Files**; **New Chat in This Project** (pick the agent if there is more than one). The "…" menu: Rename and Goal, Add Task from Board, Send Project…, Delete Project….
- **Inside a chat:** under the agent's name, "<emoji> <project> ›" opens the project.
- **Add to Project:** one more line in the menu that press-and-hold on a chat row already opens (Home, All Chats), after Rename. A sheet lists the projects (a tick on the current one; tap it again to take the chat out), **New Project from This Chat**, **Done**.
- **A first project:** from the side menu's Projects (owner, 2026-12-28), or from a chat ("Add to Project" › "New Project from This Chat"). With projects, Home's Projects row ends in a small **+**.
- **Send Project…:** the iPhone's share sheet with a readable summary (name, goal, tasks and where each stands, chat titles) and the project's files, so it can go to Mail, Notes, Drive or any app. Notion, Google Sheets and other services: ask an agent that has that service connected (MCP).

## Hermes side
The truth is in Lekora's store on the Hermes machine (`lekora.db`), never only on the phone; every record carries `instance_id` and `profile_id` (a project's is the agent it was started from, else `default`). Nothing is written to Hermes' config, chats or board.

## Protocol
`protocol.md` §33.

## Tests
Plugin: `tests/test_projects.py` (fake Hermes) and `tests/test_projects_hermes.py` (real Hermes, throwaway home). App: `LekoraTests/ProjectsTests.swift` against the fake host.
