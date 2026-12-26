# Board (Phase 6, feature 1; rebuilt 2026-12-24)

First request (2026-11-15): a menu at the top left of the home screen opens a left pane holding the Board, Settings and future features (learning from Hermex, not copying it), with every action on the board available. Rebuild (owner, 2026-12-24): the first Board was "all suit and tie and kind of hard to see at a glance everything, search, etc."; it must be a much better kanban with all of Hermes' features, in the look of Home (`home-feed.md`).

## What the board is
Hermes' own kanban board, as Hermes keeps it (its main board, plus any others). Boards are shared by every agent on the instance. Lekora reads and changes them only through Hermes' own kanban code (`hermes_cli.kanban_db` and the handlers of Hermes' dashboard), so its dispatcher, rules and history stay correct. Lekora stores nothing about the board; the truth is on the instance. A Hermes version without one of the features refuses that one thing in plain words and the rest keeps working.

## The Board page
Opened from the menu. Home's canvas, soft cards, agents' bots, glass only on controls.

- **Search** at the top looks through every task on the board, finished ones too: titles, descriptions, results, comments and ids (a whole id, not a few letters of one). Open ones come first, then finished ones, newest first; the matching words are picked out. Archived tasks are not searched.
- **Boards:** with more than one, a row of capsules (emoji or colour, name, open tasks); one tap switches.
- **Four numbers:** Needs You (waiting for your answer, to sort out, or to review when no agent here is reviewing it), Working (running, or being reviewed by an agent here), Up Next (ready, todo, scheduled) and Done Today. Tapping one shows only those; again shows everything.
- **Agents:** the bots of everyone with open tasks, with how many. Tapping one shows only theirs, "Nobody" the unassigned ones.
- **Lanes:** the same four, one under another, the first few of each with "Show all". Overdue tasks come first, then the most important. The whole Done lane loads older finished tasks as you ask, back to the first.
- **A card:** the agent's bot, the title, and the one thing worth knowing now: what a blocked task needs from you (in the words of whoever blocked it), how long a running one has been going and its newest summary, or what came out of a finished one. Under it: status, due date (red when late), importance, how many of the tasks it waits on are done, files, comments, agent. The next step is a button on the card: **Answer** (blocked), **Approve** and **Send Back** (review), **Start** or **Choose Agent** (To Sort Out).
- **Answer** sends your words as a comment and lets the task go on, in one step.
- **Press and hold** a card: answer, assign, every move Hermes allows, delete.
- **Columns** (a button at the top; remembered): every status side by side; swipe or tap a status to get there, and drag a card to another column to move it. A move Hermes doesn't allow says why and changes nothing.
- **Undo:** a quick move shows what happened with Undo, when Hermes allows the way back.
- **Choose Several:** move, assign or delete many at once; the ones that couldn't stay chosen, with the reason.
- **Archived Tasks**, **New Board** and **Edit Board** (name, what it's for, emoji, colour; make it the main board, the one agents add to when nobody says which; archive it) are in the page's menu. The default board can't be archived, nor one with a running task.

## A task
Cards on the canvas, washed at the top in the status's colour.

- The agent's bot, the title, the status and, while it runs, for how long; then the next steps as buttons.
- Blocked: what it needs, in full; the answer goes in the bar at the bottom, with a switch between answering and letting it go on, and only commenting.
- Hermes' own warnings about a task in trouble.
- Agent, due date, importance, model and thinking for this one task: each changed with a tap where it stands. A new model or thinking level counts from the next run.
- Description, newest summary, result and last problem; files (open in the same viewer as in chats, 3D models included: `file-viewer.md`; add from Photos or Files, remove after asking); the tasks it waits on, with progress, and the ones waiting on it; comments (signed with your name); runs; the worker's log (the end of what it printed); history (Hermes' own bookkeeping left out).
- Menu: edit the title and description, every allowed move, stop (a running task then waits under “Waiting for Your Answer”), archive, delete.

## A new task
"What needs doing?", details, who it's for, when it's due, how important, and files. Under More Options: the tasks it waits on, model, thinking, skills (of the chosen agent), a time limit, "Keep going until it's done" (Hermes' goal mode) and "Hold it for now" (To Sort Out). A task with files is held in “To Sort Out” until they are all on it, so no agent starts without them; then it goes on by itself.

## AI helpers
Hermes can write up a vague task, split it into several (both only in “To Sort Out”), and guess a task's size. Each asks a model, so each costs a little: they run only when you tap them, are labelled as using AI, and never run by themselves from Lekora.

## Deleting
Always asks first. Before Hermes deletes a task, the plugin writes a copy (the task, its comments, runs and history, and the names of its files, not the files themselves) to `<Hermes>/lekora-backups/tasks/<board>/<task>-<UTC time>.json`. If the copy can't be written, nothing is deleted. A running task must be stopped first. Archiving is the gentler way and doesn't ask, unless an agent is working on the task: that stops the work, so it asks "Stop …?" first.

## Also
- **Live:** the plugin watches every board's history every few seconds while a phone is connected and tells phones what changed; an open board or task refreshes itself.
- **Offline:** the board needs the instance; offline it says so.
- **All agents equal:** every agent can be assigned; none is special. A task for a name that isn't an agent on this instance shows an empty seat, since nobody picks it up.
- **Older plugin:** the board and its tasks still show and the first version's actions still work; search looks through what's on the phone, and the new actions ask to update the plugin.
- **Protocol:** `protocol.md` §20.

## Left out, and why
- **Hermes' settings for automatic work** (how many tasks run at once, sorting out Triage by itself, agents' descriptions for it): they are written to Hermes' config, which `AGENTS.md` rule 8 doesn't allow without a new exception from the owner.
- **Exporting and importing a board:** Hermes works with files on its own machine, not on the phone.
- **Workspace folders, branches and projects:** paths on the Hermes machine; tasks get the board's own defaults.
- **Chat notifications about a task** (Hermes' subscriptions): push is out of scope for now.

## Adding and editing without surprises (2026-12-24)
- **Names:** Hermes' Triage, Blocked and Review are "To Sort Out", "Waiting for Your Answer" and "To Review" everywhere in Lekora. The worker's log is "Log".
- **A lost reply:** when the connection drops while a task, comment or answer is on its way, Lekora says it may have been added. Trying again looks at the board (or the task) first and only sends it if it isn't there (`protocol.md`, "Trying again").
- **Editing the title or description** sends only what you changed. If the same thing was changed elsewhere meanwhile, both are shown and you choose which stays.
- **An open task** loads again when the connection returns. An open editor stays open with your words.
- **Cancel** asks "Discard your changes?" when something was typed or chosen.
- **Giving a running task to someone else, moving it or archiving it** asks "Stop …?" first and names the agent whose work stops: from a card's menu, by dragging it to another column, on the task's page, by Undo, and with several tasks chosen (once for all of them). Moving it to “Waiting for Your Answer” asks that and what it waits for in one question.
- **An answer that arrived after all** is cleared from the field when the task loads again. If the task has gone on and waits for something new by then, sending the same words again doesn't answer that: Lekora shows the new question first.
- **Your own save** whose reply was lost isn't shown as someone else's change.
- **A model** is ticked with its provider. One that isn't in the list is shown as "Chosen Now"; tapping the one it has already changes nothing.

## Tests
- Plugin: `test_kanban.py` (a stand-in board: every action, checks, refusals with reasons, search, files, deleting with a copy, several at once, boards, helpers only when asked, gateway messages) and `test_kanban_hermes.py` (the same against Hermes' real kanban code, in a throwaway Hermes home, on a machine with Hermes; no model is called).
- App: `KanbanTests` (columns, lanes and their order, due words, moves; exactly what is sent; every action against the fake host; an older plugin's board).
- Waiting: the owner's check on a real phone.
