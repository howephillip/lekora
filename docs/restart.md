# Restarting Hermes from the app

Some changes hold only after Hermes restarts (`keys.md`). The owner can restart it from the app: a button
in Settings, and a question after leaving Keys when a change needs it.

## What happens

- Before anything happens the app shows what is running, and the owner chooses: wait, or restart now.
- **Wait:** Lekora asks Hermes to restart the way its own `/restart` command does.
- **Restart now:** the same, without the wait: Hermes' own stop path runs at once. Chats it cuts off are marked to be
  picked up again, and Hermes continues them when it is back. Choosing it while a restart is waiting ends the wait.
- Lekora never restarts on its own, and writes no settings.
- Waiting, Hermes lets working agents finish. Its limit is 30 minutes (`agent.restart_after_turn_timeout`); after
  that it cuts off what is still running (marked to be picked up again, as above).
- Background helpers and commands are never waited for: a restart stops them, either way.
- Restarting now still gives running agents Hermes' `agent.restart_drain_timeout` if one is set (none by default).
- Hermes picks a cut-off chat up again by itself, within limits of its own: not if it takes more than about an hour
  to come back, and not a chat that several restarts in a row have cut off.
- A message sent during the wait is refused and has to be sent again (Hermes set to queue or steer busy messages
  holds it for after the restart instead). Once Hermes is down, nothing is answered until it is back.
- Where one Hermes process serves every agent (`gateway.multiplex_profiles`), all of them and every connected chat
  app restart together. Otherwise only the one Lekora runs in restarts; other agents' own Hermes processes don't.
- Hermes tells each chat app it is restarting and that it is back, as after any restart.
- Hermes run by a service manager (systemd, launchd, s6) or in Docker is started again by it. Hermes typed
  into a terminal is started again by Hermes' own helper, in the background, no longer in that window.
  Lekora takes a gateway with a terminal as hand-run even when the terminal carries a service's markers.

## Messages

- `hello.ack`: `restart: true` and `boot: "<id>"` when this Hermes can be restarted from the app, with
  `restarting: true` while a restart is waiting. Without `restart`, the app shows no button and no question.
- `hermes.restart.status` `{}` → `hermes.restart.status.result` `{busy, background, restarting}`. `busy`: agents and
  scheduled jobs working now. `background`: helpers and commands running in the background (0 when Hermes can't say).
  `restarting`: a restart is waiting.
- `hermes.restart` `{boot, now?: true}` → `hermes.restart.result` `{restarting, busy}`. Without `now`, Hermes waits
  for `busy` work; with it, it doesn't, also when a restart is already waiting. Asking the same again changes nothing.
  `boot` is required, the one from `hello.ack`: if Hermes has restarted since, the answer is `restarting: false`,
  so a request sent again after a reconnect can't restart it twice.
- Errors: `RESTART_UNAVAILABLE`, `INVALID_REQUEST` (no `boot`), `HERMES_STOPPING` (it is already shutting down),
  `RESTART_FAILED`.

## How the app knows it is back

Nothing is sent for it. The connection drops, the phone reconnects, and `hello.ack` carries another `boot`.
The same `boot` means Hermes hasn't restarted yet. If the phone can't reconnect after a few minutes, someone
has to look at the computer Hermes runs on: the app can't start a Hermes that is down.

## When it may not come back

- A settings file or plugin broken since Hermes last started.
- A service definition of your own that doesn't restart Hermes when it exits.
- Hermes started by hand from a shell that carries a service manager's markers, in the background (`nohup`).
- Keys or settings typed only into the window Hermes was started from can be missing afterwards.

## Tests

`plugin/tests/test_restart.py` (fake runner) and `plugin/tests/test_restart_hermes.py` (Hermes' own runner
and restart code; no real restart: stopping and launching are records, and in one test Hermes' own stop runs with the
helper's process and the tool-process sweep replaced, to check the cut-off chat is marked to continue). Still needed: the owner's check on a phone.
