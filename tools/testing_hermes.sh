#!/bin/zsh
# A pretend new computer for Lekora Testing: Hermes just installed, nothing set up, no Lekora yet.
# Spec: docs/testing-app.md. Mac only.
#
#   tools/testing_hermes.sh          a terminal on it (the first time, it installs Hermes: 5 minutes, 4 GB)
#   tools/testing_hermes.sh new      as new again: everything done on it is gone (asks first)
#   tools/testing_hermes.sh update   as new again, with the newest Hermes (asks first)
#   tools/testing_hermes.sh stop     its Hermes stops until you open the terminal again
#
# It lives in one folder and is sealed in it (macOS' sandbox): it can't read your files, write outside
# its folder, or stop your other programs. Your own Hermes is never touched.
set -eu
ROOT=${LEKORA_TESTING_DIR:-$HOME/.lekora-testing}
PC=$ROOT/computer       # in use
CLEAN=$ROOT/as-new      # the same, right after installing Hermes; takes no extra room on the disk
INSTALLER=https://hermes-agent.nousresearch.com/install.sh
say() { print -r -- "$*" }
fail() { say "$*" >&2; exit 1 }
[[ $(uname) == Darwin ]] || fail "This only works on a Mac."
[[ $ROOT == /* && $ROOT != *[\"\ ]* ]] || fail "LEKORA_TESTING_DIR has to be a full path without spaces."

sealed() {  # runs a command on the pretend computer
  local above= part=${PC:h}
  while [[ $part != / ]]; do above+="(literal \"$part\")"; part=${part:h}; done
  local rules="(version 1)(allow default)
(deny file-read* file-write* (subpath \"/Users\"))
(allow file-read-metadata $above)
(deny file-write* (subpath \"/\"))
(allow file-read* (subpath \"$PC\"))
(allow file-write* (subpath \"$PC\") (subpath \"/dev\") (regex #\"^/private/tmp/hermes-\") (regex #\"/xcrun_db\") (regex #\"/pnpm-store-operation-locks\"))
(deny signal)(allow signal (target same-sandbox))
(deny process-exec (literal \"/bin/launchctl\") (literal \"/usr/bin/security\") (literal \"/usr/bin/osascript\") (literal \"/usr/bin/sudo\") (literal \"/usr/bin/open\") (subpath \"/opt/homebrew\") (subpath \"/usr/local\"))
(deny file-read* (subpath \"/opt/homebrew\") (subpath \"/usr/local\"))"
  (cd $PC/home && exec /usr/bin/env -i HOME=$PC/home TMPDIR=$PC/tmp USER=newuser LOGNAME=newuser SHELL=/bin/zsh \
    TERM=${TERM:-xterm-256color} LANG=en_US.UTF-8 PATH=$PC/home/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
    /usr/bin/sandbox-exec -p "$rules" "$@")
}

running() {  # prints the pid of its own Hermes, never another one
  local pid
  pid=$(plutil -extract pid raw $PC/home/.hermes/gateway_state.json 2>/dev/null) || return 1
  [[ $pid == <-> ]] && [[ "$(ps -o command= -p $pid 2>/dev/null)" == $PC/* ]] && print $pid
}
stop() {
  local pid i
  pid=$(running) || return 0
  kill $pid
  for i in {1..40}; do running >/dev/null || return 0; sleep 0.5; done
  fail "The testing Hermes didn't stop (process $pid)."
}

sure() {
  [[ -d $PC ]] || return 0
  say "This deletes everything on the testing Hermes: its chats, settings, and any key you added there."
  say "Your real Hermes and Lekora aren't touched."
  local answer=; read -r "answer?Go ahead? (y/n) "
  [[ $answer == [yY]* ]] || { say "Nothing changed."; exit 0 }
}

install() {
  local log=$ROOT/install.log
  mkdir -p $ROOT; rm -rf $PC $CLEAN; mkdir -p $PC/home/.local/bin $PC/tmp
  # No background service in here: Hermes is told there isn't one, and starts by itself instead.
  print -r -- $'#!/bin/bash\necho "Could not find service" >&2\nexit 113' > $PC/home/.local/bin/launchctl
  chmod +x $PC/home/.local/bin/launchctl
  say "Installing Hermes on the testing computer. This takes about 5 minutes…"
  if ! sealed /bin/bash -c "curl -fsSL $INSTALLER -o ~/install.sh && bash ~/install.sh" < /dev/null > $log 2>&1 \
      || [[ ! -x $PC/home/.local/bin/hermes ]]; then
    rm -rf $PC
    fail "Hermes didn't install. What happened is in $log"
  fi
  rm -f $PC/home/install.sh
  print -r -- "PROMPT='testing computer %# '" >> $PC/home/.zshrc  # so it can't be mistaken for this Mac's own
  cp -Rc $PC $CLEAN
}

as_new() { stop; rm -rf $PC; cp -Rc $CLEAN $PC }

case ${1:-open} in
open)
  [[ -d $CLEAN ]] || install
  [[ -d $PC ]] || as_new
  # Hermes only answers to the terminal it was started from, so what runs moves to this one.
  stop
  if [[ -d $PC/home/.hermes/plugins/lekora-platform ]]; then
    start="hermes gateway ensure >/dev/null 2>&1;"
    hello="You're back on the testing computer, with everything as you left it. Hermes is starting…"
    next="For a new code, type: hermes lekora pair"
  else
    start=
    hello="You're on the testing computer. Hermes is installed; nothing else is."
    next="In Lekora Testing, follow the steps. Paste the line it gives you here."
  fi
  say ""
  say "$hello"
  say "$next"
  say "Leave this window open while you test. Type exit when you're done."
  say ""
  caffeinate -i -w $$ &!  # the Mac stays awake meanwhile
  trap 'stop; exit 0' HUP TERM  # the window was closed
  sealed /bin/zsh -c "$start exec /bin/zsh -i" || true
  stop
  say "The testing Hermes is off. Open it again with tools/testing_hermes.sh" ;;
new)
  [[ -d $CLEAN ]] || { install; say "Ready."; exit 0 }
  sure; as_new; say "As new. In Lekora Testing, tap Start Over, or remove the old Hermes under Settings." ;;
update)
  sure; [[ -d $PC ]] && stop; install; say "As new, with the newest Hermes." ;;
stop)
  stop; say "The testing Hermes is off." ;;
*)
  fail "Use it with: nothing, new, update or stop." ;;
esac
