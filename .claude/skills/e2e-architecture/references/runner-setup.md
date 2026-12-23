# One-time self-hosted runner setup

Other files refer to these steps by number, so keep the numbering.

1. `brew install blackhole-2ch switchaudio-osx` then reboot (or
   `sudo killall coreaudiod`), set BlackHole 2ch as the default Input in
   System Settings → Sound. Mac mini hosts have no built-in mic; without a
   virtual input device the dual-source recorder hits the libmalloc abort path.

   **BlackHole as the input carries no signal on its own**, and that is worth
   knowing before reading a silent mic track as a bug. It is a loopback: its
   input carries exactly what something plays into its *output*, and the default
   output is the speakers, which nothing routes back. Measured 2026-08-18: four
   mic tracks sampled from earlier runs each read -120 dBFS, while the analyzer
   reports -22 dBFS for the shipped fixture. Every lane except `--mic-only` is
   unaffected, because the app track comes from the CATap, which reads process
   output and touches no device at all.

   `switchaudio-osx` is what `--mic-only` uses to point the default output at
   the loopback for its own duration (and to put it back). Only that lane needs
   it, and it preflights for it with this hint, so a runner without it fails
   loudly rather than recording silence.
2. Configure auto-login for the runner user so loginwindow brings up an
   Aqua session at boot. CATapDescription captures silence in non-GUI
   contexts even when API calls return `noErr`.
3. Run `scripts/setup-self-hosted-runner.sh` once. It creates a self-signed
   code-signing cert in a dedicated dev keychain, builds the dev `.app`, signs
   it with that cert, and deploys to `~/Applications/`. It does NOT install a
   configuration profile: macOS ignores a non-MDM-delivered PPPC payload, and
   the MDM/`add-trusted-cert -d` path needs an actual MDM server (unavailable
   here). TCC permissions are instead granted manually, once, and macOS keys
   the grant on the cert leaf SHA-1.
4. In the GUI session, launch the deployed `.app`
   (`open ~/Applications/MeetingTranscriber-Dev.app`). Click "Allow" on the
   Microphone prompt, and toggle the dev `.app` on under System Settings →
   Privacy & Security → Screen & System Audio Recording. Detection does not need
   that one: it gives the real meeting title and is the fallback grant for the
   app-audio tap, and `e2e-permission-health.sh` asserts that it is healthy.
5. Verify Microphone + Screen & System Audio Recording show the dev `.app`
   with the toggle on.
6. Grant **Accessibility** and **Automation** for the `--naming-escape` lane.
   Nothing else needs them, and they are of a different shape than the grants
   above: they key on a *binary path* and a *user account*, not on the app's
   signing cert, so they survive app rebuilds but not a reinstall that moves the
   binary.

   The lane needs them because posting a real key event through the WindowServer
   is the only way to reach SwiftUI's exit command — a synthetic `NSEvent` with
   keycode 53 never gets there, since the translation to `cancelOperation:`
   happens inside `interpretKeyEvents:`, which no responder in that window calls
   unless a name field holds focus.

   **Grant as the runner's own account.** The agent runs as its own user
   (`runner`, `~/runners/<runner-name>/`), which on this host is also the console
   user, and TCC is per-user: granting from the account a person normally uses
   leaves the runner's database untouched, so a hand-run passes while CI keeps
   skipping.

   **The two do not attribute the same way** — the detail that cost the most
   time here. Measured on the mini:

   - **Automation** carried over from a hand-run to CI on its own.
   - **Accessibility** did not. Granting Terminal did not help, nor did granting
     `/usr/bin/osascript`. TCC attributes it to the *responsible* process, which
     for a CI job is the service's top-level binary, so the entry that works is
     the agent's own Node: `~/runners/<runner-name>/externals/node20/bin/node`.
     The listener binary itself cannot be picked — the Accessibility chooser
     greys out bare executables — and launchd starts `runsvc.sh` → node → the
     listener anyway, so node is both the selectable and the correct answer.

   Only the runner carrying the `audio` label serves this workflow, so only that
   one needs the grant. A second runner given that label would need its own node
   binary added, since the grant is per path.

   **macOS 27 renamed Accessibility** to **Device Control and Data Access**
   (System Settings → Privacy & Security). Same grant, same chooser; every
   "Accessibility" in this skill means that pane on macOS 27.

   **A runner update can move node, and then every grant goes at once.**
   `runsvc.sh` picks the node directory (`externals/node20` → `externals/node24`
   after a macOS update and runner restart, measured on the mini), and the
   grants are per binary path, so the new node holds none of them: not Device
   Control, not **Files & Folders → Downloads** (the lanes read and write the
   app's output folder under `~/Downloads`), not **Automation → System Events**,
   and not **Automation → MeetingTranscriber-Dev** (`quit_running_app` asks the
   dev app to quit through an Apple Event at the start of nearly every lane,
   which is what runs the app's quit hold: stopping a recording, flushing the
   pipeline snapshots. The call is bounded at twice that hold plus a margin.
   Refused (-1743), it reports `TCC Automation → MeetingTranscriber-Dev not
   usable`, ends the app by signal so the next lane does not inherit it, and
   fails the calling lane, since a signal skips the hold. Unanswered, which a
   pending prompt causes but so do a modal run loop or a slow teardown, it
   waits for the app as after an answer and, if the app stays, warns `dev app
   did not quit` with all of those causes and ends it by signal without failing
   the lane).
   Each first access then raises a NEW consent prompt on the mini's screen, and
   while a prompt is open the call that raised it **blocks** rather than fails.
   Seen that way: a `wc -c` on a transcript hung until the step timeout and the
   orphaned driver then blocked the rerun ("another e2e-app.sh is already
   running"); the silent-recording lane printed an empty "Final state:" and
   blamed the detector; `osascript` timed out with -1712.

   How to recognise it now: the **Preflight TCC grants** step
   (`scripts/ci/tcc-preflight.sh`), the first step of each self-hosted e2e
   workflow that touches these resources, probes each one under a short bound
   (`E2E_TCC_PROMPT_TIMEOUT`, 10 s) and reports `TCC <grant> not usable` with
   the binary to allow, resolved from the running service rather than assumed,
   and, for a probe that got no answer, that a prompt is probably waiting on the
   screen. A missing Downloads grant fails the job there, since nearly every
   lane would hang or misreport behind it (and a green job that ran nothing
   would also satisfy the stable-tag check); Device Control only warns, because
   the two naming lanes that need it host-skip on their own (below). Automation
   is not probed at job start: on an ungranted host the probe would leave a
   prompt on screen over every later lane, so the `--naming-escape` lane's own
   probe (now under a hard bound as well) raises it last and host-skips. Inside
   the lanes, the first transcript read and the silent lane's `/state` reads
   are bounded too and say "blocked" rather than give a verdict. The fix:
   answer the open prompts at the mini's screen, or allow the named node under
   each of those panes (both Automation entries), then re-run. By hand:
   `bash scripts/ci/tcc-preflight.sh --downloads --automation --accessibility`.

   A driver that a step timeout leaves behind is ended by the pid and start
   time each self-hosted `e2e-*.sh` driver records in `$RUNNER_TEMP` right after it sources the
   helpers (`e2e_reap_registered_drivers` in `scripts/lib/e2e-helpers.sh`),
   never by name: at the start of every later driver in the job, for the steps
   that still run after a timeout (`always()`, `!cancelled()`, after a
   `continue-on-error` lane), and in an `if: always()` step at the end of each
   job, so the next run does not find it still holding the host.

   To raise the prompts by hand, run the lane once in the runner's GUI session:
   `E2E_TCC_PROMPT_TIMEOUT=300 bash scripts/e2e-app.sh --no-build --naming-escape`.
   The env var widens the preflight's probe window from its 10 s CI default so
   the prompt stays up long enough to answer; without it the probe gives up
   first and the prompt goes with it. `tccutil` can only reset, and the MDM/PPPC
   route is unavailable here (see step 3), so a click is unavoidable.

   Until both are in place the lane (and `--naming-switch`, which needs the
   Accessibility half) **skips and passes**, via `host_skip` in
   `scripts/lib/e2e-helpers.sh`: cause and fix go to the log and the step
   summary, a `::warning::` annotation goes on the run page, and the lane is
   listed in `$RUNNER_TEMP/e2e-host-skips`. Passing is deliberate: an ungranted
   host would otherwise turn every PR (and every main push, which carries the
   stable-tag check) red for a prerequisite unrelated to the change under test.
   A skip nobody sees would be worse still, since it would read as coverage, and
   that is what happened: both lanes skipped on every main run for a stretch
   with the step reading green. So the last step of `e2e-app.yml` fails a
   **scheduled or dispatched** run when that list is not empty: the nightly
   belongs to no change, and a dispatch is how someone checks a restored grant.
   Failing at the end rather than in the step keeps every later lane running;
   the step calls `fail_on_host_skips` from the helper lib. The tolerance is
   narrow: a lane may skip only on a cause that is certainly the host's. The
   naming preflights skip only on the driver's explicit `trusted=false` or the
   specific refusal (a System Events timeout is retried once with a longer
   window first); anything else fails the lane.

   A **screen-locked console session** is the other host condition these lanes
   tolerate, and the `--screenshot` arm of `e2e-channel-health.sh` with them:
   locked, no keystroke from outside the app lands, none of its AX windows is
   found and no screenshot is written, while every grant still reads as given. After their grant
   checks (and again after a long pipeline wait) they ask
   `host_skip_if_screen_locked`, which reads `CGSSessionScreenIsLocked` of this
   user's on-console session from `ioreg -n Root -d1 -a` and skips the same way.
   An unreadable answer runs the assertion. To keep it from recurring, set
   System Settings → Lock Screen → "Require password after screen saver begins
   or display is turned off" to Never for the runner account.

After setup, every CI run rebuilds + re-signs the `.app`; the cdhash differs
per build but the cert leaf SHA-1 doesn't, so TCC keeps the manual grant across
rebuilds. The grant keys on the cert of whatever bundle you Allowed — CI
re-signs with the Developer ID cert each run, so make the grant against a
Developer-ID-signed bundle (the state CI leaves at `~/Applications/`).

NOTE: the dev `.app` is **unnotarized** Developer ID (`spctl` reports
"rejected"), and macOS occasionally revokes TCC grants for such apps — observed
2026-06-05: e2e-app went green→red overnight with no reboot, no OS/XProtect
update, and no rebuild, because the Microphone grant was silently dropped and
the headless run then blocked on the consent prompt (first lane fails with
`no new pipeline job within 240s, active=0`). Remedy: re-click "Allow" in the
GUI session. Notarizing the dev build or a real MDM-delivered PPPC profile
would make the grant fully durable; neither is set up.
