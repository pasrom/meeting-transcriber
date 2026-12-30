# Shared helpers for the dev-app e2e scripts. Source this file from a
# bash script that has already set `set -euo pipefail`.
#
#   source "$ROOT/scripts/lib/e2e-helpers.sh"
#   quit_running_app
#   bootout_stale_launchctl
#   wait_for_rpc "$MTCLI"
#   restore_bool_default "$DEV_BUNDLE_ID" autoWatch "$SAVED"
#
# This file has no shebang and no `set -e` — it inherits the caller's.
# Sourcing it also gives the caller $RELEASE_BUNDLE_ID / $DEV_BUNDLE_ID, so no
# driver has to restate an identifier that only Info.plist should own, plus
# resign_deployed_bundle, which every driver that deploys a bundle needs.

# shellcheck source=bundle-ids.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/bundle-ids.sh"
# shellcheck source=signing.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/signing.sh"

# Graceful AppleScript quit → SIGTERM → SIGKILL ladder. Returns 0 when the app
# is gone, 2 when it is gone but the AppleScript quit was refused for want of
# the Automation grant (see below), 1 if it survived even SIGKILL (unusual;
# means the process is wedged in a kernel call). The bundle id can be
# overridden for the rare case a forked dev variant uses a different one.
#
# The AppleScript quit is what runs the app's applicationShouldTerminate, and
# with it the quit hold that stops a recording and flushes the pipeline
# snapshots (TerminationFlush in the app: recordingBudget 5 s, then flushBudget
# 2 s, then a second flushBudget 2 s, so up to E2E_APP_QUIT_HOLD_S = 9 s; the
# app has no SIGTERM handler, so a signal skips all of it). The waits are sized
# from that hold, with margin: the Apple Event gets twice the hold to be
# answered, and the process twice the hold to be gone after it.
#
# The Apple Event needs the Automation grant for this job's process to control
# the dev app, and a pending consent prompt for it blocks rather than fails, so
# it runs under run_bounded. What the answer means:
#   - Answered: the hold runs; wait for the process.
#   - Refused (-1743): the grant is missing for certain and the hold never ran.
#     An ::error naming the grant, the signal ladder so the next lane does not
#     inherit the app, and status 2, so a lane does not carry on as if the app
#     had quit.
#   - No answer (-1712, or the bound): a pending prompt, or an app that got the
#     event and is in a modal or nested run loop, or a teardown past its hold.
#     Nothing here tells those apart, so it is no verdict on the grant: wait
#     the same as after an answer; if the app is still there, a ::warning
#     naming all of them, then the signal ladder, and the old outcome (0).
#   - Any other error (-600 not running, -128 cancelled, ...): not a grant
#     question; the short wait the ladder always had, then signals.
#
# Worst case, the unanswered path, as the reaper's grace has to cover it:
# run_bounded for 2 x hold + 5 = 23 s overshoots by at most its whole-second
# wall-clock cap, 25 s; the exit wait of 2 x hold polls whole seconds, 19 s;
# the TERM and KILL waits 4 s each: about 52 s.
: "${E2E_APP_QUIT_HOLD_S:=9}"
_app_gone() { ! pgrep -f "$1" >/dev/null; }
quit_running_app() {
    local bundle_id="${1:-$DEV_BUNDLE_ID}"
    # Default pattern matches the dev bundle. Release-bundle callers
    # (e.g. test_rpc.sh against the homebrew-cask binary) override by
    # passing a second arg.
    local pattern="${2:-MeetingTranscriber-Dev.app/Contents/MacOS/MeetingTranscriber}"
    local hold="$E2E_APP_QUIT_HOLD_S" out status=0 verdict gone_status=0 wait_s
    _app_gone "$pattern" && return 0
    out="$(run_bounded $(( hold * 2 + 5 )) osascript \
        -e "with timeout of $(( hold * 2 )) seconds" \
        -e "tell application id \"$bundle_id\" to quit" \
        -e 'end timeout' 2>&1)" || status=$?
    verdict="$(tcc_probe_verdict "$status" "$out")"
    case "$verdict" in
        granted|blocked) wait_s=$(( hold * 2 )) ;;
        denied) wait_s=0 ;;
        *) wait_s=3 ;;
    esac
    if [ "$wait_s" -gt 0 ] && poll_until "$wait_s" 0.2 _app_gone "$pattern"; then
        return 0
    fi
    case "$verdict" in
        denied)
            gone_status=2
            echo "::error title=TCC Automation → MeetingTranscriber-Dev not usable::the AppleScript quit was refused (${out:-exit $status}), so the app's quit hold (stopping a recording, flushing the pipeline snapshots) did not run; ending it by signal instead. Fix: $(tcc_fix_hint 'Automation → MeetingTranscriber-Dev')" >&2
            ;;
        blocked)
            echo "::warning title=dev app did not quit::the AppleScript quit got no answer (${out:-exit $status}) and the app was still running $(( hold * 2 )) s later; ending it by signal, without its quit hold. Possible causes: a pending Automation → MeetingTranscriber-Dev prompt on the runner's screen ($(tcc_fix_hint 'Automation → MeetingTranscriber-Dev')), a modal or nested run loop in the app, or a teardown past its quit budget." >&2
            ;;
    esac
    pkill -f "$pattern" 2>/dev/null || true
    poll_until 3 0.2 _app_gone "$pattern" && return "$gone_status"
    pkill -KILL -f "$pattern" 2>/dev/null || true
    # Mirror the post-TERM wait for the post-KILL reap. A process
    # wedged in a kernel call can take longer than one `sleep 1` to
    # be reaped — a single check would false-negative.
    poll_until 3 0.2 _app_gone "$pattern" && return "$gone_status"
    echo "ERROR: could not stop running MeetingTranscriber — kill it manually and retry" >&2
    return 1
}

# Boot out stale launchctl entries for `$DEV_BUNDLE_ID.*`.
# A previous run that exited ungracefully can leave per-PID service
# registrations in `gui/<uid>` even after the process is dead, which
# in turn can hold per-bundle TCC state or block re-launches. Safe to
# call repeatedly; the awk filter scopes the cleanup to our bundle so
# it never touches unrelated services.
bootout_stale_launchctl() {
    # `|| true` swallows pipefail when `launchctl list` exits non-zero
    # (e.g. an SSH session without a `gui/<uid>` domain) so callers
    # outside an EXIT trap aren't taken down by a best-effort cleanup.
    { launchctl list 2>/dev/null \
        | awk -v id="$DEV_BUNDLE_ID" 'index($3, id) == 1 {print $3}' \
        | while read -r srv; do
            launchctl bootout "gui/$(id -u)/$srv" 2>/dev/null || true
        done
    } || true
}

# Poll mt-cli healthz until the dev RPC server responds or `timeout`
# seconds elapse. Returns 0 on success, 1 on timeout, 2 on
# misconfiguration (mtcli path not executable — fail fast rather than
# burn the full timeout silently). Default timeout 30 s matches the
# dev-app cold-start budget on a Mac mini.
wait_for_rpc() {
    local mtcli="${1:?mt-cli binary path required}"
    local timeout="${2:-30}"
    if [ ! -x "$mtcli" ]; then
        echo "wait_for_rpc: $mtcli is not executable" >&2
        return 2
    fi
    # Probe-then-sleep so a warm restart (RPC already up) returns
    # immediately and an app that becomes ready right at `timeout`
    # still gets one last probe before we give up.
    local _
    for _ in $(seq 1 "$timeout"); do
        if "$mtcli" healthz >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    "$mtcli" healthz >/dev/null 2>&1
}

# Print "FAIL: <msg>" to stderr and exit 1. The e2e drivers fail-fast
# on the first error, so a one-liner is more readable than the
# `{ echo "FAIL: …" >&2; exit 1; }` block that gets repeated across
# `||` chains and bare guards.
#
# Callers that need a script-specific prefix (e.g. e2e-app.sh's
# `[e2e-app] FAIL:`) keep their own local `fail()` — `die()` is for
# scripts that don't have one yet.
die() {
    echo "FAIL: $*" >&2
    exit 1
}

# host_skip <lane> <summary> — the lane could not run its assertion for a host
# condition only a person can fix; only a cause that is certainly the host's
# may come here. Returns 0 (the lane passes); in CI it also annotates, writes
# the step summary and lists the lane for fail_on_host_skips. Rationale: the
# e2e-architecture skill, runner setup step 6.
host_skip() {
    local lane="$1" summary="$2"
    echo "[$lane]: SKIP — $summary"
    [ "${GITHUB_ACTIONS:-}" = "true" ] || return 0
    echo "::warning title=$lane lane skipped::$summary"
    # A lost entry in the skip list is reported, since the gate reads nothing
    # else; a lost summary line is not.
    step_summary "$(printf '### %s lane skipped\n\n%s' "$lane" "$summary")"
    if [ -n "${RUNNER_TEMP:-}" ] && ! echo "$lane" 2>/dev/null >>"$RUNNER_TEMP/e2e-host-skips"; then
        echo "::error title=$lane skip not recorded::could not write $RUNNER_TEMP/e2e-host-skips, so the scheduled-run gate will not see this skip"
    fi
    return 0
}

# step_summary <markdown> — append a paragraph to the job's step summary.
# Guarded: GITHUB_ACTIONS alone (exported by hand, or under act) does not
# promise $GITHUB_STEP_SUMMARY, and `set -u` would turn a report into a
# failure; a write that fails must not change any outcome either.
step_summary() {
    [ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '%s\n\n' "$1" 2>/dev/null >>"$GITHUB_STEP_SUMMARY" || true
}

# fail_on_host_skips — the body of e2e-app.yml's last step on scheduled and
# dispatched runs: exit 1, with an error per lane, when any lane of this job
# called host_skip.
fail_on_host_skips() {
    local skips="${RUNNER_TEMP:-}/e2e-host-skips" lane
    [ -s "$skips" ] || return 0
    while read -r lane; do
        echo "::error title=$lane lane skipped::a host condition kept this lane from running its assertion (see the lane's warning above and the e2e-architecture skill)"
    done <"$skips"
    return 1
}

# --- a screen-locked console session -----------------------------------------
#
# With the runner's console session screen-locked, the WindowServer delivers
# nothing a lane drives from outside the app: a posted Escape does not dismiss
# the naming window, another process finds none of the app's AX windows, and
# screencapture writes no image. Measured on the runner: all three failed
# while the TCC preflight read every grant as given, and each failure message
# pointed at a product bug or at the wrong grant. So the lanes that need it ask
# first, after their grant checks (a missing grant stays reported as one).

# _console_lock_from_ioreg <uid> — read `ioreg -n Root -d1 -a` (a plist) on
# stdin and print `locked`, `unlocked`, or `unknown: <why>`.
#
# The entry that counts is the IOConsoleUsers session of <uid> that is on the
# console: the lanes' app runs in this user's session, and only the session in
# front gets the WindowServer's events. Another user's lock says nothing about
# ours, and our session not being in front (Fast User Switching, nobody signed
# in) is a different fault with its own message (assert_console_user), so both
# read as unknown here. CGSSessionScreenIsLocked is absent on an unlocked
# session, so absent and false both mean unlocked. plutil's raw extraction
# reads single values, which no data or date value elsewhere in the tree can
# break, unlike a conversion of the whole tree to JSON.
_console_lock_from_ioreg() {
    local uid="$1" plist count i found="" locked
    plist="$(cat)"
    count="$(plutil -extract IOConsoleUsers raw -o - - <<<"$plist" 2>/dev/null)" || count=""
    case "$count" in
        ''|*[!0-9]*) echo "unknown: no IOConsoleUsers array in the ioreg output"; return 0 ;;
    esac
    for (( i = 0; i < count; i++ )); do
        [ "$(plutil -extract "IOConsoleUsers.$i.kCGSSessionUserIDKey" raw -o - - <<<"$plist" 2>/dev/null)" = "$uid" ] || continue
        [ "$(plutil -extract "IOConsoleUsers.$i.kCGSSessionOnConsoleKey" raw -o - - <<<"$plist" 2>/dev/null)" = true ] || continue
        [ -z "$found" ] || { echo "unknown: more than one console session for uid $uid"; return 0; }
        found="$i"
    done
    [ -n "$found" ] || { echo "unknown: no console session for uid $uid"; return 0; }
    locked="$(plutil -extract "IOConsoleUsers.$found.CGSSessionScreenIsLocked" raw -o - - <<<"$plist" 2>/dev/null)" || locked=false
    case "$locked" in
        true) echo locked ;;
        false) echo unlocked ;;
        *) echo "unknown: CGSSessionScreenIsLocked reads '$locked'" ;;
    esac
}

# console_lock_state — _console_lock_from_ioreg for this process's user, over a
# fresh ioreg read. Always status 0.
console_lock_state() {
    { run_bounded 10 ioreg -n Root -d1 -a 2>/dev/null || true; } | _console_lock_from_ioreg "$(id -u)"
}

# host_skip_if_screen_locked <lane> <assertion> — host_skip <lane> and return 0
# when this user's console session is screen-locked; return 1 to run the
# assertion otherwise. Unknown runs it too, with a note: host_skip may only
# take a cause that is certainly the host's, and a probe that cannot read the
# lock must neither skip lanes for good (silently green on PR runs) nor fail a
# healthy one. A locked screen then fails as it did before this check existed.
host_skip_if_screen_locked() {
    local lane="$1" what="$2" state user
    state="$(console_lock_state)"
    case "$state" in
        locked)
            user="$(id -un)"
            host_skip "$lane" "The runner's screen is locked (ioreg reports CGSSessionScreenIsLocked for the console session of $user), so from outside the app no keystroke lands, no AX window is found and no screenshot is written, and $what did not run. This is not a missing grant. Fix: unlock the runner's screen; to keep it from locking again, set System Settings → Lock Screen → \"Require password after screen saver begins or display is turned off\" to Never for the account $user (see the e2e-architecture skill, runner setup)."
            return 0 ;;
        unlocked) return 1 ;;
    esac
    echo "[$lane]: could not tell whether the screen is locked ($state); running $what anyway"
    return 1
}

# --- Reading the RPC server: an answer, or no answer -------------------------
#
# A driver that pipes an RPC read into jq cannot tell an app that answered
# `false` from one that did not answer at all: a refused connection, a timeout,
# an app blocked behind a TCC consent prompt all come out as empty input, jq
# turns that into empty or `null`, and the caller reads it as the real value. A
# poll then waits out its whole window on "not yet" and blames the feature, and
# a negative check ("the window is gone", "the prompt was cleared") passes on an
# app that said nothing. These helpers keep the two apart by status:
#
#   rpc_read <path>       one GET into RPC_STATUS + RPC_BODY; 0 answered, 2 no
#                         usable answer (reason in RPC_ERR)
#   poll_rpc <path> [--not-yet <code>]... [opts] <t> <i> <pred...>
#                         poll_state's loop over fresh rpc_read's of <path>,
#                         plus 5: answered a code that cannot turn into a 200
#   rpc_is <f> [a]        a poll_rpc predicate: HTTP 200 and jq -e <f> [a]
#   rpc_field <f> [a]     jq -r <f> [a] on the last answer, only if it was a 200
#   metrics_snapshot      one usable /metrics snapshot into RPC_BODY
#   rpc_ready             poll_until predicate: token loaded, /healthz answers 200
#   rpc_why <rc> <path> <msg>
#                         the failure message for an rpc_read / poll_rpc status
#
#   state_read            one read of /state into STATE_BODY; 0 answered, 2 no
#                         usable answer
#   state_query <f> [a]   jq -r <f> [a] over one read; 0 + output, 2 no answer,
#                         3 the filter failed on an answer
#   poll_state [--each <cmd>] [--judge-deadline-read] <t> <i> <pred...>
#                         poll_until over fresh reads; 0 pred held, 1 timed
#                         out with the app answering, 2 app not answering,
#                         4 the --each check returned non-zero
#   state_is <f> [a]      a poll_state predicate: jq -e <f> [a] on STATE_BODY
#   state_why <rc> <msg>  the failure message for one of those statuses
#
# What counts as an answer, the same for every reader:
# - No reply within the bound, or a transport error: no answer.
# - 401 or 403: the app refused the driver's token. That says nothing about
#   the path, so it is no usable answer (status 2) for every reader, with
#   RPC_REFUSED=1 and the reason saying so; and since a token does not start
#   working by waiting, a poll stops on it at once instead of sitting out its
#   window.
# - Any other HTTP status is an answer, and the caller judges the code: the
#   /v1 routes answer 404 or 409 on purpose. A poll judges it for the caller:
#   poll_rpc stops with status 5 on a code outside 200, 409 and its --not-yet
#   list, since such a code (an unknown job, a bad request, a server error)
#   does not turn into a 200 by waiting. Only /state is narrower, because it
#   only ever means one thing: there an answer is a 200 whose body is a JSON
#   object, and anything else is no usable answer.

# The per-read bound, enforced by run_bounded whichever transport is used
# (mt-cli's own 5 s request timeout does not cover everything it can block on),
# and also handed to curl as --max-time: RPC_READ_BOUND_S, or the older name
# STATE_READ_BOUND_S, or 15 s. Read at each call, so either can be set for one
# read (`RPC_READ_BOUND_S=5 rpc_read /healthz`).

# rpc_curl <curl args>...: curl with the driver's RPC_TOKEN as bearer token. The
# header comes from a pipe, so the token is not in curl's arguments, which the
# process list shows.
rpc_curl() { curl --header @<(printf 'Authorization: Bearer %s\n' "$RPC_TOKEN") "$@"; }

# _rpc_fetch <path> — one bounded GET <path> with the driver's RPC_TOKEN. Leaves
# the HTTP status in _RPC_FETCH_CODE, the body in _RPC_FETCH_BODY and, when it
# fails, the reason in _RPC_FETCH_WHY; the readers copy what they keep, so a
# /state read does not overwrite a caller's RPC_BODY. 0: an HTTP status came
# back. 3: it was 401 or 403. 2: none came back.
_rpc_fetch() {
    local dir rc=0 bound="${RPC_READ_BOUND_S:-${STATE_READ_BOUND_S:-15}}"
    _RPC_FETCH_CODE="" _RPC_FETCH_BODY="" _RPC_FETCH_WHY=""
    if [ -z "${RPC_TOKEN:-}" ]; then
        _RPC_FETCH_WHY="RPC_TOKEN is not set, so there is no way to ask the app"
        return 2
    fi
    dir="$(mktemp -d "${TMPDIR:-/tmp}/rpc-read.XXXXXX")" || { _RPC_FETCH_WHY="mktemp failed"; return 2; }
    _RPC_FETCH_CODE="$(run_bounded "$bound" rpc_curl --silent --show-error --max-time "$bound" \
        --output "$dir/body" --write-out '%{http_code}' \
        "${RPC_BASE:-http://127.0.0.1:9876}$1" 2>"$dir/err")" || rc=$?
    _RPC_FETCH_BODY="$(cat "$dir/body" 2>/dev/null || true)"
    case "$rc:$_RPC_FETCH_CODE" in
        0:401 | 0:403)
            _RPC_FETCH_WHY="the app refused the request with HTTP $_RPC_FETCH_CODE (a wrong or rotated token)"
            rm -rf "$dir"
            return 3 ;;
        0:[1-5][0-9][0-9]) rm -rf "$dir"; return 0 ;;
        # 28: curl's own --max-time, which usually fires just before
        # run_bounded's; the same condition either way.
        124:* | 28:*) _RPC_FETCH_WHY="no reply within ${bound}s" ;;
        0:*) _RPC_FETCH_WHY="no HTTP status came back ('$_RPC_FETCH_CODE')" ;;
        *) _RPC_FETCH_WHY="the request failed (exit $rc): $(tr '\n' ' ' <"$dir/err" | head -c 300)" ;;
    esac
    rm -rf "$dir"
    return 2
}

# rpc_read <path> — one bounded GET of <path>. Answered: the HTTP status in
# RPC_STATUS, the body in RPC_BODY and the path in RPC_PATH, status 0. Not
# answered (a refusal included, see above): those three keep the last answer,
# the reason goes to RPC_ERR and to stderr, RPC_REFUSED says whether it was a
# refusal, status 2. Runs in the current shell so all of them survive; call it
# bare or in a condition. Meant for
# `rpc_read "$p" || fail "$(rpc_why $? "$p" ...)"`, then a check of RPC_STATUS.
rpc_read() {
    local rc=0
    _rpc_fetch "$1" || rc=$?
    if [ "$rc" -eq 0 ]; then
        RPC_STATUS="$_RPC_FETCH_CODE" RPC_BODY="$_RPC_FETCH_BODY" RPC_PATH="$1" RPC_REFUSED=0
        return 0
    fi
    RPC_ERR="$_RPC_FETCH_WHY"
    RPC_REFUSED=0
    [ "$rc" -ne 3 ] || RPC_REFUSED=1
    echo "rpc_read: no usable answer from the app on $1 ($RPC_ERR)" >&2
    return 2
}

# rpc_is <filter> [jq-args...] — true when the last rpc_read answered 200 and
# `jq -e <filter>` holds on its body. Any other code is false, so a 404 cannot
# satisfy a negative filter; a filter that errors is false too.
rpc_is() {
    local filter="$1"
    shift
    [ "${RPC_STATUS:-}" = 200 ] && [ -n "${RPC_BODY:-}" ] \
        && jq -e "$@" "$filter" <<<"$RPC_BODY" >/dev/null 2>&1
}

# rpc_field <filter> [jq-args...] — `jq -r <filter>` over the last rpc_read's
# body when it answered 200; prints nothing and returns 1 for any other code
# or a filter that fails. For reading a field (`.state`) out of an answer
# whose code the caller has not checked.
rpc_field() {
    local filter="$1"
    shift
    [ "${RPC_STATUS:-}" = 200 ] && jq -r "$@" "$filter" <<<"$RPC_BODY" 2>/dev/null
}

# poll_rpc <path> [--not-yet <code>]... [--each <cmd>] [--judge-deadline-read]
#          <timeout_s> <interval_s> <predicate> [args...]   (options in any order)
# poll_state over fresh rpc_read's of <path>: same options, same statuses,
# same logging and deadline rule (see poll_state). The predicate runs only on
# an answer and reads RPC_STATUS and RPC_BODY (rpc_is, or a function that also
# stashes fields).
#
# A 200 and a 409 are answers the predicate judges; so is each --not-yet code,
# for a route that answers it while the awaited thing is still on its way (a
# 404 on GET .../naming before the job parks, on GET /v1/jobs/<id> before a
# restore). Any other code cannot turn into a 200 by waiting (a 404 for an
# unknown job, a 400, a 5xx), so the poll stops at once with status 5 rather
# than sit out the window and read as a feature timeout. A route whose 503
# means "not ready yet" (the /ui endpoints, while their window is not open)
# needs --not-yet 503. A refusal (401/403)
# stops it at once too, as no usable answer (status 2).
poll_rpc() {
    local _p_path="$1"
    shift
    local _p_read=_poll_rpc_read _p_err=RPC_ERR _p_what="$_p_path" _p_name=poll_rpc
    local _p_settles=_poll_rpc_settles _p_not_yet="200 409"
    local -a _p_keep=(RPC_STATUS RPC_BODY RPC_PATH)
    _poll_answers "$@"
}

# poll_rpc's reader: quiet, since the poll logs the first and last gap itself.
_poll_rpc_read() { rpc_read "$_p_path" 2>/dev/null; }

# poll_rpc's check on an answer: true when its code is one the wait may get past.
_poll_rpc_settles() {
    case " $_p_not_yet " in
        *" $RPC_STATUS "*) return 0 ;;
    esac
    return 1
}

# rpc_why <status> <path> <message> — the failure message for an rpc_read,
# poll_rpc or metrics_snapshot status. 1 (answered, never held): <message>, and
# the last answer to <path>, code and body, when this shell holds one (not
# when the read ran in a $(...) subshell). 2: that the app gave no usable
# answer (or refused the token), so the check never ran. 5: the code the app
# answered, which the wait could not get past.
rpc_why() {
    local last=""
    [ "${RPC_PATH:-}" != "$2" ] || last=" (last answer: HTTP $RPC_STATUS ${RPC_BODY:-<empty body>})"
    case "$1" in
        1) echo "$3$last" ;;
        2)
            if [ "${RPC_REFUSED:-0}" = 1 ]; then
                echo "the app refused the driver's token on $2 (reason logged above), so this went unchecked: $3"
            else
                echo "no answer from the app on $2 (reason logged above), so this went unchecked: $3"
            fi ;;
        4) echo "the per-tick check handed to poll_rpc failed (its output is above), so this went unchecked: $3" ;;
        5) echo "the app answered $2 with a code this wait cannot get past (an unknown id, a bad request or a server error): $3$last" ;;
        *) echo "$3" ;;
    esac
}

# rpc_ready — a poll_until predicate for the app's RPC server coming up: the
# driver's RPC_TOKEN_FILE exists, RPC_TOKEN is loaded from it (for every read
# after), and GET /healthz answers 200 within 5 s. It asks the server, never
# just the file: the token file outlives every run on the host, so the file
# alone once let "RPC up" be logged 70 ms after launch with nothing listening.
rpc_ready() {
    [ -f "$RPC_TOKEN_FILE" ] || return 1
    RPC_TOKEN="$(cat "$RPC_TOKEN_FILE")"
    RPC_READ_BOUND_S=5 rpc_read /healthz 2>/dev/null && [ "$RPC_STATUS" = 200 ]
}

# metrics_snapshot — one GET /metrics into RPC_BODY. 0: a usable snapshot. 1:
# an answer that is not one. 2: no usable answer (rpc_read logged why). Call it
# bare, not in $(...), so rpc_why sees the read:
# `metrics_snapshot || fail "$(rpc_why $? /metrics ...)"; snap="$RPC_BODY"`.
metrics_snapshot() {
    rpc_read /metrics || return 2
    rpc_is '.monotonicTimeSeconds > 0'
}

# state_read — one bounded read of /state. Answered: the body in STATE_BODY,
# status 0. Not answered: STATE_BODY keeps the last answer (what a timed-out
# poll wants to show), the reason goes to STATE_ERR, status 2, and
# RPC_REFUSED says whether it was a refusal. Runs in the current shell so all
# of them survive; call it bare or in a condition, not in $(...).
# curl with the driver's RPC_TOKEN when it holds one, since its token file can
# sit in a lane's own home where mt-cli does not look; mt-cli (which exits
# non-zero on any transport failure) for the drivers that only ever talk
# through $MTCLI.
state_read() {
    local body err rc=0 bound
    RPC_REFUSED=0
    if [ -n "${RPC_TOKEN:-}" ]; then
        _rpc_fetch /state || rc=$?
        [ "$rc" -ne 3 ] || RPC_REFUSED=1
        [ "$rc" -eq 0 ] || { STATE_ERR="$_RPC_FETCH_WHY"; return 2; }
        body="$_RPC_FETCH_BODY"
        if [ "$_RPC_FETCH_CODE" != 200 ]; then
            STATE_ERR="the app answered HTTP $_RPC_FETCH_CODE instead of the state: '$(head -c 200 <<<"$body")'"
            return 2
        fi
    elif [ -n "${MTCLI:-}" ]; then
        bound="${RPC_READ_BOUND_S:-${STATE_READ_BOUND_S:-15}}"
        err="$(mktemp "${TMPDIR:-/tmp}/state-read.XXXXXX")" || { STATE_ERR="mktemp failed"; return 2; }
        body="$(run_bounded "$bound" "$MTCLI" state 2>"$err")" || rc=$?
        case "$rc" in
            0) ;;
            124) STATE_ERR="no reply within ${bound}s" ;;
            *) STATE_ERR="the request failed (exit $rc): $(tr '\n' ' ' <"$err" | head -c 300)" ;;
        esac
        rm -f "$err"
        [ "$rc" -eq 0 ] || return 2
    else
        STATE_ERR="neither RPC_TOKEN nor MTCLI is set, so there is no way to ask the app"
        return 2
    fi
    if [ -n "$body" ] && jq -e 'type == "object"' <<<"$body" >/dev/null 2>&1; then
        STATE_BODY="$body"
        return 0
    fi
    STATE_ERR="the reply was not a JSON object: '$(head -c 200 <<<"$body")'"
    return 2
}

# state_query <filter> [jq-args...] — one read, `jq -r <filter>` over it.
# Answered: jq's output, status 0, even when that is `false`, `null` or empty.
# No answer: the reason on stderr, status 2. A filter that fails on the answer:
# status 3. Meant for `v="$(state_query ...)" || fail "$(state_why $? ...)"`;
# `state_query .` is the whole body, for several fields from one snapshot.
state_query() {
    local filter="$1"
    shift
    state_read || { echo "state_query: no answer from the app on /state ($STATE_ERR)" >&2; return 2; }
    jq -r "$@" "$filter" <<<"$STATE_BODY" || return 3
}

# state_is <filter> [jq-args...] — true when `jq -e <filter>` holds on
# STATE_BODY. A filter that errors (a field not there yet) is false, as it
# would be in the pipe it replaces.
state_is() {
    local filter="$1"
    shift
    jq -e "$@" "$filter" <<<"$STATE_BODY" >/dev/null 2>&1
}

# permission_health_reported: true once STATE_BODY carries the result of the
# app's permission check, which runs asynchronously after launch. Keyed on a
# verdict field rather than on `isHealthy`, which reads false until the first
# check completes and would be indistinguishable from a real problem.
permission_health_reported() {
    state_is '(.permissionHealth.microphone // "unknown") != "unknown"'
}

# assert_console_user: die unless this user holds the foreground Aqua session.
# `open` routes to the WindowServer of that session, so with another user in
# front (Fast User Switching) or nobody signed in it fails with a bare
# `procNotFound (-600)`. For lanes that launch through `open`; a directly
# executed binary does not need it.
assert_console_user() {
    local fg_user my_user
    fg_user="$(stat -f "%Su" /dev/console)"
    my_user="$(id -un)"
    [ "$fg_user" != "$my_user" ] || return 0
    # `root` means the login window is up and nobody is signed in, a different
    # fix from another user holding the foreground.
    if [ "$fg_user" = "root" ]; then
        die "no user is signed in at the console (loginwindow), so \`open\` has no Aqua session to route to. Sign '$my_user' in and re-run."
    fi
    die "Aqua foreground user is '$fg_user', not '$my_user': Fast User Switching is active, and \`open\` would fail with a bare -600. Log '$fg_user' out completely, then re-run."
}

# poll_state [--each <cmd>] [--judge-deadline-read] <timeout_s> <interval_s>
#            <predicate> [args...]
# poll_until with a fresh state_read before every tick; the predicate runs
# only on an answer and reads STATE_BODY (state_is, or a function that also
# stashes fields or traces, in the current shell). The app going quiet and
# coming back is logged, once each way, and does not stop the poll.
#
# --each <cmd>: run <cmd> at the start of every tick, before the read and
#   whether or not the app then answers, and once more before the deadline
#   read below. It is for the liveness check (assert_app_alive), which has to
#   run on an unanswered tick above all: a crashed app answers nothing, so a
#   check inside the predicate would never run, and the poll would sit out its
#   window and report no answer instead of a dead process. <cmd> is one word
#   (wrap a check that takes arguments in a function) and is expected to end
#   the run itself on failure, as assert_app_alive does; if it returns
#   non-zero instead, the poll stops at once with status 4.
# --judge-deadline-read: run the predicate on the deadline read too (below).
#   Only for a predicate whose verdict is in the snapshot's own content, such
#   as "a job that is new and terminal": seen on that read after a gap, it
#   proves as much as it would on any answered tick, the last of which can
#   land past the deadline as well. Not for a predicate with a time bound: the
#   deadline read can return up to RPC_READ_BOUND_S after the window. It
#   passes only when the app also answered inside the window. Without it, a
#   condition first seen on the deadline read is not a pass.
#
# 0: the predicate held. 1: the window ran out with the app answering at its
# end, so the condition was false on every answer (gaps inside the window are
# logged, not held against the verdict). 2: the app was not answering: no
# answer in the whole window, or none at its end and none to one more read, so
# a single dropped read at the deadline is not taken for a dead app; also, at
# once, the app refusing the driver's token (RPC_REFUSED=1). 4: the --each
# command returned non-zero. 1 and 2 are what keep "never happened" apart
# from "nobody there to ask"; state_why words them.
poll_state() {
    # _p_settles and _p_not_yet empty: a poll_state nested in a poll_rpc
    # predicate must not see the outer poll's through dynamic scoping.
    local _p_read=state_read _p_err=STATE_ERR _p_what=/state _p_name=poll_state
    local _p_settles="" _p_not_yet=""
    local -a _p_keep=(STATE_BODY)
    _poll_answers "$@"
}

# The loop behind poll_state and poll_rpc. The wrapper sets, as locals this
# sees through dynamic scoping: _p_read (the reader, 0 answered / non-zero
# not, RPC_REFUSED=1 for a refusal), _p_err (the variable it leaves the reason
# in), _p_keep (the variables that hold its answer, put back to the window's
# last answer when the deadline read is not judged), _p_what / _p_name for the
# log lines, and optionally _p_settles (a check on each answer; false stops the
# poll with status 5).
_poll_answers() {
    local each="" judge_late=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --each) each="$2"; shift 2 ;;
            --judge-deadline-read) judge_late=1; shift ;;
            --not-yet) _p_not_yet="$_p_not_yet $2"; shift 2 ;;
            *) break ;;
        esac
    done
    local timeout="$1" interval="$2" answered=0 last=0 quiet_since="" stop_rc=0
    shift 2
    if poll_until "$timeout" "$interval" _poll_answers_tick "$@"; then
        return "$stop_rc"
    fi
    if [ "$last" -eq 1 ]; then
        return 1
    fi
    # The extra read asks whether the app still answers. Without
    # --judge-deadline-read the predicate is not run on it, since a condition
    # first true after the window is not one that held inside it, and the
    # answer variables stay the window's last answer, for the caller's
    # diagnostics.
    local -a _p_window=()
    local _p_v _p_i=0
    for _p_v in "${_p_keep[@]}"; do
        _p_window+=("${!_p_v:-}")
    done
    if [ -n "$each" ]; then
        "$each" || return 4
    fi
    if ! "$_p_read"; then
        echo "$_p_name: no answer from the app on $_p_what at the end of the ${timeout}s window${quiet_since:+, none for the last $(( SECONDS - quiet_since ))s} (${!_p_err})" >&2
        return 2
    fi
    if [ -n "${_p_settles:-}" ] && ! "$_p_settles"; then
        _poll_answers_unsettled
        return 5
    fi
    # Judged only after answers inside the window: a pass needs the window to
    # have been observed at all, or what a caller collected per tick (a value
    # seen or never seen) would stand on nothing.
    if [ "$judge_late" -eq 1 ] && [ "$answered" -eq 1 ]; then
        "$@" && return 0
    elif [ "$judge_late" -eq 0 ]; then
        for _p_v in "${_p_keep[@]}"; do
            printf -v "$_p_v" '%s' "${_p_window[$_p_i]}"
            _p_i=$(( _p_i + 1 ))
        done
    fi
    if [ "$answered" -eq 0 ]; then
        echo "$_p_name: the app answered $_p_what only after the ${timeout}s window, never inside it" >&2
        return 2
    fi
    return 1
}

# One _poll_answers tick: the --each command, a read, then the predicate if
# the app answered. It updates _poll_answers' answered / last / quiet_since /
# stop_rc, which bash's dynamic scoping makes visible here. Whatever has to
# stop the poll before its window ends (a failed --each command, a refused
# token, an answer _p_settles rejects) ends poll_until by returning 0, with
# stop_rc set.
_poll_answers_tick() {
    if [ -n "$each" ] && ! "$each"; then
        stop_rc=4
        return 0
    fi
    if ! "$_p_read"; then
        if [ "${RPC_REFUSED:-0}" = 1 ]; then
            echo "$_p_name: ${!_p_err} on $_p_what; a token does not start working by waiting, so the poll stops" >&2
            stop_rc=2
            return 0
        fi
        last=0
        if [ -z "$quiet_since" ]; then
            quiet_since="$SECONDS"
            echo "$_p_name: no answer from the app on $_p_what (${!_p_err}); still polling" >&2
        fi
        return 1
    fi
    if [ -n "$quiet_since" ]; then
        echo "$_p_name: the app answers $_p_what again, after $(( SECONDS - quiet_since ))s without an answer" >&2
        quiet_since=""
    fi
    answered=1 last=1
    if [ -n "${_p_settles:-}" ] && ! "$_p_settles"; then
        _poll_answers_unsettled
        stop_rc=5
        return 0
    fi
    "$@"
}

_poll_answers_unsettled() {
    echo "$_p_name: the app answered $_p_what with HTTP ${RPC_STATUS:-?}, which waiting cannot turn into a 200, so the poll stops" >&2
}

# state_why <status> <message> — the failure message for a state_query or
# poll_state status: <message> as given when the app answered, and a statement
# that the app did not, so the check never ran, when it did not.
state_why() {
    case "$1" in
        2)
            if [ "${RPC_REFUSED:-0}" = 1 ]; then
                echo "the app refused the driver's token on /state (reason logged above), so this went unchecked: $2"
            else
                echo "no answer from the app on /state (reason logged above), so this went unchecked: $2"
            fi ;;
        3) echo "the jq filter failed on the app's /state answer (jq's error is above): $2" ;;
        4) echo "the per-tick check handed to poll_state failed (its output is above), so this went unchecked: $2" ;;
        *) echo "$2" ;;
    esac
}

# --- menu-bar badge seen during a lane ----------------------------------------
#
# /state.badge is the BadgeKind the menu bar shows (MenuBarIcon.swift:
# inactive, recording, transcribing, diarizing, processing, userAction, done,
# error, updateAvailable). A lane notes it on each snapshot its polls already
# read and asserts on the set at the end, which needs no extra reads: only a
# badge that lasts longer than the poll interval can be asserted as seen
# (recording, for the length of the meeting), while an absence holds whatever
# the timing.
E2E_BADGES_SEEN=""

# badge_note [<state json>] — add the snapshot's badge (the argument, or
# STATE_BODY) to E2E_BADGES_SEEN, space-separated, each value once. Always
# returns 0, since it runs inside poll predicates.
badge_note() {
    local badge
    badge="$(jq -r '.badge // empty | strings' <<<"${1:-${STATE_BODY:-null}}" 2>/dev/null)" || return 0
    [ -n "$badge" ] || return 0
    case " $E2E_BADGES_SEEN " in
        *" $badge "*) ;;
        *) E2E_BADGES_SEEN="${E2E_BADGES_SEEN:+$E2E_BADGES_SEEN }$badge" ;;
    esac
    return 0
}

# badge_seen <badge> — whether badge_note has seen that value.
badge_seen() {
    case " $E2E_BADGES_SEEN " in *" $1 "*) return 0 ;; esac
    return 1
}

# badges_seen_among <badge>... — those of the given values badge_note has seen,
# space-separated, in the order given; empty when none.
badges_seen_among() {
    local badge out=""
    for badge in "$@"; do
        if badge_seen "$badge"; then out="${out:+$out }$badge"; fi
    done
    printf '%s' "$out"
}

# watch_state — the app's watch state: the loop's state, empty when there is no
# watch loop, and `unreadable` when the app did not answer, so a dead or hung
# app never reads as "not watching".
watch_state() { state_query '.watchState // ""' 2>/dev/null || echo unreadable; }

# rpc_post_status <path> <json> [max-time] — POST a JSON body to the debug RPC
# server and print only the HTTP status, `000` when nothing answered. For the
# calls whose status code is the contract under test. Uses the calling
# driver's RPC_BASE and RPC_TOKEN.
rpc_post_status() {
    local code
    code="$(rpc_curl --silent --max-time "${3:-15}" -o /dev/null -w '%{http_code}' -X POST \
        --header "Content-Type: application/json" \
        --data "$2" "$RPC_BASE$1" 2>/dev/null)" || true
    echo "${code:-000}"
}

# rpc_post <path> <json> — POST a JSON body to the dev RPC server and print the
# response body, `{}` when nothing answered, so a caller's jq reads a missing
# answer as a missing field. Same base, token and timeout as rpc_post_status.
rpc_post() {
    rpc_curl --silent --show-error --max-time 15 -X POST \
        --header "Content-Type: application/json" \
        --data "$2" "$RPC_BASE$1" 2>/dev/null || echo '{}'
}

# Assert that a process matching `$pattern` is running. Exits 1 with a
# clear error if not. Intended for polling loops that would otherwise
# burn their full timeout if the app crashed mid-poll — the loop just
# sees `{}` (or no /state response) and surfaces a misleading
# "expected X never happened" error.
#
# Pattern-based (via `pgrep -f`) rather than PID-based: an app started
# through `open` (the way the lanes launch it, see the e2e-architecture
# skill) is no child of the driver, so there is no PID to hold. The default
# matches the deployed dev .app — same string as `quit_running_app`.
assert_app_alive() {
    local pattern="${1:-MeetingTranscriber-Dev.app/Contents/MacOS/MeetingTranscriber}"
    if ! pgrep -f "$pattern" >/dev/null 2>&1; then
        die "app process matching '$pattern' is not running"
    fi
}

# Poll a predicate until it succeeds or a timeout elapses. The loop
# mechanics (deadline tracking, probe-then-sleep, timeout result) live
# here so the e2e drivers stop re-deriving them inline.
#
# Usage: poll_until <timeout_s> <interval_s> <predicate> [args...]
#
# <predicate> is a command — typically a shell function — re-run each
# tick in the CURRENT shell, so it can both read and assign caller-scope
# variables (e.g. stash a parsed /state field for post-loop asserts).
# Running in an `if` condition also suspends `set -e` for the predicate
# body, so intermediate `jq`/`curl` hiccups don't abort the script.
# Probe-then-sleep: an already-true condition returns on the first tick,
# and one final probe runs right before the deadline check.
#
# Returns 0 on success, 1 on timeout. The caller decides how to report a
# timeout (its own prefixed `fail()`, `die`, or a custom diagnostic
# dump) — this stays agnostic to per-script conventions.
poll_until() {
    local timeout="$1" interval="$2"
    shift 2
    local deadline=$(( $(date +%s) + timeout ))
    while true; do
        if "$@"; then
            return 0
        fi
        [ "$(date +%s)" -lt "$deadline" ] || return 1
        sleep "$interval"
    done
}

# Snapshot a defaults value for later restoration, or empty when the
# key isn't set. The caller's `$()` command substitution strips the
# trailing newline that `defaults read` emits, so internal whitespace
# in string values (e.g. "hello world") is preserved — important once
# this gets used for keys beyond the current numeric/bool callsites.
# Trailing `|| true` keeps a missing key from tripping `set -e`.
snapshot_default() {
    local bundle="$1"
    local key="$2"
    /usr/bin/defaults read "$bundle" "$key" 2>/dev/null || true
}

# Restore a defaults boolean from a snapshotted value as returned by
# `defaults read`. That command returns "0"/"1" but `-bool` only
# accepts the literal tokens `true`/`false`/`yes`/`no`; without this
# translation the cleanup path bails out on the first restore call
# and prints the defaults usage screen. Empty `saved` (key wasn't set
# before the test) deletes the key.
restore_bool_default() {
    local bundle="$1"
    local key="$2"
    local saved="$3"
    case "$saved" in
        1) /usr/bin/defaults write "$bundle" "$key" -bool true ;;
        0) /usr/bin/defaults write "$bundle" "$key" -bool false ;;
        *) /usr/bin/defaults delete "$bundle" "$key" 2>/dev/null || true ;;
    esac
}

# Float companion to `restore_bool_default`. Empty `saved` (key wasn't
# set before the test) deletes the key; anything else is written back
# as `-float`. `defaults read` returns floats as plain numeric strings
# (e.g. "30" or "30.5"), and `-float "30"` is happily accepted by
# `defaults write` even without a decimal point.
restore_float_default() {
    local bundle="$1"
    local key="$2"
    local saved="$3"
    if [ -n "$saved" ]; then
        /usr/bin/defaults write "$bundle" "$key" -float "$saved"
    else
        /usr/bin/defaults delete "$bundle" "$key" 2>/dev/null || true
    fi
}

# Integer companion to restore_bool_default / restore_float_default. Empty
# `saved` deletes the key; anything else is written as `-int`. Keys like
# `minSpeakers` are read by the app as `defaults.object(forKey:) as? Int`, so
# they must round-trip through `-int` (a `-float` or bare-string write would
# fail the cast and silently fall back to the default sentinel).
restore_int_default() {
    local bundle="$1"
    local key="$2"
    local saved="$3"
    if [ -n "$saved" ]; then
        /usr/bin/defaults write "$bundle" "$key" -int "$saved"
    else
        /usr/bin/defaults delete "$bundle" "$key" 2>/dev/null || true
    fi
}

# Write a dev-bundle default so the RUNNING APP actually sees it.
#
# Say once per run that this host redirects `defaults <bundle-id>` into a
# container, so the next time one appears it carries a timestamp in a log
# instead of surfacing days later as a lane that configures nothing.
_CONTAINER_WARNED=""
_warn_once_about_container() {
    local bundle="$1"
    [ -n "$_CONTAINER_WARNED" ] && return 0
    if [ -d "$HOME/Library/Containers/$bundle" ]; then
        _CONTAINER_WARNED=1
        echo "note: $HOME/Library/Containers/$bundle exists, so \`defaults <bundle-id>\` is redirected there." >&2
        echo "note: lane settings are written to $(dev_standard_plist "$bundle") instead. Remove the container to clear the redirect." >&2
    fi
    return 0
}

# The write that matters is the FIRST one: the standard-domain plist, because a
# non-sandboxed app resolves its UserDefaults there and the dev .app is not
# sandboxed. Writing it by absolute path was measured coherent with cfprefsd on
# macOS 26.6.2 in every configuration tried: cold and warm daemon cache, file
# absent or present, container present or absent, and a live client that does
# its own set plus synchronize after an external write. No failure window, so
# this is not a race the lanes keep winning by luck.
#
# `defaults write <bundle-id>` is deliberately NOT used. cfprefsd redirects it
# into the app's container, and the trigger is a container that
# containermanagerd has REGISTERED for the identifier, not the directory merely
# existing: creating the path by hand does not redirect, and `rm -rf` of a
# registered container stops the redirect without the directory coming back.
# That removal is the operational cure on a host that has one. What created the
# container on the runner is NOT established, and it was not this repo:
# build_release.sh signs even the App Store variant with the release
# identifier, and that workflow runs on a GitHub-hosted image.
#
# The container plist is written only when it already exists, so a lane never
# creates one. Feeding a domain nothing reads would leave a future sandboxed
# build under this identifier starting up with a test lane's settings.
#
# Measured on the self-hosted runner: with only the redirected write, every
# setting a lane wrote was invisible to the app, which is how e2e-app and
# e2e-browser came to fail with no record-only sidecar and no error anywhere.
#
# `type` is one of bool / int / float / string (default string).
write_dev_default() {
    local bundle="$1" key="$2" value="$3" type="${4:-string}"
    local -a args
    case "$type" in
        bool) args=(-bool "$value") ;;
        int) args=(-int "$value") ;;
        float) args=(-float "$value") ;;
        data) args=(-data "$value") ;; # as hexadecimal digits
        *) args=("$value") ;;
    esac
    /usr/bin/defaults write "$(dev_standard_plist "$bundle")" "$key" "${args[@]}" 2>/dev/null || true
    _warn_once_about_container "$bundle"
    local container
    container="$(dev_container_plist "$bundle")"
    if [ -f "$container" ]; then
        /usr/bin/defaults write "$container" "$key" "${args[@]}" 2>/dev/null || true
    fi
    return 0
}

# Delete a dev-bundle default from every domain `write_dev_default` writes.
# Deleting only some of them leaves the app reading a stale value from the one
# that was missed, which looks exactly like the delete having had no effect.
delete_dev_default() {
    local bundle="$1" key="$2"
    /usr/bin/defaults delete "$(dev_standard_plist "$bundle")" "$key" 2>/dev/null || true
    local container
    container="$(dev_container_plist "$bundle")"
    if [ -f "$container" ]; then
        /usr/bin/defaults delete "$container" "$key" 2>/dev/null || true
    fi
    return 0
}

# Read the EFFECTIVE value of a dev-bundle default the way the app resolves it.
# The dev .app is NOT sandboxed, so it resolves its UserDefaults from the
# standard domain, and that is what this returns when the file exists. The
# container copy is only a fallback for a host where the standard plist has not
# been created yet; a plain `defaults read <bundle> <key>` cannot stand in for
# either, because cfprefsd redirects it into the container whenever one exists.
# Empty when unset. Two callers: e2e-app.sh, for diagnostic log lines and to
# skip the retention default check on a host that switched retention on (see
# `retention_default_verdict`); and e2e-bt-headset.sh, to refuse to launch
# while the dev app's preferences hold a custom Output Folder or a
# terminology rules file. It exists so a reader does not re-derive the
# container redirect by hand. Mutating a dev default needs `write_dev_default`; this is
# for verification and readback only.
read_dev_default_effective() {
    local bundle="$1"
    local container_plist="$2"
    local key="$3"
    local standard_plist
    standard_plist="$(dev_standard_plist "$bundle")"
    if [ -f "$standard_plist" ]; then
        /usr/bin/defaults read "$standard_plist" "$key" 2>/dev/null || true
    elif [ -f "$container_plist" ]; then
        /usr/bin/defaults read "$container_plist" "$key" 2>/dev/null || true
    else
        /usr/bin/defaults read "$bundle" "$key" 2>/dev/null || true
    fi
}

# --- settings as launch arguments ---------------------------------------------
#
# A lane that writes its settings into the dev bundle's preferences has to
# record and restore them, and a killed run leaves them changed for the next
# lane. Passed as launch arguments instead (`open <app> --args -key value`),
# they land in the process's argument domain, which UserDefaults.standard
# consults before the stored preferences and never writes back: nothing to
# restore, nothing a killed run can leave behind, and the container redirect
# described at write_dev_default does not matter.
#
# Only keys whose read in the app takes an argument-domain value are listed.
# Arguments arrive as strings: "YES", or a raw value. AppSettings reads the
# boolean keys below through `UserDefaults.flag(forKey:)`
# (`bool(forKey:default:)`), which accepts "YES"/"NO", the engine and the
# protocol provider through `string(forKey:)`, and the microphone's device UID
# as `object(forKey:) as? String`, which a string argument satisfies; the app shell's own
# auto-watch start reads `bool(forKey: "autoWatch")`, which takes "YES" too.
# The upgrade lane passes the same kind of arguments to the binary and asserts
# them. Keys read as `object(forKey:) as? Int` or `as? Double` (minSpeakers,
# pollInterval, the OpenAI sampling values) would not cast from a string and
# are deliberately absent. Each listed key has its /state.settings path, which
# is how the helper proves the argument arrived, or `-` for the few that
# /state does not show, which are passed unproven.
_e2e_launch_setting() {
    case "$1" in
        autoWatch) echo "bool .settings.detection.autoWatch" ;;
        recordOnly) echo "bool .settings.recording.recordOnly" ;;
        liveTranscriptionEnabled) echo "bool .settings.recording.liveTranscriptionEnabled" ;;
        liveTranscriptFileEnabled) echo "bool .settings.recording.liveTranscriptFileEnabled" ;;
        transcriptionEngine) echo "string .settings.transcription.engine" ;;
        unloadModelsWhenIdle) echo "bool .settings.transcription.unloadModelsWhenIdle" ;;
        noMic) echo "bool .settings.recording.noMic" ;;
        micDeviceUID) echo "string .settings.recording.micDeviceUID" ;;
        diarize) echo "bool .settings.diarization.diarize" ;;
        protocolProvider) echo "string .settings.protocolGeneration.provider" ;;
        parakeetLanguage) echo "string .settings.transcription.parakeetLanguage" ;;
        customVocabularyEnabled) echo "bool .settings.transcription.customVocabularyEnabled" ;;
        vadEnabled) echo "bool .settings.diarization.vadEnabled" ;;
        compressKeptRecordings) echo "bool .settings.output.compressKeptRecordings" ;;
        # Not in /state.settings, so passed without a readback ("-"): a lane
        # that depends on one asserts its effect instead.
        startRecordingsMicMuted) echo "bool -" ;;
        recordingRetentionEnabled) echo "bool -" ;;
        recordingStorageLimitEnabled) echo "bool -" ;;
        echoCancellationEnabled) echo "bool -" ;;
        echoDedupEnabled) echo "bool -" ;;
        terminologyRulesText) echo "string -" ;;
        terminologyRulesFilePath) echo "string -" ;;
        # Read as `data(forKey:)`, which an argument-domain string is not: an
        # empty argument hides a stored bookmark.
        terminologyRulesFileBookmark) echo "string -" ;;
        *) return 1 ;;
    esac
}

# launch_dev_app <bundle> [--env NAME=VALUE]... [--] [<key>=<value>]...
# Start the bundle with `open`, the settings as launch arguments (`true`/`false`
# for a boolean key), wait up to RPC_READY_TIMEOUT_S (default 30) for the RPC
# server (rpc_ready, so the caller's RPC_TOKEN_FILE), then read
# /state.settings and require every setting to be what was passed. `--env`
# goes to `open`, the one way an environment variable reaches a process
# LaunchServices starts (MEETINGTRANSCRIBER_DEBUG_RPC=1 brings the RPC server
# up without the debugRPCEnabled preference). The app must not be running:
# `open` only activates a running app and drops the arguments, which the
# readback then reports.
# 0: launched and every setting in effect. 1: the RPC server did not come up,
# or the app reports another value (a launch argument that did not arrive). 2:
# a key or value this helper cannot pass, refused before anything starts. On
# 1 and 2 the reason is in E2E_LAUNCH_ERR.
# shellcheck disable=SC2034 # E2E_LAUNCH_ERR is the caller's to read
launch_dev_app() {
    local bundle="$1" pair key value spec path got
    shift
    local -a open_args=() app_args=() settings=()
    E2E_LAUNCH_ERR=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --env) open_args+=(--env "$2"); shift 2 ;;
            --) shift; break ;;
            -*) E2E_LAUNCH_ERR="launch_dev_app: unknown option $1"; return 2 ;;
            *) break ;;
        esac
    done
    for pair in "$@"; do
        key="${pair%%=*}" value="${pair#*=}"
        spec="$(_e2e_launch_setting "$key")" \
            || { E2E_LAUNCH_ERR="launch_dev_app: $key cannot be passed as a launch argument (see _e2e_launch_setting)"; return 2; }
        case "${spec%% *}:$value" in
            bool:true) app_args+=("-$key" YES) ;;
            bool:false) app_args+=("-$key" NO) ;;
            bool:*) E2E_LAUNCH_ERR="launch_dev_app: $key takes true or false, not '$value'"; return 2 ;;
            *) app_args+=("-$key" "$value") ;;
        esac
        settings+=("$key|$value|$spec")
    done
    # `${a[@]+...}`: bash 3.2 under `set -u` calls an empty array unbound.
    open ${open_args[@]+"${open_args[@]}"} "$bundle" ${app_args[@]+--args "${app_args[@]}"} \
        || { E2E_LAUNCH_ERR="\`open\` could not launch $bundle (see its message above)"; return 1; }
    local ready_s="${RPC_READY_TIMEOUT_S:-30}"
    poll_until "$ready_s" 1 rpc_ready \
        || { E2E_LAUNCH_ERR="RPC /healthz did not respond within ${ready_s}s of launching $bundle"; return 1; }
    [ "${#settings[@]}" -gt 0 ] || return 0
    local rc=0
    local readback_s="${E2E_LAUNCH_READBACK_S:-20}"
    poll_state "$readback_s" 1 state_is '.settings | type == "object"' || rc=$?
    if [ "$rc" -ne 0 ]; then
        E2E_LAUNCH_ERR="$(state_why "$rc" "the app answered, but no /state carrying settings arrived within ${readback_s}s, so whether the launch arguments took effect could not be read back")"
        return 1
    fi
    for pair in "${settings[@]}"; do
        IFS='|' read -r key value spec <<<"$pair"
        path="${spec#* }"
        [ "$path" != - ] || continue
        got="$(jq -r "$path | if . == null then \"<absent>\" else tostring end" <<<"$STATE_BODY" 2>/dev/null)" || got="<unreadable>"
        if [ "$got" != "$value" ]; then
            E2E_LAUNCH_ERR="the app was launched with $key=$value but reports ${path#.}=$got: the launch argument did not reach it (an app that was already running when \`open\` ran, or an \`open\` that dropped the arguments), so the lane would run on the stored setting instead"
            return 1
        fi
    done
    return 0
}

# --- mic-stall lane state that outlives one run -------------------------------
#
# The --mic-stall lane of e2e-app.sh switches the dev bundle's protocolProvider
# to `none` and runs the app in a throwaway home. Both have to be undone even
# when a run is killed, so what it needs to undo them is kept on disk and every
# later run of e2e-app.sh, whatever its lane, finishes the job.

# Restore protocolProvider from the record a mic-stall run wrote before it set
# `lane_value`. Nothing to do without a record. Restores only while the current
# value is still `lane_value`: anything else is a choice made since, which the
# old record must not overwrite, so the record is dropped and that is said.
# Verified by reading the value back, because the defaults helpers swallow
# every error: on a mismatch the record is kept for a later run and this
# returns 1.
mic_stall_restore_protocol() {
    local bundle="$1" container_plist="$2" record="$3" lane_value="$4"
    [ -f "$record" ] || return 0
    local before current after
    before="$(cat "$record")"
    current="$(read_dev_default_effective "$bundle" "$container_plist" protocolProvider)"
    if [ "$current" != "$lane_value" ]; then
        printf '[e2e-app] [mic-stall] protocolProvider is %s, not the %s a mic-stall run left; keeping it and dropping the record of %s\n' \
            "'${current:-<unset>}'" "'$lane_value'" "'${before:-<unset>}'"
        rm -f "$record"
        return 0
    fi
    if [ -n "$before" ]; then
        write_dev_default "$bundle" protocolProvider "$before"
    else
        delete_dev_default "$bundle" protocolProvider
    fi
    after="$(read_dev_default_effective "$bundle" "$container_plist" protocolProvider)"
    if [ "$after" != "$before" ]; then
        printf '[e2e-app] WARNING: could not restore protocolProvider to %s (it reads %s); keeping %s for the next run\n' \
            "'${before:-<unset>}'" "'${after:-<unset>}'" "$record" >&2
        return 1
    fi
    rm -f "$record"
    return 0
}

# e2e_is_lane_home <home> <stem> <parent> — whether `home` is one of a lane's
# own `mktemp` homes: directly inside `parent`, named `<stem>.` plus the letters
# and digits mktemp fills in. Anchored on purpose: a substring match would take
# `<parent>/<stem>.a/../../Documents` too, and the callers remove what this
# accepts. The lanes with an isolated home (--mic-stall, --upgrade) each pass
# their own stem, so neither can remove the other's home.
e2e_is_lane_home() {
    local home="$1" stem="$2" parent="${3%/}"
    [[ "$home" =~ ^.*/${stem}\.[A-Za-z0-9]+$ ]] || return 1
    [ "${home%/*}" = "$parent" ]
}

# Whether `home` is one of the mic-stall lane's homes, created in
# MIC_STALL_HOME_PARENT (by default $TMPDIR or /tmp, as the lane does).
mic_stall_is_lane_home() {
    e2e_is_lane_home "$1" e2e-mic-stall-home "${MIC_STALL_HOME_PARENT:-${TMPDIR:-/tmp}}"
}

# Remove a mic-stall run's throwaway home, unless the app that used it (`pid`)
# is still running: a failed run leaves its app up and writing there. A kept
# home is listed with that pid in `kept_list`, so a later run can remove it
# once that app is gone (`mic_stall_sweep_kept_homes`). Only the lane's own
# homes are ever touched (`mic_stall_is_lane_home`).
mic_stall_release_home() {
    local home="$1" pid="$2" kept_list="$3"
    mic_stall_is_lane_home "$home" || return 0
    [ -d "$home" ] || return 0
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        mkdir -p "$(dirname "$kept_list")"
        printf '%s %s\n' "$pid" "$home" >>"$kept_list"
        printf '[e2e-app] [mic-stall] app (pid %s) still running; leaving its home %s for a later run to remove\n' "$pid" "$home"
    else
        rm -rf "$home"
    fi
}

# Remove every home in `kept_list` whose app has exited; keep the entries
# whose app still runs. The list goes once it is empty.
mic_stall_sweep_kept_homes() {
    local kept_list="$1" keep="" pid home
    [ -f "$kept_list" ] || return 0
    while read -r pid home; do
        [ -n "$home" ] || continue
        mic_stall_is_lane_home "$home" || continue
        if kill -0 "$pid" 2>/dev/null; then
            keep="$keep$pid $home"$'\n'
        elif [ -d "$home" ]; then
            rm -rf "$home"
        fi
    done <"$kept_list"
    if [ -n "$keep" ]; then
        printf '%s' "$keep" >"$kept_list"
    else
        rm -f "$kept_list"
    fi
}

# The pids of every running MeetingTranscriber that is not the dev app, the
# installed one above all, space-separated. Matched on the exact process name,
# then excluded by the dev bundle in its command line.
non_dev_meetingtranscriber_pids() {
    { pgrep -x MeetingTranscriber || true; } | while read -r p; do
        ps -o command= -p "$p" 2>/dev/null | grep -q "MeetingTranscriber-Dev.app/" || printf '%s ' "$p"
    done
}

# Delete the recording artifacts THIS run created — every file under `rec_dir`
# newer than `marker` (create the marker before the run starts recording).
# Killing the app mid-recording orphans a raw temp; the next run's app
# crash-recovers it into a garbage job that, once errored, never enters
# processed_recordings.json and so re-enqueues on every launch.
#
# GUARDED to CI via $GITHUB_ACTIONS (never set in a developer's shell): dev and
# prod share the recordings dir on a developer machine, so a local sweep could
# delete a real recording made during the run. Locally the orphans are harmless
# — the next app launch recovers them. `-newer` leaves pre-existing files alone.
sweep_run_artifacts() {
    local rec_dir="$1"
    local marker="$2"
    if [ "${GITHUB_ACTIONS:-}" = "true" ] && [ -n "$marker" ] && [ -d "$rec_dir" ]; then
        find "$rec_dir" -type f -newer "$marker" -delete 2>/dev/null || true
    fi
}

# Common German words, matched whole. Function words rather than words from the
# fixture's script, because the live lane cannot choose which part of the
# meeting it records: the app starts recording only once it has DETECTED the
# meeting, so the opening seconds are never captured and the remaining slice
# shifts run to run. Measured over 13 runs, a content-word list drawn from the
# script matched exactly [Status Entwicklung] twelve times and [Entwicklung]
# once — a ceiling of 2 against a floor of 2, so the gate was one dropped word
# from red while nothing was wrong with the recording.
#
# What the gate is actually for is unchanged: catching an English hallucination
# or garbage that got past the size check. Any German speech carries several of
# these; English carries none.
# Kept broad on purpose: the margin comes from the list being long enough that
# any few German sentences hit several, not from a low threshold.
GERMAN_MARKER_WORDS=(
    und die der den das ein ist sind nicht noch mit für haben wir ich
)
GERMAN_MARKER_WORDS_MIN=3

# True when the transcript reads as German. Word-boundary matching (`-w`) is
# load-bearing: with substring matching, English "submit"/"listed"/"sound"
# contain mit/ist/und and fluent English would pass the very check meant to
# reject it.
transcript_is_german() {
    local transcript_path="$1"
    local matched=0 hit="" word
    for word in "${GERMAN_MARKER_WORDS[@]}"; do
        if grep -qiw -- "$word" "$transcript_path" 2>/dev/null; then
            matched=$(( matched + 1 )); hit="$hit $word"
        fi
    done
    GERMAN_MARKER_HITS="${hit# }"
    GERMAN_MARKER_MATCHED="$matched"
    [ "$matched" -ge "$GERMAN_MARKER_WORDS_MIN" ]
}

# transcript_covered_seconds <transcript> — how far into the recording the
# transcript reaches, in whole seconds, on stdout; status 1 and no output when it
# has no segment line (or cannot be read). A line is `[MM:SS] Label: text`, or
# `[H:MM:SS] ...` from an hour on (TimestampedSegment in the app); only a stamp
# at the start of a line counts, so a time spoken in the text is not one. A line
# is a block of one speaker's consecutive segments (mergeConsecutiveSpeakers)
# and carries only its first segment's start, so where it ends is estimated
# from its words at TRANSCRIPT_WORDS_PER_SECOND, a rate faster than speech:
# the estimate falls short of the real end, never past it. Without it a
# complete transcript whose diarization heard one voice, a single block at
# [00:00], would read as covering nothing. The latest estimated end over all
# lines, since nothing promises a merged dual-track transcript is in time order.
TRANSCRIPT_WORDS_PER_SECOND=4
transcript_covered_seconds() {
    awk -v rate="$TRANSCRIPT_WORDS_PER_SECOND" '
        match($0, /^\[([0-9]+:)?[0-9][0-9]:[0-9][0-9]\]/) {
            n = split(substr($0, 2, RLENGTH - 2), part, ":")
            s = (n == 3) ? part[1] * 3600 + part[2] * 60 + part[3] : part[1] * 60 + part[2]
            text = substr($0, RLENGTH + 1)
            colon = index(text, ": ")
            if (colon > 0) text = substr(text, colon + 2)
            words = split(text, w, /[ \t]+/)
            for (i = 1; i <= words; i++) if (w[i] == "") words--
            end = s + int(words / rate)
            if (!found || end > max) { max = end; found = 1 }
        }
        END { if (found) print max; else exit 1 }
    ' "$1" 2>/dev/null
}

# _pid_is_alive <pid> — does this process exist, whether or not we may signal it.
#
# `kill -0` answers a different question: "may I signal it". It fails the same
# way for a dead pid and for a live one owned by somebody else, so a guard whose
# whole purpose is not to fail open cannot rest on it alone. Measured: `kill -0 1`
# reports "Operation not permitted" and exits 1 while launchd is plainly
# running. `ps -p` answers existence regardless of ownership.
_pid_is_alive() {
    kill -0 "$1" 2>/dev/null && return 0
    ps -p "$1" >/dev/null 2>&1
}

# _no_pid_alive <pid>... — the pids arrive as separate arguments rather than as
# one string on purpose. Splitting a string depends on the CALLER's IFS, and a
# caller with IFS unset of its space turns both the kill and the check into
# no-ops whose failures cancel into a false success. Measured on two live
# processes with IFS set to newline: reported gone, both still running.
_no_pid_alive() {
    local pid
    for pid in "$@"; do
        _pid_is_alive "$pid" && return 1
    done
    return 0
}

# kill_and_verify_gone <pattern> [timeout_s] — SIGKILL every process matching
# `pattern` and prove those processes are gone. Returns 1 when the pattern
# matched nothing, when pgrep could not answer, and when a victim is still
# alive after `timeout_s`.
#
# `pkill` reports "matched nothing" and "killed it" identically to a caller that
# discards the status, and a lane that kills and then asserts on files cannot
# tell the two apart: a live process leaves the files in exactly the state the
# assertions expect.
#
# THE WHOLE SEQUENCE LIVES HERE, and that is the point. An earlier draft of this
# same change only waited for the pattern to stop matching, which reads "gone" on
# the first tick when the pattern matches nothing — the likeliest failure of all,
# since a pattern is a path fragment and paths get renamed. A caller cannot fix
# that by checking first either, because the process can exit on its own between
# its check and its kill. So the victims are captured once, before the signal,
# and it is THOSE PROCESS IDS that have to disappear.
#
# Watching ids rather than the pattern also matters on a shared host: the pattern
# names a deploy path that every lane and the console user share, so another
# process matching it can appear while this one waits. An empty victim list is a
# refusal rather than an early success, because having nothing to wait for and
# having killed something are opposite facts.
kill_and_verify_gone() {
    local pattern="$1" timeout_s="${2:-10}" raw status=0 pid
    local -a victims=()

    # `--` because a pattern may begin with a dash, which pgrep would otherwise
    # read as an option; measured, it exits 2 for a usage error. And the status
    # is examined rather than discarded: 1 means no match, anything above it
    # means pgrep could not answer, and reporting that as "matched no process"
    # would be a confident wrong diagnosis.
    raw="$(pgrep -f -- "$pattern")" || status=$?
    if [ "$status" -gt 1 ]; then
        echo "kill_and_verify_gone: pgrep failed with status $status for '$pattern'," >&2
        echo "  so whether anything matched is unknown. Refusing rather than guessing." >&2
        return 1
    fi

    while IFS= read -r pid; do
        if [ -n "$pid" ]; then
            victims+=("$pid")
        fi
    done <<< "$raw"

    if [ "${#victims[@]}" -eq 0 ]; then
        echo "kill_and_verify_gone: '$pattern' matched no process, so the kill would" >&2
        echo "  be a no-op. Refusing rather than reporting a kill that never happened:" >&2
        echo "  everything a caller does after this point is equally true of a process" >&2
        echo "  that is still running." >&2
        return 1
    fi

    kill -KILL "${victims[@]}" 2>/dev/null || true

    if poll_until "$timeout_s" 0.2 _no_pid_alive "${victims[@]}"; then
        return 0
    fi
    echo "kill_and_verify_gone: still alive after ${timeout_s}s despite SIGKILL:" >&2
    for pid in "${victims[@]}"; do
        _pid_is_alive "$pid" && echo "    pid $pid" >&2
    done
    return 1
}

# Files a completed pipeline would have written under the output folder, newer
# than `marker`. The record-only lanes use this as a negative assertion:
# record-only short-circuits before transcription and protocol generation, so a
# `.txt` or `.md` belonging to this meeting means the pipeline ran when it must
# not have.
#
# Searches the output ROOT rather than one subdirectory, deliberately. The
# transcript and the protocol land in `<output>/protocols` while the audio and
# its sidecar land in `<output>/recordings`, and pinning the search to the
# recordings directory is how this assertion came to be satisfied
# unconditionally: no `.txt` or `.md` can appear there in either the working or
# the broken world. Searching from the root cannot be outlived by a change to
# which subdirectory the app writes into.
#
# record_only_violation <state-json> <expected-last-job-id> — why the pipeline
# is not idle, or nothing at all when it is.
#
# Two observations, and the second is the one a record-only lane was missing.
# `lastJob` is the last FINISHED job, so a job that is still waiting or
# transcribing is invisible to it, and the transcript that would betray the same
# job is written near the END of the pipeline. A lane checking both a few
# seconds after the recording stops would therefore pass while a regression was
# busy transcribing, which is precisely what record-only forbids.
#
# The queue counters see exactly the states `lastJob` hides. Together the two
# turn "nothing finished" into "nothing ran", which is the actual promise.
#
# Pure on purpose: it takes the snapshot rather than fetching it, so the
# decision can be exercised against crafted state without an app.
record_only_violation() {
    local snapshot="$1" expected_id="$2" lj_id in_flight
    lj_id="$(jq -r '.lastJob.jobID // empty' <<<"$snapshot")"
    if [ "$lj_id" != "$expected_id" ]; then
        printf 'lastJob.jobID changed to %s (was %s)' "${lj_id:-<none>}" "${expected_id:-<none>}"
        return 0
    fi
    # No `// 0` default. An absent counter and a counter reading zero are
    # opposite facts: the first means the snapshot cannot answer the question,
    # which a renamed field or an older app would produce, and defaulting it to
    # zero would make this assertion quietly stop looking while still reporting
    # success. That is the failure this whole check exists to remove.
    in_flight="$(jq -r 'if (.pipeline.activeJobCount == null) or (.pipeline.waitingJobCount == null)
                        then "unknown"
                        else (.pipeline.activeJobCount + .pipeline.waitingJobCount) end' <<<"$snapshot")"
    if [ "$in_flight" = unknown ]; then
        printf 'the pipeline job counters are missing from /state, so whether a job is in flight cannot be told'
        return 0
    fi
    if [ "${in_flight:-0}" != 0 ]; then
        printf '%s pipeline job(s) waiting or running' "$in_flight"
        return 0
    fi
}

# live_transcript_violation <file>: why a finished live transcript file (one
# JSON Lines file per recording, docs/live-transcript.md) breaks its format, or
# nothing at all when it holds. A finished file starts with `start`, ends with
# `end`, carries at least one `final` with text, and every line is a JSON object
# with `v` 1. Each line is parsed on its own (`jq -R`), so one broken line names
# its number instead of failing the whole read. A file with no text at all
# gives exactly LIVE_TRANSCRIPT_NO_TEXT, so a caller that reads several files
# (a recording split into two calls) can accept one without finals.
LIVE_TRANSCRIPT_NO_TEXT="no final event carries text"
live_transcript_violation() {
    local file="$1" verdict
    [ -s "$file" ] || { printf 'the live transcript %s is missing or empty' "$file"; return 0; }
    verdict="$(jq -R -s -r --arg no_text "$LIVE_TRANSCRIPT_NO_TEXT" '
        [split("\n") | to_entries[] | select(.value != "")
         | {n: (.key + 1), e: (.value | try fromjson catch null)}] as $lines
        | ([$lines[] | select((.e | type) != "object" or .e.v != 1)] | first) as $bad
        | if $bad != null and ($bad.e | type) != "object" then "line \($bad.n) is not a JSON object"
          elif $bad != null then "line \($bad.n) has v \($bad.e.v | tojson), not 1"
          elif $lines[0].e.type != "start" then "the first line is a \($lines[0].e.type | tojson) event, not start"
          elif $lines[-1].e.type != "end" then "the last line is a \($lines[-1].e.type | tojson) event, not end: the recording was never ended"
          elif ([$lines[] | select(.e.type == "final" and ((.e.text // "") | length) > 0)] | length) == 0
            then $no_text
          else empty end' "$file" 2>/dev/null)" || verdict="jq could not read $file"
    printf '%s' "$verdict"
}

# echo_suppressed_violation <job-json> <min>: why the job left fewer than <min>
# microphone segments out of its transcript, or nothing at all when it left
# enough. A missing or non-numeric count and a record jq cannot read fail too:
# none of them shows that anything was removed, and jq orders every string
# above every number, so a count of "0" would otherwise clear any floor. An
# empty record is refused before jq, which reads it as no input and says nothing.
# jq's output is kept only when it succeeds, so a record that is not JSON, not
# shaped like a job or followed by junk gives one reason, not a partial verdict
# with the error appended.
echo_suppressed_violation() {
    case "$2" in
        '' | *[!0-9]*) printf 'the floor %s is not a count' "${2:-<empty>}"; return 0 ;;
    esac
    [ -n "$1" ] || { printf 'the job record is empty'; return 0; }
    local out
    out="$(jq -r --argjson min "$2" '
        .echo.suppressedSegments as $n
        | if ($n | type) != "number" then "no suppressedSegments count in the verdict"
          elif $n < $min then "\($n) segment(s) suppressed, below the floor of \($min)"
          else empty end' <<<"$1" 2>/dev/null)" \
        || { printf 'jq could not read the job record (not JSON, or not shaped like a job)'; return 0; }
    printf '%s' "$out"
}

# NOT LOOKING IS NOT THE SAME AS FINDING NOTHING, and both callers read this
# function's OUTPUT, so the distinction has to live in its status. Two ways to
# come back empty without having looked, both measured:
#
#   - `find` exits 1 when a subtree cannot be read, having printed its complaint
#     to stderr and nothing to stdout. Leaving stderr visible makes that legible
#     in a log and changes nothing for the caller, which sees an empty string
#     and calls it clean.
#   - a directory that is not there yields nothing at all.
#
# The second is worth refusing rather than tolerating precisely because this
# lane now asserts the app resolved this exact path: if it then does not exist,
# something is wrong somewhere else, and answering "no artifacts" would report
# that as a pass.
#
# So: 0 and output means artifacts were found, 0 and no output means the tree was
# read and is clean, and 2 means the question could not be answered. Callers must
# separate the last one, or the fail-open comes straight back.
pipeline_output_artifacts() {
    local output_dir="$1" marker="$2" found status=0

    # Belt and braces, and deliberately so: `find` fails on a missing directory
    # by itself and would reach the same refusal below. This branch exists to
    # say WHY in the one case that has a likely cause, so removing it costs a
    # diagnosis rather than the verdict.
    if [ ! -d "$output_dir" ]; then
        echo "pipeline_output_artifacts: $output_dir does not exist, so nothing could be" >&2
        echo "  looked at. Refusing rather than reporting an empty tree as a clean one." >&2
        return 2
    fi

    # `-L` because BSD find defaults to -P and will not descend a symlink, while
    # `test -d` above follows one. Measured: with the output folder itself, or
    # just `protocols/` inside it, symlinked elsewhere, the search returned
    # nothing and status 0 while a transcript sat plainly behind the link. For a
    # NEGATIVE assertion, following links is also the safe direction: seeing more
    # can only make this fail, never pass.
    found="$(find -L "$output_dir" -type f -newer "$marker" \
        \( -name '*.txt' -o -name '*.md' \))" || status=$?
    if [ "$status" -ne 0 ]; then
        echo "pipeline_output_artifacts: find exited $status under $output_dir, so whether" >&2
        echo "  the pipeline wrote anything is unknown. Reporting that as clean is the" >&2
        echo "  defect this function exists to remove." >&2
        return 2
    fi
    printf '%s' "$found"
}

# snapshot_new_job_ids <snapshot.json> <title> [known-id...] — the ids of the
# jobs in a pipeline snapshot file titled exactly <title> and not among the
# known ids, one per line. Used by the --quit-flush lane to read what a quit
# left on disk, after the process is gone and before anything relaunches.
#
# Status 2 when the file is missing or does not parse: that is not the same
# as "the job is absent", and the lane reports the two differently. Empty
# output with status 0 means the file was read and holds no such job.
snapshot_new_job_ids() {
    local snapshot="$1" title="$2"
    shift 2
    if [ ! -f "$snapshot" ]; then
        echo "snapshot_new_job_ids: no snapshot at $snapshot" >&2
        return 2
    fi
    # Validate before extracting. `jq -e` cannot carry both answers: measured
    # with jq 1.7, a torn file exits 4, the same status as "no output", so a
    # half-written snapshot would read as one that lacks the job.
    if ! jq -e 'type == "array"' "$snapshot" >/dev/null 2>&1; then
        echo "snapshot_new_job_ids: $snapshot does not parse as a job array" >&2
        return 2
    fi
    local known
    known="$(printf '%s\n' "$@" | jq -R . | jq -s .)"
    jq -r --arg title "$title" --argjson known "$known" \
        '.[] | select(.meetingTitle == $title) | .id | select(. as $id | $known | index($id) | not)' \
        "$snapshot"
}

# Must equal `PersistentDiagnosticLog.streamPredicate`. A drift cannot pass
# silently: the --quit-flush lane asserts at launch that the app has no
# leftover `log stream` child matching it, so a changed predicate fails
# there, before the orphan check that relies on it could report a false
# "none left".
MT_LOG_STREAM_PREDICATE="subsystem CONTAINS 'com.meetingtranscriber'"

# unified_log_unusable <stream|show> [log-binary] — whether this user cannot
# use the unified log the way the --quit-flush lane needs (its header says why
# that rules out a non-admin user on macOS 26).
#   stream  a one-second `log stream` must run;
#   show    an entry written through `logger` just before must come back, so a
#           `log show` that answers but returns nothing also counts.
# Prints a one-line reason unless usable. Status 0: refused for want of
# permission (the macOS 26 non-admin case); 1: usable; 2: unknown mode; 3: any
# other failure (a failed write, an empty answer, an unrecognised error), which
# is not that host property. For tests: the binary is the second
# argument, and UNIFIED_LOG_PROBE_LOGGER and UNIFIED_LOG_PROBE_SLEEP replace the
# logger command and the wait between reads.
unified_log_unusable() {
    local mode="$1" bin="${2:-/usr/bin/log}" out="" token i
    case "$mode" in
        stream)
            out="$("$bin" stream --predicate 'process == "mt-e2e-log-probe"' --timeout 1 2>&1)" && return 1
            ;;
        show)
            token="mt-e2e-log-probe-$$-$RANDOM"
            if ! "${UNIFIED_LOG_PROBE_LOGGER:-logger}" -t mt-e2e-log-probe "$token"; then
                echo "could not write the probe entry with logger"
                return 3
            fi
            # The entry can take a moment to become visible: up to five reads.
            # The predicate names logger's process, so `log`'s own record of
            # this invocation (which carries the token) is not returned.
            for i in 1 2 3 4 5; do
                [ "$i" -eq 1 ] || sleep "${UNIFIED_LOG_PROBE_SLEEP:-1}"
                out="$("$bin" show --last 1m --style compact \
                    --predicate "process == \"logger\" AND eventMessage CONTAINS \"$token\"" 2>&1)" || break
                grep -q -- "$token" <<<"$out" && return 1
                out="log show answered but did not return an entry written a moment before"
            done
            ;;
        *) echo "unknown mode '$mode'"; return 2 ;;
    esac
    # The refusal line, not the filter banner `log` prints before it; a
    # placeholder when the banner was all there was.
    local line
    if line="$(grep -m1 -E 'Must be admin|Could not open|not permitted' <<<"$out")"; then
        echo "$line"
        return 0
    fi
    line="$(grep -v '^Filtering the log data' <<<"$out" | grep -m1 . || true)"
    echo "${line:-<no output>}"
    return 3
}

# second_quit_outcome <trace> <osascript-output> — which of the two measured
# answers a second AppleScript quit, sent while the first was held open, got.
# <trace> is AppKit's and the Apple Event log of the quit (`log show --style
# compact`, the lines the --quit-flush lane greps), <osascript-output> what the
# script that sent the second quit printed. Prints one of:
#   cancelled                    AppKit refused it itself: the script got -128
#                                and AppKit logged "Canceling termination";
#   asked-after-reply <answer>   AppKit queued it and asked the delegate only
#                                after the held quit's reply, <answer> being
#                                what the delegate returned (NSTerminateNow,
#                                NSTerminateLater, ...).
# Status 1 and nothing printed when the trace is neither: a -128 without
# AppKit's cancel, a cancel without a -128, a second ask before the reply (the
# delegate's held-open guard, never measured), or no second ask at all.
second_quit_outcome() {
    local trace="$1" osa="$2" minus128="" cancel="" after
    grep -q -- '-128' <<<"$osa" && minus128=yes
    grep -q 'Canceling termination' <<<"$trace" && cancel=yes
    if [ -n "$minus128" ] || [ -n "$cancel" ]; then
        [ -n "$minus128" ] && [ -n "$cancel" ] || return 1
        echo cancelled
        return 0
    fi
    # Asked twice, the second time after the first reply: the answer is the
    # first delegate answer logged after that reply.
    [ "$(grep -c 'Asking app delegate whether applicationShouldTerminate' <<<"$trace" || true)" -ge 2 ] || return 1
    after="$(awk '/replyToApplicationShouldTerminate/ { seen = 1; next }
        seen && /applicationShouldTerminate: NS/ { sub(/.*applicationShouldTerminate: /, ""); print $1; exit }' <<<"$trace")"
    [ -n "$after" ] || return 1
    # Both asks must not precede the reply: a second answer before it is the
    # held-open path.
    [ "$(awk '/replyToApplicationShouldTerminate/ { exit } /applicationShouldTerminate: NS/ { n++ } END { print n + 0 }' <<<"$trace")" -eq 1 ] || return 1
    echo "asked-after-reply $after"
}

# streamer_pids <parent-pid> — read a `ps -axo pid=,ppid=,command=` table on
# stdin and print the pids of the app's persistent-log `log stream` processes
# whose parent is <parent-pid>, one per line. Parent 1 asks for orphans: a
# streamer that outlived its app is re-parented to launchd. The predicate
# match keeps a user's own `log stream` out of it.
streamer_pids() {
    local parent="$1"
    awk -v parent="$parent" -v pred="$MT_LOG_STREAM_PREDICATE" '
        $2 == parent && $3 == "/usr/bin/log" && $4 == "stream" && index($0, pred) { print $1 }
    '
}

# queue_snapshot_is_empty <pipeline_queue.json> — 0 when the snapshot holds no
# job (exactly an empty array, or no file at all: nothing was ever queued),
# 1 when it holds any job, 2 when it does not parse. A lane that adds jobs to
# the shared queue and restores it afterwards may only start from empty.
queue_snapshot_is_empty() {
    local snapshot="$1"
    [ -f "$snapshot" ] || return 0
    jq -e 'type == "array"' "$snapshot" >/dev/null 2>&1 || return 2
    jq -e 'length == 0' "$snapshot" >/dev/null 2>&1
}

# backup_state_files <src-dir> <backup-dir> <name>... — copy each named file
# with its metadata. Names that do not exist are listed in <backup-dir>/.absent
# so a restore can tell "absent before" from "lost from the backup".
backup_state_files() {
    local src="$1" dst="$2" name
    shift 2
    mkdir -p "$dst"
    : >"$dst/.absent"
    for name in "$@"; do
        if [ -f "$src/$name" ]; then
            cp -p "$src/$name" "$dst/$name" || return 1
        else
            printf '%s\n' "$name" >>"$dst/.absent"
        fi
    done
}

# compare_state_files <backup-dir> <dir> <name>... — read-only SHA-256 compare,
# one line per name: "<name>: match", "<name>: MISMATCH (...)", "<name>:
# absent before, still absent", or "<name>: absent before, now present". Status
# 1 when any backed-up file differs or a file absent before is present now: the
# shared state did not end as it began.
compare_state_files() {
    local backup="$1" dir="$2" name status=0 want got
    shift 2
    for name in "$@"; do
        if grep -qx "$name" "$backup/.absent" 2>/dev/null; then
            if [ -f "$dir/$name" ]; then
                echo "$name: absent before, now present"
                status=1
            else
                echo "$name: absent before, still absent"
            fi
            continue
        fi
        want="$(shasum -a 256 "$backup/$name" 2>/dev/null | cut -d' ' -f1)"
        got="$(shasum -a 256 "$dir/$name" 2>/dev/null | cut -d' ' -f1)"
        if [ -n "$want" ] && [ "$want" = "$got" ]; then
            echo "$name: match ($want)"
        else
            echo "$name: MISMATCH (backup ${want:-missing}, now ${got:-missing})"
            status=1
        fi
    done
    return "$status"
}

# state_file_records <file> <name> — the records of a shared state file, one per
# line: job ids (lowercased) for the queue, the terminal-job store and the
# pipeline log, paths for the processed-recordings ledger. Status 2 when the
# file does not parse or <name> is not a file this helper knows.
state_file_records() {
    local file="$1" name="$2" filter slurp=()
    case "$name" in
        pipeline_queue.json) filter='.[] | .id | ascii_downcase' ;;
        terminal_jobs.json) filter='.[] | .jobID | ascii_downcase' ;;
        pipeline_log.jsonl) filter='.[] | .job_id | ascii_downcase'; slurp=(-s) ;;
        processed_recordings.json) filter='.[]' ;;
        *) return 2 ;;
    esac
    jq -e ${slurp[@]+"${slurp[@]}"} 'type == "array" and all(.[]; . != null)' "$file" >/dev/null 2>&1 || return 2
    jq -r ${slurp[@]+"${slurp[@]}"} "$filter" "$file" 2>/dev/null || return 2
}

# state_file_foreign_records <file> <name> <ids-file> <paths-file> [<backup>] —
# print each record of <file> that is neither this run's (a job id in
# <ids-file>, or for the ledger a path in <paths-file>) nor already in the
# backed-up copy <backup>. Nothing printed means everything in it is the run's
# or was there before. Status 2 when either file does not parse.
state_file_foreign_records() {
    local file="$1" name="$2" ids="$3" paths="$4" backup="${5:-}" records known
    records="$(state_file_records "$file" "$name")" || return 2
    if [ "$name" = processed_recordings.json ]; then
        known="$(cat "$paths" 2>/dev/null)"
    else
        known="$(tr '[:upper:]' '[:lower:]' <"$ids" 2>/dev/null)"
    fi
    if [ -n "$backup" ]; then
        known="$known
$(state_file_records "$backup" "$name")" || return 2
    fi
    [ -n "$records" ] || return 0
    grep -Fxv -f <(printf '%s\n' "$known" | grep -v '^$' || true) <<<"$records" || true
}

# restore_state_files <backup-dir> <dir> <ids-file> <paths-file> <name>... —
# put the shared state back as the backup found it, then report the compare.
# Only this run's records may have changed in the meantime, so each file is
# checked first (state_file_foreign_records):
#   existed before: copied back byte for byte when everything added since the
#     backup is the run's;
#   absent before: removed when everything in it is the run's, so the run
#     created it.
# The pipeline log is append-only and its history holds torn fragments that do
# not parse, so for it the check is on what the run appended: the backup must
# be a byte prefix of the file, and every appended line the run's.
# A file holding anyone else's record, or one that does not parse, is left as
# it is, said so, and the compare fails: a blind copy would erase what another
# writer added after the backup, and keeping it quietly would leave the run's
# records in the app's data.
restore_state_files() {
    local backup="$1" dir="$2" ids="$3" paths="$4" name status foreign
    shift 4
    for name in "$@"; do
        local before=""
        grep -qx "$name" "$backup/.absent" 2>/dev/null || before="$backup/$name"
        if [ -z "$before" ] && [ ! -f "$dir/$name" ]; then continue; fi
        if [ -n "$before" ] && [ "$name" = pipeline_log.jsonl ] && [ -f "$dir/$name" ]; then
            # Append-only, and its history is not all JSON (torn fragments of
            # earlier interleaved appends): check only what the run appended.
            local size appended
            size="$(stat -f%z "$before")"
            if ! head -c "$size" "$dir/$name" | cmp -s - "$before"; then
                echo "$name: NOT RESTORED, no longer an append of the backup"
                continue
            fi
            appended="$(mktemp)"
            tail -c +"$((size + 1))" "$dir/$name" >"$appended"
            status=0
            foreign="$(state_file_foreign_records "$appended" "$name" "$ids" "$paths")" || status=$?
            rm -f "$appended"
            if [ "$status" -ne 0 ]; then
                echo "$name: NOT RESTORED, what was appended since the backup does not parse"
                continue
            fi
            if [ -n "$foreign" ]; then
                echo "$name: NOT RESTORED, appended records that are not this run's: $(tr '\n' ' ' <<<"$foreign")"
                continue
            fi
            cp -p "$before" "$dir/$name" || echo "$name: restore copy FAILED"
            continue
        fi
        if [ -f "$dir/$name" ]; then
            status=0
            foreign="$(state_file_foreign_records "$dir/$name" "$name" "$ids" "$paths" "$before")" || status=$?
            if [ "$status" -ne 0 ]; then
                echo "$name: NOT RESTORED, does not parse, so what changed in it since the backup cannot be told apart"
                continue
            fi
            if [ -n "$foreign" ]; then
                echo "$name: NOT RESTORED, holds records neither in the backup nor this run's: $(tr '\n' ' ' <<<"$foreign")"
                continue
            fi
        fi
        if [ -z "$before" ]; then
            rm -f "$dir/$name" && echo "$name: created by this run (only its records), removed"
        else
            cp -p "$before" "$dir/$name" || echo "$name: restore copy FAILED"
        fi
    done
    compare_state_files "$backup" "$dir" "$@"
}

# remove_state_backup <backup-dir> <name>... — remove a backup taken by
# backup_state_files for these names, once the state matched it: only the
# files it wrote (each name, and .absent), then the directory if that leaves
# it empty. Status 1, and the directory left, when anything else is in it.
remove_state_backup() {
    local backup="$1" name
    shift
    for name in "$@" .absent; do
        rm -f "$backup/$name"
    done
    rmdir "$backup" 2>/dev/null || { echo "backup $backup holds files it did not write; left in place"; return 1; }
}

# --- calls that a TCC consent prompt can block --------------------------------
#
# While macOS shows a consent prompt for a protected resource (Files & Folders,
# Automation, ...), the call that raised it does not fail: it BLOCKS until
# someone answers, and on the unattended runner nobody does. The grants key on
# the binary path of the job's responsible process, the runner service's node,
# and a runner update can move that node (externals/node20 -> node24), which
# drops every grant at once. Full story: the e2e-architecture skill, runner
# setup step 6.

# run_bounded <seconds> <cmd> [args...] — run a command with a hard wall-clock
# bound. Its stdout and stderr are replayed to ours once it ends. Status: the
# command's own, or 124 when it was still running at the bound; it is then
# SIGKILLed with its descendants and abandoned, never waited for. <seconds>
# may carry one decimal (0.5).
#
# Nothing simpler survives the case it exists for: macOS ships no `timeout`, a
# `perl -e alarm` wrapper leaves the caller waiting on a process the signal
# does not stop, and a `$(...)` around a background child waits for EOF on a
# pipe the abandoned child keeps open. So the command writes to files and the
# caller polls a status file its subshell writes last.
run_bounded() {
    local limit="$1" dir pid status whole frac limit_cs waited=0 step=5 started="$SECONDS"
    shift
    whole="${limit%%.*}"
    frac="${limit#"$whole"}"
    frac="${frac#.}"
    limit_cs=$(( 10#${whole:-0} * 100 + 10#${frac:0:1}0 ))
    [ "$limit_cs" -gt 0 ] || limit_cs=5
    dir="$(mktemp -d "${TMPDIR:-/tmp}/run-bounded.XXXXXX")" || return 125
    # `set +e`: the subshell inherits errexit, and a failing command must
    # still reach the line that records its status.
    ( set +e; "$@"; echo "$?" >"$dir/status" ) >"$dir/out" 2>"$dir/err" </dev/null &
    pid=$!
    # Probe before sleeping: 0.05 s steps for the first second, so a quick
    # command costs almost nothing, then 0.5 s, so a long bound is not
    # hundreds of forks. Slept time is counted, and the wall clock caps it
    # too (rounded up, plus one: SECONDS counts whole seconds and can tick
    # over at once), so a loaded host cannot stretch the bound by much.
    while [ ! -s "$dir/status" ] && [ "$waited" -lt "$limit_cs" ] \
        && [ $(( SECONDS - started )) -le $(( (limit_cs + 99) / 100 + 1 )) ]; do
        [ "$waited" -lt 100 ] || step=50
        [ "$step" -le $(( limit_cs - waited )) ] || step=$(( limit_cs - waited ))
        sleep "$(printf '%d.%02d' $(( step / 100 )) $(( step % 100 )))"
        waited=$(( waited + step ))
    done
    if [ -s "$dir/status" ]; then
        wait "$pid" 2>/dev/null || true
        status="$(cat "$dir/status")"
    else
        local -a victims=()
        _read_pids victims < <(_descendant_pids "$pid")
        kill -KILL ${victims[@]+"${victims[@]}"} "$pid" 2>/dev/null || true
        # Out of the job table, so the shell neither waits for it nor writes a
        # "Killed: 9" notice into the log when it goes.
        disown "$pid" 2>/dev/null || true
        status=124
    fi
    cat "$dir/out"
    cat "$dir/err" >&2
    rm -rf "$dir"
    return "$status"
}

# _read_pids <array-name> — append the pids on stdin, one per line, to the
# named array. An array rather than a space-joined string, so no caller's IFS
# can turn the kill into a no-op (see _no_pid_alive).
_read_pids() {
    local _pid
    while IFS= read -r _pid; do
        [ -n "$_pid" ] && eval "$1+=(\"\$_pid\")"
    done
    return 0
}

# _descendant_pids <pid> — every descendant of pid, one per line, deepest
# first, found by parent pid only. Nothing here is matched by name.
_descendant_pids() {
    local child children
    children="$(pgrep -P "$1" 2>/dev/null || true)"
    # Read line by line rather than split, so a caller's IFS cannot matter.
    while IFS= read -r child; do
        [ -n "$child" ] || continue
        _descendant_pids "$child"
        echo "$child"
    done <<<"$children"
}

# e2e_tcc_prompt_timeout — E2E_TCC_PROMPT_TIMEOUT (default 10) as a positive
# whole number of seconds, base 10 so a leading zero is not octal. Status 1,
# with the reason on stderr, for anything else. The bound for every TCC probe:
# short in CI so a missing grant is reported in seconds, long (300) for a
# one-time grant session at the runner's screen.
e2e_tcc_prompt_timeout() {
    local raw="${E2E_TCC_PROMPT_TIMEOUT:-10}"
    case "$raw" in
        ''|*[!0-9]*) ;;
        *) if [ $(( 10#$raw )) -gt 0 ]; then echo $(( 10#$raw )); return 0; fi ;;
    esac
    echo "E2E_TCC_PROMPT_TIMEOUT must be a positive whole number of seconds, got '$raw'" >&2
    return 1
}

# tcc_probe_verdict <status> <output> — what a probe of a TCC-guarded resource
# answered: `granted` (status 0); `blocked` (status 124 from run_bounded, or
# AppleScript's own timeout -1712: no answer, which on the runner means a
# consent prompt is waiting on the screen); `denied` (the system's refusal:
# Files & Folders' "Operation not permitted", Automation's -1743,
# Accessibility's -1719 / "assistive access"); or `error` for anything else,
# which is not a grant answer and must not be read as one.
tcc_probe_verdict() {
    local status="$1" output="$2"
    case "$status" in
        0) echo granted; return 0 ;;
        124) echo blocked; return 0 ;;
    esac
    case "$output" in
        *"-1712"*|*"timed out"*) echo blocked ;;
        *"Operation not permitted"*|*"-1743"*|*"not authori"*|*"-1719"*|*"assistive access"*|*"not allowed"*)
            echo denied ;;
        *) echo error ;;
    esac
}

# _tcc_grantee_from_ps <pid> — read a `ps -axo pid=,ppid=,comm=` table on stdin
# and print "<pid> <comm>" of the process TCC most likely attributes <pid>'s
# accesses to: the topmost GitHub runner node (`.../externals/node*/bin/node`)
# among its ancestors, else the topmost ancestor below launchd (Terminal, sshd,
# ...). `comm` may be relative (runsvc.sh starts node as ./externals/...), so
# the caller resolves the path. Status 1 when <pid> is not in the table.
_tcc_grantee_from_ps() {
    awk -v start="$1" '
        { pid = $1; ppid = $2; sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, ""); parent[pid] = ppid; comm[pid] = $0 }
        END {
            if (!(start in parent)) exit 1
            p = start; top = ""; node = ""
            for (n = 0; (p in parent) && p > 1 && n < 200; n++) {
                top = p
                if (comm[p] ~ /(^|\/)externals\/node[^\/]*\/bin\/node$/) node = p
                p = parent[p]
            }
            pick = (node != "" ? node : top)
            print pick, comm[pick]
        }'
}

# tcc_grantee [pid] — the absolute path of the binary to allow in System
# Settings for this job (see _tcc_grantee_from_ps), resolved from the running
# process, never assumed: a runner update moves it. Falls back to a
# description when nothing can be resolved.
tcc_grantee() {
    local line pid comm path
    if line="$(ps -axo pid=,ppid=,comm= | _tcc_grantee_from_ps "${1:-$$}")" && [ -n "$line" ]; then
        pid="${line%% *}"
        comm="${line#* }"
        # lsof's first `txt` entry is the executable itself, absolute even when
        # the process was started through a relative path.
        path="$(lsof -a -p "$pid" -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
        echo "${path:-$comm}"
        return 0
    fi
    echo "the binary that started this job (for the CI runner: <runner dir>/externals/node<N>/bin/node, whichever node runsvc.sh starts)"
}

# tcc_fix_hint <pane> [grantee] — the one-sentence fix every TCC message ends
# with: where to allow which binary, and where the background is.
tcc_fix_hint() {
    printf 'System Settings → Privacy & Security → %s: allow %s (answer the prompt on the runner'"'"'s screen if one is open), then re-run; see the e2e-architecture skill, runner setup step 6.' \
        "$1" "${2:-$(tcc_grantee)}"
}

# --- drivers a step timeout left behind ---------------------------------------
#
# A step that times out does not reliably take its driver down: one blocked in
# a TCC-guarded read outlived its step, and the rerun's e2e-app.sh refused to
# start next to it. So every e2e driver records itself in CI, by pid AND start
# time, and the next driver of the job and the workflow's `if: always()` step
# end exactly those: a pid alone may have been reused, and a pattern would
# match whatever else names the script.

# _ancestor_pids [pid] — pid (default: this shell) and each ancestor up to,
# not including, launchd, space-delimited with a leading and trailing space so
# a caller can test membership with `case " $list " in *" $p "*`.
_ancestor_pids() {
    local p="${1:-$$}" out=" "
    while [ -n "$p" ] && [ "$p" -gt 1 ]; do
        out="$out$p "
        p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
    done
    echo "$out"
}

# e2e_register_driver — record this script's pid in the job's driver list,
# after ending what an earlier step left in it (a step that runs after a
# timeout, `if: always()` or `!cancelled()` or after a continue-on-error lane,
# would otherwise start next to the leftover driver). Every e2e-*.sh driver
# that sources this file calls it right after; it is explicit rather than a
# side effect of `source`, since it can signal processes and wait. CI only
# ($RUNNER_TEMP is per job); a no-op elsewhere.
e2e_register_driver() {
    [ "${GITHUB_ACTIONS:-}" = "true" ] && [ -n "${RUNNER_TEMP:-}" ] || return 0
    e2e_reap_registered_drivers || true
    local started
    started="$(ps -o lstart= -p $$ 2>/dev/null)" || return 0
    printf '%s\t%s\t%s\n' "$$" "$started" "$(basename "$0")" 2>/dev/null >>"$RUNNER_TEMP/e2e-driver-pids" || true
}

# e2e_reap_registered_drivers [list] — end every driver in the list that is
# still running as the process recorded (same pid, same start time).
#
# Every driver gets SIGTERM at the same moment, together rather than one by
# one: a nested driver that exits early would otherwise start its parent's
# cleanup, and a TERM sent to the parent a moment later would cut it off. A
# driver whose trap can run then runs it with its children still there (the
# drivers that trap only EXIT clean up at once, and some of them quit or sweep
# an app that is their own child). After E2E_REAP_UNBLOCK_S (10) seconds, the
# drivers still running have the non-driver descendants they had before the
# TERM SIGKILLed: bash holds a TERM trap until its foreground child returns,
# and that child is the call blocked behind the prompt. What a trap started
# after the TERM is left alone. A descendant that is itself a registered
# driver (an e2e-app.sh --redeploy-only under e2e-browser.sh, e2e-soak.sh or
# e2e-channel-fault.sh) is spared, and gets its own TERM. The drivers share
# E2E_REAP_GRACE_S (90) seconds in all for their traps. The arithmetic: a
# trap held until the unblock starts by about 11 s (10 s plus the poll's
# whole-second overshoot); quit_running_app's worst case is about 52 s (see
# there); restoring routing, settings and shared state, and sweeping
# recordings, is allowed 10 s; that is 73 s, and 90 leaves 17 s of margin.
# Then SIGKILL for what is left, with whatever the traps started, which with
# its 3 s wait keeps the whole reap under 100 s; the workflows' reaper steps
# allow 3 minutes. This shell and its ancestors are never touched. Entries that are
# gone are dropped; a driver that survives SIGKILL stays listed, so the job's
# last step still sees it, and makes the status 1.
e2e_reap_registered_drivers() {
    local list="${1:-${RUNNER_TEMP:-}/e2e-driver-pids}" pid started name p ancestors
    local keep="" survivors="" entries="" members=" "
    local -a drivers=() children=() all=()
    [ -s "$list" ] || return 0
    ancestors="$(_ancestor_pids)"
    while IFS=$'\t' read -r pid started name; do
        [ -n "$pid" ] || continue
        case "$ancestors" in
            *" $pid "*) keep="$keep$pid"$'\t'"$started"$'\t'"$name"$'\n'; continue ;;
        esac
        [ "$(ps -o lstart= -p "$pid" 2>/dev/null)" = "$started" ] || continue
        echo "::warning title=leftover e2e driver::$name (pid $pid) was still running from an earlier step; ending it and its children. A step timeout leaves one behind; look in that step's log for a call blocked behind a TCC prompt."
        drivers+=("$pid")
        members="$members$pid "
        entries="$entries$pid"$'\t'"$started"$'\t'"$name"$'\n'
    done <"$list"
    if [ "${#drivers[@]}" -gt 0 ]; then
        local unblock="${E2E_REAP_UNBLOCK_S:-10}" grace="${E2E_REAP_GRACE_S:-90}" before="" owner
        # The descendants as they are before the TERM, with start times and
        # the driver they hang under. Only these are ever SIGKILLed below, and
        # only while their start time still matches, so neither what a trap
        # starts after the TERM nor a pid reused meanwhile is touched.
        for pid in "${drivers[@]}"; do
            while IFS= read -r p; do
                [ -n "$p" ] || continue
                case "$members" in *" $p "*) continue ;; esac
                before="$before$p"$'\t'"$(ps -o lstart= -p "$p" 2>/dev/null)"$'\t'"$pid"$'\n'
            done < <(_descendant_pids "$pid")
        done
        kill -TERM "${drivers[@]}" 2>/dev/null || true
        # Phase 1: a driver whose trap can run does so now, with its children
        # (the app it started, its simulator) still there for the cleanup to
        # quit or sweep after.
        poll_until "$unblock" 0.2 _no_pid_alive "${drivers[@]}" || true
        # Phase 2: a driver still here is most likely held by a foreground
        # child blocked behind a prompt, which keeps bash from running its
        # pending TERM trap. SIGKILL the descendants it had before the TERM,
        # so the trap runs, and give it the rest of the grace.
        while IFS=$'\t' read -r p started owner; do
            [ -n "$p" ] && [ -n "$started" ] || continue
            _pid_is_alive "$owner" || continue
            if [ "$(ps -o lstart= -p "$p" 2>/dev/null)" = "$started" ]; then children+=("$p"); fi
        done <<<"$before"
        [ "${#children[@]}" -eq 0 ] || kill -KILL "${children[@]}" 2>/dev/null || true
        poll_until $(( grace > unblock ? grace - unblock : 1 )) 0.2 _no_pid_alive "${drivers[@]}" || true
        # Then SIGKILL what is left: the drivers, what their traps started,
        # and what they had before (orphaned if their driver died on TERM).
        all=("${drivers[@]}")
        for pid in "${drivers[@]}"; do
            if _pid_is_alive "$pid"; then _read_pids all < <(_descendant_pids "$pid"); fi
        done
        while IFS=$'\t' read -r p started owner; do
            [ -n "$p" ] && [ -n "$started" ] || continue
            if [ "$(ps -o lstart= -p "$p" 2>/dev/null)" = "$started" ]; then all+=("$p"); fi
        done <<<"$before"
        kill -KILL "${all[@]}" 2>/dev/null || true
        poll_until 3 0.2 _no_pid_alive "${all[@]}" || true
        for p in "${all[@]}"; do
            if _pid_is_alive "$p"; then survivors="$survivors $p"; fi
        done
        while IFS=$'\t' read -r pid started name; do
            [ -n "$pid" ] || continue
            case " $survivors " in *" $pid "*) keep="$keep$pid"$'\t'"$started"$'\t'"$name"$'\n' ;; esac
        done <<<"$entries"
    fi
    printf '%s' "$keep" >"$list"
    [ -s "$list" ] || rm -f "$list"
    if [ -n "$survivors" ]; then
        echo "::error title=e2e driver could not be ended::pid(s)${survivors} survived SIGKILL, most likely stuck in a call a TCC prompt holds; answer the prompt on the runner's screen (see the e2e-architecture skill, runner setup step 6)"
        return 1
    fi
    return 0
}

# --- preference overrides a lane must undo, even after a killed run ----------
#
# A lane that changes a host's own settings (not a test toggle but a user's
# choice, such as the protocol provider) has to put them back on every exit, and
# a run killed before its trap fires must not leave them changed for good. So
# the old values go to a record file on disk BEFORE the first write, and every
# later run of the driver restores a record it finds before changing anything.
#
# Values are kept as their property-list XML (`<real>0.7</real>`, `<true/>`,
# `<string>…</string>`), read through `defaults export` and written back with
# `defaults write <plist> <key> '<fragment>'`, both through cfprefsd. Not
# `defaults read` and `-float`: `-float` stores a 32-bit float (0.7 comes back
# as 0.69999998807907104), and `defaults read` prints both as "0.7", so a
# read-back would hide the loss. Measured on macOS 26.
#
# Record lines are plist, key, value fragment (or `absent`) and, once marked,
# the lane's own value, separated by the ASCII unit separator (0x1f), not a tab:
# a tab is IFS whitespace, so `read` would collapse an empty field.

# _defaults_export <plist> — the whole plist as XML, through cfprefsd. Returns
# 1 when nothing readable came back, which callers must not mistake for "every
# key absent". A plist that does not exist exports as an empty dictionary.
_defaults_export() {
    local xml
    xml="$(/usr/bin/defaults export "$1" - 2>/dev/null)" || return 1
    case "$xml" in *"<plist"*) printf '%s' "$xml" ;; *) return 1 ;; esac
}

# _defaults_fragment <export-xml> <key> — the key's value in what
# `_defaults_export` printed, as one line of plist XML; `absent` when the key is
# not there. Returns 1 for empty input, for a value that spans lines (a string
# with a newline, a dictionary or an array; not data, which is put on one),
# which a record line cannot carry,
# and when plutil fails for any other reason than a missing key.
_defaults_fragment() {
    local out
    [ -n "$1" ] || return 1
    if ! out="$(plutil -extract "$2" xml1 -o - - <<<"$1" 2>&1)"; then
        case "$out" in
            *"No value at that key path"*) printf 'absent'; return 0 ;;
            *) return 1 ;;
        esac
    fi
    out="$(sed -n '/^<plist/,/^<\/plist>/p' <<<"$out" | sed '1d;$d')"
    # Data is broken over lines whatever it holds, and white space in it means
    # nothing.
    case "$out" in "<data>"*) out="$(tr -d '[:space:]' <<<"$out")" ;; esac
    case "$out" in
        ''|*$'\n'*|*$'\x1f'*) return 1 ;;
    esac
    printf '%s' "$out"
}

# defaults_record_keys <record> <plist> <key>... — append one line per key to
# `record`: plist, key, the value's plist XML (or `absent`). `plist` is an
# absolute path, as write_dev_default writes. Returns 1, recording nothing for
# this plist, when the plist cannot be read or a key holds something a line
# cannot carry: the caller must not change a value it could not put back.
defaults_record_keys() {
    local record="$1" plist="$2" key xml fragment lines=""
    shift 2
    xml="$(_defaults_export "$plist")" || {
        echo "defaults_record_keys: could not read $plist" >&2; return 1; }
    for key in "$@"; do
        fragment="$(_defaults_fragment "$xml" "$key")" || {
            echo "defaults_record_keys: $key in $plist is not a single-line value; not recordable" >&2; return 1; }
        lines="$lines$plist"$'\x1f'"$key"$'\x1f'"$fragment"$'\n'
    done
    printf '%s' "$lines" >>"$record"
}

# dev_defaults_record <record> <bundle> <key>... — defaults_record_keys over
# every plist write_dev_default writes: the standard one, and the container one
# when it exists. A lane that snapshots only the standard plist leaves its
# values in the container on exit. Put back with defaults_restore_record, which
# is a no-op for a record that does not exist yet, so an exit trap armed before
# this ran restores nothing rather than deleting keys it never read.
dev_defaults_record() {
    local record="$1" bundle="$2" container
    shift 2
    defaults_record_keys "$record" "$(dev_standard_plist "$bundle")" "$@" || return 1
    container="$(dev_container_plist "$bundle")"
    [ ! -f "$container" ] || defaults_record_keys "$record" "$container" "$@"
}

# defaults_mark_lane_values <record> — append to each line the value its key
# holds now, once the lane has written its own. The restore then puts back only
# keys that still hold the lane's value: anything else is a choice made since (a
# killed run, then a person changing the setting before the next run repairs
# it), which an old record must not overwrite. A record never marked (a run
# killed between the record and its writes) restores every key. Marking again
# replaces the old marks. Returns 1, leaving the record unmarked, when a plist
# cannot be read: a mark taken from a failed read would later make every key
# look changed and nothing would be restored.
defaults_mark_lane_values() {
    local record="$1" plist key value _old xml="" xml_of="" now out=""
    [ -f "$record" ] || return 0
    # shellcheck disable=SC2034  # an old mark is read only to be dropped
    while IFS=$'\x1f' read -r plist key value _old; do
        [ -n "$key" ] || continue
        if [ "$plist" != "$xml_of" ]; then
            xml="$(_defaults_export "$plist")" || return 1
            xml_of="$plist"
        fi
        now="$(_defaults_fragment "$xml" "$key")" || return 1
        out="$out$plist"$'\x1f'"$key"$'\x1f'"$value"$'\x1f'"$now"$'\n'
    done <"$record"
    printf '%s' "$out" >"$record.tmp" && mv "$record.tmp" "$record"
}

# defaults_drop_with <record> <leader> <key>... — drop the lines of these keys for
# each plist where `leader` no longer holds the lane's marked value. For keys the
# app writes along with `leader`, which so have no mark of their own: a choice
# made since must not lose half of it to the restore. A plist that cannot be read
# keeps its lines, as in the restore.
defaults_drop_with() {
    local record="$1" leader="$2" plist key _value lane xml now line changed="" out=""
    [ -f "$record" ] || return 0
    shift 2
    while IFS=$'\x1f' read -r plist key _value lane; do
        [ "$key" = "$leader" ] && [ -n "$lane" ] || continue
        xml="$(_defaults_export "$plist")" || continue
        now="$(_defaults_fragment "$xml" "$key")" || now="<not representable>"
        [ "$now" = "$lane" ] || changed="$changed$plist"$'\n'
    done <"$record"
    [ -n "$changed" ] || return 0
    while IFS= read -r line; do
        IFS=$'\x1f' read -r plist key _value <<<"$line"
        if [[ " $* " == *" $key "* ]] && grep -qxF -- "$plist" <<<"$changed"; then
            echo "defaults_drop_with: $leader in $plist changed since the lane set it; keeping $key too" >&2
        else
            out="$out$line"$'\n'
        fi
    done <"$record"
    printf '%s' "$out" >"$record.tmp" && mv "$record.tmp" "$record"
}

# defaults_restore_record <record> — put back every value `record` holds, then
# read each one back. A key no longer holding the lane's marked value is left
# as it is, and said; so is one whose current value a line could not carry,
# which the lane never writes. A line not in this format is dropped, and said.
# Lines that are settled are dropped; a line whose value did not come back, or
# whose plist could not be read at all, stays in the record, and then this
# returns 1, so a later run retries exactly those and never re-applies a settled
# one over a choice made in between. The defaults writes swallow their own
# errors, so the read-back is the only evidence a restore landed. Each plist is
# exported once before the writes and once after them.
defaults_restore_record() {
    local record="$1" plist key value lane line xml="" xml_of="" now keep="" written=""
    [ -f "$record" ] || return 0
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        IFS=$'\x1f' read -r plist key value lane <<<"$line"
        case "$value" in
            absent|"<"*) ;;
            *) echo "defaults_restore_record: dropping a line it cannot read: $key in $plist" >&2; continue ;;
        esac
        case "$lane" in
            *$'\x1f'*) echo "defaults_restore_record: dropping a line it cannot read: $key in $plist" >&2; continue ;;
        esac
        if [ "$plist" != "$xml_of" ]; then
            xml="$(_defaults_export "$plist")" || xml=""
            xml_of="$plist"
        fi
        [ -n "$xml" ] || { keep="$keep$line"$'\n'; continue; }
        now="$(_defaults_fragment "$xml" "$key")" || now="<not representable>"
        if [ -n "$lane" ] && [ "$now" != "$lane" ]; then
            echo "defaults_restore_record: $key in $plist changed since the lane set it; keeping it" >&2
            continue
        fi
        if [ "$value" = absent ]; then
            /usr/bin/defaults delete "$plist" "$key" >/dev/null 2>&1 || true
        else
            /usr/bin/defaults write "$plist" "$key" "$value" 2>/dev/null || true
        fi
        written="$written$line"$'\n'
    done <"$record"
    xml_of=""
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        IFS=$'\x1f' read -r plist key value lane <<<"$line"
        if [ "$plist" != "$xml_of" ]; then
            xml="$(_defaults_export "$plist")" || xml=""
            xml_of="$plist"
        fi
        now="$(_defaults_fragment "$xml" "$key")" || now=""
        [ "$now" = "$value" ] || keep="$keep$line"$'\n'
    done <<<"$written"
    if [ -n "$keep" ]; then
        printf '%s' "$keep" >"$record.tmp" && mv "$record.tmp" "$record"
        echo "defaults_restore_record: did not restore: $(cut -d $'\x1f' -f2 "$record" | tr '\n' ' '); keeping them in $record for the next run" >&2
        return 1
    fi
    rm -f "$record"
}

# openai_stub_request_violations <request> <expect> — what is wrong with one
# request the --protocol lane's stub logged (scripts/fixtures/openai-chat-stub.py),
# one line per problem, nothing when it is the request the lane expects. Both
# arguments are JSON. `expect` carries: path, model, language, transcript,
# temperature and topP (null: the key must be absent from the body), and
# languageInPrompt (false when a custom prompt is installed, which need not name
# the language at all). The API key is not checked here: the lane runs with
# whatever key the host has, and where it goes is covered by
# OpenAIProtocolGeneratorTests.
openai_stub_request_violations() {
    jq -nr --argjson r "$1" --argjson e "$2" '
        def sampling($name; $want):
            if $want == null then
                (if ($r.body | has($name)) then "\($name) was sent (\($r.body[$name])) but no override is set" else empty end)
            elif $r.body[$name] != $want then "\($name) is \($r.body[$name] // "absent"), expected \($want)"
            else empty end;
        if ($r.body | type) != "object" then "the body is not a JSON object (\($r.bodyBytes) bytes)"
        else
            (if $r.method != "POST" then "method is \($r.method), expected POST" else empty end),
            (if $r.path != $e.path then "path is \($r.path), expected \($e.path)" else empty end),
            (if ($r.contentType | startswith("application/json") | not) then "Content-Type is \($r.contentType | tojson), expected application/json" else empty end),
            (if $r.body.model != $e.model then "model is \($r.body.model | tojson), expected \($e.model | tojson)" else empty end),
            (if $r.body.stream != true then "stream is \($r.body.stream | tojson), expected true" else empty end),
            (if ($r.body.max_tokens | type) != "number" then "max_tokens is \($r.body.max_tokens | tojson), expected a number on the first attempt" else empty end),
            sampling("temperature"; $e.temperature),
            sampling("top_p"; $e.topP),
            (if ($r.body.messages | type) != "array" or ($r.body.messages | length) != 2 then "messages is not a [system, user] pair"
             else
                $r.body.messages[0] as $sys | $r.body.messages[1] as $user |
                (if $sys.role != "system" then "messages[0].role is \($sys.role | tojson), expected system" else empty end),
                (if $user.role != "user" then "messages[1].role is \($user.role | tojson), expected user" else empty end),
                (if ($sys.content | tostring | contains("{LANGUAGE}")) then "the system prompt still holds the {LANGUAGE} placeholder" else empty end),
                (if $e.languageInPrompt and ($sys.content | tostring | contains($e.language) | not) then "the system prompt does not name the protocol language \($e.language | tojson)" else empty end),
                (if $user.content != $e.transcript then "the user message is not the transcript (\($user.content | tostring | length) chars sent, \($e.transcript | length) in the transcript file)" else empty end)
             end)
        end'
}

# --- diagnostics bundle of a failed lane ---------------------------------------
#
# What a failed e2e-app.sh lane leaves for the workflow to upload: the app's
# /state, its queue snapshot, the tail of its pipeline log, the lane's simulator
# log and the app's crash reports from this run. The artifact is public, since
# the repository is, so every structured file is rebuilt from an ALLOWLIST of
# fields (a field the app adds later stays out until someone adds it here), and
# what is kept was checked field by field for what it can carry:
#   - left out: speaker names (speakerDB.recentNames, knownSpeakerNames),
#     meeting titles and naming slugs, participants, spoken text (live-caption
#     hypotheses and finals), notification bodies, every path (transcript,
#     protocol, output folder, vocabulary file, Claude CLI), the microphone's
#     name and device UID, the OpenAI endpoint and model, export page ids and
#     URLs, the update check's error text;
#   - also left out: the text of job errors and warnings. It is the most
#     useful line of a failure, and it is in the lane's own log already, but
#     it is free text: an NSError names the file it failed on (a recording's
#     name carries the meeting title), a protocol error can echo a server's
#     body, and no pattern can tell which words are a title. The bundle says
#     whether there was an error and how many warnings;
#   - kept: counts, states, booleans, enum values, durations, levels, the
#     engine and model names, permission verdicts, notification titles (fixed
#     strings in the app), window pin flags, and the capture event log
#     (channelHealth.events, a list of objects or null; other elements are
#     dropped) field by field and by type: enum values only as
#     letters, times and rates only as numbers, mute only as a boolean, and
#     its device fields only where they have the app's token shape
#     (dev- and 8 hex digits, an HMAC under a key random per recording that
#     never leaves the app), null otherwise, so a device UID, whose Bluetooth
#     form carries the MAC address, cannot reach the bundle by that key.
# The simulator log has the account name taken out of /Users paths. A crash
# report is taken only when it is the dev app's (the installed app has the
# same process name) and is rebuilt from an allowlist of its keys too: the
# exception, the termination, the threads and the binary images, without the
# application-specific messages (where a fatalError's text lands), the
# mapped-region summaries (which name mapped files) and the per-machine
# crash-reporter key; then the account name goes from its paths. Tested by
# scripts/tests/test_e2e_diagnostics.sh, which feeds each one a sample full of
# names and asserts they are gone.

# The pipeline-log lines the bundle keeps: the latest transitions, which is
# what a failure is read from, without the whole history of a long-lived host.
E2E_DIAG_LOG_TAIL_LINES=200

# E2E_CAPTURE_EVENTS_JQ: the jq definition every redacted copy of /state
# rebuilds the capture event log with, so the lanes that upload one keep the
# same allowlist. `capture_events` takes a channelHealth object and gives
# {events, eventsDropped}, field by field and by type.
E2E_CAPTURE_EVENTS_JQ='
    # A device token as the app writes it, else null: the app never puts a
    # device UID here, and a UID that ever did is not let through.
    def token: if type == "string" and test("^dev-[0-9a-f]{8}$") then . else null end;
    # Each capture-event field by its type: an enum value is letters only,
    # a number a number, a boolean a boolean; anything else becomes null.
    def word: if type == "string" and test("^[A-Za-z]+$") then . else null end;
    def number: if type == "number" then . else null end;
    def flag: if type == "boolean" then . else null end;
    def capture_events: {
        eventsDropped: (.eventsDropped | number),
        events: (if (.events | type) != "array" then null else [.events[] | select(type == "object") | {
            channel: (.channel | word), kind: (.kind | word), reason: (.reason | word), pinFailure: (.pinFailure | word),
            wallSeconds: (.wallSeconds | number), trackSeconds: (.trackSeconds | number),
            sampleRateBefore: (.sampleRateBefore | number), sampleRateAfter: (.sampleRateAfter | number),
            paddingSeconds: (.paddingSeconds | number), muted: (.muted | flag),
            deviceBefore: (.deviceBefore | token), deviceAfter: (.deviceAfter | token)}] end)
    };
'

# e2e_redact_state — a /state answer on stdin, its allowlisted copy on stdout.
e2e_redact_state() {
    jq "$E2E_CAPTURE_EVENTS_JQ"'
        def pick($o; $keys): if $o == null then null else reduce $keys[] as $k ({}; . + {($k): $o[$k]}) end;
        {
            pipeline: pick(.pipeline; ["isProcessing", "activeJobCount", "waitingJobCount", "pendingNamingJobCount"]),
            speakerDB: (if .speakerDB == null then null else {count: .speakerDB.count} end),
            pendingNamingJobs: [(.pendingNamingJobs // [])[] | {jobID, speakerCount}],
            engines: (if .engines == null then null else {
                active: .engines.active,
                whisperKit: pick(.engines.whisperKit; ["modelVariant", "language", "modelState"]),
                parakeet: pick(.engines.parakeet; ["modelState"])
            } end),
            lastJob: (if .lastJob == null then null else {
                jobID: .lastJob.jobID, state: .lastJob.state, appName: .lastJob.appName,
                durationSec: .lastJob.durationSec,
                hasTranscript: (.lastJob.transcriptPath != null), hasProtocol: (.lastJob.protocolPath != null),
                exportStatus: .lastJob.export.status,
                hasError: (.lastJob.error != null), warningCount: ((.lastJob.warnings // []) | length),
                participantCount: ((.lastJob.participants // []) | length)
            } end),
            channelHealth: (.channelHealth as $h | pick($h; ["micSilent", "appSilent", "recordingSilent", "appNoiseFloorOnly", "micRawArray",
                "micFault", "appFault", "micLevelDBFS", "appLevelDBFS", "micSecondsSinceLastBuffer",
                "micSecondsSinceLastEnergy", "appSecondsSinceLastBuffer", "appSecondsSinceLastEnergy", "micStallCount", "micGiveUpCount"])
                | if . == null then null else . + ($h | capture_events) end),
            permissionHealth: pick(.permissionHealth; ["screenRecording", "microphone", "accessibility", "isHealthy",
                "notifications", "notificationsAlertStyle", "notificationsTimeSensitive", "notificationsScheduledDelivery"]),
            liveCaptions: (if .liveCaptions == null then null else {recentFinalsCount: ((.liveCaptions.recentFinals // []) | length)} end),
            watchState, pendingConsentApp, isManualRecording,
            notifications: [(.notifications // [])[] | {title, postedAt, posted}],
            settings: (.settings as $s | if $s == null then null else {
                detection: pick($s.detection; ["watchTeams", "watchZoom", "watchWebex", "autoWatch", "pollIntervalSeconds"]),
                recording: pick($s.recording; ["endGraceSeconds", "noMic", "recordOnly", "perChannelIndicatorEnabled",
                    "liveTranscriptionEnabled", "liveCaptionsOverlayEnabled", "liveCaptionsSize", "liveTranscriptFileEnabled",
                    "asymmetricSilenceWarningSeconds"]),
                transcription: pick($s.transcription; ["engine", "whisperKitModel", "whisperLanguage", "parakeetLanguage",
                    "customVocabularyEnabled"]),
                diarization: pick($s.diarization; ["diarize", "mode", "numSpeakers", "minSpeakers", "maxSpeakers", "vadEnabled", "vadThreshold",
                    "clusterThreshold", "warmStartFa", "warmStartFb", "minSegmentDurationSeconds", "excludeOverlap"]),
                protocolGeneration: pick($s.protocolGeneration; ["provider", "language", "openAITemperature", "openAITopP"]),
                output: pick($s.output; ["hasCustomDirectory", "hasCustomPrompt", "includeFullTranscriptInProtocol",
                    "saveRawTranscriptSeparately", "useAITitleForFilenames"]),
                diagnostics: pick($s.diagnostics; ["verboseDiagnostics", "debugRPCEnabled"]),
                updates: pick($s.updates; ["checkForUpdates", "includePreReleases"])
            } end),
            badge,
            updateStatus: pick(.updateStatus; ["available", "availableVersion", "isPrerelease", "isChecking"]),
            windows: [(.windows // [])[] | {id, isVisible, floating, canJoinAllSpaces, fullScreenAuxiliary}]
        }'
}

# e2e_redact_queue — a pipeline_queue.json on stdin, its allowlisted copy on
# stdout: per job its id, state, app, timing and diarizer mode, which audio it
# has, and whether it has an error and how many warnings.
e2e_redact_queue() {
    jq '
        if type != "array" then {unreadable: true} else [.[] | {
            id, state, appName, enqueuedAt, usedDiarizerMode, autoSkipNaming,
            hasMix: (.mixPath != null), hasApp: (.appPath != null), hasMic: (.micPath != null),
            hasTranscript: (.transcriptPath != null),
            hasError: (.error != null), warningCount: ((.warnings // []) | length)
        }] end'
}

# e2e_redact_pipeline_log — pipeline_log.jsonl lines on stdin, each reduced to
# the five keys the app writes (PipelineEventLog); a line that is not a JSON
# object is dropped.
e2e_redact_pipeline_log() {
    jq -cR 'fromjson? | objects | {timestamp, job_id, event, from, to}'
}

# e2e_scrub_text — free text on stdin, with the account name taken out of every
# /Users path.
e2e_scrub_text() {
    sed -E -e 's#/Users/[^/[:space:]"'"'"']+#/Users/<user>#g'
}

# e2e_redact_crash_report <ips> — the report's allowlisted copy on stdout when
# it is a crash of the dev app (`MeetingTranscriber-Dev.app` in its procPath);
# status 1 and nothing written for any other report, or one that does not
# parse. An .ips file is a one-line JSON header followed by the JSON body.
e2e_redact_crash_report() {
    local header body
    header="$(head -n 1 "$1" | jq -c '{app_name, app_version, build_version, bundleID, bug_type, os_version, timestamp, incident_id, name}' 2>/dev/null)" || return 1
    body="$(tail -n +2 "$1" | jq -c '
        select((.procPath // "") | contains("MeetingTranscriber-Dev.app"))
        | {procName, procPath, bundleInfo, osVersion, captureTime, exception, termination,
           faultingThread, threads, usedImages, lastExceptionBacktrace}' 2>/dev/null)" || return 1
    [ -n "$header" ] && [ -n "$body" ] || return 1
    printf '%s\n%s\n' "$header" "$body" | e2e_scrub_text
}

# e2e_write_diagnostics <out-dir> <app-data-dir> <marker> <simulator-log> [<crash-dir>]
# Write the bundle into <out-dir> (created, never emptied: only files of the
# names below are written, so pointing it at a shared folder deletes nothing).
# Each part is best effort and the call always returns 0 once <out-dir>
# exists: a diagnostics step must not change a lane's verdict. /state is read
# once, bounded to 5 s, through state_read, so the caller's RPC_TOKEN (or
# MTCLI) decides how. Crash reports are the dev app's (see
# e2e_redact_crash_report) newer than <marker>; none are taken without a marker.
e2e_write_diagnostics() {
    local out="$1" data="$2" marker="$3" sim_log="$4" crash_dir="${5:-$HOME/Library/Logs/DiagnosticReports}"
    local redacted f report
    mkdir -p "$out" || return 1
    if RPC_READ_BOUND_S=5 state_read 2>/dev/null && redacted="$(e2e_redact_state <<<"$STATE_BODY" 2>/dev/null)"; then
        printf '%s\n' "$redacted" >"$out/state.json"
    else
        echo "No usable /state answer when this bundle was written: the app had exited, hung, or answered something that is not a state snapshot." >"$out/state.unavailable.txt"
    fi
    if [ -f "$data/ipc/pipeline_queue.json" ] && redacted="$(e2e_redact_queue <"$data/ipc/pipeline_queue.json" 2>/dev/null)"; then
        printf '%s\n' "$redacted" >"$out/pipeline_queue.json"
    fi
    if [ -f "$data/ipc/pipeline_log.jsonl" ]; then
        tail -n "$E2E_DIAG_LOG_TAIL_LINES" "$data/ipc/pipeline_log.jsonl" 2>/dev/null \
            | e2e_redact_pipeline_log >"$out/pipeline_log.tail.jsonl" 2>/dev/null || true
    fi
    if [ -n "$sim_log" ] && [ -f "$sim_log" ]; then
        e2e_scrub_text <"$sim_log" >"$out/simulator.log" 2>/dev/null || true
    fi
    if [ -n "$marker" ] && [ -f "$marker" ] && [ -d "$crash_dir" ]; then
        while IFS= read -r f; do
            report="$(e2e_redact_crash_report "$f")" || continue
            mkdir -p "$out/crash-reports" && printf '%s\n' "$report" >"$out/crash-reports/$(basename "$f")" || true
        done < <(find "$crash_dir" -maxdepth 1 -type f -name 'MeetingTranscriber*.ips' -newer "$marker" 2>/dev/null)
    fi
    return 0
}

# --- recording retention default ---------------------------------------------
#
# Recording retention (issue #723) is off unless the user switches it on, and a
# finished job then keeps its relocated audio. Unit tests pin the default and
# the policy; the meeting lanes of e2e-app.sh pin the production chain with
# this: the retention pass that runs when a job reaches done, against the app's
# real settings and output folder. In CI the lane runs with a period of 0 days,
# so the switch is all that keeps the recording (see where e2e-app.sh launches
# the app). The pass runs on its own right after done and, switched off, logs
# nothing to wait for, so the file is looked at again after `grace_s`; a pass
# that starts later than that goes unseen.

# Whether `defaults read` printed a value the app reads as on
# (`UserDefaults.flag`): any integer but 0, or yes/true in any case. A string
# "2" reads as unset in the app but prints like the integer 2; it counts as on
# here, so the doubt goes to skipping rather than to a false red.
retention_reads_as_on() {
    case "$1" in
        [Yy][Ee][Ss] | [Tt][Rr][Uu][Ee]) return 0 ;;
        '' | *[!0-9-]* | -) return 1 ;;
    esac
    [ "$1" -ne 0 ] 2>/dev/null
}

# Prints one verdict and returns 0, so the caller decides what fails:
#   skip     retention is on for this host (`retention_reads_as_on`):
#            deleting is what the user asked for
#   missing  the recording was not there when the job finished
#   deleted  it was there, and gone `grace_s` later
#   kept     it was there both times
#
# `mix` is the WAV name; its FLAC twin counts as the same recording, since
# with "Store recordings as FLAC" on the app converts the tracks right after
# done, within the grace period.
retention_default_verdict() {
    local enabled="$1" mix="$2" grace_s="$3"
    if retention_reads_as_on "$enabled"; then echo skip; return 0; fi
    if ! kept_file_exists "$mix"; then echo missing; return 0; fi
    sleep "$grace_s"
    if kept_file_exists "$mix"; then echo kept; else echo deleted; fi
}

# kept_file_exists <path-to-track.wav>: true when the track is there as the
# WAV the recorder wrote or as the FLAC the app may have converted it to
# after the job (`<stem>_mix.flac` beside `<stem>_mix.wav`).
kept_file_exists() {
    [ -f "$1" ] || [ -f "${1%.wav}.flac" ]
}

# kept_track <dir> <stem-or-glob> <mix|app|mic>: the path of that track of a
# kept recording directly in <dir>, as `.wav`, else as `.flac`: the order the
# app's own readers take them in. A glob stem (`'*'`) takes the first match.
# Prints nothing and returns 1 when neither exists. Not for staging, which
# only ever holds WAV.
kept_track() {
    local dir="$1" stem="$2" track="$3" ext found
    for ext in wav flac; do
        found="$(find "$dir" -maxdepth 1 -type f -name "${stem}_${track}.${ext}" 2>/dev/null | head -1)"
        if [ -n "$found" ]; then
            echo "$found"
            return 0
        fi
    done
    return 1
}

# is_native_flac <file>: true when the file starts with the FLAC stream
# marker. A FLAC stream inside a CAF file decodes through the same Apple API
# that wrote it, so only the first bytes tell the two apart.
is_native_flac() {
    [ "$(head -c 4 "$1" 2>/dev/null)" = "fLaC" ]
}

# --- record-only lane: a hook of its own --------------------------------------

# write_record_hook <folder>: a hook that keeps what it is sent in `folder`,
# and prints its path. It keeps the copies it gets in <event_id>.input, writes
# the payload to <event_id>.json, stays while a file named `hold` is there, and
# leaves <event_id>.done when it ends by itself.
# Bounded, so that one left behind by a killed run does not stay for good.
write_record_hook() {
    local hook="$1/record-hook"
    cat >"$hook" <<HOOK
#!/bin/sh
set -eu
umask 077
folder='$1'
part="\$folder/\$\$.part"
cat >"\$part"
id=\$(plutil -extract event_id raw -o - "\$part")
[ ! -d input ] || cp -R input "\$folder/\$id.input"
mv "\$part" "\$folder/\$id.json"
tries=0
while [ -e "\$folder/hold" ] && [ "\$tries" -lt 1500 ]; do
    sleep 0.2
    tries=\$((tries + 1))
done
: >"\$folder/\$id.done"
HOOK
    chmod 700 "$hook"
    printf '%s' "$hook"
}

# record_hook_violation <payload> <sidecar>: why the payload is not the
# `recording.finished` of the record-only recording `sidecar` describes, empty
# when it is. Compared with the sidecar, which the app wrote on another way:
# the times to within a second, since the sidecar has whole ones. The copies the
# hook could read are compared with the originals.
record_hook_violation() {
    local payload="$1" sidecar="$2" folder violation copies name copy original
    # The app resolves the folder before it writes there.
    folder="$(cd "$(dirname "$sidecar")" && pwd -P)"
    [ "$(wc -l <"$payload" | tr -d ' ')" = 1 ] || { echo "the payload is not one line"; return 0; }
    violation="$(jq -r --slurpfile sidecars "$sidecar" --arg folder "$folder" --arg sidecar "$(basename "$sidecar")" '
        def seconds: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
        # The file as the payload has to name it, with the copy.
        def file($name): if . == null then {path: null, input_path: null}
            else {path: "\($folder)/\(.)", input_path: "input/\($name).\(split(".") | last)"} end;
        $sidecars[0] as $s
        | if .event != "recording.finished" then "event is \(.event)"
          elif .job_id != null then "job_id is \(.job_id), a record-only recording has none"
          elif .recording.mode != "record_only" then "mode is \(.recording.mode)"
          elif .recording.files.mix != ($s.files.mix | file("mix")) then "files.mix is \(.recording.files.mix)"
          elif .recording.files.app != ($s.files.app | file("app")) then "files.app is \(.recording.files.app)"
          elif .recording.files.mic != ($s.files.mic | file("mic")) then "files.mic is \(.recording.files.mic)"
          elif .recording.files.sidecar != ($sidecar | file("sidecar")) then "files.sidecar is \(.recording.files.sidecar)"
          elif ((.capture.started_at | seconds) - ($s.startedAt | seconds) | fabs) > 1 then "capture.started_at is \(.capture.started_at), the sidecar says \($s.startedAt)"
          elif ((.capture.ended_at | seconds) - ($s.stoppedAt | seconds) | fabs) > 1 then "capture.ended_at is \(.capture.ended_at), the sidecar says \($s.stoppedAt)"
          else empty end
    ' "$payload" 2>&1)" || violation="the payload could not be read"
    [ -z "$violation" ] || { echo "$violation"; return 0; }
    copies="${payload%.json}.input"
    while IFS=$'\t' read -r name copy original; do
        cmp -s "$copies/${copy#input/}" "$original" || { echo "the hook could not read a copy of files.$name"; return 0; }
    done < <(jq -r '.recording.files | to_entries[] | select(.value.path != null)
        | [.key, .value.input_path, .value.path] | @tsv' "$payload")
}

# --- what a recording's tracks hold -------------------------------------------

# The silence floor of `mt-cli wav-verdict` itself.
WAV_VERDICT_THRESHOLD_DBFS=-50

# Whether mt-cli has to be built: when it is missing, and when any of its
# sources is newer than the binary. A hand-run host keeps .build across
# checkouts, and an mt-cli older than the lane could lack a subcommand or flag
# it calls and fail with an error that blames the app.
mtcli_stale() {
    [ ! -x "$MTCLI" ] \
        || [ -n "$(find "$MTCLI_PKG/Sources" "$MTCLI_PKG/Package.swift" "$MTCLI_PKG/Package.resolved" -newer "$MTCLI" -print -quit 2>/dev/null)" ]
}

# track_holds_seconds FILE SECONDS: whether a track the app is still recording
# holds that much audio. Its length has to come from the file size: the header
# of an open WAV still says 0, and the app's raw track has none. Both are 16 kHz
# mono, the microphone 16-bit after a header of 4096 bytes, the app 32-bit.
track_holds_seconds() {
    local header=4096 rate=32000 size
    case "$1" in *_app16k_raw.tmp) header=0 rate=64000 ;; esac
    size="$(wc -c 2>/dev/null <"$1")" || return 1
    [ "$size" -ge $((header + $2 * rate)) ]
}

# recordings_started_since DIR MARKER: the record-only sidecars of recordings
# that started no earlier than MARKER was made, one path per line. The sidecar's
# own start time decides. Its file date only narrows the search: an older
# recording's sidecar written again since has a fresh one.
recordings_started_since() {
    local since file
    since="$(date -r "$2" +%s)" || return 1
    while IFS= read -r file; do
        # startedAt holds whole seconds, as does `since`. UTC, because jq 1.6
        # on macOS adds an hour in summer where the host's zone has one.
        if TZ=UTC jq -e --argjson since "$since" '(.startedAt | fromdateiso8601) >= $since' "$file" >/dev/null 2>&1; then
            printf '%s\n' "$file"
        fi
    done < <(find "$1" -name '*_meta.json' -newer "$2" 2>/dev/null)
}

# Assert one track named in the sidecar exists and carries audio.
# $4 is the active-seconds floor: pass the fixture-calibrated one where the
# lane controls what is played, so a capture that dies partway is caught.
assert_sidecar_track_has_signal() {
    local label="$1" sidecar="$2" key="$3" min_active="$4" hint="$5"
    local name path verdict
    name="$(jq -r ".files.$key // empty" "$sidecar")"
    [ -n "$name" ] || fail "$label: sidecar has no $key track (.files.$key is null). $hint"
    path="$(dirname "$sidecar")/$name"
    [ -f "$path" ] || fail "$label: $key track WAV not found: $path"
    # `=` form for the negative threshold: ArgumentParser reads a bare `-50` as
    # another flag and errors out.
    if verdict="$("$MTCLI" wav-verdict "$path" --threshold-dbfs=$WAV_VERDICT_THRESHOLD_DBFS --min-active-seconds="$min_active")"; then
        log "$label: $key track $name capture OK: $verdict"
    else
        fail "$label: $key track $name is silent/too quiet (reason above). $hint"
    fi
}

# --- a job's warnings ---------------------------------------------------------

# The warnings a healthy run carries, word for word as the app writes them
# (test_unexpected_warnings.sh compares the two). The first comes from the CI
# host.
#
# No provider can answer there: the default is the Claude CLI, and the host has
# no login for it. On a host with one, the warning is absent, and that is fine.
E2E_WARNING_NO_PROTOCOL="Protocol generation failed — transcript saved"

# Not about the host: a job of v0.8.1 that was told not to keep its transcript,
# in a lane that writes no protocol. The app then keeps it and says so.
E2E_WARNING_TRANSCRIPT_KEPT="Raw transcript retained because no protocol was saved"

# unexpected_warnings <job JSON> [allowed...]: prints every warning of the job
# that is not one of the allowed texts, one per line. A job without a list of
# warnings is one too: a renamed field must not read as a clean job.
unexpected_warnings() {
    local job="$1"; shift
    # jq answers nothing to an empty input, which would read as a clean job.
    [ -n "$job" ] || { echo "the job could not be read"; return 0; }
    jq -r 'if (.warnings | type) != "array" then "the job carries no list of warnings"
        else .warnings[] | select(IN($ARGS.positional[]) | not) end' --args "$@" <<<"$job" 2>/dev/null \
        || echo "the job could not be read"
}

# assert_no_unexpected_warnings <label> <job JSON> [allowed...]
assert_no_unexpected_warnings() {
    local label="$1" job="$2" unexpected; shift 2
    unexpected="$(unexpected_warnings "$job" "$@")"
    [ -z "$unexpected" ] || fail "$label: the job finished with a warning this lane does not expect: $unexpected"
    log "$label: no warning on the job beyond the ones expected on this host"
}
