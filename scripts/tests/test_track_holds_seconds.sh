#!/bin/bash
# Regression test for track_holds_seconds in scripts/lib/e2e-helpers.sh, by
# which the crash-recovery lane knows that both tracks hold enough audio before
# it kills the app.
#
# No EXIT trap: without one an abort of this file exits non-zero, so it needs
# no completion sentinel.
# shellcheck disable=SC2016  # the patterns hold $ literally
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/e2e-helpers.sh
source "$ROOT/scripts/lib/e2e-helpers.sh"
TMP="$(mktemp -d)"
FAILED=0

# holds NAME yes|no FILE BYTES: whether a FILE of BYTES holds 2 s.
holds() {
    local got=no
    head -c "$4" /dev/zero >"$TMP/$3"
    if track_holds_seconds "$TMP/$3" 2; then got=yes; fi
    if [ "$got" = "$2" ]; then echo "$1 ... PASS"; else echo "$1 ... FAIL: $got"; FAILED=1; fi
}
holds "a fresh microphone file holds nothing" no a_mic.wav 4096
holds "a sample short of 2 s is not enough" no a_mic.wav 68094
holds "2 s of 16-bit audio after the header are" yes a_mic.wav 68096
holds "the app track is 32-bit, so the same bytes are not" no a_app16k_raw.tmp 68096
holds "2 s of it are" yes a_app16k_raw.tmp 128000
if track_holds_seconds "$TMP/gone_mic.wav" 2; then echo "a missing file holds nothing ... FAIL"; FAILED=1
else echo "a missing file holds nothing ... PASS"; fi

says() { if grep -qE -- "$2" "$ROOT/$3"; then echo "$1 ... PASS"; else echo "$1 ... FAIL: not in $3"; FAILED=1; fi; }
# The byte rates are the app's.
says "the app still captures at 16 kHz" '^public let speechSampleRate: Double = 16000$' tools/audiotap/Sources/Helpers.swift
says "the microphone file is still 16-bit" 'AVLinearPCMBitDepthKey: 16,' tools/audiotap/Sources/MicCaptureHandler+OutputFile.swift
# The lane asks about both tracks, and says which one was short.
says "the meeting outlasts the waits before the kill" '^    _start_simulator "\$label" "\$SIMULATOR_FIXTURE" --loop --duration 180$' scripts/e2e-app.sh
says "the lane waits for the app track" '^    poll_until 20 1 track_holds_seconds "\$orphan_tmp" 3 \\$' scripts/e2e-app.sh
says "the lane waits for the microphone track" '^    poll_until 20 1 track_holds_seconds "\$CRASH_RECORDINGS/\$\{stem\}_mic\.wav" 2 \\$' scripts/e2e-app.sh
says "the lane names the microphone track" 'fail "\$label: the microphone track did not reach 2 s' scripts/e2e-app.sh

rm -rf "$TMP"
exit "$FAILED"
