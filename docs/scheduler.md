# Cron Jobs (Phase 6, feature 2; called Schedules at first)

Owner's request (2026-11-15): schedule what agents do, with simple pickers and plain words, plus an advanced section that gives more control.

- **What a schedule is:** a Hermes cron job, as Hermes keeps them (each agent's `cron/jobs.json`, history in its execution log and `cron/output/`). Hermes' own scheduler runs them; Lekora reads and changes them only through Hermes' own cron code (the same functions its dashboard uses), so nothing new runs on the instance and every existing job shows. Lekora keeps nothing about schedules itself.
- **Where:** the left menu › **Cron Jobs** (one per instance): every agent's (all agents equal). Also Chat Settings › Cron Jobs for one agent. Back from Cron Jobs (or Board) returns to the open menu (owner, 2026-11-17).

## What you see (2026-12-24, in Home's look)

- **The list is by what matters, not by agent:**
  - **Needs a Look:** the last run failed, or it ran and the result didn't arrive. The card says why, with **Run Now**, **Edit** and **Pause** on it.
  - **Coming Up:** soonest first, under Today, Tomorrow, the weekday, then the date. The next time is the big thing on the card; "in 2 hours" under it stays right while the page is open.
  - **Paused** (with **Resume** on the card) and **Finished**.
  - Each card: the agent's bot, the name, when it runs in plain words, how the last run went.
  - **Search** looks in names, what the agent is asked, when, whose it is and where results go. With several agents, tap a circle to see only that agent's.
  - **New Cron Job** is the round + button, bottom right.
- **Swipe (owner, 2026-11-17):** swipe a card left for **Run Now** and **Delete**, like Messages; swiping all the way is Delete. A paused or finished job offers only Delete. Delete always asks first, and the job stays in the list until you say yes. Press and hold has the same, plus Pause or Resume, and Edit.
- **A job's page:** the next run, big, with how often and the times after it; **Run Now**, **Pause** / **Resume** and **Edit**; what went wrong, if something did; what the agent is asked; where results go, how many runs, the model and skills (tap one to change it); the history, each run as a card with whether it worked, when and how long it took, failures in red; open one to read what it produced. Delete is at the bottom and asks first. Pausing offers Undo.
- **Describe It (owner, 2026-11-17):** first in New Cron Job, with a few examples to start from. Say it in your own words and tap **Draft It for Me**: Hermes' model (through Hermes' own model access for plugins, `ctx.llm`, on the instance's active model) drafts the name, the instruction and when; Lekora checks the schedule with Hermes (one retry with Hermes' hint) and fills the form. Nothing is made until you tap Add Cron Job. Each draft is one small request to the active model.
- **New / Edit:**
  - **Who does it** (with several agents), **what to do**, and a name.
  - **When**, as chips: Every Day, Weekdays, Chosen Days, At Intervals (every N minutes or hours), Monthly, Once, or In My Words ("every 2h", "weekdays at 9am", "every monday 8am", "in 30m").
  - **Under it, what Hermes understood** in plain words and the next three times, or a hint when it can't read it.
  - **Advanced**, folded, says what's set in it: where results go (this agent's Lekora chat, kept on the instance only, or as it was, e.g. Telegram); how many times to run (forever, or N times); skills (chosen from the agent's own, or by name); the model; a cron expression, used instead of the choice.
  - **Add Cron Job / Save** stays at the bottom of the screen.
  - A monthly job on the 29th to 31st opens as words, so saving doesn't move it to the 28th. A one-off changed to a repeating one goes on repeating.

## How it works

- **Results:** by default a new schedule's result arrives in that agent's Lekora chat (Hermes delivers it to `lekora:<agent>`). An existing job keeps its delivery unless you change it.
- **Actions:** Run Now (the next scheduler tick, within a minute), Pause / Resume, Delete (asks first), and History: each run with its time and outcome; open one to read what it produced.
- **Times:** shown in the phone's time zone; schedules run on the instance's clock.
- **Live:** the plugin notices changes to an agent's schedules (a run finishing, an agent or Hermes adding one) within seconds and tells phones.
- **Offline:** needs the instance; offline it says so.
- **Protocol:** `protocol.md` §21.
- **Tests:** plugin `test_schedules.py` (stand-in Hermes: list, preview, create with Lekora delivery, edit, pause/resume, run now, delete, history and output, refusals, change watching, gateway messages) and `test_schedules_hermes.py` (the same against Hermes' real cron code in a throwaway Hermes home); app `ScheduleTests` (what goes in which part of the list and in what order, search, times in plain words, the form makes and changes only what it should, the pickers make the right Hermes schedule, every action, live refresh). Simulator: menu, list, create with pickers and words, advanced, run history.

## Adding and editing without surprises (2026-12-24)
- **A lost reply:** Lekora says the cron job may have been added. "Check and Add" looks at the agent's list first, so it never runs twice (`protocol.md`, "Trying again").
- **Editing** sends only what you changed. If the same thing was changed elsewhere meanwhile, both are shown and you choose which stays.
- **The page** loads again when the connection returns; an open editor stays as it is.
- **Cancel** asks "Discard your changes?" when something was typed or changed.
- **Model:** picked from the list tasks use, or typed as an ID. With the updated plugin the job also keeps the model's provider.
