# Bluetooth headset lane (`e2e-bt-headset.yml`, `scripts/e2e-bt-headset.sh`)

- The rig as a map, what runs where and over which link: `docs/architecture/e2e-bt-headset.md`.
- The only lane that records a real Bluetooth microphone. The headset is an
  ESP32 DevKitC running the mt-test-mic firmware
  (github.com/pasrom/mt-test-mic, Apache-2.0), which a Mac sees as the
  hands-free headset "MT Test Mic" (HFP, mSBC at 16 kHz). It sends a 1 kHz tone
  or a clip stored in its flash, and its serial console changes the tone,
  silences it (`gap <ms>`), plays the clip and resets the board over RTS. The
  lane downloads the board's scripts of the mt-test-mic release pinned in
  `scripts/lib/bt-headset.sh` (tag `v0.2.0`, commit e66ae47c4e45) by the
  commit's archive, since a tag can be moved, into a temporary folder;
  nothing of them is vendored here. For local runs only, `E2E_BT_RIG_DIR`
  points the lane at an offline copy of the release's scripts instead; a
  board running any other build is refused by the `ver=`/`fw=` check all
  the same.
- Scenarios (`--scenario`, default all), each asserting what reached the app:
  `clip` records the board playing `two_speakers_de.wav` through
  `POST /v1/record` and compares the job's transcript with the app's own
  transcript of the same fixture file (`POST /v1/transcribe`), so the word
  error rate measures what the Bluetooth path loses, not what the engine gets
  wrong anyway (`scripts/lib/transcript_wer.py`, normalised like the quality
  suite's `WERCalculator`); `reset` resets the board in the middle of a
  record-only recording and requires the tone back in the microphone track
  within a bound and to the end, the recording still running, no "Capture
  Channel Lost" notice and, after the stop, `/state`
  `channelHealth.micGiveUpCount` 0 (a missing count fails). Not `GET /log`:
  on the runner the app cannot read its own log as a non-admin user and
  that route answers 503; `gap`
  sends
  `gap 3000 at <frame>` right after `play clip`, so that the board itself
  replaces the clip from that frame on with 3 s of silence and goes on with
  the same frame, and requires the board to show `sched_gap=done@<frame>` by
  the clip's end and the track to be the fixture with 3 s of silence
  inserted at the frame's time, the speech after it the fixture's own
  (`scripts/lib/clip_gap.py`, which aligns level envelopes of the track
  before and after the gap with the fixture). The frame is the middle of the
  fixture's longest stretch of speech away from its own pauses
  (`clip_gap.py targets`, 15.35 s to 17.64 s: frame 2199). Before the board
  could do that, the lane sent a plain `gap` from the host, and estimating
  where it took hold from the clip's count missed the stop by 0.4 to 0.67 s
  in four board runs. A stop is judged only where it can be
  measured, kept as a check: near one of the fixture's own pauses the track
  goes quiet where the pause begins, wherever in or just after it the clip
  stopped, so with a pause within the tolerance plus one 0.05 s window of
  the position, `clip_gap.py` reports it as unmeasurable (exit 3), and the
  scenario fails. A judged stop is off by at most the tolerance plus one
  window on the window grid; where the link's start falls within a window
  adds up to about one window more. The track must last as long as its
  recording, and a pass needs `clip_gap.py`'s numeric readings, not only its
  status; `a2dp` (the switch from A2DP playback to the hands-free profile)
  needs an A2DP sink on the board, which no release image has. It takes a
  local build (`-DEXTRA_CONF_FILE=a2dp.conf`), which reports `ver=0.2.0`
  only when built from a clean checkout of tag `v0.2.0` with its tags
  fetched, and `ver=dev`, which the lane refuses, otherwise. Without an
  `a2dp` field in the status the scenario is skipped in a run of all
  scenarios and named in the last line (`PASS (clip gap reset; skipped:
  a2dp)`); asked for with `--scenario a2dp`, the run fails in the preflight,
  before pairing. A list that holds `all` counts as all
  (`bt_scenario_plan`), and a run in which nothing ran fails.
- Where the reset lands is judged inside the track
  (`scripts/lib/tone_track.py`): the lane switches the tone to 440 Hz as a
  marker, times the reset against that command, and reads both from the track,
  because the link opens the track late by a varying amount. The clip
  scenarios send `play clip` before the recording starts; the board holds it
  until the audio link is up, so the clip starts with the link. Both, and the
  gap at a frame, need firmware built from the pinned release. The
  preflight logs the board's `ver=` (the release tag its firmware was built
  from, `dev` for any other build) and `fw=` (the commit, the last status
  field), and refuses the board unless they read `ver=0.2.0
  fw=e66ae47c4e45` (`bt_firmware_mismatch`): one message names what it
  reports, what is pinned, why (missing, `dev`, `unknown`, `-dirty`, another
  release or commit) and the flash command. The two fields identify the tag,
  the commit and a clean tree, not the image or its configuration: the
  release's CVSD-only image, or a local build of the tag, reports the same,
  and a board without clip support is caught by the clip check instead,
  which names the mSBC image `mt-test-mic-v0.2.0.bin`.
- The serial line sometimes replays old output, one line dozens of times, and
  the board's console script takes the first `cmd: ` line it reads as the
  answer. `bt_cmd` therefore accepts only an answer that names the command it
  sent, reads a repeated line once and sends again otherwise
  (`scripts/tests/test_bt_headset_helpers.sh`). Sending again is wrong for
  `play clip` once the clip plays, and the console script resends an
  unanswered line by itself as well: `bt_cmd --once` sends such a line once
  at both levels. `gap <ms> at <frame>` goes out once too: a second arrival
  would be refused while the first is armed, and after a lost answer the
  board's status (`sched_gap=armed@<frame>`, in an answer carrying the
  script's request tag) tells whether it arrived; anything else fails.
- Every status read is logged as numbers (`status-polls.txt` in the
  evidence: scenario, host time, `tx`, `sent`, `played`, `sco_seen`,
  `sco_link`, `sched_gap`, `fail_link`; `sco_link` is the last audio link
  the board saw at that read, and on a 3.75 ms mSBC link `tx` counts half
  packets) and watched (`bt_status_seen`). A `voice_fail` other than `none`
  or `never` means the board could not take an audio link, as when the Mac
  opened an mSBC link whose interval does not carry a whole fraction of a
  60-byte packet or whose MTU cannot hold that part, or a link above 10 ms.
  Where the scenario fails depends on when: refused at the recording's
  start, no mSBC link comes up and it fails in `await_link`, whose message
  names only `sco=`; refused after an mSBC link dropped mid-clip, with no
  link after it, the clip stops advancing and clip and gap fail with "the
  clip has not ended", printing the whole status; when an mSBC link carries
  the recording after a refused one, and in a2dp after any refusal
  mid-recording, the link check at the end (`bt_link_problem`) fails it
  with the `voice_fail` and its `fail_link=<sco|esco>/<interval us>/<MTU>`
  (each scenario starts its own watch, so one scenario's failure is not
  reported as the next one's; a recording without a started watch fails
  too). The pinned firmware takes both links the Mac opens, 7.5 ms and
  3.75 ms eSCO, the latter for mSBC in two halves per packet; v0.1.0
  refused 3.75 ms mSBC links (`fail_link=esco/3750/255`), which is what
  earlier runs with an empty track came from
  (`docs/architecture/e2e-bt-headset.md`). `voice_fail` stays until the
  board restarts, so one seen before the run fails the preflight with a
  hint to reset the board.
  More than one new audio link during a recording (`sco_seen`) fails it as a
  second audio link mid-clip: the board's packet count restarts with a link,
  the clip's does not, and the track misses what fell between.
- A damaged track, cause unknown: in about 4 of 14 runs on d36ae89 the whole
  gap track came back 8 to 15 dB low with both halves 13 to 17 dB off the
  fixture, while the board's counters were clean. Such a run fails like any
  other; it is never retried, because dropouts or level pumping inside the
  app (the microphone stalls this lane exists to catch) look the same in the
  track's numbers as a damaged uplink. The failure is only labelled: with
  that whole-track pattern (`bt_gap_damaged`: level at least 6 dB low, both
  halves beyond the mismatch limit and spread around their own level by more
  than 8 dB, `clip_gap.py`'s spread line; a track only quieter has a spread
  near 0 and gets no label) it reads `[gap] FAIL (whole track damaged, board
  counters clean; cause unproven, uplink or app)` or names the counter that
  was not clean (`tx_err`, `nobuf` or `underruns` above 0 or missing at the
  clip's end; the firmware zeroes `tx_err` for each new link). The 8 dB is
  not validated on a real damaged track in either direction, none having
  been kept. The gap's level offset, mismatch and spread are logged on every
  run. The clip scenario has no such label: it reads the job's transcript,
  keeps no track, and has no alignment of a whole track without a gap to
  measure against.
- Settings go in as launch arguments: no watching, the headset's input pinned
  as the microphone (`micDeviceUID`), no diarization, no protocol, record-only
  for `reset` and `gap`.
- **The app runs in a home of its own**, a temporary folder handed to it as
  `CFFIXED_USER_HOME`, as `--mic-stall` and `--upgrade` do in `e2e-app.sh`:
  its data folder (token, queue snapshot, staging), its output folder and so
  every recording and transcript it makes are in there, and the recordings
  folders and queue snapshot it shares with the user's own Meeting
  Transcriber are out of reach. The lane asserts that the transcripts and
  tracks it reads lie inside that home (resolved, so `..` and symlinks cannot
  take them out) and that the output folder is the home's own.
  **Preferences are not isolated** (cfprefsd ignores `CFFIXED_USER_HOME`), so
  every setting the results depend on goes in as a launch argument: Parakeet
  in German (what the thresholds were measured with), VAD, vocabulary and
  terminology rules off (the rules file path and its bookmark emptied too,
  since a selected file wins over the text; and since a stale bookmark is
  re-selected at launch and its path written back into the host's
  preferences, the lane refuses to start while the dev app's preferences
  hold one), no mute at start, compression, retention,
  storage limit and echo handling off. `launch_dev_app` reads back the ones
  `/state` shows; the mute at start, retention, storage limit, echo handling
  and terminology rules are passed unproven, since `/state` does not show
  them. The mute at start applies to app recordings only, not to the
  microphone-only ones the lane makes, so it is pinned but has nothing to
  check against. A custom Output Folder
  in the dev app's preferences is refused before the launch (read with
  `read_dev_default_effective`, which knows the container redirect), and
  again after it, an unresolvable one included. **Nothing is downloaded:**
  the home links in the host's FluidAudio cache, and the lane refuses to
  start unless Parakeet's model is complete in it, checked as FluidAudio
  0.18.5 checks a cache before it skips the download: the four compiled
  models of v3, each with `coremldata.bin`, no `*.partial` file inside it,
  and a program that loads (a `model.mil` ending in its closing brace whose
  `@model_path/` weight files are there and not empty; or else a non-empty
  `model.espresso.net`; or else sub-bundles, analytics aside, each passing
  the same), and the vocabulary. The remote sizes FluidAudio compares only
  after a failed load are not checked. This keeps a download through the
  link from landing in the host's real cache. The microphone
  grant is per bundle and holds. Checked without the board: the pinned
  microphone reads back, the microphone reads healthy, and the fixture
  transcribes in about 15 s with Parakeet into the home. A home a killed run
  or a surviving app left behind is removed by a later run, without any list:
  every lane home in this `$TMPDIR` (trailing slashes dropped) older than 6
  hours, unless a `.e2e-keep` marker inside says it was kept on purpose, and
  nothing while a dev app runs, asked right before. A lane home is a folder
  named exactly as the lane makes one (the stem, a dot, 12 letters or
  digits), never reached through a symlink, holding the lane's own marker
  file from when it was made, so a folder of someone else's that fits the
  name is left alone. A home with a modification time in the future is
  set to now and ages from there.
  The age stands in for "no run uses it": a run takes minutes. The price is
  that a killed run's home stays for those hours, and a run that took longer
  would lose its home under it.
- Its exit trap puts back what the lane changed, not the whole host as it was,
  what needs no board first: the recording stopped, the dev app quit, the
  home removed (`--keep-recordings` or `--keep-app` keep it and print where;
  so does an app that could not be stopped), the default input and output put
  back if the pairing moved them (not when they were the headset itself, in
  either address form, as in a run started paired); then, only if the board
  answers one of two status reads, with every command sent once at both
  levels (`BT_CMD_ONCE`) and the console commands stopping at the first one
  not answered, its console back to the plain tone and the board unpaired on
  both sides (`forget` on the board first, then the Mac's pairing; removing
  only the Mac's leaves a board that keeps paging and a connection dialog on
  screen), and the default devices put back once more in case the board
  reconnected. The trap's comment adds up its worst case, about 85 s,
  against the reaper's 90 s grace. A paired headset would otherwise reconnect by itself and become an
  audio device every other lane could pick up. `--keep-paired` skips the
  unpairing for repeated local runs. An address in `E2E_BT_ADDR` whose
  pairing carries another name than the rig's is refused before anything is
  paired or unpaired. The lane still refuses to start while any other
  Meeting Transcriber runs (installed: always; dev: unless
  `--quit-running-app`, which CI passes): the microphone, the pairing and the
  RPC port are shared.
- The uploaded evidence (`E2E_BT_ARTIFACT_DIR`) is numbers and an allowlist:
  the track readings, the word error rate, and the app's redacted state (its
  channel health, the microphone give-up count among it, and the titles and
  times of its notices), in `reset` both from before the stop and from the
  read after it that the verdicts are taken from. No
  audio, no transcript, no log text, no device names or ids; the tracks stay
  in the app's home until the exit removes it. On CI the lane's own log masks
  every Bluetooth address (the board's, and the Mac's in a status line's
  `peer=`) and the device uids built on them.
- Triggered by `workflow_dispatch` and the `run-e2e-bt` label (same-repo PRs,
  `labeled` only); no schedule, not a required check. Runs only on a runner
  with the `bt-headset` label; hosted runners and VMs have no Bluetooth. Put
  that label on the runner that carries `audio`: the two runners on the mini
  share one OS user, so a second runner would deploy over the same dev bundle
  and bind the same RPC port as `e2e-app.yml` at the same time.
- By hand: `./scripts/run_app.sh --build-only`, then
  `bash scripts/e2e-bt-headset.sh --no-build --app app/MeetingTranscriber/.build/MeetingTranscriber-Dev.app`.
  `--measure` prints the measured values without judging the thresholds of
  the clip, gap and reset scenarios; the track length and the a2dp
  scenario's tone are still judged.
- Measured on one MacBook with the board on af10843 firmware, an earlier
  mt-test-mic commit that is not an ancestor of the pin. On the runner, on
  firmware at 08607cad6f5f, the commit before the release (one full run),
  `clip` gave WER 0.000
  and `gap` 3.00 s inserted, level -0.4 dB, halves 3.7/3.5 dB off. On the
  MacBook: `clip` WER
  0.000 in 9 of 9 runs, the same as an mSBC encode and decode of the fixture
  without the radio link; `gap` 3.00 s inserted, the clip stopped within
  0.05 s of where the board's frame count put it, the level within 0.6 dB of
  the fixture's and every 0.5 s window within 8.3 dB of what the board sent,
  7 of 7. `scripts/lib/clip_gap.py` fails a track with 2 s silenced after the
  gap or later, one 6 dB quieter, and one without its last 5 s (unit tests).
  The thresholds and the reasoning for each margin are at the top of the
  script.
- **`reset` runs last** and checks that the app returns to the headset
  after a hard reset of the board in the middle of a recording. On the
  runner the track went 8.65 to 9.40 s without the tone in the 5 runs
  whose track was read, under the 30 s of `E2E_BT_RESET_MAX_GAP_S`, and the
  app's level showed the tone again 9.59 to 11.64 s after the reset in 6.
  On a MacBook
  the app stayed on the built-in microphone after the reset instead, in 7 of
  7 runs: the board was back within seconds (`slc=up`), the Mac never
  reopened its audio link (`sco=down` for the rest of the recording), and
  the app wrote no microphone log line after the reset (no device change,
  no restart, no give-up). The microphone track then ran 2.2 to 2.6 times
  longer than the recording (208.9 s for 80 s), as if the built-in
  microphone's samples were written at the headset's 16 kHz. The runner has
  no built-in microphone, only BlackHole, so that case is not covered there.
  That is the difference between the two hosts; whether it is the cause is
  not established. On such a host the track length check
  (`assert_track_length`, all record-only scenarios) catches the longer
  track on its own. The level the app reports is no proof of return: room
  noise on the fallback microphone reached the tone's level once, so the
  lane also requires the board's audio link open again. A tone that does not
  come back fails the scenario, with the board's status saying whether the
  board or the app did not return.
- One-time setup on the Mac mini (the lane builds and flashes nothing):
  1. Plug the board straight into the Mac, no hub. Its serial port appears as
     `/dev/cu.usbserial-*`; with more than one, set `E2E_BT_PORT` in the
     runner's `.env`.
     Place the board under the Mac: on this runner, an M4 Pro Mac mini, the
     Wi-Fi and Bluetooth antenna sits in the bottom plate. The mini stands
     raised and the board lies a few cm below the bottom plate, nothing metal
     in between, fixed in place. There the link reads -65 to -69 dBm and the
     gap runs come back undamaged; beside the mini it reads -80 to -84 dBm and
     4 of 4 gap runs came back damaged; about 1 m away pairing fails with a
     Page Timeout. The link's RSSI is in the HFP summary of the Mac's log
     (bluetoothd "summary type HFP"), which only an admin can read.
  2. `brew install blueutil ffmpeg`, and a Python with pyserial in a venv
     (`python3 -m venv <dir> && <dir>/bin/pip install pyserial`), named by
     `E2E_BT_PYTHON` in the runner's `.env`. The board's scripts run Python
     isolated (`-I`), which ignores a `pip install --user`.
  3. Grant **Bluetooth** to the process the runner starts the job with
     (System Settings, Privacy & Security, Bluetooth), the agent's node as for
     the grants in [runner setup](runner-setup.md), step 6: blueutil fails without it. Check with
     `blueutil --power` from a job.
  4. Flash the pinned release from a checkout of mt-test-mic:
     `scripts/flash-release.sh --full v0.2.0 <port>` on a new board (it erases
     the whole flash, the bond included), `scripts/flash-release.sh v0.2.0
     <port>` later (the clip and the bond stay). The release ships no clip;
     step 5 writes it. `status` then shows `ver=0.2.0 fw=e66ae47c4e45`.
  5. Store the clip: `MIC_PORT=... MIC_ADDR=... scripts/clip.sh
     app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav` from a checkout
     of mt-test-mic. The lane requires the sha its `status` shows to be the one
     pinned in `scripts/e2e-bt-headset.sh`; another ffmpeg can encode the
     fixture differently, and `E2E_BT_CLIP_SHA` then takes the sha clip.sh
     printed.
  6. Pair once with its `scripts/pair.sh` and note the address blueutil prints
     as `E2E_BT_ADDR` in the runner's `.env`: after the lane has unpaired the
     board, the address cannot be looked up by name any more.
  7. Add the `bt-headset` label to the `audio` runner.
