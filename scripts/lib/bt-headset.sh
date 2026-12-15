# shellcheck shell=bash
# Helpers for the Bluetooth headset e2e lane (scripts/e2e-bt-headset.sh): the
# test headset, an ESP32 running the mt-test-mic firmware
# (https://github.com/pasrom/mt-test-mic, Apache-2.0), its serial console and
# its pairing. Source it from a bash script that has `set -euo pipefail`.
#
# The headset's own scripts are not vendored: bt_rig_fetch downloads them from
# the release pinned below into a temporary directory. What the lane uses of
# them: scripts/mic_serial.py (console commands, hard reset over RTS),
# scripts/pair.sh (pairing from scratch on both sides) and scripts/common.sh,
# which pair.sh sources. Their environment: MIC_PORT, MIC_ADDR, PYTHON.

# The mt-test-mic release whose scripts and console protocol the lane is
# written against: the tag BT_RIG_TAG on its main branch and the commit it
# points to, BT_RIG_SHA. The board must run firmware built from that tag
# (bt_firmware_mismatch); scripts/flash-release.sh of mt-test-mic flashes the
# release's mSBC image. The console answers each command with
# `cmd: ok <line>` or `cmd: error <errno> <line>`; `status` and `forget`
# follow with one line of their own. The firmware holds the clip at its
# position during `gap` and `mute`, and takes `play clip` before the audio
# link is up; the clip scenarios rely on both. It takes `gap <ms> at <frame>`,
# a gap the board starts itself when the clip reaches that frame, and reports
# it as `sched_gap=`. Its status says, after `voice_fail`, which link it could
# not take (`fail_link=<sco|esco>/<interval us>/<MTU>`, or `none`), and ends
# with the release tag it was built from (`ver=<X.Y.Z>`, or `dev` for any
# other build) and the commit (`fw=<12 hex>[-dirty]`, or `unknown`). Its
# console script tags every line with a request tag of exactly 8 hex digits,
# which the firmware requires and repeats in its answers (an older script's
# shorter tag is refused, and every answer then reads as untagged). Moving the
# pin means re-reading those, and the status fields the lane reads
# (bt_status_field).
BT_RIG_TAG="v0.1.0"
BT_RIG_SHA="3f3e8b45f219e72431f448652148ddd7229f4102"
# By the commit, not the tag: a tag can be moved (the repository has no tag
# ruleset, and release assets are not immutable), a commit's archive cannot.
BT_RIG_URL="https://github.com/pasrom/mt-test-mic/archive/$BT_RIG_SHA.tar.gz"

# bt_rig_fetch <dir>: the headset's scripts at BT_RIG_SHA, extracted under
# <dir>; sets BT_RIG to the folder that holds scripts/. For local runs only,
# E2E_BT_RIG_DIR names a folder to use instead: an offline copy of the
# release's scripts. It is used as it is, and CI never sets it. A board
# running any other build is refused all the same (bt_firmware_mismatch).
bt_rig_fetch() {
    local dir="$1"
    if [ -n "${E2E_BT_RIG_DIR:-}" ]; then
        BT_RIG="$E2E_BT_RIG_DIR"
    else
        # Relies on the caller's pipefail: bsdtar exits 0 on an empty stdin.
        curl --silent --show-error --fail --location --max-time 60 "$BT_RIG_URL" \
            | tar -xzf - -C "$dir" || return 1
        BT_RIG="$dir/mt-test-mic-$BT_RIG_SHA"
    fi
    local f
    for f in scripts/mic_serial.py scripts/pair.sh scripts/common.sh; do
        [ -f "$BT_RIG/$f" ] || { echo "bt_rig_fetch: $BT_RIG/$f is missing" >&2; return 1; }
    done
}

# bt_parse_reply <command>: read mic_serial.py's output for one command on
# stdin and print the answer: the `cmd: ok <command>` line, then for `status`
# and `forget` the line that follows it. Returns 1 when the output holds no
# such answer.
#
# The serial line sometimes replays old output, one line repeated dozens of
# times. mic_serial.py takes the first `cmd: ` line it reads as the answer, so
# a replayed answer to an earlier command can stand in for the one sent. A
# line repeated is therefore read once, an answer is taken only when it names
# the command that was sent, and an error answer is no answer.
bt_parse_reply() {
    local command="$1" ok follow=""
    ok="cmd: ok $command"
    case "$command" in
        status) follow="status: " ;;
        forget) follow="forget: " ;;
    esac
    awk -v ok="$ok" -v follow="$follow" '
        { sub(/\r$/, "") }
        $0 == last { next }
        { last = $0 }
        !got && $0 == ok { got = 1; print; if (follow == "") { done = 1; exit } ; next }
        got && follow != "" && index($0, follow) == 1 { print; done = 1; exit }
        END { exit done ? 0 : 1 }
    '
}


# bt_cmd [--once] <command>: send one console command and check its answer.
# The answer goes to BT_REPLY, for `status` the status line to BT_STATUS, and
# the epoch time the answer was in to BT_ANSWERED_AT: the console script exits
# as soon as it has read the answer, so that time trails the board acting on
# the command by little, while the time before the script starts would lead it
# by the interpreter's start and the port's opening.
#
# The console script tags each line it sends ("status #001a2b3c"), and firmware
# of the pinned release repeats the tag in its answers, so a replayed answer
# can never pass for this one. Firmware without tags refuses the tagged line,
# the script then sends it untagged and says so on stderr; BT_UNTAGGED=1 then
# tells the caller that this answer is not tied to its request.
#
# Sending is repeated at two levels. The console script itself sends a line
# that got no answer up to three times, unless called with `--once`; and this
# function runs the script again, up to E2E_BT_CMD_TRIES (3) times in all,
# when the output holds no answer to the command as sent (a replayed answer
# to another one included). That is safe for the commands that set a state
# (status, mute, unmute, tone, play stop, forget). It is not for `play clip`
# once the clip plays, which a second arrival starts over, nor for `gap <ms>
# at <frame>`, whose second arrival is refused: `--once` sends those exactly
# once at both levels (one attempt of the script, which then also makes one
# attempt itself), and the caller reads `status` to tell whether it arrived,
# as bt_gap_schedule does. The script's last output, an error answer with its
# reason included, is in BT_CMD_OUT. Needs BT_RIG, BT_PORT, BT_PYTHON.
# BT_CMD_ONCE=1 makes every command a `--once` one (the exit trap's budget).
# shellcheck disable=SC2034 # BT_ANSWERED_AT, BT_CMD_OUT, BT_STATUS and BT_UNTAGGED are the caller's to read
bt_cmd() {
    local once=() tries="${E2E_BT_CMD_TRIES:-3}" attempt out command
    if [ "$1" = --once ]; then
        shift
        once=(--once)
        tries=1
    elif [ "${BT_CMD_ONCE:-}" = 1 ]; then
        once=(--once)
        tries=1
    fi
    command="$1"
    BT_REPLY=""
    BT_UNTAGGED=0
    for attempt in $(seq 1 "$tries"); do
        out="$(run_bounded 20 "$BT_PYTHON" -I "$BT_RIG/scripts/mic_serial.py" "$BT_PORT" cmd ${once[@]+"${once[@]}"} "$command" 2>&1)" || true
        BT_CMD_OUT="$out"
        case "$out" in *"takes no request tag"*) BT_UNTAGGED=1 ;; esac
        if BT_REPLY="$(bt_parse_reply "$command" <<<"$out")"; then
            BT_ANSWERED_AT="$(bt_now)"
            if [ "$command" = status ]; then
                BT_STATUS="$(tail -1 <<<"$BT_REPLY")"
                bt_status_seen "$BT_STATUS"
            fi
            return 0
        fi
        echo "bt_cmd: no answer to '$command' (attempt $attempt): $(head -c 300 <<<"$out" | tr '\n' '|' | bt_mask)" >&2
    done
    return 1
}

# bt_status_seen <status line>: what every status read does besides being
# answered (bt_cmd calls it). With BT_POLL_LOG set, a line of numbers goes
# there: BT_POLL_LABEL (the scenario), the host's time of the answer, and tx,
# sent, played, sco_seen, sched_gap and fail_link ("-" where the board prints
# none). The first voice_fail other than none or never (an audio link the
# board could not take, as when the Mac opens an mSBC link that is not 7.5 ms
# or offers an MTU below 60) goes to BT_STATUS_PROBLEM with the link's
# fail_link (bt_voice_fail_text), and the highest sco_seen
# to BT_SCO_SEEN_MAX; bt_link_problem reads both.
# shellcheck disable=SC2034 # BT_STATUS_PROBLEM and BT_SCO_SEEN_MAX are read by bt_link_problem
bt_status_seen() {
    local line="$1" vf sco k
    if [ -n "${BT_POLL_LOG:-}" ]; then
        {
            printf '%s %s' "${BT_POLL_LABEL:--}" "${BT_ANSWERED_AT:-?}"
            for k in tx sent played sco_seen sched_gap fail_link; do
                printf ' %s=%s' "$k" "$(bt_status_field "$line" "$k" || echo -)"
            done
            echo
        } >>"$BT_POLL_LOG"
    fi
    vf="$(bt_status_field "$line" voice_fail || true)"
    case "$vf" in
        "" | none | never) ;;
        *) [ -n "${BT_STATUS_PROBLEM:-}" ] || BT_STATUS_PROBLEM="$(bt_voice_fail_text "$line")" ;;
    esac
    sco="$(bt_status_field "$line" sco_seen || true)"
    if [[ "$sco" =~ ^[0-9]+$ ]] && { [ -z "${BT_SCO_SEEN_MAX:-}" ] || [ "$sco" -gt "$BT_SCO_SEEN_MAX" ]; }; then
        BT_SCO_SEEN_MAX="$sco"
    fi
}

# bt_link_watch_start: BT_STATUS_PROBLEM and BT_SCO_SEEN_MAX start afresh with a
# status of its own, whose sco_seen becomes BT_SCO_BASE. Returns 1 when the
# status goes unanswered.
# shellcheck disable=SC2034 # BT_SCO_BASE is the caller's to pass to bt_link_problem
bt_link_watch_start() {
    BT_STATUS_PROBLEM="" BT_SCO_SEEN_MAX=""
    bt_cmd status >/dev/null || return 1
    BT_SCO_BASE="$(bt_status_field "$BT_STATUS" sco_seen || true)"
}

# bt_link_problem <sco base>: what went wrong with the audio link since the
# watch started, on stdout with status 0; nothing and status 1 when nothing
# did. A voice_fail at any status read, or more than one new link since the
# base: the board's packet count restarts with a link, the clip's does not,
# and the track misses what fell between the two. A base of `none` counts
# voice_fail only (before any recording); no base at all means no watch was
# started, which is a problem of its own rather than a reason to skip.
bt_link_problem() {
    local base="$1"
    if [ -n "${BT_STATUS_PROBLEM:-}" ]; then
        echo "the board could not take an audio link: $BT_STATUS_PROBLEM"
        return 0
    fi
    if [ -z "$base" ]; then
        echo "no link watch was started for this recording (bt_link_watch_start), so a second audio link would go unseen"
        return 0
    fi
    if [ "$base" != none ] && [ -n "${BT_SCO_SEEN_MAX:-}" ] && [ "$BT_SCO_SEEN_MAX" -gt $(( base + 1 )) ]; then
        echo "second audio link mid-clip: sco_seen went from $base to $BT_SCO_SEEN_MAX"
        return 0
    fi
    return 1
}

# start_clip_recording <scenario> [hook]: `play clip` while the audio link is
# still down, which the board holds until the link comes up, then the
# recording. The clip so starts with the link, and the track holds the clip
# from its first frame, with nothing of the tone before it. Before `play clip`
# the link watch starts (bt_link_watch_start); [hook] runs right after it,
# before the recording starts (the gap scenario schedules its gap there).
# Calls the lane's record, await_link and fail.
start_clip_recording() {
    bt_restore_console || { fail "[$1] the board's console did not answer"; return 1; }
    bt_link_watch_start || { fail "[$1] the board's status was not answered"; return 1; }
    bt_cmd "play clip" >/dev/null || { fail "[$1] play clip was refused or not answered (see above)"; return 1; }
    if [ -n "${2:-}" ]; then
        "$2" || { fail "[$1] the step after play clip failed (see above)"; return 1; }
    fi
    record start
    await_link buffers
    bt_cmd status >/dev/null || { fail "[$1] status after the link opened was not answered"; return 1; }
    [ "$(bt_status_field "$BT_STATUS" play || true)" = clip ] \
        || { fail "[$1] the board is not playing the clip with the link up: $BT_STATUS"; return 1; }
}

# await_clip_end <scenario>: the board reports the clip played to its end
# (CLIP_FRAMES frames), and no status read since start_clip_recording showed
# a link problem (bt_link_problem). Calls the lane's assert_app_alive, log
# and fail.
await_clip_end() {
    local wait_s link_problem
    wait_s="$(awk -v f="$CLIP_FRAMES" 'BEGIN { printf "%d", f * 0.0075 + 20 }')"
    # shellcheck disable=SC2329 # called by poll_until
    _clip_ended() { bt_cmd status >/dev/null 2>&1 && [ "$(bt_status_field "$BT_STATUS" play || true)" = end ]; }
    poll_until "$wait_s" 2 _clip_ended || { fail "[$1] the clip has not ended on the board within ${wait_s}s: $BT_STATUS"; return 1; }
    assert_app_alive
    log "[$1] board: $BT_STATUS"
    if link_problem="$(bt_link_problem "${BT_SCO_BASE:-}")"; then
        fail "[$1] $link_problem"
        return 1
    fi
    [ "$(bt_status_field "$BT_STATUS" sent || true)" = "$CLIP_FRAMES" ] \
        || log "WARNING: [$1] the board sent $(bt_status_field "$BT_STATUS" sent) of $CLIP_FRAMES frames (underruns=$(bt_status_field "$BT_STATUS" underruns))"
}

# bt_preflight_board <status line>: what keeps the board from a run, on
# stdout with status 0: firmware not built from the pinned release
# (bt_firmware_mismatch), or a voice_fail from before the run, which stays
# until the board restarts. Nothing and status 1 when the board is ready.
bt_preflight_board() {
    local vf
    bt_firmware_mismatch "$1" && return 0
    vf="$(bt_status_field "$1" voice_fail || true)"
    case "$vf" in
        "" | none | never) return 1 ;;
    esac
    echo "the board could not take an audio link: $(bt_voice_fail_text "$1"), from before this run. Reset the board (the headset's scripts/mic_serial.py $BT_PORT reset) and run again"
}

# bt_voice_fail_text <status line>: its voice_fail, and the link it names as
# fail_link (the Mac's offer: sco or esco, interval in us, MTU) where the
# firmware prints one.
bt_voice_fail_text() {
    local fl
    fl="$(bt_status_field "$1" fail_link || true)"
    printf 'voice_fail=%s%s\n' "$(bt_status_field "$1" voice_fail || true)" "${fl:+ fail_link=$fl}"
}

# bt_now: the epoch time with milliseconds. A function, so a test can set the
# clock.
bt_now() { python3 -c 'import time; print("%.3f" % time.time())'; }

# bt_gap_targets: where the fixture lets a stop be judged at the lane's
# GAP_AT_TOLERANCE_S (`clip_gap.py targets`: "FROM TO" in seconds per line,
# longest first), into BT_GAP_TARGETS.
# shellcheck disable=SC2034 # BT_GAP_TARGETS is read by bt_gap_attempt
bt_gap_targets() {
    BT_GAP_TARGETS="$(python3 -I "${BT_CLIP_GAP:-$ROOT/scripts/lib/clip_gap.py}" targets "$FIXTURE" --at-tolerance "$GAP_AT_TOLERANCE_S")"
}

# bt_gap_frame <targets>: the clip frame (7.5 ms each, from 0) the gap is made
# at: the middle of the first, longest, stretch of <targets>, in whole
# milliseconds so that float noise cannot move it. Returns 1 with a message
# when there is none.
bt_gap_frame() {
    awk 'NF == 2 {
            mid = int(($1 + $2) * 500 + 0.5)
            print int(mid * 2 / 15); found = 1; exit
        }
        END { exit !found }' <<<"$1" && return 0
    echo "bt_gap_frame: no measurable stretch of the fixture at tolerance ${GAP_AT_TOLERANCE_S:-?}" >&2
    return 1
}

# bt_gap_schedule <ms> <frame>: `gap <ms> at <frame>`, sent once: the board
# itself silences the clip from that frame on for <ms> and goes on with the
# same frame. A refusal comes back as `cmd: error <errno>` with a `gap:` line
# naming the reason (no clip playing, another gap armed or held, the clip past
# the frame or ending before it), which is printed. When the answer is lost,
# the board's status tells whether it arrived: sched_gap=armed@<frame>. Not
# sent again: a second one would be refused while the first is armed, but the
# status says all that is needed. Returns 1, with the reason on stderr,
# otherwise.
bt_gap_schedule() {
    local ms="$1" frame="$2" command reason state
    command="gap $ms at $frame"
    bt_cmd --once "$command" 2>/dev/null && return 0
    reason="$(awk -v c="$command" '
        { sub(/\r$/, "") }
        index($0, "cmd: error ") == 1 && substr($0, length($0) - length(c) + 1) == c { err = $3; next }
        err != "" && index($0, "gap: ") == 1 { print err, substr($0, 6); exit }' <<<"$BT_CMD_OUT")"
    if [ -n "$reason" ]; then
        echo "bt_gap_schedule: the board refused '$command': $reason" >&2
        return 1
    fi
    if ! bt_cmd --once status >/dev/null 2>&1 || [ "$BT_UNTAGGED" = 1 ]; then
        echo "bt_gap_schedule: no answer to '$command', and no status tied to its request to tell whether it arrived" >&2
        return 1
    fi
    state="$(bt_status_field "$BT_STATUS" sched_gap || true)"
    if [ "$state" != "armed@$frame" ]; then
        echo "bt_gap_schedule: no answer to '$command', and the board's status shows sched_gap=${state:-?}, not armed@$frame" >&2
        return 1
    fi
    echo "bt_gap_schedule: the answer to '$command' was lost, but the board shows it armed" >&2
}

# bt_gap_done_at <status line> <frame>: whether the board made the scheduled
# gap at <frame>; when not, a message naming its sched_gap= on stdout and
# status 1.
bt_gap_done_at() {
    local state
    state="$(bt_status_field "$1" sched_gap || true)"
    [ "$state" = "done@$2" ] && return 0
    echo "the board shows sched_gap=${state:-?} at the clip's end, not done@$2"
    return 1
}

# _bt_gap_fields <clip_gap output>: "L B A SB SA", the level offset, the
# mismatch of the halves before and after the gap and their spread, each "?"
# where the output has none. The one reader of clip_gap.py's readings.
_bt_gap_fields() {
    awk 'function v(x) { return x == "" ? "?" : x }
         /^before the gap:/ { b = $(NF - 1) } /^after the gap:/ { a = $(NF - 1) }
         /^level offset/ { l = $(NF - 1) } /^spread/ { sb = $(NF - 4); sa = $(NF - 1) }
         END { print v(l), v(b), v(a), v(sb), v(sa) }' "$1"
}

# bt_gap_levels <clip_gap output>: "level L dB, mismatch B/A dB, spread
# SB/SA dB", for the log.
bt_gap_levels() {
    local l b a sb sa
    read -r l b a sb sa <<<"$(_bt_gap_fields "$1")"
    echo "level $l dB, mismatch $b/$a dB, spread $sb/$sa dB"
}

# bt_gap_damaged <clip_gap output>: whether the track shows the damaged-track
# pattern, a label for a failure only: the whole track at least
# GAP_DAMAGED_OFFSET_DB below the fixture (a negative number), both halves off
# it by more than GAP_MAX_MISMATCH_DB, and both spread around their own level
# by more than GAP_DAMAGED_SPREAD_DB (the measurements are by those constants
# in the lane). The spread tells that apart from a track that is only quieter
# (a uniform gain makes the mismatch equal the level offset, with a spread
# near 0), but not from dropouts or level pumping inside the app, which
# spread the same: the pattern names a failure, it never excuses one. A
# failure only in part of the track is not this pattern either.
bt_gap_damaged() {
    # Judged in END on exactly one record, so that a reader that died fails
    # here too, with or without pipefail.
    _bt_gap_fields "$1" | awk -v off="$GAP_DAMAGED_OFFSET_DB" -v mis="$GAP_MAX_MISMATCH_DB" -v spr="$GAP_DAMAGED_SPREAD_DB" '
        { hit = NF == 5 && $1 != "?" && $2 != "?" && $3 != "?" && $1 + 0 <= off + 0 \
                && $2 + 0 > mis + 0 && $3 + 0 > mis + 0 && $4 + 0 > spr + 0 && $5 + 0 > spr + 0 }
        END { exit !(NR == 1 && hit) }'
}

# bt_counters_unclean <status at the clip's end>: what the board counted
# against the recording, on stdout with status 0: tx_err (packets that failed
# to encode or to queue), nobuf or underruns above 0, or missing from the
# status; nothing and status 1 when the counters are clean. The firmware zeroes tx_err when an audio link
# starts (voice_init), so at the clip's end it counts the recording's link
# from its first packet; a second link fails on sco_seen. voice_fail and
# sco_seen are watched at every read (bt_link_problem).
bt_counters_unclean() {
    local end="$1" k v found=""
    for k in tx_err nobuf underruns; do
        if ! v="$(bt_status_field "$end" "$k")"; then
            found="${found:+$found, }$k missing"
        elif [ "$v" != 0 ]; then
            found="${found:+$found, }$k=$v"
        fi
    done
    [ -n "$found" ] || return 1
    echo "$found"
}

# bt_gap_judge <position>: clip_gap.py on the recording's microphone track
# (MIC_TRACK) against the gap's position in seconds, with the lane's limits;
# its output into EVIDENCE/gap.txt and the log, its exit status returned. A
# measuring run (MEASURE=true) lifts every limit but places the stop the same
# way (--reach).
bt_gap_judge() {
    local at="$1" rc=0
    local limits=(--gap-tolerance "$GAP_TOLERANCE_S" --at-tolerance "$GAP_AT_TOLERANCE_S"
        --max-mismatch "$GAP_MAX_MISMATCH_DB" --max-chunk-mismatch "$GAP_MAX_CHUNK_DB"
        --max-level-offset "$GAP_MAX_OFFSET_DB")
    [ "$MEASURE" = false ] || limits=(--gap-tolerance 1e9 --at-tolerance 1e9 --reach "$GAP_AT_TOLERANCE_S"
        --max-mismatch 1e9 --max-chunk-mismatch 1e9 --max-level-offset 1e9 --end-tolerance 1e9)
    python3 -I "${BT_CLIP_GAP:-$ROOT/scripts/lib/clip_gap.py}" "$MIC_TRACK" "$FIXTURE" --expect-gap 3.0 --expect-at "$at" "${limits[@]}" \
        >"$EVIDENCE/gap.txt" || rc=$?
    cat "$EVIDENCE/gap.txt"
    echo "MEASURED gap at=$at rc=$rc $(grep '^clip stopped' "$EVIDENCE/gap.txt" || true)"
    return "$rc"
}

# bt_gap_attempt: the recording with `gap 3000 at <frame>` (bt_gap_frame of
# BT_GAP_TARGETS), scheduled right after `play clip`. Calls the lane's own
# steps: start_clip_recording (which runs a hook right after `play clip`, and
# starts the link watch), await_clip_end (which fails on a link problem),
# record, await_mic_track, assert_track_length and log. The board must show
# the gap done at that frame by the clip's end; the track is then judged
# against the frame's time, and its level offset, mismatch and spread are
# logged. Returns 0 only when the track passes. A failure is never retried:
# when the whole track came back damaged (bt_gap_damaged), the failure says
# so and whether the board's counters were clean (when clean, it points at
# the board's placement against the Mac's antenna first), but the cause stays
# unproven, as dropouts inside the app look the same in these numbers as a
# damaged uplink. A pass needs clip_gap.py's numeric readings (bt_gap_readings)
# after the board showed the gap done at its frame, and is said with
# bt_gap_passed. Run it through bt_gap_run, which keeps errexit on inside it.
bt_gap_attempt() {
    local done_msg end numbers unclean rc=0
    BT_GAP_AT_FRAME="$(bt_gap_frame "$BT_GAP_TARGETS")"
    log "[gap] gap 3000 at frame $BT_GAP_AT_FRAME"
    start_clip_recording gap _bt_gap_schedule_now
    await_clip_end gap
    if ! done_msg="$(bt_gap_done_at "$BT_STATUS" "$BT_GAP_AT_FRAME")"; then
        echo "bt_gap_attempt: $done_msg" >&2
        return 1
    fi
    end="$BT_STATUS"
    record stop
    await_mic_track gap
    assert_track_length gap
    bt_gap_judge "$(awk -v f="$BT_GAP_AT_FRAME" 'BEGIN { printf "%.4f", f * 0.0075 }')" || rc=$?
    numbers="$(bt_gap_levels "$EVIDENCE/gap.txt")"
    log "[gap] $numbers"
    case "$rc" in
        0)
            # A pass needs the readings it rests on, not only the status.
            if ! bt_gap_readings "$EVIDENCE/gap.txt"; then
                log "[gap] FAIL (clip_gap.py passed the track without its readings): $numbers"
                return 1
            fi
            bt_gap_passed
            return 0 ;;
        1) ;;
        3)
            log "[gap] FAIL (the gap's frame lies near one of the fixture's own pauses, where the track cannot show where the clip stopped; the targets should have kept it away)"
            return 1 ;;
        *)
            log "[gap] FAIL (clip_gap.py ended with status $rc, neither a verdict nor unmeasurable)"
            return 1 ;;
    esac
    # A label for the failure only; the spread margin is not validated on a
    # real damaged track in either direction (see GAP_DAMAGED_SPREAD_DB).
    if bt_gap_damaged "$EVIDENCE/gap.txt"; then
        if unclean="$(bt_counters_unclean "$end")"; then
            log "[gap] FAIL (whole track damaged, board counters not clean: $unclean): $numbers"
        else
            log "[gap] FAIL (whole track damaged, board counters clean; cause unproven, uplink or app): $numbers; check the board's placement against the Mac's Bluetooth antenna first; the HFP summary in the Mac's log (bluetoothd \"summary type HFP\", admin only) shows the link's RSSI"
        fi
    fi
    return 1
}
_bt_gap_schedule_now() { bt_gap_schedule 3000 "$BT_GAP_AT_FRAME"; }

# bt_gap_readings <clip_gap output>: whether it holds the readings a pass
# rests on: the level offset, both halves' mismatch and both halves' spread,
# each a number.
bt_gap_readings() {
    # One record of five numbers, judged in END, so that a reader that died
    # (no record) fails here too, with or without pipefail.
    _bt_gap_fields "$1" | awk '{ ok = NF == 5; for (i = 1; i <= 5; i++) if ($i !~ /^[-+]?[0-9]+(\.[0-9]+)?$/) ok = 0 }
        END { exit !(NR == 1 && ok) }'
}

# bt_gap_passed: the attempt's own word that it passed, for bt_gap_run.
bt_gap_passed() { echo pass >"$BT_GAP_PASS_FILE"; }

# bt_gap_run <attempt>: runs <attempt> once in a subshell with errexit on, so
# that a step that fails unchecked ends it. BT_GAP_RESULT is pass only when
# the attempt said so (bt_gap_passed) and then ended with status 0; a status 0
# alone, from a stray `exit 0`, is no pass. Returns 0, with the caller's
# errexit as it was. Inside a condition (`bt_gap_run ... || ...`, or anywhere
# up the call chain) bash ignores errexit in the attempt even where it is set
# again, so it refuses to run there and returns 1.
# shellcheck disable=SC2034 # BT_GAP_RESULT is the caller's to read
bt_gap_run() {
    local rc errexit=false
    BT_GAP_RESULT=fail
    BT_GAP_PASS_FILE="$(mktemp "${TMPDIR:-/tmp}/bt-gap-pass.XXXXXX")" || return 0
    [[ $- == *e* ]] && errexit=true
    set +e
    # The probe runs as the attempt will: in a subshell, not a command
    # substitution, which does not carry the condition with it.
    ( set -e; false; echo ignored >"$BT_GAP_PASS_FILE" )
    if [ -s "$BT_GAP_PASS_FILE" ]; then
        [ "$errexit" = false ] || set -e
        rm -f "$BT_GAP_PASS_FILE"
        echo "bt_gap_run: called inside a condition, where errexit cannot hold in the attempt; call it as a plain statement" >&2
        return 1
    fi
    ( set -e; "$@" )
    rc=$?
    [ "$errexit" = false ] || set -e
    if [ "$rc" = 0 ] && [ "$(cat "$BT_GAP_PASS_FILE")" = pass ]; then
        BT_GAP_RESULT=pass
    fi
    rm -f "$BT_GAP_PASS_FILE"
}

# bt_gap_verdict <result>: the lane's words for bt_gap_run's result on
# stdout; returns 0 only for a pass.
bt_gap_verdict() {
    if [ "$1" = pass ]; then
        echo "[gap] PASS"
        return 0
    fi
    echo "[gap] the microphone track does not show the clip held for 3 s where the gap was made, or a step failed (see the FAIL line or the reason above)"
    return 1
}

# bt_mask: stdin to stdout, with every Bluetooth address (the board's, and in
# `peer=` the Mac's) and every device uid built on one replaced by a mask, when
# GITHUB_ACTIONS is set: the job log is public there. Elsewhere unchanged.
bt_mask() {
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
        sed -E 's/[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}/xx-xx-xx-xx-xx-xx/g'
    else
        cat
    fi
}

# bt_reset_failure_kind <status line>: after a reset whose tone the app did
# not get back, whether the board itself is back: `board-back` when its status
# shows the link and the hands-free connection up (the app did not return to
# the headset), `board-gone` otherwise (the board or the Mac's Bluetooth).
bt_reset_failure_kind() {
    if [ "$(bt_status_field "$1" link || true)" = up ] && [ "$(bt_status_field "$1" slc || true)" = up ]; then
        echo board-back
    else
        echo board-gone
    fi
}

# bt_firmware_mismatch <status line>: a message, and status 0, unless the
# board's status ends in the pinned release's `ver=` (the tag without its
# leading v) and `fw=` (the commit's first 12 hex digits). Nothing and status
# 1 when it does. The two fields identify the tag, the commit and a clean
# tree, not the image or its configuration: the firmware takes `ver` from
# `git tag --points-at HEAD` on a clean tree, with no build option in it, so
# the release's CVSD-only image, or a local build of the tag, reports the
# same. Each field that differs is named: missing (firmware older than the
# field), `dev` (not built from a release tag), `unknown` (built without its
# git HEAD), `-dirty` (uncommitted changes), or another release or commit.
# This check does not imply sched_gap either: the firmware prints it only
# when built with CONFIG_APP_CLIP and holding a valid clip, which the lane's
# clip check (bt_clip_problem) catches.
bt_firmware_mismatch() {
    local ver fw want_ver="${BT_RIG_TAG#v}" want_fw="${BT_RIG_SHA:0:12}" why=()
    ver="$(bt_status_field "$1" ver || true)"
    fw="$(bt_status_field "$1" fw || true)"
    case "$ver" in
        "$want_ver") ;;
        "") why+=("no ver= in its status, so it is older than releases") ;;
        dev) why+=("ver=dev, a development build") ;;
        *) why+=("ver=$ver, another release") ;;
    esac
    case "$fw" in
        "$want_fw") ;;
        "") why+=("no fw= in its status") ;;
        unknown) why+=("fw=unknown, built without its git HEAD") ;;
        *-dirty) why+=("fw=$fw, built with uncommitted changes") ;;
        *) why+=("fw=$fw, another commit") ;;
    esac
    [ "${#why[@]}" -gt 0 ] || return 1
    local reasons
    reasons="$(printf '%s; ' "${why[@]}")"
    echo "the board's firmware reports ver=${ver:-none} fw=${fw:-none}, not the pinned ver=$want_ver fw=$want_fw (${reasons%; }). $(bt_flash_hint)"
    return 0
}

# bt_flash_hint: how to put the pinned release on the board.
bt_flash_hint() {
    echo "Flash the release's mSBC image mt-test-mic-$BT_RIG_TAG.bin with mt-test-mic's scripts/flash-release.sh $BT_RIG_TAG ${BT_PORT:-<port>} (one-time setup in the e2e-architecture skill)"
}

# bt_clip_problem <status line>: a message, and status 0, when the board does
# not hold the fixture's clip (BT_CLIP_SHA); nothing and status 1 when it
# does. No clip= at all is a build without clip support, such as the
# release's CVSD-only image, which reports the same ver= and fw= as the mSBC
# one.
bt_clip_problem() {
    local clip
    clip="$(bt_status_field "$1" clip || true)"
    case "$clip" in
        "$BT_CLIP_SHA") return 1 ;;
        "") echo "the board's firmware has no clip support (no clip= in its status), as with the release's CVSD-only image mt-test-mic-$BT_RIG_TAG-cvsd.bin. $(bt_flash_hint)" ;;
        none) echo "the board holds no clip. Provision it once: MIC_PORT=${BT_PORT:-<port>} MIC_ADDR=${BT_ADDR:-<address>} sh <mt-test-mic>/scripts/clip.sh app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav" ;;
        *) echo "the board holds clip $clip, not the fixture's $BT_CLIP_SHA. Write the fixture with the headset's scripts/clip.sh (see the e2e-architecture skill); if that reports $clip for the fixture, your ffmpeg encodes differently, and E2E_BT_CLIP_SHA=$clip accepts it" ;;
    esac
    return 0
}

# bt_scenario_plan <requested>: from the scenarios named with --scenario
# (space-separated, possibly none), SCENARIOS in the order they run and
# BT_ALL_SCENARIOS. Nothing named, or a list that holds `all` whatever else it
# names, runs all of them, and BT_ALL_SCENARIOS is true; otherwise only the
# named ones run, and it is false. reset runs last, whatever the order given:
# it can leave the microphone on another device for the rest of the session.
# shellcheck disable=SC2034 # SCENARIOS and BT_ALL_SCENARIOS are the caller's to read
bt_scenario_plan() {
    local s ordered=""
    BT_ALL_SCENARIOS=false
    SCENARIOS="$1"
    if [ -z "${1// /}" ] || [[ " $1 " == *" all "* ]]; then
        SCENARIOS="clip gap a2dp reset"
        BT_ALL_SCENARIOS=true
    fi
    for s in $SCENARIOS; do
        [ "$s" = reset ] || ordered="$ordered $s"
    done
    [[ " $SCENARIOS " != *" reset "* ]] || ordered="$ordered reset"
    SCENARIOS="${ordered# }"
}

# bt_a2dp_missing: why the a2dp scenario cannot run on a board whose status
# has no a2dp field.
bt_a2dp_missing() {
    echo "the board's firmware has no A2DP sink (no a2dp field in its status), and no release image has one. It takes a local build with -DEXTRA_CONF_FILE=a2dp.conf, which the lane accepts only when built from a clean checkout of tag $BT_RIG_TAG with its tags fetched (it then reports ver=${BT_RIG_TAG#v}); any other build reports ver=dev and is refused"
}

# _bt_cannot_run <scenario> <reason>: the failure of a scenario asked for by
# name that cannot run on this board, the same wherever it is found.
_bt_cannot_run() { echo "[$1] asked for with --scenario, but cannot run on this board: $2"; }

# bt_plan_problem <status line>: a message, and status 0, when a scenario
# asked for by name (BT_ALL_SCENARIOS false) cannot run on this board: a2dp
# without an A2DP sink. Nothing and status 1 otherwise. For the preflight, so
# such a run fails before pairing and the other scenarios; in a run of all
# scenarios the scenario skips itself instead (bt_skip).
bt_plan_problem() {
    if [ "${BT_ALL_SCENARIOS:-false}" = false ] && [[ " $SCENARIOS " == *" a2dp "* ]] \
        && ! bt_status_field "$1" a2dp >/dev/null; then
        _bt_cannot_run a2dp "$(bt_a2dp_missing)"
        return 0
    fi
    return 1
}

# bt_skip <scenario> <reason>: a scenario that cannot run on this board. In a
# run of all scenarios (BT_ALL_SCENARIOS=true) it is logged as skipped, kept
# in BT_SKIPPED for the final line, and returns 2, so the caller returns on
# it (`bt_skip ... || return 0`): a caller that does not stops the lane under
# errexit instead of running the scenario on. Asked for by name, it fails, so
# a run that was to prove it cannot pass without it (bt_plan_problem catches
# that earlier for a2dp). Calls the lane's log and fail.
# shellcheck disable=SC2034 # BT_SKIPPED is the caller's to read
bt_skip() {
    if [ "${BT_ALL_SCENARIOS:-false}" = true ]; then
        log "[$1] SKIP: $2"
        BT_SKIPPED="${BT_SKIPPED:-} $1"
        return 2
    fi
    fail "$(_bt_cannot_run "$1" "$2")"
}

# bt_final_line <scenarios> <skipped>: the lane's last line, the scenarios
# that ran and, when any were skipped, which. Status 1 when nothing ran, with
# a line for the lane's fail, which adds its own FAIL.
bt_final_line() {
    local ran="" s
    for s in $1; do
        [[ " $2 " == *" $s "* ]] || ran="$ran $s"
    done
    if [ -z "$ran" ]; then
        echo "nothing ran (skipped:${2})"
        return 1
    fi
    if [ -n "${2// /}" ]; then
        echo "PASS (${ran# }; skipped:${2})"
    else
        echo "PASS (${ran# })"
    fi
}

# bt_status_field <status line> <key>: the value of key=value in a status
# line, or nothing (and status 1) when the line has no such field.
bt_status_field() {
    awk -v key="$2" '{
        for (i = 1; i <= NF; i++) if (index($i, key "=") == 1) { print substr($i, length(key) + 2); found = 1; exit }
    } END { exit found ? 0 : 1 }' <<<"$1"
}

# bt_reset: hard-reset the headset (EN over RTS). Its console settings start
# over: 1000 Hz, unmuted, no gap, the clip stopped.
bt_reset() {
    run_bounded 20 "$BT_PYTHON" -I "$BT_RIG/scripts/mic_serial.py" "$BT_PORT" reset
}

# bt_restore_console [--first-failure-ends]: the console state every scenario
# starts from and the lane leaves behind: the tone instead of the clip,
# unmuted, no gap, 1000 Hz (`tone` keeps the amplitude). Returns 1 when one of
# them is not answered; with --first-failure-ends it then sends no more (a
# board gone is not asked three more times).
bt_restore_console() {
    local command rc=0 first_failure_ends=false
    [ "${1:-}" != --first-failure-ends ] || first_failure_ends=true
    for command in "play stop" unmute "gap 1" "tone 1000"; do
        if ! bt_cmd "$command" >/dev/null; then
            rc=1
            [ "$first_failure_ends" = false ] || break
        fi
    done
    return "$rc"
}

# bt_uid_not_to_restore <uid> <board address>: whether a saved default device
# uid is not to be put back at exit: none macOS could name ("?"), or the
# board's own (its uid starts with the address, upper case with dashes,
# which E2E_BT_ADDR may give in either case and with colons).
bt_uid_not_to_restore() {
    local addr
    addr="$(tr ':' '-' <<<"$2" | tr '[:lower:]' '[:upper:]')"
    [ "$1" = "?" ] && return 0
    [ -n "$addr" ] && [ "${1#"$addr"}" != "$1" ]
}

# bt_paired_name <addr>: the name of the device this Mac holds a pairing with
# at that address, read from `blueutil --paired`; nothing (status 1) when
# there is none. The address is compared without case, with `-` and `:` alike.
# The listing is read whole before it is matched: a matcher that stops early
# would end blueutil with SIGPIPE, which pipefail reports as a failure.
bt_paired_name() {
    local listing
    listing="$(blueutil --paired 2>/dev/null)" || true
    awk -v want="$1" '
        function norm(a) { a = tolower(a); gsub(/:/, "-", a); return a }
        /^address: / {
            addr = $2; sub(/,$/, "", addr)
            if (norm(addr) != norm(want)) next
            if (match($0, /name: "[^"]*"/)) { print substr($0, RSTART + 7, RLENGTH - 8); found = 1; exit }
        }
        END { exit found ? 0 : 1 }
    ' <<<"$listing"
}

# bt_mac_paired: whether this Mac holds a pairing with BT_ADDR.
bt_mac_paired() {
    bt_paired_name "$BT_ADDR" >/dev/null
}

# bt_addr_is_rig <addr> <name>: whether the Mac's pairing at that address is
# the rig, by its exact name. Unpairing acts on an address, so an address
# typed into the runner's environment must not reach anything but the board.
bt_addr_is_rig() {
    [ "$(bt_paired_name "$1" || true)" = "$2" ]
}

# bt_addr_by_name <name>: the Bluetooth address of the paired device with
# exactly that name, as blueutil writes it.
bt_addr_by_name() {
    local listing
    listing="$(blueutil --paired 2>/dev/null)" || true
    awk -v name="name: \"$1\"" '
        /^address: / && index($0, name) { addr = $2; sub(/,$/, "", addr); print addr; exit }
    ' <<<"$listing"
}

# bt_pair: pairing from scratch on both sides, with the headset's own
# pair.sh: `forget` on the board first, then unpair, pair and connect on the
# Mac, then wait for the hands-free connection. Run twice when the Mac could
# not pair (its exit 3), as the headset's own hardware test does.
bt_pair() {
    local rc=0
    MIC_PORT="$BT_PORT" MIC_ADDR="$BT_ADDR" PYTHON="$BT_PYTHON" sh "$BT_RIG/scripts/pair.sh" || rc=$?
    [ "$rc" -eq 3 ] || return "$rc"
    echo "bt_pair: the Mac could not pair, once more" >&2
    MIC_PORT="$BT_PORT" MIC_ADDR="$BT_ADDR" PYTHON="$BT_PYTHON" sh "$BT_RIG/scripts/pair.sh"
}

# bt_unpair <name>: the opposite, in the order the headset needs: `forget` on
# the board first, and the Mac's pairing removed only once the board answered.
# Removing it on the Mac alone leaves a board that keeps paging a Mac that
# forgot it, which macOS answers with a connection dialog. When the board does
# not answer, the link is only closed, which the board takes as a request to
# stay away for a while (30 s, then doubling up to 5 min), and status 1.
# Refused (status 2, nothing done) unless the pairing at BT_ADDR carries the
# rig's exact name.
bt_unpair() {
    if ! bt_addr_is_rig "$BT_ADDR" "$1"; then
        echo "bt_unpair: the pairing at $BT_ADDR is not named \"$1\"; leaving it alone" | bt_mask >&2
        return 2
    fi
    if bt_cmd forget >/dev/null; then
        blueutil --unpair "$BT_ADDR" >/dev/null 2>&1 || true
        bt_mac_paired && return 1
        return 0
    fi
    blueutil --disconnect "$BT_ADDR" >/dev/null 2>&1 || true
    return 1
}

# --- the app's own home ------------------------------------------------------
#
# The lane's app runs in a temporary home of its own (CFFIXED_USER_HOME), so
# every recording, sidecar, transcript and queue entry it makes is in there,
# and nothing the user has is in reach. Two helpers read that home.

# bt_new_sidecar <recordings dir> <listing before>: the one record-only
# sidecar (`*_meta.json`) in the folder that the listing taken before the
# recording started (one name per line) does not hold. Nothing when there is
# none yet; status 1 when there are several, which in a home of the lane's own
# cannot be one recording.
bt_new_sidecar() {
    local new
    # shellcheck disable=SC2012 # the app's own file names, no newlines
    new="$(comm -13 <(sort -u "$2") <(ls -1 "$1" 2>/dev/null | sort -u) | grep '_meta\.json$' || true)"
    [ -n "$new" ] || return 0
    [ "$(wc -l <<<"$new" | tr -d ' ')" = 1 ] || { echo "bt_new_sidecar: more than one new sidecar: $(tr '\n' ' ' <<<"$new")" >&2; return 1; }
    echo "$1/$new"
}

# bt_path_inside <path> <home>: whether the file at <path> lies inside <home>,
# both resolved (realpath), so neither `..` nor a symbolic link can take it
# out, and a sibling that only starts like the home (`<home>2/...`) is not in
# it. A path that does not exist is not inside anything.
bt_path_inside() {
    [ -n "$1" ] && [ -n "$2" ] || return 1
    python3 -I -c '
import os, sys
path, home = sys.argv[1], sys.argv[2]
if not os.path.lexists(path):
    sys.exit(1)
real, root = os.path.realpath(path), os.path.realpath(home)
sys.exit(0 if os.path.commonpath([real, root]) == root and real != root else 1)
' "$1" "$2"
}

# bt_quit_app: quit_running_app (e2e-helpers.sh), read as _ug_cleanup in
# e2e-app.sh reads it: 0 and 2 ("gone, ended by signal", the Automation grant
# missing, so the quit hold was skipped) both leave no app, the latter with a
# warning on stderr; only 1 means it could not be stopped. Status 0 or 1.
bt_quit_app() {
    local status=0
    quit_running_app || status=$?
    [ "$status" != 2 ] || echo "WARNING: the dev app was ended by signal, without its quit hold (see the Automation grant in the e2e-architecture skill)" >&2
    [ "$status" != 1 ]
}

# --- homes left behind ----------------------------------------------------------
#
# The exit removes the lane's home once its app is gone. One stays behind when
# the app outlived the run, when the run was killed before its exit ran, or on
# purpose (--keep-recordings, --keep-app: a `.e2e-keep` marker inside). There
# is no list of them: a later run removes, from the folder the homes are made
# in, every lane home older than BT_HOME_MAX_AGE_MIN without the keep marker,
# and nothing while a dev app runs. A lane home is a folder named exactly as
# bt_make_home names one (bt_is_lane_home: the stem, a dot and 12 letters or
# digits, directly in that folder) that also holds the lane's own marker,
# written when it is made, so a folder of someone else's that happens to fit
# the pattern is left alone. The age stands in for "no run uses it any more":
# a run takes minutes, so a home hours old is no live run's.
# The price: a killed run's home stays for those hours (it is only a temporary
# folder), and a run that lasted longer would lose its home under it.

BT_HOME_MAX_AGE_MIN=360
BT_HOME_KEEP_MARKER=.e2e-keep
BT_HOME_LANE_MARKER=.e2e-bt-headset-lane
BT_HOME_SUFFIX=XXXXXXXXXXXX

# bt_home_parent: TMPDIR (or /tmp) without trailing slashes, the folder the
# homes are made in.
bt_home_parent() {
    local p="${TMPDIR:-/tmp}"
    while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
    echo "$p"
}

# bt_join <folder> <name>: the path of <name> in <folder>, with one slash
# between them, also when the folder is `/` (TMPDIR=/), where a plain
# "$folder/$name" would start with two and no lane home would match.
bt_join() {
    if [ "$1" = / ]; then echo "/$2"; else echo "${1%/}/$2"; fi
}

# bt_make_home <parent> <stem>: a new lane home, with the lane's marker in it.
# When the marker cannot be written (a full disk), the new folder is removed
# again rather than left behind as a home no sweep would recognise.
bt_make_home() {
    local home
    home="$(mktemp -d "$(bt_join "$1" "$2.$BT_HOME_SUFFIX")")" || return 1
    if ! : 2>/dev/null >"$home/$BT_HOME_LANE_MARKER"; then
        rmdir "$home" 2>/dev/null || true
        return 1
    fi
    echo "$home"
}

# bt_is_lane_home <home> <stem> <parent>: named as bt_make_home names one
# (e2e_is_lane_home, and a suffix of exactly the template's length).
bt_is_lane_home() {
    e2e_is_lane_home "$1" "$2" "$3" || return 1
    local suffix="${1##*/"$2".}"
    [ "${#suffix}" = "${#BT_HOME_SUFFIX}" ]
}

# bt_dev_app_running: whether a dev app runs (a function, so tests can say).
bt_dev_app_running() {
    pgrep -f "MeetingTranscriber-Dev.app/Contents/MacOS/MeetingTranscriber" >/dev/null 2>&1
}

# bt_sweep_old_homes <parent> <stem>: remove the old lane homes in <parent>
# (see above). A symlink is never followed or removed. Reports on stdout,
# always status 0.
bt_sweep_old_homes() {
    local parent="$1" stem="$2" home
    if bt_dev_app_running; then
        echo "a dev app is running; old lane homes are left for a later run"
        return 0
    fi
    local now
    now="$(date +%s)"
    for home in "$(bt_join "$parent" "$stem")".*; do
        # The name first: a pure string test, so what the glob produced is
        # judged before anything on disk is looked at.
        bt_is_lane_home "$home" "$stem" "$parent" || continue
        [ -d "$home" ] && [ ! -L "$home" ] || continue
        [ -f "$home/$BT_HOME_LANE_MARKER" ] || continue
        # A keep marker is one even as a dangling link.
        [ ! -e "$home/$BT_HOME_KEEP_MARKER" ] && [ ! -L "$home/$BT_HOME_KEEP_MARKER" ] || continue
        # A time in the future counts as now: set to now, it ages from here
        # instead of never.
        if [ "$(stat -f %m "$home" 2>/dev/null || echo 0)" -gt "$now" ]; then
            touch "$home" 2>/dev/null || true
            continue
        fi
        [ -n "$(find "$home" -maxdepth 0 -mmin +"$BT_HOME_MAX_AGE_MIN" 2>/dev/null)" ] || continue
        if rm -rf "$home" 2>/dev/null && [ ! -e "$home" ]; then
            echo "removed an old lane home: $home"
        else
            echo "WARNING: could not remove the old lane home $home; remove it by hand"
        fi
    done
}

# bt_home_release <home> <keep> <stopped>: the lane's own home at its exit:
# kept, marked so no sweep takes it, with <keep> true; left while its app runs
# (<stopped> false, or a dev app running), for the age sweep; otherwise
# removed. Reports on stdout.
bt_home_release() {
    local home="$1" keep="$2" stopped="$3"
    if [ "$keep" = true ]; then
        if : 2>/dev/null >"$home/$BT_HOME_KEEP_MARKER"; then
            echo "the app's home, with its recordings and transcripts, is kept at $home"
        else
            echo "WARNING: could not keep the app's home $home: its keep marker cannot be written, so a later run removes it once it is $((BT_HOME_MAX_AGE_MIN / 60)) hours old"
        fi
    elif [ "$stopped" = false ] || bt_dev_app_running; then
        echo "WARNING: the dev app is still running; its home is left at $home, which a later run removes once it is $((BT_HOME_MAX_AGE_MIN / 60)) hours old"
    elif ! { rm -rf "$home" 2>/dev/null && [ ! -e "$home" ]; }; then
        echo "WARNING: could not remove the app's home $home; a later run tries again once it is $((BT_HOME_MAX_AGE_MIN / 60)) hours old"
    fi
}

# bt_parakeet_cache_missing <model dir>: what keeps the Parakeet v3 model in
# that folder from loading without a download, one item per line, nothing
# when it is complete. Follows FluidAudio 0.18.5 (AsrModels.modelsExist,
# ModelCache.incompleteFiles and validateCompiledModelLayout) for the four
# compiled models of v3 with the int8 encoder the app uses: each bundle a
# folder with coremldata.bin, no `*.partial` file inside it, and a program
# that loads: a model.mil that ends with its closing brace and whose
# `@model_path/` files are all there and not empty, or else a non-empty
# model.espresso.net, or else sub-bundles (not analytics) each passing the
# same. Plus the vocabulary file. Not checked: the remote sizes FluidAudio
# compares only after a load failed.
bt_parakeet_cache_missing() {
    python3 -I - "$1" <<'PY'
import os, re, sys
root = sys.argv[1]
def nonempty(p):
    try:
        return os.path.getsize(os.path.realpath(p)) > 0
    except OSError:
        return False
def missing_program(bundle):
    mil = os.path.join(bundle, "model.mil")
    if os.path.isfile(mil):
        data = open(mil, "rb").read()
        if not data.rstrip(b" \t\r\n").endswith(b"}"):
            return "model.mil"
        refs = sorted(set(m.decode("utf-8", "replace") for m in re.findall(rb'@model_path/([^"]+)"', data)))
        for ref in refs:
            if not nonempty(os.path.join(bundle, ref)):
                return ref
        return None
    if nonempty(os.path.join(bundle, "model.espresso.net")):
        return None
    subs = sorted(d for d in os.listdir(bundle) if d != "analytics"
                  and os.path.isfile(os.path.join(bundle, d, "coremldata.bin")))
    if not subs:
        return "model.mil"
    for sub in subs:
        m = missing_program(os.path.join(bundle, sub))
        if m:
            return sub + "/" + m
    return None
if not os.path.isdir(root):
    print(root + " (no such folder)")
    sys.exit(0)
for name in ("Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc"):
    bundle = os.path.join(root, name)
    if not os.path.isdir(bundle) or not os.path.isfile(os.path.join(bundle, "coremldata.bin")):
        print(name)
        continue
    m = missing_program(bundle)
    if m:
        print(name + "/" + m)
        continue
    for dirpath, _, files in os.walk(bundle):
        for f in files:
            if f.endswith(".partial"):
                print("partial download: " + os.path.relpath(os.path.join(dirpath, f), root))
if not os.path.isfile(os.path.join(root, "parakeet_vocab.json")):
    print("parakeet_vocab.json")
PY
}

# bt_lane_settings <recordOnly> <microphone uid>: the launch arguments the lane
# starts its app with (launch_dev_app), one `key=value` per line. Every setting
# the results depend on, since preferences are the host's (the home does not
# redirect them): Parakeet in German is what the thresholds were measured
# with; VAD, vocabulary and terminology rules change the transcript (a
# selected rules file wins over the text, and a stale bookmark to one is
# re-selected at launch, so path and bookmark go empty too); a mute at start
# the track (app recordings only, pinned anyway); compression, retention and
# the storage limit the kept files; echo handling the microphone audio.
bt_lane_settings() {
    printf '%s\n' autoWatch=false "recordOnly=$1" noMic=false "micDeviceUID=$2" \
        diarize=false protocolProvider=none liveTranscriptionEnabled=false \
        transcriptionEngine=parakeet parakeetLanguage=de vadEnabled=false customVocabularyEnabled=false \
        terminologyRulesText= terminologyRulesFilePath= terminologyRulesFileBookmark= \
        startRecordingsMicMuted=false compressKeptRecordings=false \
        recordingRetentionEnabled=false recordingStorageLimitEnabled=false \
        echoCancellationEnabled=false echoDedupEnabled=false
}

# --- the app's log ---------------------------------------------------------------

# bt_log_give_up_verdict <http status> <body>: judge an answer of GET /log for
# a microphone that gave up, by the app's own "Mic: ... giving up" lines.
# Prints one line and returns 0 when the log was read and holds none, 1 when
# it holds some, 2 when the app cannot read its own log store on this machine,
# 3 for any other answer. A body that is empty, has no entries, has an entry
# without a message, or was cut off by `limit` is never read as a clean log.
#
# Status 2 is the route's 503 "log store unavailable" for a user that is not
# an admin (the app runs as the lane's user; BT_USER_GROUPS, for tests, takes
# the place of `id -Gn`). On the self-hosted runner's account, which is not an
# admin, opening the unified log store for the app's own process fails on
# every attempt (`log show` fails there the same way, "Operation not
# permitted"), so a retry would only wait. The caller then relies on its other
# witness of a give-up, the app's "Capture Channel Lost" notice. The route
# sends the same 503 for any failure to open or read the store, so for an
# admin, who can read it, the 503 is a route that broke, and fails.
bt_log_give_up_verdict() {
    local lines
    case "$1" in
        200) ;;
        503)
            if [[ "$2" == "log store unavailable"* ]]; then
                if [[ " ${BT_USER_GROUPS:-$(id -Gn)} " != *" admin "* ]]; then
                    echo "the app cannot read its own log on this machine ($(head -c 200 <<<"$2" | tr -d '\n')), so its microphone lines were not checked"
                    return 2
                fi
                echo "GET /log answered 503 although this user is an admin and can read the log: $(head -c 200 <<<"$2")"
                return 3
            fi
            echo "GET /log answered 503: $(head -c 200 <<<"$2")"
            return 3 ;;
        *)
            echo "GET /log answered $1: $(head -c 200 <<<"$2")"
            return 3 ;;
    esac
    # `input` fails on an empty body, which `jq -e` alone reads as true.
    if ! jq -en 'input | .entries | type == "array" and all(.[]; .message | type == "string")' >/dev/null 2>&1 <<<"$2"; then
        echo "GET /log answered with no entries, or an entry without a message: $(head -c 200 <<<"$2")"
        return 3
    fi
    if [ "$(jq -r '.truncated' <<<"$2")" = true ]; then
        echo "GET /log cut off its oldest entries, so a line that the microphone gave up may be among them"
        return 3
    fi
    lines="$(jq -r '[.entries[].message | select(test("^Mic")) | select(test("giving up|gave up|give up"; "i"))] | length' <<<"$2")" || {
        echo "GET /log could not be read for the microphone's lines"
        return 3
    }
    [ "$lines" = 0 ] || { echo "the app's log says the microphone gave up ($lines line(s))"; return 1; }
}

# bt_log_give_up_check <scenario> <http status> <body>: the lane's step on
# that verdict, with the lane's log and fail. Clean goes on in silence; a
# store this user cannot read is logged and goes on, the caller having
# checked for the "Capture Channel Lost" notice first; anything else fails.
bt_log_give_up_check() {
    local verdict rc=0
    verdict="$(bt_log_give_up_verdict "$2" "$3")" || rc=$?
    case "$rc" in
        0) ;;
        2) log "[$1] $verdict; a give-up would have shown as the notice checked above" ;;
        *) fail "[$1] $verdict" ;;
    esac
}
