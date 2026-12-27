# Menu bar icon

The app uses an animated waveform icon in the menu bar that reflects the current pipeline stage:

<p>
<img src="menu-bar-idle.gif" width="80" alt="Idle">&nbsp;&nbsp;
<img src="menu-bar-recording.gif" width="80" alt="Recording">&nbsp;&nbsp;
<img src="menu-bar-transcribing.gif" width="80" alt="Transcribing">&nbsp;&nbsp;
<img src="menu-bar-diarizing.gif" width="80" alt="Diarizing">&nbsp;&nbsp;
<img src="menu-bar-protocol.gif" width="80" alt="Meeting Notes">
</p>

**Idle** → **Recording** (bars bounce) → **Transcribing** (bars morph to text) → **Diarizing** (bars split into groups) → **Meeting Notes** (lines appear sequentially)

## Permission problem badge

<p>
<img src="menu-bar-permission.gif" width="80" alt="Permission problem">
</p>

A red exclamation mark in the bottom-right corner is overlaid on top of the current icon (idle, recording, transcribing, …) whenever a permission that your settings make use of is missing or broken, including the two optional ones. Accessibility counts only while Teams is watched, and the microphone unless "No microphone (app audio only)" is on. The mark means at least one of the following is not in a working state:

- **Microphone**: denied, not connected, or granted but the capture engine can't open the device
- **Screen Recording**: denied
- **Accessibility**: denied, or granted but the AX API refuses to read Teams participant info (not checked in the App Store build, which does not use it)

The health check distinguishes *denied* from *broken*. "Broken" usually means the permission is toggled on in System Settings but macOS hasn't actually wired it through; the fix is to toggle the permission off and on again for Meeting Transcriber under **System Settings → Privacy & Security**. **Settings → General → Permissions** shows which one is affected; a notification is also posted when the state changes.

## Record-only mode badge

<p>
<img src="menu-bar-record-only.gif" width="80" alt="Record-only mode">
</p>

A small red dot in the bottom-right corner is overlaid on top of the current icon (idle, recording, transcribing, …) whenever **Record-only mode** is enabled (Settings → General → "Record-only mode"). In this mode the app keeps detecting meetings and producing dual-source recordings, but skips the entire post-recording pipeline (VAD, transcription, diarization, meeting notes generation). Recordings + a per-meeting `<timestamp>_meta.json` sidecar are dropped into your configured Output Folder for an external pipeline (e.g. a Linux GPU host via Syncthing) to pick up. The dot stays visible across all states so the mode is always clearly indicated; if a permission problem coexists, the red exclamation badge takes precedence.

## Per-channel asymmetric-silence indicator

<p>
<img src="menu-bar-channel-silent-app.gif" width="80" alt="App-audio channel silent, bottom half red">&nbsp;&nbsp;
<img src="menu-bar-channel-silent-mic.gif" width="80" alt="Mic channel silent, top half red">
</p>

When one capture channel goes silent while the other is still carrying audio for longer than the configured debounce window, the waveform bars are tinted red to surface the half-broken capture at a glance:

- **Bottom half red**: app-audio channel is dead (you're speaking but nothing from the meeting app is being captured: bad tap, broken routing, system output muted)
- **Top half red**: mic channel is dead (the meeting is audible but your voice isn't being captured: wrong input device, mic muted at system level)
- **Both halves red**: both channels are silent while in recording state

The tint follows the levels, and **Settings → Audio → Silent Tracks → Turn the menu bar icon red when a track goes silent** is what turns it on or off (default: on). Dual dBFS thresholds with hysteresis keep transient dips between syllables from resetting the debounce timer.

Notifications do not follow the tint. A single channel is reported only once it stops delivering, either no buffers at all or buffers carrying nothing but digital zeroes, measured from what the capture layer records per buffer rather than from a level: a microphone whose owner is listening rather than talking is quiet, not broken, and is not reported. The separate "Recording Appears Silent" warning, for the case where *both* channels are quiet, is still decided from levels and can therefore still fire on a call in which nobody is speaking. How long the condition must last first is the **Warn after** slider (30–300 s, default 90 s), which applies whether or not the tint is switched on.

If a permission problem coexists, the red exclamation badge takes precedence over the channel-silent tint.
