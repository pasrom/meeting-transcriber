# Browser-meeting lane (`e2e-browser.yml`, `scripts/e2e-browser.sh`)

- Proves the issue #503 chain end-to-end without a real meeting service:
  deploys the dev `.app` (`watchBrowserMeetings` + `recordOnly` + `noMic` +
  RPC, reusing `e2e-app.sh --redeploy-only` for build/sign), opens Chrome with
  the self-contained `scripts/fixtures/webrtc-tone.html` (an in-page pc1↔pc2
  WebRTC loopback carrying a 440 Hz WebAudio tone), then answers the parked
  consent prompt over RPC (`mt-cli confirm-browser-consent`) instead of a
  click, records ~15 s, quits Chrome to end the meeting, and asserts the
  record-only `_app.wav` is non-silent (`mt-cli wav-verdict`).
- The consent prompt normally requires a click; the debug-RPC
  `POST /action/confirmBrowserConsent` resolves the parked
  `ConsentPromptCoordinator` continuation so the whole flow runs headless.
  `askToRecord` waits in a task of its own while the watch loop keeps polling
  (`WatchLoop+Consent.swift`), and it parks whether or not notifications are
  allowed, so the RPC resolve works even when they are denied.
- Detection uses the sandbox-safe power-assertion path (no Screen Recording),
  so it needs no extra TCC beyond e2e-app's; the only new runner prerequisite
  is Google Chrome installed. No mic (`noMic`).
- The signal the driver polls is `confirm-browser-consent` returning
  `{"resolved":true}` (a prompt has parked) — detection alone can't be read
  from `watchState` (it stays `"watching"` both before detection and while
  deferring for consent). After granting, it polls `watchState == "recording"`.
- NON-GATING canary: reports red but is not a required check and not in
  `tag-ruleset.json`. The assertion-hold (does a loopback PeerConnection hold
  "WebRTC has active PeerConnections") and tap-capture (does the CATap record
  Chrome's shared-audio-service output) are verified live on the mini when the
  lane is first brought up.
- Limitation: like `e2e-app`, self-hosted mini only; the fixture's Chrome
  assertion wording is Chrome-version-dependent (the likeliest flake vector).
- **Real-meeting variant (`--jitsi`, `scripts/fixtures/jitsi-keeper.mjs`):** the
  synthetic fixture is an in-page `pc1↔pc2` loopback, not a real remote meeting.
  `e2e-browser.sh --jitsi` instead drives Chrome via CDP (puppeteer-core) so two
  tabs join a REAL public Jitsi room (`meet.ffmuc.net`, no login — `meet.jit.si`
  requires a moderator login since 2023) — a genuine 2-participant WebRTC SFU
  meeting; each tab's `getUserMedia` is overridden to a 440 Hz WebAudio tone, so
  no real mic is touched (the macOS Chrome **mic-TCC** gate otherwise *hangs*
  `getUserMedia` on a headless runner, and `--use-file-for-fake-audio-capture`
  is buggy on macOS). Verified live on the mini: Chrome holds the assertion
  (detection fires) and the tone flows tab-A → real server → tab-B (`recvPeak`
  ≈ the tone), so the CATap captures real server-transported meeting audio.
  Runs **nightly/dispatch only, never on labeled PRs**, and `continue-on-error`
  (best-effort, depends on a third-party public instance being up — an outage is
  not our regression). Chrome must be installed; `~/Applications` works for a
  runner user without `/Applications` write access, and `node`/`npm` are needed
  (puppeteer-core is installed on demand into `scripts/fixtures` with `npm ci` from the committed lockfile).
