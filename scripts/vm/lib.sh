#!/bin/bash
# Shared helpers for the scripts/vm/*.sh host scripts. Sourced, not run.
# shellcheck disable=SC2034  # settings read by the scripts that source this
# Host side only: these run on the Mac that hosts the Tart VMs.

# One shared root outside any home: the tart binary, its VM store and the
# per-run staging. It must belong to the user who starts the VMs, and that
# user must have a logged-in GUI session: on macOS 27 Virtualization.framework
# refuses to boot a macOS guest for a user without one ("Failed to get current
# host key"), even with an unlocked file keychain. On a self-hosted CI Mac that
# is the runner's own user, which owns the auto-login GUI session; a user that
# only ever logs in over SSH cannot host the VMs.
MT_VM_ROOT="${MT_VM_ROOT:-/Users/Shared/mt-e2e-tart}"
TART="${TART:-$MT_VM_ROOT/tart.app/Contents/MacOS/tart}"
export TART_HOME="${TART_HOME:-$MT_VM_ROOT/home}"
GOLDEN="${MT_VM_GOLDEN:-mt-e2e-golden}"
# Every per-run clone and its staging folder carry one of these prefixes and
# end in the process id of their run, so a sweep can find what a killed run left
# behind and spare a run by hand that is still going (sweep_run_clones).
CI_PREFIX="mt-e2e-run-"
HAND_PREFIX="mt-e2e-hand-"
RUN_PREFIX="$HAND_PREFIX"
[ "${GITHUB_ACTIONS:-}" != true ] || RUN_PREFIX="$CI_PREFIX"
# Modest on purpose: the VM shares the host with the CI runners.
VM_CPU="${MT_VM_CPU:-4}"
VM_MEMORY_MB="${MT_VM_MEMORY_MB:-8192}"
# Apple's macOS licence allows two macOS VMs per Mac; these scripts never
# start a second one.
MAX_RUNNING=1

# Where a `tart run --dir NAME:PATH` share appears inside a macOS guest.
GUEST_SHARES="/Volumes/My Shared Files"

log() { printf '[vm %s] %s\n' "$(date +%H:%M:%S)" "$*"; }

# Runs CMD... every INTERVAL seconds until it succeeds; after TIMEOUT seconds
# logs WHAT it waited for and returns 1. For a state that can be checked; a
# fixed sleep only where there is none.
poll() {
    local timeout="$1" interval="$2" what="$3" start=$SECONDS
    shift 3
    while :; do
        "$@" && return 0
        [ $((SECONDS - start)) -lt "$timeout" ] || break
        sleep "$interval"
    done
    log "timed out after ${timeout}s waiting for $what"
    return 1
}

# Waits while a GitHub Actions job runs on this host, so a test VM never
# competes with CI for CPU, memory or the audio stack. MT_VM_IGNORE_CI=1 skips
# the wait (for a host without runners, or for a job that IS the CI job).
wait_for_idle_ci() {
    [ "${MT_VM_IGNORE_CI:-0}" = 1 ] && return 0
    local waited=0
    while pgrep -f Runner.Worker >/dev/null; do
        [ $waited = 0 ] && log "a CI job is running on this host; waiting"
        sleep 30
        waited=$((waited + 30))
    done
    [ $waited = 0 ] || log "CI idle after ${waited}s"
}

running_vms() { "$TART" list --format json | python3 -c 'import json,sys; print(sum(1 for v in json.load(sys.stdin) if v.get("Running")))'; }

refuse_if_vm_running() {
    local n
    n="$(running_vms)"
    if [ "$n" -ge "$MAX_RUNNING" ]; then
        log "refusing: $n VM(s) already running (limit $MAX_RUNNING)"
        "$TART" list
        exit 1
    fi
}

# Starts VM $1 headless in the background, extra `tart run` options after it.
# Sets VM_PID and VM_LOG.
start_vm() {
    local name="$1"; shift
    VM_LOG="${TMPDIR:-/tmp}/tart-run-$name.log"
    "$TART" run "$name" --no-graphics --no-audio --no-clipboard "$@" >"$VM_LOG" 2>&1 &
    VM_PID=$!
    log "started $name (tart pid $VM_PID, log $VM_LOG)"
}

# Waits until the guest agent answers in VM $1.
wait_for_guest() {
    local name="$1" timeout=300 start=$SECONDS
    while [ $((SECONDS - start)) -lt "$timeout" ]; do
        if "$TART" exec "$name" /usr/bin/true >/dev/null 2>&1; then
            log "guest agent up after $((SECONDS - start))s"
            return 0
        fi
        kill -0 "$VM_PID" 2>/dev/null || { log "tart run exited"; cat "$VM_LOG"; return 1; }
        sleep 1
    done
    log "guest agent did not answer within ${timeout}s"
    return 1
}

gexec() { local name="$1"; shift; "$TART" exec "$name" "$@"; }

# Stops VM $1 and waits for its `tart run` to exit. A second argument is the
# shutdown timeout in seconds: 0 cuts the power, for a clone that is deleted
# next anyway.
stop_vm() {
    local name="$1" timeout="${2:-60}"
    "$TART" stop "$name" --timeout "$timeout" >/dev/null 2>&1 || true
    if [ -n "${VM_PID:-}" ]; then wait "$VM_PID" 2>/dev/null || true; fi
}

# The designated requirement of a signed bundle, read on the host. An ad hoc
# signature has only the implicit one, which codesign prints commented out
# ("# designated => cdhash H\"...\"").
designated_requirement() {
    { codesign -d -r- "$1" 2>/dev/null || true; } | sed -n 's/^\(# \)\{0,1\}designated => //p'
}

# The bundle identifier of an app bundle.
bundle_id() {
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist"
}

# Whether run $1 was started by hand and its script is still running: its VM is
# in use, or its staging folder waits for CI to finish.
hand_run_is_alive() {
    case "$1" in "$HAND_PREFIX"*) ;; *) return 1 ;; esac
    ps -p "${1##*-}" -o command= 2>/dev/null | grep -q run-gui-e2e
}

# Stops and deletes every per-run clone and its staging folder, except those of
# a run by hand that is still going. For a job's cleanup: a step timeout kills
# run-gui-e2e.sh before its EXIT trap runs.
sweep_run_clones() {
    local vm dir
    for vm in $("$TART" list --format json | python3 -c 'import json,sys; print("\n".join(v["Name"] for v in json.load(sys.stdin)))' | grep -E "^($CI_PREFIX|$HAND_PREFIX)" || true); do
        if hand_run_is_alive "$vm"; then log "left $vm alone, its run is still going"; continue; fi
        stop_vm "$vm" 0
        "$TART" delete "$vm" && log "deleted leftover $vm"
    done
    for dir in "${MT_VM_ROOT:?}/runs/$CI_PREFIX"* "$MT_VM_ROOT/runs/$HAND_PREFIX"*; do
        vm="${dir##*/}"
        hand_run_is_alive "${vm%.*}" || rm -rf "$dir"
    done
}
