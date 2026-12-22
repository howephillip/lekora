# Status Updates (owner's request, 2026-12-22)

"I'm getting inundated with a bunch of status updates I really don't care about, especially kanban card updates." Each chat now has a **Status Updates** setting.

## Where it is
- **Chat Settings → Status Updates** (tap the agent at the top of a chat). For a group: the group's settings (tap the group at the top).
- Two choices: **Minimal** (the default, for every agent and every group) and **All** (everything, as before).
- Saved on the Hermes instance (rule 3), so every phone, and a new phone, shows the same. Changing it on one phone changes it on the others straight away.

## What Minimal hides
Small grey lines from Hermes itself, not from the agent:
- **Task board updates**: "✔ Kanban t_… done — …", "⏸ … blocked: …", "👀 … ready for review", "🛑 … review requested changes", "✖ … its worker stopped unexpectedly", "⏱ … ran past its limit". The Delegated card in the chat already shows where each task is.
- **Memory lines**: "👁️ Hindsight — recalled 166 memories".
- **Busy lines**: "⚡ Interrupting current task…", "↪ Redirected current run…", "⏩ Steered into current run…", "⏳ Queued for the next turn…", "⏳ Compressing context…", "⚠️ Iteration budget exhausted (90/90) — asking model to summarise".
- **Background tasks**: "✅ Background task finished — …", "🔄 Background task started…".
- **Hermes restarting**: "Hermes is restarting…", "Gateway online — Hermes is back and ready.", "Gateway restarted successfully", "Restarting gateway…", "🔄 MCP Servers Reloaded", "🔄 Skills Reloaded".
- **Tool activity that slipped through**: "📄 Reading https://…", "💻 Running …", "📚 Reading skill …" (the thinking line under the chat already shows this live).

## What Minimal keeps
Anything that failed or needs you:
- "⚠️ Cron '…' failed: …", "⛔ Cron '…' did not run: …", "❌ Background task failed", "❌ MCP reload failed: …".
- Board tasks that need you: "🛑 … routed to TRIAGE — needs a human decision", and "⛔ … is now blocked: it failed N times… Fix the cause…".
- "I seem to be stuck…", "Agent inactive for N min", and "your message was not processed" lines (you need to send it again).
- Everything the agent says, cards, files, and Hermes' answers to your own commands ("Session reset!", "Reasoning effort set to…").

These important ones count as new (unread dot). Hidden ones never do, never move the chat or its place in the list, and are never read aloud.

## How it works
- The plugin recognises Hermes' notices from Hermes' own message texts (its translation catalogue, in the user's language, with English as a fallback; `plugin/lekora/notices.py`), saves each as a system line tagged with its group, and keeps them all. Board pings used to arrive as agent messages; they are now system lines, never voice notes.
- The phone hides tagged notices by the chat's setting. Switching to **All** shows them again, including earlier ones.
- Older chats tidy up too: when the plugin starts, it tags notices saved before this (once), and phones that already hold them receive the update.
- The "Working — N min" heartbeat and named tool-activity bubbles are still dropped, as before (the thinking line shows both).

## Protocol
`protocol.md` §29: `notice` on `chat.message`, `hello.ack` `status_updates`, `status_updates.set` / `status_updates.changed`.

## Tests
- **Plugin** (`tests/test_status_updates.py`): real notices from the owner's chats sorted into groups (board pings, triage, cron failures, memory, busy, restarts, tool activity), agent words never taken for notices, board pings saved as system lines and never spoken or handed to call listeners, saved messages tagged once with new change numbers, the setting per chat (default Minimal, groups too), over the connection to every phone. Also run on the owner's instance against Hermes' real catalogue.
- **App** (`ChatSettingsTests`, `ChatTimelineTests`): Minimal hides board/memory/busy lines but keeps important ones, hidden lines never show the unread dot, All shows earlier ones again, the setting follows other phones and the instance, an old board ping saved as a reply turns into a hidden system line, cached chats from before still load.
