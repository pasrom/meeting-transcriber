#!/usr/bin/env bash
# Starting a built app bundle in CI and ending exactly that process again.
# Sourced by scripts/appstore-bundle-check.sh and scripts/shipped-app-check.sh.

# command_regex <path>: an extended regex for `pgrep -f` that matches a
# command line starting with <path>, taken literally, as the whole first
# word. Unanchored, a tool whose arguments mention the path would match too.
command_regex() {
    printf '^%s( |$)' "$(printf '%s' "$1" | sed 's/[][\.*^$+?(){}|]/\\&/g')"
}

# plist_value <app> <key>
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }

# launch_app <app> <seconds>: starts a fresh instance and sets LAUNCHED_PID.
# Fails when the binary already runs (that run is not ours to judge or end),
# when no process of it is left after <seconds>, and when there are several.
launch_app() {
    local app seconds="$2" executable binary pattern stamp pids
    LAUNCHED_PID=""
    # LaunchServices runs the binary at its physical path; match that one.
    app="$(cd "$1" && pwd -P)"
    executable="$(plist_value "$app" CFBundleExecutable)"
    binary="$app/Contents/MacOS/$executable"
    pattern="$(command_regex "$binary")"

    if pgrep -f -- "$pattern" >/dev/null; then
        echo "$binary is already running; refusing to judge a run this script did not start." >&2
        return 1
    fi

    stamp="$(mktemp)"
    # `open` needs an absolute path; -n starts a fresh instance.
    if ! open -na "$app"; then
        rm -f "$stamp"
        echo "macOS refused to open $app" >&2
        return 1
    fi
    sleep "$seconds"
    pids="$(pgrep -f -- "$pattern" || true)"
    if [ -z "$pids" ]; then
        echo "$executable died within $seconds s of launch."
        echo "--- Crash report from this run (if any): ---"
        find "$HOME/Library/Logs/DiagnosticReports" -name "$executable-*.ips" -newer "$stamp" \
            -exec cat {} + 2>/dev/null | grep . || echo "no crash report found"
        rm -f "$stamp"
        return 1
    fi
    rm -f "$stamp"
    if [ "$(printf '%s\n' "$pids" | wc -l)" -ne 1 ]; then
        echo "More than one process runs $binary: $(printf '%s ' "$pids")" >&2
        return 1
    fi
    # shellcheck disable=SC2034  # read by the scripts that source this
    LAUNCHED_PID="$pids"
}

# stop_launched <pid> <marker>...: SIGTERM, SIGKILL after 5 s, and a failure
# if the process outlives that by 5 s more. Then removes each marker that
# still names <pid>: SIGTERM skips AppKit's quit path, which is what would
# have removed it, and a leftover reads as a crash to the next launch.
stop_launched() {
    local pid="$1" i marker; shift
    kill "$pid" 2>/dev/null || true
    for i in $(seq 1 20); do
        kill -0 "$pid" 2>/dev/null || break
        if [ "$i" -eq 10 ]; then kill -KILL "$pid" 2>/dev/null || true; fi
        sleep 0.5
    done
    if kill -0 "$pid" 2>/dev/null; then
        echo "launched app (PID $pid) is still running after SIGKILL" >&2
        return 1
    fi
    for marker in "$@"; do
        if [ -f "$marker" ] && [ "$(<"$marker")" = "$pid" ]; then
            rm -f "$marker"
        fi
    done
}
