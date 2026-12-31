# Meeting Transcriber

> **A native macOS menu bar app that records your Teams, Zoom and Webex calls and transcribes them on your Mac.** It uses Whisper or Parakeet, tells the speakers apart, and writes Markdown meeting notes with your own Claude CLI or a local model, or leaves you just the transcript. **Your audio never leaves your Mac. The text of the transcript leaves it only if you have a cloud service write the notes, for example through the Claude CLI, or turn on the Notion export. A new install does neither.** Written in Swift, no Electron. Needs an Apple Silicon Mac with macOS 14.2 or later. No account, free and open source.

<p align="center">
  <img src="docs/hero.gif" alt="Illustration: a Teams call is recorded, transcribed and turned into Markdown meeting notes" width="860">
  <br><sub>An illustration, not a screen recording; it leaves out the step where you name the speakers. The menu bar icon and a notification tell you that the app records. The others in the call are not told, so <a href="#telling-the-others">tell them</a>.</sub>
</p>

<p align="center">
  <a href="https://github.com/pasrom/meeting-transcriber/actions?query=branch%3Amain"><img src="https://img.shields.io/github/checks-status/pasrom/meeting-transcriber/main?label=build" alt="Build status"></a>
  <a href="https://github.com/pasrom/meeting-transcriber/releases"><img src="https://img.shields.io/github/v/release/pasrom/meeting-transcriber?label=release" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-14.2%2B-blue" alt="macOS 14.2+">
  <img src="https://img.shields.io/badge/Swift-6.2-orange" alt="Swift 6.2">
  <a href="https://github.com/pasrom/meeting-transcriber/blob/main/LICENSE"><img src="https://img.shields.io/github/license/pasrom/meeting-transcriber" alt="MIT License"></a>
  <a href="https://github.com/pasrom/meeting-transcriber/stargazers"><img src="https://img.shields.io/github/stars/pasrom/meeting-transcriber?style=social" alt="GitHub stars"></a>
</p>

<p align="center">
  <a href="https://github.com/pasrom/meeting-transcriber/releases/latest"><b>Download for Mac</b></a> · <a href="#install">Install with Homebrew</a> · <a href="https://meetingtranscriber.app/compare">Compare</a>
</p>

## Why this exists

Cloud meeting recorders (Otter, Fireflies, Granola, tl;dv) send what is said in every meeting to a third-party server. Some teams cannot accept that (legal, healthcare, M&A, anything under NDA), and some people would rather not.

Meeting Transcriber records, transcribes and tells the speakers apart on your Mac. Your audio is never uploaded, and there is no account. For the summary you choose: a local model, your own Claude CLI or another provider (these get the text of the transcript, not the audio), or no summary.

|                                | Cloud transcribers | **Meeting Transcriber** |
|--------------------------------|:------------------:|:-----------------------:|
| Audio leaves your machine      | Yes                | **No**                  |
| Transcript leaves your machine | Yes                | **Only if you choose a cloud service for the notes**, for example through the Claude CLI, or turn on the Notion export. A new install does neither; a local model keeps the transcript on the Mac |
| Recurring cost                 | Often a subscription | **Free** (a cloud model for summaries is your choice and your bill) |
| Works offline                  | No                 | **Yes**, after the one-time model download (summaries too, with a local model) |
| Choice of summarization LLM    | Vendor-locked      | **Claude · Ollama · LM Studio · any OpenAI API** |
| Source available               | No                 | **MIT licensed**        |

For a sourced, product-by-product view, see the [comparison with Otter, Granola, Meetily and Biscotti](https://meetingtranscriber.app/compare).

## Install

Needs an Apple Silicon Mac with macOS 14.2 or later. The audio capture needs that macOS version, and the models are built for Apple's chips.

[**Download the DMG**](https://github.com/pasrom/meeting-transcriber/releases/latest) (signed and notarized) and drag the app to Applications, or use Homebrew:

```bash
brew install --cask pasrom/meeting-transcriber/meeting-transcriber
```

> The full name also tells Homebrew 6.0 and later that you [trust](https://docs.brew.sh/Tap-Trust) this cask. If it still reports an untrusted tap, run `brew trust --cask pasrom/meeting-transcriber/meeting-transcriber`.

1. Open the app. It lives in your menu bar. macOS asks whether it may send notifications; the app uses them to ask before a recording and to report problems.
2. A welcome window asks for your language and who writes the notes, and offers a test recording that says whether both sides of a call are heard. macOS asks for the microphone and for the audio of other apps when you start the test, otherwise at the next step and at the first call; both sides of a call need both.
3. Choose **Start Watching**. macOS also asks for Screen Recording (for the real meeting title; it counts from the next launch of the app) and Accessibility (for participant names in Teams). Calls are recorded without those two, but the menu bar icon shows a red mark until both are allowed.
4. Join a Teams, Zoom or Webex call. It is recorded automatically. After it, the **Name Speakers** window asks for the names of the voices, and the transcript is saved to `~/Downloads/MeetingTranscriber/protocols`; macOS may ask for access to Downloads.

The speech model is downloaded on first run, about 1.6 GB for the default. The menu shows how far it is and offers a retry if the download fails. No Hugging Face token is needed.

A new install writes no notes. It saves the transcript and keeps the recording. To get notes, choose who writes them, in the welcome window or in Settings → Meeting Notes: the [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) (Homebrew build and DMG), which has to be installed and logged in, or *OpenAI-Compatible API*, for example for a [local model](#using-ollama-as-provider) in Ollama or LM Studio. An update from 0.6.0 or later keeps what you had, which is the Claude CLI if you never chose. If the app's settings were deleted, it starts like a new install.

## Telling the others

The other people in a call do not see that you are recording. No bot joins, and the app tells them nothing. Once watching is on, calls in Teams, Zoom and Webex are recorded without asking you first, and so are calls in any other app you set to *Record automatically* under Settings → Meetings → Apps to Watch. An app set to *Ask first* is recorded only after your yes, and for browser meetings the app always asks. If the others should know, or have to agree, you need to tell them yourself.

## What goes over the network

The app has no account, no analytics and no telemetry, and there is no server of ours. It connects to:

| Where | What for | When |
|---|---|---|
| Hugging Face | Downloads the speech and speaker models | Once per model, when it is first needed |
| GitHub (`api.github.com`) | Looks for a new version | Shortly after the start and once a day; can be turned off in Settings → About |
| The model that writes the notes | Gets the transcript with the speaker names, and the title, date and time of the meeting | After each meeting, once you have chosen a provider: a new install starts with *None*, which sends nothing. With a local model the transcript stays on your Mac |
| Notion (`api.notion.com`) | Gets the notes with their title and date, and the transcript if they include it | Only if you turn on the export |

Your audio goes to none of them. The Claude CLI and any [hook](docs/hooks.md) you add are programs of their own and make their own connections, and an output folder on a network or cloud drive puts your files there. The [privacy page](https://meetingtranscriber.app/privacy) has the details.

---

## How it works

```mermaid
flowchart TD
    A["Meeting Detected<br/>Teams · Zoom · Webex"]
    A2["File Import<br/>WAV · MP3 · M4A · MP4 · FLAC · AMR · 3GP · OPUS · OGG<br/>MKV · WebM (ffmpeg)"]
    B["Dual Recording<br/>App audio + Mic · 16 kHz per track"]
    C["16 kHz Mono Convert<br/>AVAudioFile → AVAsset → ffmpeg"]
    D{"Transcription Engine<br/>Core ML, on device"}
    D1["WhisperKit<br/>99 languages"]
    D2["Parakeet TDT v3 or Ultra<br/>25 European languages"]
    D3["Cohere Transcribe 2.0<br/>14 languages · Beta"]
    E["Speaker Diarization<br/>FluidAudio · dual-track + recognition"]
    F["Meeting Notes Generation<br/>Claude CLI · OpenAI-compatible · none"]
    G["Markdown Meeting Notes, or the transcript alone<br/>Summary · Decisions · Tasks · Transcript"]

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

- **Records calls by itself**: Teams, Zoom and Webex; optionally browser meetings in Chromium browsers, Firefox and Safari (it always asks first), and apps such as FaceTime, WhatsApp, Slack or Discord. Each app can be set to ask before it records
- **Two tracks**: the call and your microphone are recorded separately, so your own voice and the others stay apart
- **Transcribes on your Mac** with one of three engines:
  - [WhisperKit](https://github.com/argmaxinc/WhisperKit), the default: 99 languages (31 in the list, the others through Auto-detect), ~1.6 GB; also [custom models](docs/custom-whisperkit-models.md)
  - [Parakeet](https://github.com/FluidInference/FluidAudio): 25 European languages through Auto-detect, 18 languages in the list; faster than WhisperKit, ~480 MB, or ~630 MB for the more accurate Ultra
  - [Cohere Transcribe 2.0](https://github.com/FluidInference/FluidAudio) (beta): 14 languages, ~0.51 GB or ~4.3 GB
- **Tells speakers apart** and recognizes known voices in later meetings, on your Mac with [FluidAudio](https://github.com/FluidInference/FluidAudio)
- **Writes the notes** with the Claude CLI or any OpenAI-compatible API, once you have chosen one, from templates you can edit; until then it writes none
- **Custom vocabulary** for names and jargon
- **Live captions**, with or without a recording
- **Import** of audio and video files, and notes from saved transcripts
- **Echo removal** for calls on loudspeakers (off by default)
- **Microphone mute** for the recording only
- **Record any app** or only the microphone, for a meeting in the room
- **Record-only mode**, if another machine does the processing
- **Integrations**: [Notion export](docs/features.md), [local automation API](docs/automation-api.md), [Stream Deck and hotkeys](docs/stream-deck.md), [hooks](docs/hooks.md), including [ready-made hooks](https://github.com/pasrom/meeting-transcriber-hooks) that save the notes to a folder or Obsidian or send meeting details to a web address, [live transcript file](docs/live-transcript.md)

[All features in detail](docs/features.md).

---

## Optional setup

### ffmpeg for extra formats

Install ffmpeg to enable MKV and WebM support:

```bash
brew install ffmpeg
```

The app detects ffmpeg automatically. Status is shown in Settings → Diagnostics.

### Using Ollama as provider

1. Install Ollama: `brew install ollama`
2. Start the server: `ollama serve` (runs on `http://localhost:11434` by default)
3. Pull a model, in a second terminal window: `ollama pull llama3.1` (or any model that fits your hardware)
4. In the app's Settings, select **OpenAI-Compatible API** as provider and set:
   - **Endpoint:** `http://localhost:11434/v1/chat/completions`
   - **Model:** `llama3.1` (must match the pulled model name)
5. Give the model a context window that holds a whole meeting. On a Mac with little graphics memory Ollama defaults to 4096 tokens, which have to hold the instructions, the transcript and the notes, and silently drops the start of a transcript that does not fit. Set it in the Ollama app's settings, or start the server with `OLLAMA_CONTEXT_LENGTH=32768 ollama serve`; a larger window needs more memory. If the server reports that it read less than the transcript, the app does not save the notes and says so, and **Retry Meeting Notes** makes them once the window is larger.

### Using NexRoute as provider

[NexRoute](https://nexroute.run) is a hosted OpenAI-compatible API, so no local model server is needed. Transcription and speaker separation stay on the device either way; only the text of the transcript goes to the provider that writes the notes.

1. Sign up at [nexroute.run](https://nexroute.run) by e-mail and create an API key in the dashboard
2. In the app's Settings, select **OpenAI-Compatible API** as provider and set:
   - **Endpoint:** `https://nexroute.run/v1/chat/completions`
   - **Model:** `granite-4.0-h-micro` (in the permanent free tier: 100,000 tokens / 200 requests a day by e-mail sign-up, forever free, no Telegram or KYC, reset at 00:00 UTC)
3. Save and summarize a meeting: **Retry Meeting Notes** makes the notes for a transcript that is already there

The free tier is enough to try the notes on a short meeting. The limits and the other models are listed at [nexroute.run/docs#docs-9](https://nexroute.run/docs#docs-9).

---

## Permissions

| Permission | Required for | Notes |
|------------|-------------|-------|
| Screen Recording | Optional for detected calls: it gives them their real *title* and is a fallback for the app audio. *Record App...* needs it only to record an app without your microphone, and not even then once a recording has heard an app without it | System Settings → Privacy & Security → Screen & System Audio Recording (Screen Recording on macOS 14) |
| Microphone | Your side of the call | Prompted on first use |
| Accessibility | Optional: reads Teams participant names. Not used by the App Store build | System Settings → Privacy & Security → Device Control and Data Access (Accessibility before macOS 27) |
| Audio Recording | The other side of the call (the meeting app's own audio). Screen Recording is accepted as a fallback; with neither, the app track is silent | Prompted at the test recording or the first call. Same pane as Screen Recording; on macOS 15 and later the list *System Audio Recording Only* is enough |

---

## Menu Bar Icon

The icon shows what the app is doing:

<p>
<img src="docs/menu-bar-idle.gif" width="80" alt="Idle">&nbsp;&nbsp;
<img src="docs/menu-bar-recording.gif" width="80" alt="Recording">&nbsp;&nbsp;
<img src="docs/menu-bar-transcribing.gif" width="80" alt="Transcribing">&nbsp;&nbsp;
<img src="docs/menu-bar-diarizing.gif" width="80" alt="Diarizing">&nbsp;&nbsp;
<img src="docs/menu-bar-protocol.gif" width="80" alt="Meeting Notes">
</p>

**Idle** → **Recording** → **Transcribing** → **Telling speakers apart** → **Writing the notes**

A red exclamation mark: a permission your settings need is missing or does not work, or no microphone is connected. A red dot: record-only mode is on. Red bars: one side of the recording is silent. [What each state means](docs/menu-bar-icon.md).

---

## Usage

<img src="docs/welcome-window.png" width="360" alt="Welcome window: language, notes provider set to None, test recording">

The welcome window opens again with **Settings → General → Show Welcome Window**. Its test recording plays a soft sound, listens for it and for your voice, and saves nothing.

The app sits in your menu bar. Choose **Start Watching** (or turn on *Start watching when the app opens*, see below); when a supported meeting is detected, recording starts automatically. When the meeting ends, the pipeline runs in the background: transcription → diarization → meeting notes generation. The Mac does not go to sleep on its own meanwhile. A recording you start yourself pauses watching until it ends; if watching was off, **Start Watching After Recording** in the menu turns it on for afterwards.

For an app set to *Ask first*, the question is a notification and a menu item; without an answer nothing is recorded. A Focus such as Do Not Disturb may hide the notification; allow notifications from Meeting Transcriber in that Focus. The recording of a browser meeting ends only after the call has been gone for at least a minute, so a short network drop does not cut it in two; it also holds whatever else that browser plays.

Muting yourself in the call does not mute the recording. Your microphone is recorded until the recording ends, by default 15 seconds after the call; **Mute Mic in Recording** in the menu silences it. In a browser, a page that lets go of the microphone while you are muted can end the recording.

You can also batch-process existing audio and video files via the menu (⌘P). Supported formats: WAV, MP3, M4A, MP4, FLAC, AMR, 3GP/3G2 and OPUS/OGG (and MKV, WebM when ffmpeg is installed). Smartphone call recordings (AMR, 3GP) and voice messages (OPUS) need no extra tools.

---

## Configuration

Open Settings via the menu bar item or ⌘,. The search field above the sidebar (⌘F) finds a setting by its name or by what it is about, also one in a closed group.

<img src="docs/settings-overview.png" width="600" alt="Settings window, Meetings pane: each app is set to Off, Ask first or Record automatically">

A new install starts with the language of your Mac for transcripts and meeting notes, where the setting offers it. Otherwise it detects the spoken language, and writes the notes in English. It writes no meeting notes until you choose a provider. An update from 0.6.0 or later changes none of these settings.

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

- **Launch at login** registers the app as a macOS login item. The switch shows what macOS reports, read again whenever the app comes to the front. If macOS reports that the item waits for your approval, the switch stays on and points you to Login Items. macOS can report the same after you switch the app off under System Settings → General → Login Items. Turning it off here removes the item.
- **Start watching when the app opens** begins meeting detection a few seconds after launch, the same as pressing Start in the menu. It is only read when the app launches, so switching it in a running app changes nothing until the next launch.

With both on, the app starts when you log in and watches for meetings without a click. A new install does not do this at its first launch: the switch is off, and turning it on counts from the next launch. If a permission is still missing then, macOS asks for the microphone and for Screen Recording when watching starts, about three seconds after the launch. It asks for Accessibility only when you choose Start Watching yourself.

### Custom WhisperKit models

Settings → Transcription → Model → **Custom model…** loads a fine-tuned WhisperKit model from Hugging Face or from a folder. [How it has to be laid out](docs/custom-whisperkit-models.md).

---

## Output

Files are saved to `~/Downloads/MeetingTranscriber/`, or to the folder chosen under Settings → General → Output Folder:

| File | Content |
|------|---------|
| `protocols/20260225_1400_meeting.txt` | Raw transcript (when enabled) |
| `protocols/20260225_1400_meeting.md` | Structured meeting notes (when an AI provider is configured) |
| `recordings/20260225_1400_meeting_app.wav`, `_mic.wav`, `_mix.wav` | The recording: the call, your microphone, and both together |

**Recordings are kept until you delete them.** Settings → Recordings can delete them after a number of days or above a disk space limit, and store them as FLAC. Until a recording is transcribed, its audio is in `~/Library/Application Support/MeetingTranscriber/recordings`. If the transcription fails, it stays there so that you can retry. Dismissing the job moves it to the output folder. An imported file is not copied.

The app makes transcripts, notes, speaker data and recordings readable by your user only. A drive without file permissions, such as exFAT, cannot protect them, and files written by earlier versions keep the permissions they had.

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
| `claude not found` | Install Claude Code CLI, run `claude --version`, or switch to OpenAI-compatible provider in Settings |
| No meeting detected | Check the app is not set to Off under Settings → Meetings → Apps to Watch. Screen Recording is not required for detection; it only sharpens the meeting title |
| No app audio | Run the test recording (Settings → General → Show Welcome Window); it says for each side whether it is recorded and what to do if not. Or allow Meeting Transcriber under System Settings → Privacy & Security → Screen & System Audio Recording (Screen Recording on macOS 14); on macOS 15 and later the list *System Audio Recording Only* is enough. Then switch the system output to another device and back, which starts the capture anew. If that does not help, see [silent recordings](docs/silent-recordings.md) |
| Empty transcription | Check that the file contains an audio track; the app converts to 16 kHz mono automatically |
| Models not loading | Models download on first run (WhisperKit ~1.6 GB, Parakeet ~480 MB, Parakeet Ultra ~630 MB); check internet connectivity |
| OpenAI-compatible API connection failed | Verify the endpoint URL and that the local model server is running |

### Diagnosing silent app-audio recordings

The app can log what the audio capture hears, second by second: see [silent recordings](docs/silent-recordings.md).

---

## Uninstall

If you use *Launch at login*, turn it off in Settings → General. Quit the app, then drag it to the Trash, or run:

```bash
brew uninstall --cask meeting-transcriber
```

This leaves your files where they are. To remove them too:

| What | Where |
|---|---|
| Notes, transcripts and recordings | `~/Downloads/MeetingTranscriber`, or your output folder |
| Voice profiles, templates, Whisper models, live transcript files, unfinished jobs, recordings that were not processed or could not be moved | `~/Library/Application Support/MeetingTranscriber` |
| Settings and logs | `~/Library/Preferences/app.meetingtranscriber.plist`, `~/Library/Logs/MeetingTranscriber`, `~/.meeting-transcriber` |
| Parakeet, Cohere, caption and speaker models | `~/Library/Application Support/FluidAudio`. Other apps built on FluidAudio use the same folder |
| Whisper models from older versions | `~/Documents/huggingface`, if it is there. Other tools use this folder too |
| API keys | Keychain Access, search for `com.meetingtranscriber` |
| Permissions | `tccutil reset All app.meetingtranscriber` in Terminal |

**`brew uninstall --zap --cask meeting-transcriber` also moves the app's folder `~/Library/Application Support/MeetingTranscriber`, its settings and its logs to the Trash.** Before that:

- Save what you want to keep from that folder: your templates, voice profiles (`speakers.json`), and `recordings` and `protocols`. A recording that was not processed, or could not be moved to your output folder, may be the only copy, and notes are in `protocols` if Downloads was not available.
- Stop any recording and quit the app. An unfinished recording may go to the Trash with the folder.
- Run `brew update` and `brew reinstall --cask meeting-transcriber`, because Homebrew goes by the list from when you installed the app.

Files in your output folder stay, unless you chose a location inside a folder that `--zap` removes, and so do the last four rows of the table. If you install the app again, open it once before you put saved files back: 0.12.0 takes files in the folder for an existing install and then uses the Claude CLI for notes without asking.

---

## Build from source

Needs Xcode 26 or later (Swift 6.2).

```bash
git clone https://github.com/pasrom/meeting-transcriber
cd meeting-transcriber
./scripts/run_app.sh
```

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

All of the maintainer's code in this repository is written by AI, mostly with Claude Code, and reviewed by AI before it is merged; the maintainer decides what is built and what is released. Contributors may work by hand or with an assistant.

---

## Who is behind it

Built and maintained by Roman P. as a solo side project. Write to [meetingtranscriber@proton.me](mailto:meetingtranscriber@proton.me) or [open an issue](https://github.com/pasrom/meeting-transcriber/issues/new). Please report a security problem privately, by mail or with GitHub's [Report a vulnerability](https://github.com/pasrom/meeting-transcriber/security/advisories/new), not as a public issue.

---

## License

[MIT](LICENSE)
