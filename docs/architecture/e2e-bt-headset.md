# Bluetooth headset E2E rig

The `e2e-bt-headset` lane records a real Bluetooth hands-free headset with the dev app. The headset is an ESP32-DevKitC running the [mt-test-mic](https://github.com/pasrom/mt-test-mic) firmware. The Mac sees it as "MT Test Mic", a hands-free (HFP) device whose microphone runs mSBC at 16 kHz. It sends a 1 kHz tone or a clip stored in its flash. The lane drives the board over its USB serial console and the app over its local RPC server (the debug endpoints and the `/v1` API), then judges the recorded microphone track or its transcript.

![The Bluetooth headset E2E rig](e2e-bt-headset.svg)

This page is the map: what runs where and over which link. The rules of each scenario, the thresholds and the one-time setup are in the [`e2e-architecture` skill](../../.claude/skills/e2e-architecture/SKILL.md).

```mermaid
flowchart LR
  TRIG["GitHub Actions<br/>run-e2e-bt label or manual dispatch"]

  subgraph MAC["Mac mini: self-hosted runner with the bt-headset label"]
    DRV["scripts/e2e-bt-headset.sh<br/>drives both sides and judges"]
    APP["MeetingTranscriber-Dev.app<br/>microphone pinned to MT Test Mic<br/>RPC server on 127.0.0.1:9876"]
    BT["macOS Bluetooth<br/>input device MT Test Mic"]
    EVID["Evidence folder<br/>numbers and redacted app state,<br/>no audio, no transcript;<br/>the workflow uploads it"]
  end

  subgraph BOARD["ESP32-DevKitC with the mt-test-mic firmware"]
    CON["Serial console<br/>status, tone, play clip, gap, forget"]
    HF["Hands-free unit<br/>sends a 1 kHz tone or the stored clip"]
  end

  TRIG -- "starts the job" --> DRV
  DRV -- "USB serial: commands and hard reset (mic_serial.py)" --> CON
  CON -. "status line" .-> DRV
  CON -- "sets what is sent" --> HF
  DRV -- "blueutil: pair, connect, unpair" --> BT
  HF == "Bluetooth radio: HFP microphone audio, mSBC 16 kHz, 7.5 ms frames" ==> BT
  BT == "microphone samples" ==> APP
  DRV -- "HTTP: record start and stop, transcribe" --> APP
  APP -. "state, log, transcript, track file" .-> DRV
  DRV -- "writes" --> EVID
```

Thick arrows are the audio under test, solid arrows are commands, dotted arrows are what the driver reads back. Only two links leave the Mac: the USB cable to the board's console and the Bluetooth radio link. Everything else runs on the Mac mini. The picture above is the overview; the Mermaid diagram is the editable source of the links, and a change to the links updates both.

## Who does what

- **`mic_serial.py`** (the board's own script, Python with pyserial) sends console commands and reads the answers. It also hard-resets the board by pulling its reset line over the USB adapter (RTS); that is not a console command.
- **`blueutil`** handles the Mac's side of the pairing. Pairing from scratch goes through the board's `pair.sh`: `forget` on the board first, then unpair, pair and connect on the Mac.
- **The app's RPC server** takes the recording start and stop (`/v1/record`) and the reference transcription (`/v1/transcribe`), and gives back `/state` and `/log`.
- The lane downloads the board's scripts of the mt-test-mic release pinned in `scripts/lib/bt-headset.sh` (tag `v0.1.0`, commit 3f3e8b45f219) by the commit's archive, since a tag can be moved. Nothing of them is vendored, and the lane builds and flashes nothing. The board must run firmware built from that tag: its status ends in `ver=0.1.0 fw=3f3e8b45f219`, which the preflight checks. Those fields identify the tag, the commit and a clean tree, not the image: flash the mSBC image `mt-test-mic-v0.1.0.bin` with mt-test-mic's `scripts/flash-release.sh v0.1.0 <port>`.

## What the rig needs

- The board plugged straight into the Mac, no hub, already flashed and holding the fixture clip.
- The board fixed a few cm below the Mac's Bluetooth antenna, with nothing metal in between. On the runner, an M4 Pro Mac mini, the antenna sits in the bottom plate, so the mini stands raised with the board under it (link -65 to -69 dBm there, against -80 to -84 dBm and damaged tracks beside the mini).
- `blueutil` with the Bluetooth grant for the process that runs the lane, and a Python with pyserial.
- Bluetooth switched on. The lane never switches it.

## Scenarios

They run in this order; `reset` is always last, because it can leave the microphone on another device.

| Scenario | What happens | What the lane checks |
|---|---|---|
| clip | the board plays `two_speakers_de.wav` from flash | word error rate of the recording's transcript against the app's own transcript of the fixture file |
| gap | `gap 3000 at <frame>`: the board replaces the clip with 3 s of silence from that frame, then goes on | the board reports `sched_gap=done@<frame>`; the track is the fixture with 3 s inserted there (`scripts/lib/clip_gap.py`) |
| a2dp | the Mac plays to the board over A2DP, then the recording opens the microphone | the tone is in the track after the profile switch. Needs an A2DP sink, which no release image has: a local build (`-DEXTRA_CONF_FILE=a2dp.conf`) reports `ver=0.1.0` only from a clean checkout of tag `v0.1.0` with its tags fetched, and `ver=dev`, refused, otherwise. Without one it is skipped in a run of all scenarios and named in the last line; asked for by name, the run fails before pairing |
| reset | the lane hard-resets the board in the middle of a recording of the tone | the app returns to the headset: the tone comes back in the track within `E2E_BT_RESET_MAX_GAP_S` (30 s) and stays to the end, the recording keeps running, no "Capture Channel Lost" notice, and after the stop `/state` counts no microphone give-up (`channelHealth.micGiveUpCount`, see [recording.md](recording.md)). On a Mac with a built-in microphone the app has been measured staying on that microphone instead (7 of 7 runs on a MacBook); the runner has only BlackHole, so that case is not covered there |

Every status line read from the board is logged as numbers. In `clip`, `gap` and `a2dp`, a `voice_fail` in that status (the board could not take the audio link the Mac opened) fails the scenario, and so does a second audio link during the recording. `voice_fail` stays until the board restarts, so one from before the run fails the preflight.

### Known firmware limit: the 3.75 ms eSCO link

A status with `voice_fail=voice_init/msbc_link:-22@<link> fail_link=esco/3750/255` means the Mac opened the mSBC link as eSCO with a 3.75 ms interval, and the board refused it and sent no audio. `fail_link` is the link the board was offered: type, interval in microseconds, and the controller's SCO MTU. The v0.1.0 firmware carries mSBC only on a 7.5 ms link with at least 60 bytes per packet and does not split a frame across packets, so it refuses this link. That is a limit of the firmware, named in the release notes as a known issue, not a defect of the app. The release notes saw it once in four runs on macOS, and reconnecting usually gives a 7.5 ms link. The lane fails such a run with both fields; it does not retry it.

## Why this setup

- **Real Bluetooth path:** every other lane records a virtual input. Only a real radio link exercises the hands-free profile switch, mSBC at 16 kHz and a link that drops in the middle of a recording.
- **Scripted headset:** the board's console makes each case repeatable: the same clip, a gap at an exact frame, a reset at a chosen moment. A commercial headset offers none of that.
- **One runner:** the `bt-headset` label goes on the runner that also carries `audio`, so the lane never runs at the same time as the other live lanes, which deploy the same dev bundle and bind the same RPC port.
- **Unpaired on exit:** a paired headset reconnects by itself and would become an audio device every other lane could pick up, so the lane removes the pairing on both sides, the board first.
- **Not over SSH:** an app started from an SSH shell gets silent zero buffers from the microphone, with no error, because macOS attributes the permission check to the SSH process chain and not to the app. The script refuses to start there; it runs in the runner's GUI session.
- **Give-ups counted in `/state`, not read from the log:** the app reads its own log (`/log`) through the unified log store, which a user that is not an admin cannot open; the route answers 503 there, and the runner's account is such a user. The count in `/state` needs no log store. `/log` is still read off CI, where it can be, to show the app's microphone lines beside a failure; it decides nothing.
- **Evidence without content:** the uploaded artifact holds track readings, the word error rate, and an allowlisted copy of the app's channel health and notice titles. No audio, no transcript, no log text, no device names or ids.
- **Opt-in:** it runs by manual dispatch or the `run-e2e-bt` label on a same-repo pull request. It has no schedule and is not a required check.
