#!/bin/sh
# A real two-launch check of persistent panes (#115): launch Dealer normally with
# `[sessions] keep_panes_running = true`, start `sleep` in its pane, quit it the normal way
# (applicationShouldTerminate, as ⌘Q), check the program survived, relaunch, and check through
# `dealer list` that the same pane id shows the same foreground PID and the same screen.
#
#   scripts/test-persist-relaunch.sh [--no-build]
#
# Isolation: a temp DEALER_SESSION_FILE, XDG_CONFIG_HOME (settings.toml, and ghostty's XDG config)
# and DEALER_DAEMON_DIR, never the user's. The CLI always gets the test instance's own socket
# (DEALER_SOCKET). A normal launch still listens on the default control socket path when no other
# Dealer holds it (it never steals a live one); a socket file left there by the test is removed
# on exit, never one that was there before or that something listens on. Everything it starts (two Dealers, their daemon and
# its shells) is killed by PID on exit, also after a failure or ⌃C.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib/program-status.sh
program_status_init dealer-test persist-relaunch
trap 'program_status_exit $?; cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

APP=.build/debug/Dealer
T=$(mktemp -d /tmp/dpr.XXXXXX)
APPS=""
DAEMON=""
DEFAULT_SOCK="$HOME/Library/Application Support/Dealer/dealer.sock"
[ -e "$DEFAULT_SOCK" ] && HAD_DEFAULT_SOCK=1 || HAD_DEFAULT_SOCK=0

# The daemon holds its generation's lock in the directory, daemon-<hash>.lock (#118).
daemon_pid() {
  for l in "$T"/d/daemon-*.lock; do
    [ -e "$l" ] && lsof -t "$l" 2>/dev/null | head -1 && return 0
  done
  return 0
}

cleanup() {
  for p in $APPS; do kill "$p" 2>/dev/null || true; done
  # The daemon holds its directory's lock; SIGTERM ends it and every pane's shell.
  [ -z "$DAEMON" ] && DAEMON=$(daemon_pid)
  [ -n "$DAEMON" ] && kill "$DAEMON" 2>/dev/null || true
  for p in $APPS $DAEMON; do
    i=0; while kill -0 "$p" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    kill -9 "$p" 2>/dev/null || true
  done
  rm -rf "$T"
  if [ "$HAD_DEFAULT_SOCK" = 0 ] && [ -S "$DEFAULT_SOCK" ] && [ -z "$(lsof -t "$DEFAULT_SOCK" 2>/dev/null)" ]; then
    rm -f "$DEFAULT_SOCK"
  fi
}

fail() { echo "FAIL: $*" >&2; exit 1; }

if [ "${1:-}" != --no-build ]; then
  program_status working "Persist relaunch test: swift build"
  swift build 2>&1 | tail -1
fi

export XDG_CONFIG_HOME="$T/config" DEALER_SESSION_FILE="$T/session.json" DEALER_DAEMON_DIR="$T/d"
unset DEALER_SOCKET DEALER_PANE_ID
mkdir -p "$XDG_CONFIG_HOME/dealer"
printf '[sessions]\nkeep_panes_running = true\n' > "$XDG_CONFIG_HOME/dealer/settings.toml"

PID=""
SOCK=""
# launch N: starts Dealer, sets PID and SOCK (the control socket it listens on).
launch() {
  "$APP" > "$T/app$1.log" 2>&1 &
  PID=$!
  APPS="$APPS $PID"
  SOCK=""
  i=0
  while [ -z "$SOCK" ] && [ $i -lt 200 ]; do
    SOCK=$(lsof -a -p "$PID" -U -F n 2>/dev/null | sed -n 's/^n\(\/.*dealer[-0-9]*\.sock\)$/\1/p' | head -1)
    sleep 0.1; i=$((i + 1))
  done
  [ -n "$SOCK" ] || fail "launch $1: no control socket (log: $(tail -3 "$T/app$1.log"))"
}
cli() { DEALER_SOCKET="$SOCK" "$APP" "$@"; }
# The first pane's id, or its foreground pid, from `list --json`.
pane_field() {
  cli list --json | /usr/bin/python3 -I -c '
import json, sys
d = json.load(sys.stdin)
panes = [p for w in d["windows"] for ws in w["workspaces"] for dk in ws["decks"] for t in dk["tabs"] for p in t["panes"]]
want = sys.argv[1]
if want == "id": print(panes[0]["id"])
else:
    p = [p for p in panes if str(p["id"]) == sys.argv[2]]
    fg = p[0].get("foreground") if p else None
    print(fg["pid"] if fg and (fg.get("argv") or [""])[0].split("/")[-1] == "sleep" else "")
' "$@"
}
# quit: the normal quit path, as ⌘Q (NSRunningApplication.terminate → applicationShouldTerminate).
quit() {
  /usr/bin/osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($PID).terminate" > /dev/null
  i=0; while kill -0 "$PID" 2>/dev/null && [ $i -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
  kill -0 "$PID" 2>/dev/null && fail "Dealer $PID didn't quit"
  return 0
}
wait_fg() {
  i=0; FG=""
  while [ -z "$FG" ] && [ $i -lt 100 ]; do FG=$(pane_field fg "$1"); [ -n "$FG" ] || sleep 0.2; i=$((i + 1)); done
  [ -n "$FG" ] || fail "no sleep in the foreground of pane $1"
}

program_status working "Persist relaunch test: first launch"
launch 1
ID=$(pane_field id)
# Like the self-test's waitForShell (#62): a line typed while the shell starts can be lost.
i=0
until cli read "pane:$ID" --wait '^ready-42' --timeout 2 > /dev/null 2>&1; do
  i=$((i + 1)); [ $i -lt 10 ] || fail "the shell in pane $ID never answered"
  cli send-text -t "pane:$ID" --enter -- 'echo ready-$((6*7))'
done
cli send-text -t "pane:$ID" --enter -- 'echo relaunch-$((6*7)); sleep 4242'
cli read "pane:$ID" --wait '^relaunch-42' --timeout 10 > /dev/null || fail "the marker never showed"
wait_fg "$ID"
FG1=$FG
echo "launch 1: pane $ID, sleep $FG1"

program_status working "Persist relaunch test: quit"
quit
grep -q '"daemonPane"' "$DEALER_SESSION_FILE" || fail "session.json names no daemon pane"
kill -0 "$FG1" 2>/dev/null || fail "sleep $FG1 died with the quit"
DAEMON=$(daemon_pid)
[ -n "$DAEMON" ] || fail "no daemon running after the quit"
echo "quit: sleep $FG1 and dealer-daemon $DAEMON still run"

program_status working "Persist relaunch test: relaunch"
launch 2
cli read "pane:$ID" --scrollback --wait '^relaunch-42' --timeout 10 > /dev/null || fail "pane $ID's restored screen lacks the marker"
wait_fg "$ID"
[ "$FG" = "$FG1" ] || fail "pane $ID's sleep is $FG after the relaunch, was $FG1"
echo "launch 2: pane $ID, same sleep $FG, same screen"

program_status working "Persist relaunch test: closing ends the program"
cli close "pane:$ID" > /dev/null 2>&1 || true
i=0; while kill -0 "$FG1" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
kill -0 "$FG1" 2>/dev/null && fail "closing pane $ID left sleep $FG1 running"
echo "close: sleep $FG1 ended with its pane"
program_status done "Persist relaunch test passed"
echo PASS
