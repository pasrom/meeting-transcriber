#!/bin/bash
# Runs the GUI e2e scenario against the dev app inside a throwaway clone of the
# golden image (golden-build.sh), on the Mac that hosts the VMs. Host side; no
# sudo, no admin. Clone, boot, install, allow notifications, launch, drive,
# collect, delete: nothing the run does survives it, and the host's own TCC,
# audio devices and dev app are never touched.
#
# Usage: run-gui-e2e.sh --app PATH_TO_BUNDLE --repo PATH_TO_CHECKOUT
#                       [--out DIR] [--keep]
#                       [--lane gui|live|permissions|device-change|crash-recovery|
#                               settings-persist|import-formats|watch-switches|
#                               menu-icon|naming-return|firefox|ask-first|
#                               first-start]
#                       [--deny SERVICE[,SERVICE...]]
#                       [--firefox-dmg PATH]
#                       [--models-out DIR] [-- LANE_ARGS...]
#   --app    the dev app to test; it must satisfy the requirement the golden
#            image was seeded with (any signature by default, the same
#            identity with golden-build.sh --designated), or every TCC row is
#            ignored and the permission check reports it
#   --repo   a checkout with scripts/ and the test fixtures; copied into the VM
#   --out    where the run's evidence goes (default ./vm-e2e-out)
#   --keep   leave the clone stopped instead of deleting it (for debugging)
#   --lane   gui (default): scripts/e2e-gui-scenario.sh
#            live: scripts/e2e-app.sh --no-build (meeting simulator through
#            BlackHole); needs network in the VM for the speech models
#            unless the golden image was built with --models
#            permissions: scripts/e2e-permission-scenario.sh, which asserts
#            the degraded behaviour its --expect-denied list implies; pair it
#            with the same --deny list (a different one is a counter-test)
#            device-change: scripts/e2e-device-change-scenario.sh, input
#            devices added, switched and removed under a microphone recording
#            crash-recovery: scripts/e2e-crash-recovery-scenario.sh, a
#            recording ended by a clean quit and by SIGKILL, and the relaunch
#            settings-persist: scripts/e2e-settings-persist-scenario.sh,
#            settings changed in the Settings window, read back after a quit
#            from the menu and a relaunch
#            Every scenario lane gets the app's guest path as APP_PATH;
#            these three and ask-first use it to relaunch the app.
#            import-formats: scripts/e2e-import-formats-scenario.sh, audio
#            and video fixtures made in the guest, each imported through the
#            open panel and driven to its end, and a corrupt file to its error
#            watch-switches: scripts/e2e-watch-switches-scenario.sh, the
#            choice of every app under Apps to Watch, an added one included,
#            and the browser switch, followed on /state
#            ask-first: scripts/e2e-ask-first-scenario.sh, what each of those
#            choices does with a simulated Teams call, the question answered
#            with yes, with no and not at all; about ten minutes
#            menu-icon: scripts/e2e-menu-icon-scenario.sh, the menu bar icon
#            captured with the app's menu closed and open during a recording
#            naming-return: scripts/e2e-naming-return-scenario.sh, plain
#            Return in the speaker naming dialog with and without a click
#            and after a change of the front app, with real events
#            firefox: scripts/e2e-firefox-scenario.sh, a call in a real
#            Firefox on the guest's own input device; needs --firefox-dmg
#            first-start: scripts/e2e-first-start-scenario.sh, a new account
#            and an existing one, and the welcome window's test recording; with
#            --deny audio-capture,screen-capture pass -- --expect-app Silent
#   --firefox-dmg PATH
#            the Mozilla release pinned in firefox-release.sh, as
#            fetch-firefox.sh puts it on this Mac, installed in
#            this clone only; a file with another checksum is refused
#   --deny   start the app with these permissions denied, in this clone only:
#            microphone, screen-capture, audio-capture (TCC rows rewritten with
#            auth_value 0 over the golden image's grants) and notifications
#            (the per-app switch written off instead of on). Written after the
#            app is installed and before it starts, so it never sees a grant
#   --models-out DIR
#            after the lane, copy the app's model caches out of the VM into
#            DIR, as input for golden-build.sh --models
#
# Exit: the scenario's exit code; 1 when the VM or the app did not come up.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$HERE/lib.sh"

APP="" REPO="" OUT="$PWD/vm-e2e-out" KEEP=false LANE=gui MODELS_OUT="" DENY="" FIREFOX_DMG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        --repo) REPO="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --keep) KEEP=true; shift ;;
        --lane) LANE="$2"; shift 2 ;;
        --models-out) MODELS_OUT="$2"; shift 2 ;;
        --deny) DENY="$2"; shift 2 ;;
        --firefox-dmg) FIREFOX_DMG="$2"; shift 2 ;;
        --) shift; break ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -d "$APP" ] && [ -d "$REPO/scripts" ] || { echo "usage: $0 --app BUNDLE --repo CHECKOUT" >&2; exit 2; }
APP_REQ="$(designated_requirement "$APP")"
[ -n "$APP_REQ" ] || { echo "$APP is not signed (an ad hoc signature will do)" >&2; exit 2; }
BUNDLE_ID="$(bundle_id "$APP")"
# What the golden image's grants need by default: the bundle sealed under its
# own identifier. A bundle with only the linker's signature passes the check
# above but carries the executable name as identifier, and no grant matches.
codesign --verify --strict -R="identifier \"$BUNDLE_ID\"" "$APP" 2>/dev/null || {
    echo "$APP is not sealed as $BUNDLE_ID; re-sign the bundle (codesign --force --sign - works)" >&2
    exit 2
}
# The lane's own arguments, quoted for the guest shell that parses them again.
LANE_ARGS=""
[ $# -eq 0 ] || LANE_ARGS="$(printf ' %q' "$@")"
# Every lane but live is a scripts/e2e-<lane>-scenario.sh; permissions keeps
# its plural name for the script e2e-permission-scenario.sh.
SCENARIO=""
case "$LANE" in
    live) ;;
    permissions) SCENARIO=scripts/e2e-permission-scenario.sh ;;
    *) SCENARIO="scripts/e2e-$LANE-scenario.sh" ;;
esac
if [ -n "$SCENARIO" ] && [ ! -f "$REPO/$SCENARIO" ]; then
    lanes=live
    for f in "$REPO"/scripts/e2e-*-scenario.sh; do
        f="${f##*/e2e-}" && f="${f%-scenario.sh}"
        lanes="$lanes, $([ "$f" = permission ] && echo permissions || echo "$f")"
    done
    echo "unknown lane: $LANE ($lanes)" >&2
    exit 2
fi
if [ "$LANE" = firefox ] || [ -n "$FIREFOX_DMG" ]; then
    # shellcheck source-path=SCRIPTDIR source=firefox-release.sh
    source "$HERE/firefox-release.sh"
    [ -f "$FIREFOX_DMG" ] || { echo "the firefox lane needs --firefox-dmg PATH; fetch-firefox.sh gets it" >&2; exit 2; }
fi
# --deny names, mapped to the TCC services they rewrite; notifications is not a
# TCC service and goes through the notification seed instead.
DENY_TCC=() DENY_NOTIFICATIONS=false
for service in ${DENY//,/ }; do
    case "$service" in
        microphone) DENY_TCC+=(Microphone) ;;
        screen-capture) DENY_TCC+=(ScreenCapture) ;;
        audio-capture) DENY_TCC+=(AudioCapture) ;;
        notifications) DENY_NOTIFICATIONS=true ;;
        *) echo "unknown --deny service: $service (microphone, screen-capture, audio-capture, notifications)" >&2; exit 2 ;;
    esac
done
mkdir -p "$OUT"

NAME="$RUN_PREFIX$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "$MT_VM_ROOT/runs"
STAGE="$(mktemp -d "$MT_VM_ROOT/runs/$NAME.XXXX")"
# shellcheck disable=SC2329  # run by the EXIT trap
cleanup() {
    if $KEEP; then stop_vm "$NAME"; else stop_vm "$NAME" 0; fi
    if $KEEP; then log "kept $NAME"; else "$TART" delete "$NAME" >/dev/null 2>&1 || true; log "deleted $NAME"; fi
    rm -rf "$STAGE"
}

trap 'rm -rf "$STAGE"' EXIT

# Only what the run needs goes in: the bundle and the scripts plus fixtures.
ditto "$APP" "$STAGE/MeetingTranscriber-Dev.app"
# This script's own copy, not the one in --repo, which may be an older checkout.
cp "$HERE/guest-seed-notifications.sh" "$HERE/guest-seed-tcc.sh" "$STAGE/"
if [ -n "$FIREFOX_DMG" ]; then
    # The copy is what gets checked, since the copy is what gets installed.
    cp "$HERE/guest-install-firefox.sh" "$STAGE/"
    cp "$FIREFOX_DMG" "$STAGE/Firefox.dmg"
    echo "$FIREFOX_SHA256  $STAGE/Firefox.dmg" | shasum -a 256 -c - >/dev/null 2>&1 \
        || { echo "$FIREFOX_DMG is not Firefox $FIREFOX_VERSION from $FIREFOX_URL (checksum differs)" >&2; exit 2; }
fi
rsync -a --copy-links --exclude .git --exclude .build --exclude node_modules \
    --exclude .claude --exclude docs/plans/.local "$REPO/" "$STAGE/repo/"

wait_for_idle_ci
refuse_if_vm_running
log "cloning $GOLDEN -> $NAME"
"$TART" clone "$GOLDEN" "$NAME"
trap cleanup EXIT
SHARES=(--dir "payload:$STAGE:ro")
if [ -n "$MODELS_OUT" ]; then
    mkdir -p "$MODELS_OUT"
    SHARES+=(--dir "models-out:$(cd "$MODELS_OUT" && pwd)")
fi
start_vm "$NAME" "${SHARES[@]}"
wait_for_guest "$NAME"

G() { gexec "$NAME" "$@"; }
SHARE="$GUEST_SHARES/payload"
# Where the app is installed in the guest (the base image's user is admin).
GUEST_APP=/Users/admin/Applications/MeetingTranscriber-Dev.app
G /bin/bash -c "mkdir -p ~/Applications && rm -rf '$GUEST_APP' ~/repo \
    && ditto '$SHARE/MeetingTranscriber-Dev.app' '$GUEST_APP' \
    && ditto '$SHARE/repo' ~/repo"
G /bin/bash -c "codesign -dv '$GUEST_APP' 2>&1 | grep -E '^(Identifier|Authority|TeamIdentifier)='" | tee "$OUT/app-signature.txt"
# shellcheck disable=SC2016  # expanded by the guest's shell
G /bin/bash -c 'S=/opt/homebrew/bin/SwitchAudioSource; echo "input: $($S -t input -c)"; echo "output: $($S -t output -c)"' \
    | tee "$OUT/audio-devices.txt"

# Notifications are allowed per run rather than in the golden image: usernoted
# drops the entry of an app that is not installed yet (guest-seed-notifications.sh).
NOTIFY_ARGS=()
$DENY_NOTIFICATIONS && NOTIFY_ARGS+=(--deny)
G /bin/bash "$SHARE/guest-seed-notifications.sh" --bundle-id "$BUNDLE_ID" \
    --path "$GUEST_APP" --req "$APP_REQ" ${NOTIFY_ARGS[@]+"${NOTIFY_ARGS[@]}"}
if [ ${#DENY_TCC[@]} -gt 0 ]; then
    # Keyed on the bundle id like the golden image's rows, so these replace
    # them. The requirement is the bundle's own, which it always satisfies:
    # a row whose requirement fails is ignored, and the app would read
    # notDetermined instead of denied.
    log "denying ${DENY_TCC[*]} for $BUNDLE_ID"
    # shellcheck disable=SC2016  # expanded by the guest's shell
    G /bin/bash -c 'sudo bash "$0" --user "$(stat -f %Su /dev/console)" "$@"' "$SHARE/guest-seed-tcc.sh" \
        --client "$BUNDLE_ID" --type bundle --req "$APP_REQ" --auth denied "${DENY_TCC[@]}" \
        | tee "$OUT/tcc-denied.txt"
fi

if [ -n "$FIREFOX_DMG" ]; then
    G /bin/bash "$SHARE/guest-install-firefox.sh" "$SHARE/Firefox.dmg" | tee "$OUT/firefox.txt"
fi

log "launching the dev app with the debug RPC server"
G /usr/bin/open -n "$GUEST_APP" --env MEETINGTRANSCRIBER_DEBUG_RPC=1
# Expanded by the guest's shell, not here.
# shellcheck disable=SC2016
RPC='curl -s -m 10 -H @<(printf "Authorization: Bearer %s" "$(cat ~/Library/Application\ Support/MeetingTranscriber/.rpc-token 2>/dev/null)") http://127.0.0.1:9876'
# shellcheck disable=SC2329  # called through poll
rpc_healthy() { [ "$(G /bin/bash -c "$RPC/healthz" 2>/dev/null)" = ok ]; }
poll 120 0.5 "the app's RPC /healthz" rpc_healthy \
    || { G /bin/bash -c 'pgrep -fl MeetingTranscriber' || true; exit 1; }
log "RPC healthy"
# The permission health check runs shortly after launch; until then every
# field reads "unknown".
# shellcheck disable=SC2329  # called through poll
permissions_checked() {
    G /bin/bash -c "$RPC/state" >"$OUT/state-after-launch.json" || return 1
    python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])).get("permissionHealth", {}).get("microphone", "unknown") == "unknown")' \
        "$OUT/state-after-launch.json" 2>/dev/null
}
poll 30 0.5 "the permission health check" permissions_checked || true
python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); print(json.dumps(s.get("permissionHealth"), indent=2))' \
    "$OUT/state-after-launch.json" | tee "$OUT/permission-health.json" || log "no readable /state after launch"

# pipefail is on, so the pipeline's status is the lane's unless tee fails.
rc=0 lane_start=$SECONDS
case "$LANE" in
    live)
        # e2e-app.sh launches the app itself; the instance started above for
        # the permission check is quit by it (--quit-foreign-app).
        log "running scripts/e2e-app.sh --no-build --quit-foreign-app $LANE_ARGS"
        G /bin/bash -lc "cd ~/repo && bash scripts/e2e-app.sh --no-build --quit-foreign-app $LANE_ARGS" 2>&1 | tee "$OUT/live.log" || rc=$?
        ;;
    *)
        # APP_PATH for the scenarios that quit and relaunch the app; the
        # others ignore it.
        log "running $SCENARIO $LANE_ARGS (APP_PATH=$GUEST_APP)"
        G /bin/bash -lc "cd ~/repo && APP_PATH='$GUEST_APP' bash $SCENARIO $LANE_ARGS" 2>&1 | tee "$OUT/scenario.log" || rc=$?
        ;;
esac
lane_secs=$((SECONDS - lane_start))
G /bin/bash -c "$RPC/state" >"$OUT/state-after-run.json" || true
if [ -n "$MODELS_OUT" ]; then
    log "copying the model caches out to $MODELS_OUT"
    # shellcheck disable=SC2016  # expanded by the guest's shell
    G /bin/bash -c 'A="$HOME/Library/Application Support"; cd "$A" && for d in MeetingTranscriber/huggingface FluidAudio; do
        [ -d "$d" ] && mkdir -p "$0/$(dirname "$d")" && rsync -a --delete "$d/" "$0/$d/"; done
        du -sh "$0"/*' "$GUEST_SHARES/models-out"
fi
if [ "$LANE" = menu-icon ] || [ "$LANE" = ask-first ]; then
    # What the scenario left for a person to look at: screenshots, or the
    # app's state, log and files after a failed check.
    mkdir -p "$OUT/evidence"
    G /bin/bash -c 'tar -C /tmp/mt-e2e-evidence -cf - . | base64' 2>/dev/null \
        | base64 -d | tar -C "$OUT/evidence" -xf - 2>/dev/null || log "no evidence folder came out of the VM"
fi
G /bin/bash -c 'screencapture -x /tmp/vm-screen.png && base64 -i /tmp/vm-screen.png' 2>/dev/null \
    | base64 -d >"$OUT/screen-after-run.png" 2>/dev/null || true
log "lane $LANE exit $rc after ${lane_secs}s; evidence in $OUT"
exit "$rc"
