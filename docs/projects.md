# Projects

Owner's request (2026-12-27; drawing approved 2026-12-28): a project gathers what you already have (chats, tasks, files and the agents on them), in its own area, full enough to be useful without being overwhelming, and you can send it out (email, Notes, Drive).

## What it is
- A name, an emoji and an optional one-line goal. Shared by every agent on a Hermes instance; a chat belongs to at most one project.
- **Chats** are put in by you (or started in the project). Following a chat means following it when Hermes compresses or continues it under a new id.
- **Files** are the ones you add to the project, the files sent in the project's chats, and the documents (artifacts: the cards an agent makes) from those chats.
- **Tasks** are Board tasks you add, plus the hand-offs made in the project's chats (they appear by themselves).
- Deleting a project removes only the grouping. Chats, tasks and files stay.
- **What agents are told** (owner, 2026-12-28): every chat in a project, started there or added later, has the project's name and goal passed to its agent, as Hermes' per-turn chat instruction (never in the user's message), from its next message until the chat is taken out. Chats outside a project have nothing added.

## Adding your own files (owner, 2026-12-28)
"I would like to be able to add files from different sources… my Google Drive, Dropbox, Box, my phone… also just want to create a text file… and be able to add a file from the project to the chat."

- **Files tab › Add:** **Choose Files** (the iPhone's Files picker: On My iPhone, iCloud Drive, and Google Drive, Dropbox, Box or OneDrive once their apps are installed and switched on in Files), **Photo Library**, **Take Photo**, **New Text File**. No sign-ins and no new accounts in Lekora. A copy is taken: later changes in Drive or Dropbox don't follow.
- **Getting to Drive or Dropbox** (owner, 2026-12-28: the picker opened on On My iPhone): no app can make the picker open on its list of places. So **Choose Files** says "Google Drive, Dropbox" under it, and the first time a short note says to tap Browse until Locations shows and, if a service isn't listed, ••• › Edit to switch it on. Same in a chat's **+**; a Board task's **Files** button shows the same note.
- **New Text File:** a name and the words; saved as Markdown (`.md`) unless the name ends otherwise. A text or Markdown file you added can be edited later.
- A file you added: tap to open; press and hold for **Edit** (text), **Remove from Project** (asks first). Removing takes it off the project even if it was also sent in one of its chats, until you add it again. Files you never added, only sent in chats, can't be removed here.
- A file you sent in a chat isn't shown as the agent's work.
- **Documents** (owner, 2026-12-28: "that's going to be very important for projects"): a document card made in any of the project's chats shows in the Files tab by itself, always its latest version; tap opens it as in the chat. Every agent in the project can read it, whoever made it. **Send Project…** includes them, and **From Project** can attach one (as a file of its latest version; the project doesn't list that copy a second time). Only the agent that made it can change it. A document belongs to the project where an agent made or changed it: editing it yourself in another chat doesn't move it there.
- Deleting an agent keeps the files other agents' chats still show.
- **What agents are told** also lists, by name, the files you added and the documents (owner, 2026-12-28: "Yes, list them").
- **In a chat in a project:** the **+** by the message box has **From Project**: pick one or more of the project's files and they go with your message like any attachment.
- **Agents:** a real tool, `lekora_project_files` (the `lekora project-files` command for agents without plugin tools), lists the files of the project the current chat is in and reads them.
- Limits: 100 MB a file, 200 added files a project. Added files are kept on the Hermes machine; removing one from a project, or deleting the project, only takes it off the project.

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
