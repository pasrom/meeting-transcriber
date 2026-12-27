#!/bin/bash
# Regression test for what the soak lane says about the sound of its recording:
# assert_sidecar_track_has_signal (scripts/lib/e2e-helpers.sh) and the routing
# that puts the fixture on the microphone (scripts/lib/loopback-output.sh).
# SwitchAudioSource and mt-cli are stand-ins; no audio device is touched.
#
# No EXIT trap: without one an abort of this file exits non-zero, so it needs
# no completion sentinel.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
export TMP HOME="$TMP/home"
mkdir -p "$TMP/bin" "$HOME"
FAILED=0

# The devices are two files. BROKEN=1 makes setting the output do nothing.
cat >"$TMP/bin/SwitchAudioSource" <<'EOF'
#!/bin/bash
case "$*" in
    "-a -t output") printf 'Speakers\nBlackHole 2ch\n' ;;
    "-c -t output") cat "$TMP/output" ;;
    "-c -t input") cat "$TMP/input" ;;
    "-t output -s "*) [ -n "${BROKEN:-}" ] || printf '%s' "$4" >"$TMP/output" ;;
    *) exit 1 ;;
esac
EOF
# A track is a file holding its active seconds.
cat >"$TMP/bin/mt-cli" <<'EOF'
#!/bin/bash
[ "$1" = wav-verdict ] && [ "$(<"$2")" -ge "${4#--min-active-seconds=}" ]
EOF
chmod +x "$TMP/bin/"*
PATH="$TMP/bin:$PATH"
MTCLI="$TMP/bin/mt-cli"

# shellcheck source=../lib/e2e-helpers.sh
source "$ROOT/scripts/lib/e2e-helpers.sh"
# shellcheck source=../lib/loopback-output.sh
source "$ROOT/scripts/lib/loopback-output.sh"
log() { :; }
fail() { echo "$*"; exit 1; }

# expect NAME ok|TEXT COMMAND...: it passes, or it fails saying TEXT.
expect() {
    local name="$1" want="$2" out rc=0; shift 2
    out="$("$@" 2>&1)" || rc=$?
    if [ "$want" = ok ]; then
        if [ "$rc" -eq 0 ]; then echo "$name ... PASS"; else echo "$name ... FAIL: $out"; FAILED=1; fi
    elif [ "$rc" -ne 0 ] && grep -qF -- "$want" <<<"$out"; then echo "$name ... PASS"
    else echo "$name ... FAIL: exit $rc, no '$want' in: $out"; FAILED=1; fi
}
same() { if [ "$2" = "$3" ]; then echo "$1 ... PASS"; else echo "$1 ... FAIL: '$2', expected '$3'"; FAILED=1; fi; }

# --- the tracks ----------------------------------------------------------------
echo '{"files": {"app": "a_app.wav", "mic": "a_mic.wav"}}' >"$TMP/a_meta.json"
echo 2800 >"$TMP/a_app.wav"; echo 1200 >"$TMP/a_mic.wav"
track() { assert_sidecar_track_has_signal soak "$1" "$2" 2418 ""; }
expect "a track with sound throughout passes" ok track "$TMP/a_meta.json" app
expect "a track that went silent halfway fails" "is silent/too quiet" track "$TMP/a_meta.json" mic
echo '{"files": {"app": null, "mic": "gone_mic.wav"}}' >"$TMP/b_meta.json"
expect "a recording without the track fails" "no app track" track "$TMP/b_meta.json" app
expect "a missing file fails" "not found" track "$TMP/b_meta.json" mic

# --- which recordings are the run's --------------------------------------------
# By the recording's own start: an older one whose sidecar was written again
# during the run has a fresh file date too.
mkdir "$TMP/rec"; touch -t 203001011200.00 "$TMP/start"
sidecar() { printf '%s' "$2" >"$TMP/rec/$1_meta.json"; touch -t 203001011300.00 "$TMP/rec/$1_meta.json"; }
at() { jq -cn --argjson t "$(($(date -r "$TMP/start" +%s) + $1))" '{startedAt: ($t | todateiso8601)}'; }
found() { recordings_started_since "$TMP/rec" "$TMP/start" | sed 's|.*/||' | sort | tr '\n' ' '; }
sidecar older "$(at -1)"; sidecar broken '{'; sidecar undated '{}'
same "a recording from before the run is not the run's" "$(found)" ""
sidecar one "$(at 0)"
same "one started with the run is" "$(found)" "one_meta.json "
sidecar two "$(at 1800)"
same "a second piece is found too" "$(found)" "one_meta.json two_meta.json "
# In summer too: jq 1.6 on macOS reads the time an hour late where the zone of
# the host has daylight saving.
mkdir "$TMP/july"; TZ=UTC touch -t 202607011200.00 "$TMP/july-start"
july() { printf '{"startedAt": "%s"}' "$2" >"$TMP/july/$1_meta.json"; TZ=UTC touch -t 202607011300.00 "$TMP/july/$1_meta.json"; }
july older 2026-07-01T11:59:59Z; july own 2026-07-01T12:00:00Z
same "in summer only the run's own is found" \
    "$(TZ=Europe/Vienna recordings_started_since "$TMP/july" "$TMP/july-start" | sed 's|.*/||')" own_meta.json

# --- the routing ---------------------------------------------------------------
printf Speakers >"$TMP/output"; printf 'BlackHole 2ch' >"$TMP/input"
expect "a host with the loopback as input is ready" ok loopback_output_preflight "The soak"
printf 'USB Microphone' >"$TMP/input"
expect "a host with a real microphone is refused" "needs the default INPUT to be" loopback_output_preflight "The soak"

loopback_output_switch
same "the switch points the output at the loopback" "$(<"$TMP/output")" "BlackHole 2ch"
expect "a second switch is refused" "already BlackHole 2ch" loopback_output_switch
expect "a run whose owner lives is left alone" "currently holds" loopback_output_self_heal
BROKEN=1 loopback_output_restore
same "a restore that did not take keeps its record" "$(<"$LOOPBACK_OUTPUT_MARKER")" "$$ Speakers"
loopback_output_restore
same "the restore brings the output back" "$(<"$TMP/output")" Speakers
if [ -e "$LOOPBACK_OUTPUT_MARKER" ]; then echo "and drops the record ... FAIL"; FAILED=1; else echo "and drops the record ... PASS"; fi

# A dead run's record: the process is gone, the output still on the loopback.
bash -c 'exit 0' & dead=$!; wait "$dead"
printf 'BlackHole 2ch' >"$TMP/output"; printf '%s Speakers' "$dead" >"$LOOPBACK_OUTPUT_MARKER"
loopback_output_self_heal
same "a dead run's routing is healed" "$(<"$TMP/output")" Speakers

# --- the soak uses both ----------------------------------------------------------
soak="$ROOT/scripts/e2e-soak.sh"
uses() { if grep -qE -- "$2" "$soak"; then echo "$1 ... PASS"; else echo "$1 ... FAIL: not in $soak"; FAILED=1; fi; }
uses "the soak asks about the app track" '^assert_sidecar_track_has_signal .* app "\$MIN_ACTIVE_S"'
uses "the soak asks about the microphone track" '^assert_sidecar_track_has_signal .* mic "\$MIN_ACTIVE_S"'
uses "the soak heals a dead run's routing first" '^loopback_output_self_heal$'
uses "the soak checks the host before it changes anything" '^loopback_output_preflight "The soak"$'
uses "the soak waits for a recording of its own" '^    \[ -n "\$\(recordings_started_since "\$REC_DIR" "\$RUN_START_MARKER"\)" \]'
uses "the soak counts only its own recordings" '^SIDECAR="\$\(recordings_started_since "\$REC_DIR" "\$RUN_START_MARKER"\)"'
uses "the soak takes one recording only" '^\[ "\$\(wc -l <<<"\$SIDECAR"\)" -eq 1 \]'
uses "the soak switches the output" '^loopback_output_switch$'
uses "the soak gives the output back on exit" '^    loopback_output_restore$'
uses "the soak plays the fixture aloud" '^"\$SIMULATOR_BIN" "\$SIMULATOR_FIXTURE" --loop --duration '

rm -rf "$TMP"
exit "$FAILED"
