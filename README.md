# Meeting Transcriber

> **The local-first meeting transcriber for macOS.** Records Teams, Zoom, and Webex calls, transcribes them on-device with Whisper / Parakeet, separates speakers, and turns the result into Markdown meeting notes with your own Claude CLI, a local LLM, or none at all. **Your audio never leaves your Mac. No account, no bot in the call, free and open source.**

<p align="center">
  <img src="docs/hero.gif" alt="Meeting Transcriber turning a Teams call into Markdown meeting notes on-device" width="860">
</p>

<p align="center">
  <a href="https://github.com/pasrom/meeting-transcriber/actions?query=branch%3Amain"><img src="https://img.shields.io/github/checks-status/pasrom/meeting-transcriber/main?label=build" alt="Build status"></a>
  <a href="https://github.com/pasrom/meeting-transcriber/releases"><img src="https://img.shields.io/github/v/release/pasrom/meeting-transcriber?include_prereleases&label=release" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-14.2%2B-blue" alt="macOS 14.2+">
  <img src="https://img.shields.io/badge/Swift-6.2-orange" alt="Swift 6.2">
  <a href="https://github.com/pasrom/meeting-transcriber/blob/main/LICENSE"><img src="https://img.shields.io/github/license/pasrom/meeting-transcriber" alt="MIT License"></a>
  <a href="https://github.com/pasrom/meeting-transcriber/stargazers"><img src="https://img.shields.io/github/stars/pasrom/meeting-transcriber?style=social" alt="GitHub stars"></a>
</p>

<p align="center">
  <a href="https://github.com/pasrom/meeting-transcriber/releases/latest"><b>Download for Mac</b></a> · <a href="#install">Install with Homebrew</a> · <a href="https://meetingtranscriber.app/compare">Compare</a>
</p>

## Why this exists

Cloud meeting recorders (Otter, Fireflies, Granola, tl;dv) work great, until you remember that every word from every meeting goes to a third-party server. For a lot of teams (legal, healthcare, M&A, anything under NDA, or just folks who'd rather not) that's a non-starter.

Meeting Transcriber records, transcribes and tells the speakers apart on your Mac. Your audio is never uploaded, and there is no account. For the summary you choose: a local model, your own Claude CLI or another provider (these get the text of the transcript, not the audio), or no summary.

|                                | Cloud transcribers | **Meeting Transcriber** |
|--------------------------------|:------------------:|:-----------------------:|
| Audio leaves your machine      | Yes                | **No**                  |
| Recurring cost                 | Often a subscription | **Free** (a cloud model for summaries is your choice and your bill) |
| Works offline                  | No                 | **Yes**, after the one-time model download (summaries too, with a local model) |
| Choice of summarization LLM    | Vendor-locked      | **Claude · Ollama · LM Studio · any OpenAI API** |
| Source available               | No                 | **MIT licensed**        |

For a sourced, product-by-product view, see the [comparison with Otter, Granola, Meetily and Biscotti](https://meetingtranscriber.app/compare).

## Install

[**Download the DMG**](https://github.com/pasrom/meeting-transcriber/releases/latest) (signed and notarized), or use Homebrew:

```bash
brew tap pasrom/meeting-transcriber
brew install --cask meeting-transcriber
```

> Homebrew 6.0+ may flag the third-party tap as untrusted. If so, run `brew trust --tap pasrom/meeting-transcriber` before installing.

Needs an Apple Silicon Mac with macOS 14.2 or later.

The app lives in your menu bar. Choose **Start Watching** and the next Teams, Zoom or Webex call is recorded automatically. macOS asks for the microphone then, and for recording the audio of other apps when the first call starts; both are needed. It also asks for Screen Recording (for the real meeting title) and Accessibility (for participant names in Teams). Calls are recorded without those two.

A new install saves the transcript only, until you choose who writes the summary in the welcome window or in Settings → Meeting Notes: the Claude CLI (Homebrew build and DMG), or *OpenAI-Compatible API*, for example for a local model in Ollama or LM Studio. Up to version 0.11 the Homebrew build and the DMG use the Claude CLI unless you choose something else in Settings → Output, and an update keeps that.

If it replaces a subscription for you, a star helps others find it.

---

## How it works

```mermaid
flowchart TD
    A["Meeting Detected<br/>Teams · Zoom · Webex"]
    A2["File Import<br/>WAV · MP3 · M4A · MP4 · FLAC · AMR · 3GP · OPUS · OGG<br/>MKV · WebM (ffmpeg)"]
    B["Dual Recording<br/>App audio + Mic · 16 kHz per track"]
    C["16 kHz Mono Convert<br/>AVAudioFile → AVAsset → ffmpeg"]
    D{"Transcription Engine<br/>CoreML / ANE"}
    D1["WhisperKit<br/>99 languages"]
    D2["Parakeet TDT v3 or Ultra<br/>25 EU languages"]
    D3["Cohere Transcribe 2.0<br/>14 languages · Beta"]
    E["Speaker Diarization<br/>FluidAudio · dual-track + recognition"]
    F["Meeting Notes Generation<br/>Claude CLI · OpenAI-compatible · none"]
    G["Markdown Meeting Notes<br/>Summary · Decisions · Tasks · Transcript"]

    A --> B
    A2 --> C
    B --> D
    C --> D
    D --> D1
    D --> D2
    D --> D3
    D1 --> E
    D2 --> E
    D3 --> E
    E --> F
    F --> G

    classDef input fill:#5B8DEF,stroke:#3F6FD5,color:#fff
    classDef engine fill:#8B5CF6,stroke:#7C3AED,color:#fff
    classDef output fill:#22C55E,stroke:#16A34A,color:#fff
    class A,A2 input
    class D engine
    class G output
```

---

## Features

- **Automatic meeting detection** — Recognizes Teams, Zoom, and Webex meetings via the power assertions they hold during a call (no window titles, so no Screen Recording needed), opt-in browser meeting detection (Google Meet, Whereby, web Zoom/Teams in any Chromium browser or in Firefox, or in Safari with the Homebrew build; in Firefox, a page that releases the microphone while muted ends the recording) gated behind a recording-consent prompt, and opt-in mic-input detection for call apps without a reliable meeting signal (WeChat, Tencent Meeting, FaceTime and Phone, WhatsApp, Slack Huddles, Discord; Discord's app audio is not yet verified in a live recording) — per app, off by default. Native apps start recording without a prompt, unlike the browser path; each one can be set to ask first instead (Settings → Meetings → Apps to Watch), and a process that goes by the name of Teams, Zoom or Webex without being signed by its maker is always asked about
- **Dual audio recording** — App audio ([CATapDescription](https://developer.apple.com/documentation/coreaudio/catap)) + microphone simultaneously
- **On-device transcription** — Two engines, selectable in Settings:
  - [WhisperKit](https://github.com/argmaxinc/WhisperKit) — 99+ languages, ~1 GB model; besides the stock models, a custom WhisperKit model can be loaded from another Hugging Face repository or a local folder (see [Custom WhisperKit models](#custom-whisperkit-models))
  - [Parakeet TDT v3](https://github.com/FluidInference/FluidAudio) (NVIDIA): 25 EU languages, ~480 MB model, faster than WhisperKit; optionally [Parakeet Ultra](https://huggingface.co/FluidInference/parakeet-ultra-coreml) (CC-BY-4.0), a post-training of v3 that FluidAudio's benchmarks put at a lower word error rate, ~630 MB
  - [Cohere Transcribe 2.0](https://github.com/FluidInference/FluidAudio) (Beta, opt-in): 14 languages, Nano (~0.51 GB) or full (~4.3 GB) model, no custom vocabulary
- **Custom vocabulary & terminology** — One shared vocabulary file boosts recognition of names/jargon on Parakeet (CTC boosting) and, optionally, on WhisperKit (experimental decoder-prompt hint); an independent, opt-in terminology-normalization pass rewrites recognized spelling variants to a canonical form after transcription, regardless of engine
- **On-device speaker diarization** — [FluidAudio](https://github.com/FluidInference/FluidAudio) via CoreML/ANE — no HuggingFace token needed; three modes: standard (`OfflineDiarizer`), overlap-aware (`Sortformer`, up to 4 speakers) and NVIDIA's overlap-aware Nemotron 3 (up to 8 speakers)
- **Dual-track diarization** — App and mic tracks diarized separately, so your own voice and the remote side are kept apart from the start
- **Echo bleed handling** — On loudspeaker recordings, remote voices picked up by the microphone are detected automatically and reported. Two optional remedies, both off by default: acoustic echo cancellation removes the bleed from the microphone audio itself, and a transcript dedup leaves the duplicated lines out. The dedup is off because it can mistake a quiet remark made over the far end for echo and drop it
- **Speaker recognition** — Voice embeddings stored across meetings, matched via cosine similarity
- **VAD preprocessing** — Optional silence trimming via FluidAudio Silero v6 before transcription, with automatic timestamp remapping. For imported files and recordings with one track; a call recorded with your microphone has two and is transcribed in full
- **AI meeting notes generation** — Structured Markdown via [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code), OpenAI-compatible APIs (Ollama, LM Studio, etc.), or disabled (save transcript only)
- **Meeting notes from a transcript** — *Generate Meeting Notes from Transcript…* in the menu makes notes for one or more saved `.txt` transcripts, without transcribing again (not in the App Store build). For a transcript that already has notes, say after you corrected it or chose another template, the app asks first and writes the new ones to a file of their own (`<name>_notes_2.md`, then `_3`); existing notes are never changed
- **Meeting notes templates** — Named prompts as Markdown files in `~/Library/Application Support/MeetingTranscriber/Protocol Templates/`, created from the built-in template, opened in the app you choose, deleted and picked as the default in Settings → Meeting Notes, next to the read-only built-in "Standard (built-in)"; a custom prompt from an earlier version (`protocol_prompt.md`) becomes the template "Custom Prompt" and the default; after that the app reads `protocol_prompt.md` only to set up another build that has no default yet, so edit the template instead. Every template can use `{LANGUAGE}`, `{MEETING_DATE}` (`YYYY-MM-DD`), and `{MEETING_TIME}` (`HH:mm`) variables; recordings include authoritative metadata, while imports and recovered recordings whose start is not known resolve time placeholders to `Unknown`
- **Manual recording** — Record any app via app picker, not just detected meetings
- **Multi-format input** — Supports WAV, MP3, M4A, MP4, FLAC, plus the phone and messenger voice formats AMR, 3GP/3G2 and OPUS/OGG; MKV and WebM additionally need ffmpeg
- **Update checker**: Notifies when a new version is available (not in the App Store build)
- **Background processing** — PipelineQueue runs transcription and meeting notes generation independently from recording. The Mac does not go to sleep on its own while a recording or its processing is under way, also on battery; the display may turn off. Closing the lid still puts it to sleep, and processing goes on when it wakes
- **Record-only mode** — Skip the entire post-recording pipeline and drop dual-source recordings + a metadata sidecar into the output folder, for external/fleet processing (e.g. a separate GPU host)
- **Local automation API** (Homebrew build): drive the pipeline headlessly over localhost HTTP. POST an audio file, get a diarized transcript back. See [`docs/automation-api.md`](docs/automation-api.md)
- **Stream Deck and hotkey control** (Homebrew build): start/stop watching from a Stream Deck key, Shortcut, Raycast or any launcher. See [`docs/stream-deck.md`](docs/stream-deck.md)
- **Live captions without a recording**: Settings → Captions → Show captions → Always, or *Start Live Captions* in the menu, captions a chosen app while nothing is recording, and `/v1/captions` drives it from a script or key
- **Live transcript file**: optionally writes the live captions of a recording to a JSON Lines file as they appear, so a local agent such as Claude Code can follow the meeting and act on spoken requests. Off by default. See [`docs/live-transcript.md`](docs/live-transcript.md)
- **Mic mute in the recording**: mute and unmute your microphone track from the menu bar or an optional global shortcut, or have recordings start muted. Only the recording is silenced; people on the call still hear you
- **Notion export**: optionally exports generated meeting notes to a Notion database in the background; re-export after speaker renaming replaces the page's content in place, and a failed export can be retried without re-running transcription or meeting notes generation
- **Hooks** (Homebrew build): have the app start a program or script of yours when a recording is finished or meeting notes are saved. It gets the job, the title and the file locations as one line of JSON on standard input, and copies of the files in the folder it starts in. Off until you add one in Settings → Integrations → Hooks; the app itself sends nothing, what your program does is up to it. See [`docs/hooks.md`](docs/hooks.md)
- **Distribution** — Install via Homebrew Cask or build from source

---

## Prerequisites

- macOS 14.2+ on Apple Silicon (required for CATapDescription audio capture and the Neural Engine)
- Transcripts need nothing else. **For summaries, one of:**
  - [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) — installed and logged in (`claude --version`)
  - An OpenAI-compatible API endpoint (e.g. [Ollama](https://ollama.com), LM Studio, llama.cpp) — configure in Settings

No HuggingFace token needed — FluidAudio and WhisperKit download their models automatically on first run. The menu shows how far the speech model is, and offers a retry if its download fails.

### Optional: ffmpeg for extra formats

Install ffmpeg to enable MKV and WebM support:

```bash
brew install ffmpeg
```

The app detects ffmpeg automatically. Status is shown in Settings → Diagnostics.

### Using Ollama as provider

1. Install Ollama: `brew install ollama`
2. Pull a model: `ollama pull llama3.1` (or any model that fits your hardware)
3. Start the server: `ollama serve` (runs on `http://localhost:11434` by default)
4. In the app's Settings, select **OpenAI-Compatible API** as provider and set:
   - **Endpoint:** `http://localhost:11434/v1/chat/completions`
   - **Model:** `llama3.1` (must match the pulled model name)
5. Give the model a context window that holds a whole meeting. On a Mac with little graphics memory Ollama defaults to 4096 tokens, which have to hold the instructions, the transcript and the notes, and silently drops the start of a transcript that does not fit. Set it in the Ollama app's settings, or start the server with `OLLAMA_CONTEXT_LENGTH=32768 ollama serve`; a larger window needs more memory. If the server reports that it read less than the transcript, the app does not save the notes and says so, and **Retry Meeting Notes** makes them once the window is larger.

---

## Installation

### Via Homebrew Cask (recommended)

```bash
brew tap pasrom/meeting-transcriber
brew install --cask meeting-transcriber
```

> **Tap trust:** Homebrew 6.0 added [tap trust](https://docs.brew.sh/Tap-Trust) for third-party taps. During the 6.0.x transition non-official taps are still allowed by default (you may just see a warning); enforcement is opt-in via `HOMEBREW_REQUIRE_TAP_TRUST` and becomes mandatory in a later release. If your Homebrew enforces it, run `brew trust --tap pasrom/meeting-transcriber` before `brew install --cask`.

### Pre-release (RC) via Homebrew

```bash
brew tap pasrom/meeting-transcriber
brew install --cask meeting-transcriber@beta
```

> Note: The stable and beta casks conflict — uninstall one before installing the other.

### Build from source

```bash
git clone https://github.com/pasrom/meeting-transcriber
cd meeting-transcriber
./scripts/run_app.sh
```

---

## Permissions

| Permission | Required for | Notes |
|------------|-------------|-------|
| Screen Recording | Optional — sharpens the meeting *title* and acts as a fallback for the audio tap. Detection works without it, and so does **Record App...** with a microphone | System Settings → Privacy & Security |
| Microphone | Mic recording | Prompted on first use |
| Accessibility | Optional — reads Teams participant names. Not used by the App Store build | System Settings → Privacy & Security |
| Audio Recording | App audio capture (the meeting app's own audio). Screen Recording is accepted as a fallback; with neither, the app track is silent | System Settings → Privacy & Security |

---

## Menu Bar Icon

The app uses an animated waveform icon in the menu bar that reflects the current pipeline stage:

<p>
<img src="docs/menu-bar-idle.gif" width="80" alt="Idle">&nbsp;&nbsp;
<img src="docs/menu-bar-recording.gif" width="80" alt="Recording">&nbsp;&nbsp;
<img src="docs/menu-bar-transcribing.gif" width="80" alt="Transcribing">&nbsp;&nbsp;
<img src="docs/menu-bar-diarizing.gif" width="80" alt="Diarizing">&nbsp;&nbsp;
<img src="docs/menu-bar-protocol.gif" width="80" alt="Meeting Notes">
</p>

**Idle** → **Recording** (bars bounce) → **Transcribing** (bars morph to text) → **Diarizing** (bars split into groups) → **Meeting Notes** (lines appear sequentially)

### Permission problem badge

<p>
<img src="docs/menu-bar-permission.gif" width="80" alt="Permission problem">
</p>

A red exclamation mark in the bottom-right corner is overlaid on top of the current icon (idle, recording, transcribing, …) whenever one of the permissions the app checks is missing or broken, including the two optional ones. It means at least one of the following is not in a working state:

- **Microphone** — denied, or granted but the capture engine can't open the device
- **Screen Recording** — denied, or granted but `CGWindowListCopyWindowInfo` returns no window titles (TCC state out of sync)
- **Accessibility** — denied, or granted but the AX API refuses to read Teams participant info (not checked in the App Store build, which does not use it)

The health check distinguishes *denied* from *broken*. "Broken" usually means the permission is toggled on in System Settings but macOS hasn't actually wired it through — the fix is to toggle the permission off and on again for Meeting Transcriber under **System Settings → Privacy & Security**. Open the menu bar dropdown to see which specific permission is affected; a notification is also posted when the state changes.

### Record-only mode badge

<p>
<img src="docs/menu-bar-record-only.gif" width="80" alt="Record-only mode">
</p>

A small red dot in the bottom-right corner is overlaid on top of the current icon (idle, recording, transcribing, …) whenever **Record-only mode** is enabled (Settings → General → "Record-only mode"). In this mode the app keeps detecting meetings and producing dual-source recordings, but skips the entire post-recording pipeline (VAD, transcription, diarization, meeting notes generation). Recordings + a per-meeting `<timestamp>_meta.json` sidecar are dropped into your configured Output Folder for an external pipeline (e.g. a Linux GPU host via Syncthing) to pick up. The dot stays visible across all states so the mode is always clearly indicated; if a permission problem coexists, the red exclamation badge takes precedence.

### Per-channel asymmetric-silence indicator

<p>
<img src="docs/menu-bar-channel-silent-app.gif" width="80" alt="App-audio channel silent — bottom half red">&nbsp;&nbsp;
<img src="docs/menu-bar-channel-silent-mic.gif" width="80" alt="Mic channel silent — top half red">
</p>

When one capture channel goes silent while the other is still carrying audio for longer than the configured debounce window, the waveform bars are tinted red to surface the half-broken capture at a glance:

- **Bottom half red** — app-audio channel is dead (you're speaking but nothing from the meeting app is being captured — bad tap, broken routing, system output muted)
- **Top half red** — mic channel is dead (the meeting is audible but your voice isn't being captured — wrong input device, mic muted at system level)
- **Both halves red** — both channels are silent while in recording state

The tint follows the levels, and **Settings → Audio → Silent Tracks → Turn the menu bar icon red when a track goes silent** is what turns it on or off (default: on). Dual dBFS thresholds with hysteresis keep transient dips between syllables from resetting the debounce timer.

Notifications do not follow the tint. A single channel is reported only once it stops delivering, either no buffers at all or buffers carrying nothing but digital zeroes, measured from what the capture layer records per buffer rather than from a level: a microphone whose owner is listening rather than talking is quiet, not broken, and is not reported. The separate "Recording Appears Silent" warning, for the case where *both* channels are quiet, is still decided from levels and can therefore still fire on a call in which nobody is speaking. How long the condition must last first is the **Warn after** slider (30–300 s, default 90 s), which applies whether or not the tint is switched on.

If a permission problem coexists, the red exclamation badge takes precedence over the channel-silent tint.

---

## Usage

At the first launch a welcome window asks for the things that decide how good the first result is: the language, who writes the meeting notes, and a test recording. The test plays a soft sound for a few seconds, listens for it and for your voice, and says for each side whether it is recorded and what to do if it is not. It saves nothing. macOS asks for the microphone and for audio recording only once you start it. The window ends with **Start Watching** or **Not Now**; you can open it again with **Settings → General → Show Welcome Window**.

After that the app sits in your menu bar. Choose **Start Watching** there if you have not yet (or turn on *Start watching when the app opens*, see below); when a supported meeting is detected, recording starts automatically. When the meeting ends, the pipeline runs in the background: transcription → diarization → meeting notes generation. A recording you start yourself pauses watching until it ends.

You can also batch-process existing audio and video files via the menu (⌘P) — supported formats: WAV, MP3, M4A, MP4, FLAC, AMR, 3GP/3G2 and OPUS/OGG (and MKV, WebM when ffmpeg is installed). Smartphone call recordings (AMR, 3GP) and voice messages (OPUS) need no extra tools.

---

## Configuration

Open Settings via the menu bar item or ⌘,. The search field above the sidebar (⌘F) finds a setting by its name or by what it is about, also one in a closed group.

<img src="docs/settings-overview.png" width="600" alt="Settings window">

A new install starts with the language of your Mac for transcripts and meeting notes, where the setting offers it. Otherwise it detects the spoken language, and writes the notes in English. It writes no meeting notes until you choose a provider. An update changes none of these settings.

The panes are grouped: Capture (Meetings, Audio), Transcript (Transcription, Captions, Speakers), Results (Recordings, Meeting Notes, Integrations) and App (Diagnostics, About), with General above them.

| Tab | What's in it |
|---|---|
| **General** | Startup (launch at login, start watching on open, the welcome window), record-only mode, output folder, permissions status |
| **Meetings** | Apps to watch (Teams/Zoom/Webex/WeChat/Tencent Meeting/FaceTime and Phone/WhatsApp/Slack/Discord; Discord's app audio not yet verified in a live recording), meetings in browsers, apps never to record, detection timing |
| **Audio** | Microphone device, per-channel silence indicator, echo removal from the transcript or the microphone audio (off by default), start recordings muted, microphone mute shortcut |
| **Transcription** | ASR engine (WhisperKit / Parakeet / Cohere) and per-engine options (model incl. a custom WhisperKit model, language, custom vocabulary), terminology normalization rules, voice activity detection (VAD), when models leave memory |
| **Captions** | When live captions show (off, during recordings, or always, which also captions a chosen app while nothing records), what "Always" listens to, the caption overlay and its size, saving captions to a file |
| **Speakers** | Diarization, whether the naming window opens by itself, how long unnamed meetings wait before they get the automatic names, your name, known voices |
| **Recordings** | How recordings are stored (FLAC, combined recording) and how long, a disk space limit, compressing older recordings |
| **Meeting Notes** | AI provider (Claude CLI / OpenAI-compatible / none), saved OpenAI-compatible connections (each with its own endpoint, model and API key), transcript-retention options, notes language, a notification when meeting notes fail (on by default; the menu then offers Retry Meeting Notes), meeting notes templates (default, create, edit in the app you choose, delete, open the folder) |
| **Integrations** | Notion export, Local Automation API |
| **Diagnostics** | Verbose logging and the diagnostics export, recognition and processing stats, ffmpeg status |
| **About** | Version and build info, update checks |

### Start at login

Settings → General → Startup has two independent switches:

- **Launch at login** registers the app as a macOS login item. The switch shows what macOS reports, read again whenever the app comes to the front. While macOS reports the item as waiting for your approval, which can also be what it reports after you switch the app off under System Settings → General → Login Items, the switch stays on and points you to Login Items. Turning it off here removes the item.
- **Start watching when the app opens** begins meeting detection a few seconds after launch, the same as pressing Start in the menu. It is only read when the app launches, so switching it in a running app changes nothing until the next launch.

With both on, the app starts when you log in and watches for meetings without a click. It only starts silently once its permissions are granted: on a fresh install, macOS asks for microphone and Screen Recording access when watching starts, a few seconds after that first launch.

### Custom WhisperKit models

Settings → Transcription → Model → **Custom model…** loads a fine-tuned WhisperKit model instead of a stock one, for example a Swiss German fine-tune. Enter a Hugging Face repository laid out like [`argmaxinc/whisperkit-coreml`](https://huggingface.co/argmaxinc/whisperkit-coreml) (one folder per variant) plus the exact variant folder name, e.g. `spert/flix-swissgerman-whisperkit` and `flix-swissgerman-large-v3_8bit`; it downloads on first use and loads offline afterwards. A variant that is only the tail of the real folder name is refused with the real name, because it would load once and then never offline. Alternatively choose a model folder on disk with **Choose…** (in the App Store build only a chosen folder is accessible; a typed path works outside the sandbox). It must contain `AudioEncoder.mlmodelc`, `TextDecoder.mlmodelc`, `MelSpectrogram.mlmodelc`, `tokenizer.json` and `tokenizer_config.json`. The folder itself is never downloaded; for the tokenizer, WhisperKit prefers a stock tokenizer it has already cached and reads the folder's own tokenizer otherwise, so a folder that carries one loads without a network. Each field takes effect on Return, when you leave it or when you close the Settings window, so while you change the repository and then the variant, the new repository is briefly paired with the old variant; until a custom model is filled in, the previously selected stock model is used, and a load that fails says why under the model status.

---

## Output

Files are saved to `~/Downloads/MeetingTranscriber/`, or to the folder chosen under Settings → General → Output Folder:

| File | Content |
|------|---------|
| `20260225_1400_meeting.txt` | Raw transcript (when enabled) |
| `20260225_1400_meeting.md` | Structured meeting notes (when an AI provider is configured) |

In **Settings → Meeting Notes**, both transcript options default to enabled for backward compatibility:

- **Include full transcript** appends the verbatim transcript to generated Markdown.
- **Save raw transcript separately** retains the standalone `.txt` file.

Disable both to retain only the generated meeting notes. The recording follows its own retention policy and is not deleted by either setting. To avoid data loss, a raw transcript is retained if meeting notes generation is disabled, fails, or the job ends with an error.

**Add YAML frontmatter** (off by default) starts the local notes file with a YAML block that Obsidian, Dataview and similar tools can read: `date`, `start`, `duration_minutes`, `app` and `speakers`. The values come from the app, not the model, and a key the app does not know is left out (an imported file has no start time, for example). Notes made from a transcript you pick get `date` and `start` when the app still has the recording's metadata file, and otherwise no block. The Notion page does not get the block. If a template of your own asks the model for frontmatter, take that out, or the file has two blocks.

**Meeting notes structure:** Summary, Participants, Topics Discussed, Decisions, Tasks (with responsible person, deadline, priority), Open Questions, and optionally the Full Transcript.

With the built-in template, decisions and tasks end with the time of the transcript line they come from, such as `[12:34]`, so that you can check them. The app removes a time in square brackets that no transcript line has, since models invent some. It cannot tell whether an existing time is the right one: a small local model often names the next line, sometimes an unrelated one, and very small models give no times at all. A new template of your own starts as a copy of the built-in one and gets the same; the notes of your other templates are left as the model wrote them.

---

## Troubleshooting

| Problem | Solution |
|---------|----------|
| `claude not found` | Install Claude Code CLI, run `claude --version` — or switch to OpenAI-compatible provider in Settings |
| No meeting detected | Check the app is not set to Off under Settings → Meetings → Apps to Watch (Settings → General up to version 0.11). Screen Recording is not required for detection; it only sharpens the meeting title |
| No app audio | Run the test recording in the welcome window (Settings → General → Show Welcome Window); it names the next step. Requires macOS 14.2+ for CATapDescription audio capture |
| Empty transcription | Check that the file contains an audio track — the app converts to 16 kHz mono automatically |
| Models not loading | Models download on first run (WhisperKit ~1 GB, Parakeet ~480 MB, Parakeet Ultra ~630 MB); check internet connectivity |
| OpenAI-compatible API connection failed | Verify the endpoint URL and that the local model server is running |

### Diagnosing silent app-audio recordings

If a recording's `_app.wav` is silent or unexpectedly quiet, enable verbose audio logging to capture forensic detail during the next attempt:

1. Open **Settings → Diagnostics** (**Settings → Advanced** up to version 0.11) and turn on **Verbose diagnostic logging**.
2. Reproduce the failing recording.
3. Open **Console.app**, filter by subsystem `com.meetingtranscriber.audiotap`, and look for `[debug]` lines:
   - `[debug] Tap target: pid=… exe=… bundle=… audioObjectID=…` — which process the tap targeted
   - `[debug] Default output device: name=<private> device=… transport=… rate=…` — output device at start
   - `[debug] App audio RMS (5s): …dBFS, samples=…, totalBytes=…` — every 5 seconds; **tells you live whether the tap is delivering real audio (-40 dBFS or higher) or near-silence (≤ -90 dBFS)**
   - `[debug] Output device change → device=…` — emitted when the system output device changes mid-recording
   - `[debug] Mic input device: name=<private> device=… transport=… hwRate=… hwChannels=…` — mic hardware device at capture start
   - `[debug] Mic RMS (5s): …dBFS, samples=…` — every 5 seconds during mic capture
4. Turn the toggle off again when done — the per-5 s RMS log is moderately chatty.

The log names an audio device by a token such as `dev-1f0c9a2e`, not by its UID, which for a Bluetooth device contains the MAC address. Equal tokens within one recording mean the same device; the next recording uses new ones. Log files that an earlier version wrote with verbose logging on do contain the UIDs. The app deletes a log file at launch once it is older than 30 days, so look through such a file before you attach it to a public issue.

The toggle persists in `UserDefaults` and takes effect on the next recording without an app restart.

---

## Testing & CI

[![CI](https://github.com/pasrom/meeting-transcriber/actions/workflows/ci.yml/badge.svg)](https://github.com/pasrom/meeting-transcriber/actions/workflows/ci.yml)
[![E2E](https://github.com/pasrom/meeting-transcriber/actions/workflows/e2e.yml/badge.svg)](https://github.com/pasrom/meeting-transcriber/actions/workflows/e2e.yml)
[![E2E (App)](https://github.com/pasrom/meeting-transcriber/actions/workflows/e2e-app.yml/badge.svg)](https://github.com/pasrom/meeting-transcriber/actions/workflows/e2e-app.yml)
[![Quality & Safety](https://github.com/pasrom/meeting-transcriber/actions/workflows/quality-and-safety.yml/badge.svg)](https://github.com/pasrom/meeting-transcriber/actions/workflows/quality-and-safety.yml)
[![App Store Smoke](https://github.com/pasrom/meeting-transcriber/actions/workflows/appstore.yml/badge.svg)](https://github.com/pasrom/meeting-transcriber/actions/workflows/appstore.yml)
[![codecov](https://codecov.io/gh/pasrom/meeting-transcriber/branch/main/graph/badge.svg)](https://codecov.io/gh/pasrom/meeting-transcriber)

Pull requests run unit tests, lint, and an Xcode build in [`ci.yml`](.github/workflows/ci.yml); SwiftLint's analyzer runs there after the merge. E2E lanes run on a self-hosted Apple Silicon Mac mini, apart from a UI-harness smoke test on a GitHub-hosted runner. [`e2e.yml`](.github/workflows/e2e.yml) and [`e2e-app.yml`](.github/workflows/e2e-app.yml) run the real production models (no mocks): the first feeds fixture audio through each ASR engine + the WatchLoop pipeline, the second builds and signs the actual `.app`, drives a simulated meeting via [`tools/meeting-simulator`](tools/meeting-simulator), and asserts on the resulting transcript over the embedded debug RPC server. [`e2e-browser.yml`](.github/workflows/e2e-browser.yml) loads no model: it drives a Chromium browser with a local WebRTC tone page through meeting detection and the consent prompt (answered over the debug RPC) in record-only mode and asserts that the recorded app track is not silent; a best-effort nightly step repeats this in a real public Jitsi room. [`e2e-firefox.yml`](.github/workflows/e2e-firefox.yml) does the same with a call in a real Firefox in a throwaway VM, on a real input device. Further `e2e-*.yml` workflows cover narrower cases such as crash recovery, capture faults and a long-session soak.

---

## Contributors

Meeting Transcriber is built with help from many people: code, bug reports, testing, ideas and documentation. Some of the most active so far:

<!-- CONTRIBUTORS-PREVIEW:START count=14 - generated from .all-contributorsrc by scripts/update-contributors.sh --render -->
<a href="https://github.com/pasrom"><img src="https://avatars.githubusercontent.com/u/32713472?v=4&amp;s=80" width="40" height="40" alt="pasrom" title="pasrom"/></a>
<a href="https://github.com/TrigrD3"><img src="https://avatars.githubusercontent.com/u/55515446?v=4&amp;s=80" width="40" height="40" alt="Muhammad Jatmika Aryaputra" title="Muhammad Jatmika Aryaputra"/></a>
<a href="https://github.com/alexpfau"><img src="https://avatars.githubusercontent.com/u/77438832?v=4&amp;s=80" width="40" height="40" alt="Alex Pfau" title="Alex Pfau"/></a>
<a href="https://github.com/nsanitas"><img src="https://avatars.githubusercontent.com/u/909637?v=4&amp;s=80" width="40" height="40" alt="Nicolas Sanitas" title="Nicolas Sanitas"/></a>
<a href="https://github.com/execsumo"><img src="https://avatars.githubusercontent.com/u/168054536?v=4&amp;s=80" width="40" height="40" alt="Herwin" title="Herwin"/></a>
<a href="https://github.com/iHateCode"><img src="https://avatars.githubusercontent.com/u/6393143?v=4&amp;s=80" width="40" height="40" alt="iHateCode" title="iHateCode"/></a>
<a href="https://github.com/GB-D"><img src="https://avatars.githubusercontent.com/u/277263165?v=4&amp;s=80" width="40" height="40" alt="GB-D" title="GB-D"/></a>
<a href="https://github.com/jhavez"><img src="https://avatars.githubusercontent.com/u/213444590?v=4&amp;s=80" width="40" height="40" alt="Julien" title="Julien"/></a>
<a href="https://github.com/mickvdv"><img src="https://avatars.githubusercontent.com/u/1532028?v=4&amp;s=80" width="40" height="40" alt="Mick van der Vegt" title="Mick van der Vegt"/></a>
<a href="https://github.com/wapp-its"><img src="https://avatars.githubusercontent.com/u/26138299?v=4&amp;s=80" width="40" height="40" alt="wapp-its" title="wapp-its"/></a>
<a href="https://github.com/vanhecke"><img src="https://avatars.githubusercontent.com/u/3396438?v=4&amp;s=80" width="40" height="40" alt="Joris Vanhecke" title="Joris Vanhecke"/></a>
<a href="https://github.com/jianjettfu-oss"><img src="https://avatars.githubusercontent.com/u/229418358?v=4&amp;s=80" width="40" height="40" alt="jianjettfu-oss" title="jianjettfu-oss"/></a>
<a href="https://danielsogl.de/"><img src="https://avatars.githubusercontent.com/u/15234844?v=4&amp;s=80" width="40" height="40" alt="Daniel Sogl" title="Daniel Sogl"/></a>
<a href="https://github.com/duncanwood"><img src="https://avatars.githubusercontent.com/u/7288228?v=4&amp;s=80" width="40" height="40" alt="Duncan Wood" title="Duncan Wood"/></a>

And [52 more](<CONTRIBUTORS.md>), credited in full there.
<!-- CONTRIBUTORS-PREVIEW:END -->

[CONTRIBUTING.md](CONTRIBUTING.md) explains how to join them.

---

## License

[MIT](LICENSE)
