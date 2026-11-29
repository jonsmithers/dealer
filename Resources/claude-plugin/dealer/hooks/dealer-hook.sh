#!/bin/sh
# Claude Code hook -> `dealer notify` (issue #12), or -> `dealer agent-session` for SessionStart and
# SessionEnd (#93: the session a relaunch resumes). Usage: dealer-hook.sh <event>; hook JSON on stdin.
# Prints nothing and always exits 0, so it never makes a permission decision or blocks Claude.
# While Dealer is closed, a pane that keeps running (#116) hands these calls to dealer-daemon,
# which keeps them until Dealer reopens: the CLI does that by itself, nothing changes here.

# Only in a Dealer pane, only for interactive sessions (a nested `claude -p` that an agent runs from
# its Bash tool has CLAUDE_CODE_ENTRYPOINT=sdk-cli and must not mark the pane), and not when the
# user opted out for this shell or launch (DEALER_CLAUDE_HOOKS=0).
[ -n "${DEALER_PANE_ID:-}" ] || exit 0
[ "${CLAUDE_CODE_ENTRYPOINT:-cli}" = cli ] || exit 0
[ "${DEALER_CLAUDE_HOOKS:-1}" != 0 ] || exit 0

input=$(cat)
field() { printf '%s' "$input" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }

case "${1:-}" in
    # Every SessionStart (startup, resume, clear, compact) names the pane's session now; SessionEnd
    # forgets it, only while it's still this one (Dealer checks), so /clear's End/Start can't race.
    session-start|session-end)
        id=$(field session_id)
        [ -n "$id" ] || exit 0
        if [ "$1" = session-start ]; then
            "${DEALER_CLI:-dealer}" agent-session claude "$id" --transcript "$(field transcript_path)" >/dev/null 2>&1
        else
            "${DEALER_CLI:-dealer}" agent-session --end claude "$id" >/dev/null 2>&1
        fi
        exit 0 ;;
    permission)   state=waiting; body="Permission: $(field tool_name)" ;;
    notification) state=waiting; body=$(field message) ;;
    stop)         state=done;    body="Finished" ;;
    # An API error is a failure (red, #29); `[agent] errors_as_failed = false` makes it waiting.
    stop-failure) state=failed; [ "${DEALER_CLAUDE_ERROR_STATE:-failed}" = waiting ] && state=waiting
                  body="Error: $(field error)" ;;
    *) exit 0 ;;
esac

# --internal-log-source is undocumented and hook-only: it labels the call in Dealer's notification
# log ([notifications] log, #56) and changes nothing else.
"${DEALER_CLI:-dealer}" notify --state "$state" --title "Claude Code" --body "$body" --internal-log-source "claude:$1" >/dev/null 2>&1
exit 0
