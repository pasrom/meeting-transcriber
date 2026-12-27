# Diagnosing silent app-audio recordings

First run the test recording (Settings → General → Show Welcome Window): it says for each side of a call whether it is recorded. Then check that Meeting Transcriber may record the audio of other apps: System Settings → Privacy & Security → Screen & System Audio Recording (Screen Recording on macOS 14).

If a recording's `_app.wav` is silent or unexpectedly quiet, enable verbose audio logging to capture forensic detail during the next attempt:

1. Open **Settings → Diagnostics** and turn on **Verbose diagnostic logging**.
2. Reproduce the failing recording.
3. Open the newest file in **Settings → Diagnostics → Open Diagnostic Logs Folder** and look for `[debug]` lines. Console.app shows them too, filtered by subsystem `com.meetingtranscriber.audiotap`, but needs an admin user on macOS 26:
   - `[debug] Tap target: pid=… exe=… bundle=… audioObjectID=…`: which process the tap targeted
   - `[debug] Default output device: name=<private> device=… transport=… rate=…`: output device at start
   - `[debug] App audio RMS (5s): …dBFS, samples=…, totalBytes=…`: every 5 seconds; **tells you live whether the tap is delivering real audio (-40 dBFS or higher) or near-silence (≤ -90 dBFS)**
   - `[debug] Output device change → device=…`: emitted when the system output device changes mid-recording
   - `[debug] Mic input device: name=<private> device=… transport=… hwRate=… hwChannels=…`: mic hardware device at capture start
   - `[debug] Mic RMS (5s): …dBFS, samples=…`: every 5 seconds during mic capture
4. Turn the toggle off again when done; the per-5 s RMS log is moderately chatty.

The log names an audio device by a token such as `dev-1f0c9a2e`, not by its UID, which for a Bluetooth device contains the MAC address. Equal tokens within one recording mean the same device; the next recording uses new ones. Log files that an earlier version wrote with verbose logging on do contain the UIDs. The app deletes a log file at launch once it is older than 30 days, so look through such a file before you attach it to a public issue.

The toggle persists in `UserDefaults` and takes effect on the next recording without an app restart.
