// `@preconcurrency`: ApplicationServices AX globals + AVFoundation
// types lack Sendable annotations — same gaps as Permissions.swift /
// AudioMixer.swift; preemptively guarded.
@preconcurrency import ApplicationServices
import Audio
import AudioTapLib
@preconcurrency import AVFoundation
import Core
import CoreGraphics
import os

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PermissionHealthCheck")

package enum PermissionStatus: Equatable {
    case healthy
    case denied
    case broken
    case notDetermined
    /// Allowed, and the Mac has no input device to open: nothing about the
    /// permission is wrong.
    case noInputDevice
    /// This build, or with `limited(to:)` these settings, do not use the
    /// permission, so there is nothing for the user to grant: no problem, no
    /// badge, no notification.
    case notApplicable
}

package enum PermissionProblem: Equatable {
    case screenRecordingDenied
    case screenRecordingBroken
    case microphoneDenied
    case microphoneBroken
    case microphoneMissing
    case accessibilityDenied
    case accessibilityBroken

    var permissionName: String {
        switch self {
        case .screenRecordingDenied, .screenRecordingBroken: "Screen Recording"
        case .microphoneDenied, .microphoneBroken, .microphoneMissing: "Microphone"
        case .accessibilityDenied, .accessibilityBroken: "Accessibility"
        }
    }

    var isBroken: Bool {
        switch self {
        case .screenRecordingBroken, .microphoneBroken, .accessibilityBroken: true
        case .screenRecordingDenied, .microphoneDenied, .microphoneMissing, .accessibilityDenied: false
        }
    }

    /// Compact, PII-free token for `os_log` (safe to log with `privacy: .public`):
    /// e.g. `screen-recording=broken`. The clear-text `description` is user-facing only.
    var logToken: String {
        let key = switch self {
        case .screenRecordingDenied, .screenRecordingBroken: "screen-recording"
        case .microphoneDenied, .microphoneBroken, .microphoneMissing: "microphone"
        case .accessibilityDenied, .accessibilityBroken: "accessibility"
        }
        if self == .microphoneMissing { return "\(key)=no-input-device" }
        return "\(key)=\(isBroken ? "broken" : "denied")"
    }

    /// Whether this problem has to stop a recording from starting, as opposed to
    /// only degrading a side feature. A microphone grant blocks exactly the
    /// recordings that open the microphone: an app-only one opens no mic file at
    /// all (`DualSourceRecorder.start`). Screen Recording blocks only the
    /// recordings that would hold nothing if the tap is not allowed to hear the
    /// app, see below.
    ///
    /// Accessibility never blocks: its only consumer is `ParticipantReader` (Teams
    /// participant names, read in `handleMeeting`), which a recording does not need.
    /// Settings labels it optional too, via `PermissionRow(optional: true)`, in a
    /// build that shows the row at all (`accessibilityApplies`), but that
    /// row is not independent corroboration: nothing links the row to this switch,
    /// so flipping one leaves them disagreeing with no compile error and no failing
    /// test. (Mute handling is sample-level in `AudioMixer` and level-based in
    /// `ChannelHealthController`; neither touches Accessibility.)
    ///
    /// Screen Recording is only *one* of two sufficient grants for the app-audio
    /// tap, the other being the `NSAudioCaptureUsageDescription` "Audio
    /// Recording" grant. That one has no preflight API, so a tap that will
    /// capture nothing but zeros cannot be told from a working one before it
    /// runs. With a microphone the recording starts anyway: it holds the user's
    /// side in any case, and an app track of zeros is reported while it runs and
    /// on the finished job. Without one it would be a silent file, and whoever
    /// clicked "Record App..." can act on a refusal, so that one is refused, until
    /// a recording has shown that the tap hears apps without Screen Recording
    /// (`appAudioWasHeard`, see `AppAudioHeardStore`). The auto-detected path
    /// does not weigh this at all: `handleMeeting` starts the recorder with no
    /// permission check of any kind.
    ///
    /// The switch is exhaustive on purpose, but it guards less than it looks like.
    /// Once a permission has `PermissionProblem` cases, every classification over
    /// them has to be decided rather than defaulted. It does not force that first
    /// step: `problems` below is hand-written, so a status field added to
    /// `HealthCheckResult` compiles with no case at all and is then silently
    /// unreported and non-blocking. Adding a permission means editing `problems`
    /// too, and nothing but this sentence says so.
    func blocksRecording(for source: RecordingSource, appAudioWasHeard: Bool = false) -> Bool {
        switch self {
        case .screenRecordingDenied, .screenRecordingBroken: !source.capturesMicrophone && !appAudioWasHeard
        case .microphoneDenied, .microphoneBroken, .microphoneMissing: source.capturesMicrophone
        case .accessibilityDenied, .accessibilityBroken: false
        }
    }
}

package struct HealthCheckResult: Equatable {
    package let screenRecording: PermissionStatus
    package let microphone: PermissionStatus
    package let accessibility: PermissionStatus

    init(
        screenRecording: PermissionStatus,
        microphone: PermissionStatus,
        accessibility: PermissionStatus = .healthy,
    ) {
        self.screenRecording = screenRecording
        self.microphone = microphone
        self.accessibility = accessibility
    }

    /// The same result with a newer verdict on the microphone.
    package func withMicrophone(_ status: PermissionStatus) -> Self {
        Self(screenRecording: screenRecording, microphone: status, accessibility: accessibility)
    }

    /// The same result with a newer verdict on Screen Recording.
    package func withScreenRecording(_ status: PermissionStatus) -> Self {
        Self(screenRecording: status, microphone: microphone, accessibility: accessibility)
    }

    package var problems: [PermissionProblem] {
        var result: [PermissionProblem] = []
        switch screenRecording {
        case .denied: result.append(.screenRecordingDenied)
        case .broken: result.append(.screenRecordingBroken)
        case .healthy, .notDetermined, .noInputDevice, .notApplicable: break
        }
        switch microphone {
        case .denied: result.append(.microphoneDenied)
        case .broken: result.append(.microphoneBroken)
        case .noInputDevice: result.append(.microphoneMissing)
        case .healthy, .notDetermined, .notApplicable: break
        }
        switch accessibility {
        case .denied: result.append(.accessibilityDenied)
        case .broken: result.append(.accessibilityBroken)
        case .healthy, .notDetermined, .noInputDevice, .notApplicable: break
        }
        return result
    }

    package var isHealthy: Bool {
        problems.isEmpty
    }

    /// The subset of `problems` that has to stop a recording from starting.
    ///
    /// A different question from `isHealthy`, which stays the aggregate "every
    /// permission is fine" behind the menu bar badge, the permission notification
    /// and `/state`. Sharing the `problems` list keeps their *input* identical, not
    /// their verdict: a denied optional permission is reported by one and ignored
    /// by the other, which is the whole point and also means the badge still calls
    /// it an error while a recording proceeds.
    package func recordingBlockers(for source: RecordingSource, appAudioWasHeard: Bool = false) -> [PermissionProblem] {
        problems.filter { $0.blocksRecording(for: source, appAudioWasHeard: appAudioWasHeard) }
    }

    /// Why a recording must be refused, or nil when nothing blocks it. Names only
    /// the blocking problems, so a refusal never points at a permission that was
    /// irrelevant to it.
    ///
    /// One call rather than a separate predicate and message, so a caller cannot
    /// ask the two with different arguments and refuse with an empty reason.
    func recordingRefusalReason(for source: RecordingSource, appAudioWasHeard: Bool = false) -> String? {
        let blockers = recordingBlockers(for: source, appAudioWasHeard: appAudioWasHeard)
        guard !blockers.isEmpty else { return nil }
        return blockers.map { $0.refusal(of: source) }.joined(separator: "\n")
    }

    /// The same as the error a start is refused with. A Mac without a microphone
    /// is told apart: no permission is missing there.
    func recordingRefusal(for source: RecordingSource, appAudioWasHeard: Bool = false) -> RecorderError? {
        guard let reason = recordingRefusalReason(for: source, appAudioWasHeard: appAudioWasHeard) else { return nil }
        return recordingBlockers(for: source, appAudioWasHeard: appAudioWasHeard) == [.microphoneMissing]
            ? .microphoneMissing(reason)
            : .permissionDenied(reason)
    }

    /// What the title is about first: an optional permission that is merely off
    /// comes after what is wrong.
    package var notificationBody: String {
        (problems.filter { !$0.isOptionalAndOff } + problems.filter(\.isOptionalAndOff))
            .map(\.description).joined(separator: "\n")
    }

    /// Comma-joined `logToken`s, safe to log with `privacy: .public`: it names only
    /// which permission is in which bad state, never any user data. Empty when healthy.
    var logSummary: String {
        problems.map(\.logToken).joined(separator: ",")
    }
}

package enum PermissionHealthCheck {
    // MARK: - Screen Recording (pure, testable)

    /// Pure decision function for Screen Recording: trusts the TCC system verdict.
    ///
    /// - `systemAllowed`: whether macOS says the process has the Screen Recording
    ///   entitlement (via `CGPreflightScreenCaptureAccess()` or equivalent).
    ///
    /// Outcomes:
    /// - `healthy`: system says yes
    /// - `denied`: system says no
    ///
    /// We deliberately do not down-rank to `.broken` when `CGWindowListCopyWindowInfo`
    /// returns no foreign window title. Absence of a readable foreign title is not proof
    /// of a broken grant: on recent macOS the window list omits foreign `kCGWindowName`
    /// values even when Screen Recording is granted, which produced false `.broken`
    /// verdicts and a persistent red error badge (issue #446). The window-title probe is
    /// still computed for diagnostic logging in `checkScreenRecordingLive`.
    static func checkScreenRecording(systemAllowed: Bool) -> PermissionStatus {
        systemAllowed ? .healthy : .denied
    }

    /// Parses a raw window list and reports whether any foreign window has a non-empty title.
    static func hasForeignWindowWithTitle(
        windowList: [[String: Any]]?, // swiftlint:disable:this discouraged_optional_collection
        ownPID: Int32,
    ) -> Bool {
        guard let windows = windowList else { return false }
        return windows.contains { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  pid != ownPID
            else { return false }
            let name = info[kCGWindowName as String] as? String
            return name != nil && !(name?.isEmpty ?? true)
        }
    }

    package static func checkScreenRecordingLive() -> PermissionStatus {
        // CGPreflightScreenCaptureAccess does NOT trigger the TCC prompt — it only reports status.
        let systemAllowed = CGPreflightScreenCaptureAccess()

        let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly],
            kCGNullWindowID,
        ) as? [[String: Any]]
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let windowCount = list?.count ?? -1
        let foreignCount = (list ?? []).count { info in
            (info[kCGWindowOwnerPID as String] as? Int32) != ownPID
        }
        let hasForeignTitle = hasForeignWindowWithTitle(windowList: list, ownPID: ownPID)

        // `hasForeignTitle`/`foreignCount`/`windowCount` are no longer part of the
        // verdict (see `checkScreenRecording`); they stay for diagnostic logging.
        let result = checkScreenRecording(systemAllowed: systemAllowed)
        debugLog(
            "checkScreenRecordingLive: systemAllowed=\(systemAllowed) ownPID=\(ownPID) " +
                "windows=\(windowCount) foreign=\(foreignCount) hasForeignTitle=\(hasForeignTitle) → \(result)",
        )
        return result
    }

    // MARK: - Microphone (pure, testable)

    static func checkMicrophone(
        authStatus: AVAuthorizationStatus,
        probeSucceeds: Bool,
    ) -> PermissionStatus {
        switch authStatus {
        case .notDetermined:
            .notDetermined

        case .denied, .restricted:
            .denied

        case .authorized:
            probeSucceeds ? .healthy : .broken

        @unknown default:
            .denied
        }
    }

    /// The mic probe succeeds iff the input delivered at least one audio buffer within the
    /// timeout. Silence is NOT failure: a granted, working mic that is muted, virtual, or
    /// in a quiet room delivers all-zero buffers but is perfectly fine. Genuine breakage
    /// (no input device, one that does not open or never delivers) yields zero buffers.
    /// Silence is no sign of a grant either: macOS hands zeros to an app without one, which
    /// is why `checkMicrophone` asks for the system's verdict first. Previously the verdict
    /// also required a sample above the noise floor, which false-flagged silent-but-working
    /// mics as `.broken` (issue #446).
    static func micProbeSucceeds(bufferCount: Int) -> Bool {
        bufferCount > 0
    }

    /// Peak amplitude (linear, 0…1) below which a mic stream is considered silent.
    /// Diagnostic only since issue #446: silence no longer fails the probe (see
    /// `micProbeSucceeds`); this threshold just drives a `silentDespiteBuffers` log
    /// breadcrumb that flags a likely muted/virtual input. ~−80 dBFS.
    static let silentMicPeakThreshold: Float = 0.0001

    /// Returns the maximum absolute sample amplitude in `buffer` on channel 0, normalized
    /// to 0…1. Unknown sample formats fall back to `1.0` so they pass the silence check —
    /// preserves pre-cherry-pick behavior (any buffer = live).
    static func peakAmplitude(of buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        if let channelData = buffer.floatChannelData {
            var peak: Float = 0
            for sample in UnsafeBufferPointer(start: channelData[0], count: frames) {
                let abs = Swift.abs(sample)
                if abs > peak { peak = abs }
            }
            return peak
        }
        if let channelData = buffer.int16ChannelData {
            var peak: Float = 0
            let scale = 1.0 / Float(Int16.max)
            for sample in UnsafeBufferPointer(start: channelData[0], count: frames) {
                let abs = Swift.abs(Float(sample)) * scale
                if abs > peak { peak = abs }
            }
            return peak
        }
        return 1.0
    }

    /// Maximum time to wait for the first audio buffer of an opened input: as long as a
    /// recording gives a fresh input before it opens it anew. Not less, because opening a
    /// Bluetooth headset returns before the headset has switched into its call profile, and
    /// its audio follows only then. A microphone that works ends the wait earlier.
    static let probeTimeout = MicStartLimits.firstBufferDeadline
    /// Poll interval while waiting for the first buffer to arrive.
    static let probePollInterval: TimeInterval = 0.02

    /// Polls `snapshot` until the first audio buffer arrives (`count > 0`, healthy — the tap
    /// is delivering data) or `now()` passes `deadline` (broken — no buffers at all). A
    /// silent buffer counts: even an all-zero warm-up buffer proves the tap works, and a
    /// muted/virtual/quiet mic that delivers silent buffers is healthy (issue #446). `maxPeak`
    /// is still returned for diagnostic logging but no longer gates the verdict.
    ///
    /// Also ends once `isOver` says that no buffer can come, and in a cancelled task, whose
    /// sleeps return at once: the loop would spin through what is left of the wait.
    ///
    /// `now` and `sleep` are injected so unit tests can drive the loop with a virtual clock.
    static func waitForProbeSignal(
        deadline: Date,
        pollInterval: TimeInterval,
        snapshot: @Sendable () -> (count: Int, maxPeak: Float),
        isOver: @Sendable () -> Bool = { false },
        now: @Sendable () -> Date = { Date() },
        sleep: @Sendable (TimeInterval) async -> Void = { duration in
            try? await Task.sleep(for: .seconds(duration))
        },
    ) async -> (stats: (count: Int, maxPeak: Float), elapsedMs: Int) {
        let startedAt = now()
        while now() < deadline {
            if micProbeSucceeds(bufferCount: snapshot().count) || isOver() || Task.isCancelled { break }
            await sleep(pollInterval)
        }
        let elapsedMs = Int(now().timeIntervalSince(startedAt) * 1000)
        return (snapshot(), elapsedMs)
    }

    /// Whether macOS names a default input. Opens nothing.
    package static func inputDeviceExists() -> Bool {
        AVCaptureDevice.default(for: .audio) != nil
    }

    static func checkMicrophoneLive(
        probeIfAuthorized: Bool,
        authorizationStatus status: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio),
        lastAnswered: OSAllocatedUnfairLock<PermissionStatus?> = lastAnsweredMicrophoneVerdict,
        hasInputDevice: @Sendable () -> Bool = { inputDeviceExists() },
        probe: @Sendable () async -> MicProbeOutcome = { await probeMicrophone() },
    ) async -> PermissionStatus {
        if status != .authorized {
            lastAnswered.withLock { $0 = nil }
            let r = checkMicrophone(authStatus: status, probeSucceeds: false)
            debugLog("checkMicrophoneLive: authStatus=\(status.rawValue) probe=skipped → \(r)")
            return r
        }
        // With no input device the probe fails without opening anything, so a
        // healthy verdict does not outlive an unplugged microphone.
        if !probeIfAuthorized, lastAnswered.withLock({ $0 }) == .healthy, hasInputDevice() {
            debugLog("checkMicrophoneLive: authStatus=authorized probe=skipped(alreadyHealthy) → healthy")
            return .healthy
        }
        let outcome = await probe()
        let r = microphoneVerdict(
            afterAuthorizedProbe: outcome,
            lastAnswered: lastAnswered.withLock { $0 },
        )
        if case .answered = outcome { lastAnswered.withLock { $0 = r } }
        // Looked at only now and not stored: a device can come at any time, and
        // without one the switch in System Settings changes nothing.
        let shown = r == .broken && !hasInputDevice() ? .noInputDevice : r
        debugLog("checkMicrophoneLive: authStatus=authorized probe=\(outcome) → \(shown)")
        return shown
    }

    // MARK: - Accessibility (pure, testable)

    /// What the AX probe actually learned. Three cases and not a `Bool`, because
    /// the probe reaches ACROSS PROCESSES and its failures are therefore not all
    /// about us: only one of them is evidence about our own grant.
    enum AccessibilityProbe: Equatable {
        /// The API answered. Says our grant works.
        case responded
        /// The AX API is disabled for us (`kAXErrorAPIDisabled`). The only
        /// outcome that is evidence our own grant is not working.
        case apiDisabled
        /// The call failed for a reason that has not been shown to be about our
        /// permission. Carries the raw code for the log, so the next occurrence
        /// can be attributed instead of guessed.
        case inconclusive(AXError)

        /// Compact, PII-free token for the diagnostic log. The raw `AXError`
        /// value is spelled out because the name alone ("inconclusive") is what
        /// the old `Bool` already told us; the number is the part that says
        /// which failure it was.
        var logToken: String {
            switch self {
            case .responded: "responded"
            case .apiDisabled: "apiDisabled"
            case let .inconclusive(err): "inconclusive(AXError \(err.rawValue))"
            }
        }
    }

    /// Pure decision function for Accessibility permission state.
    ///
    /// - `trusted`: whether `AXIsProcessTrusted()` returns true.
    /// - `probe`: what a concrete AX API call learned.
    ///
    /// **An inconclusive probe reports `.healthy`, not `.broken`.** This used to
    /// be a `Bool` where every non-success collapsed to "broken", and the
    /// reported consequence was a false alarm telling users to toggle a
    /// permission that was fine: one process, no user action, and the verdict
    /// flipping healthy -> broken -> healthy inside 70 seconds. A revoked grant
    /// does not repair itself in a minute.
    ///
    /// `.broken` exists for exactly one situation, TCC saying yes while the API
    /// says no, and `AXIsProcessTrusted()` is already the system's own answer
    /// about our grant. So the probe only has to catch that contradiction, which
    /// is `.apiDisabled`.
    static func checkAccessibility(
        trusted: Bool,
        probe: AccessibilityProbe,
    ) -> PermissionStatus {
        if !trusted { return .denied }
        switch probe {
        case .responded, .inconclusive: return .healthy
        case .apiDisabled: return .broken
        }
    }

    /// What one `AXError` says about *our* Accessibility access. Kept apart from
    /// the call that produces it because this mapping is the decision the fix
    /// turns on, and welding it to an I/O call would leave it untestable.
    ///
    /// `.notImplemented` takes the default branch deliberately: Apple documents
    /// it as "can be returned if a PROCESS does not support the accessibility
    /// API" — the process being asked, not us.
    static func classify(_ err: AXError) -> AccessibilityProbe {
        switch err {
        // .noValue: nothing focused right now, but the API answered.
        case .success, .noValue: .responded
        case .apiDisabled: .apiDisabled
        default: .inconclusive(err)
        }
    }

    /// Probes the Accessibility API with a lightweight system-wide call.
    ///
    /// `kAXFocusedApplicationAttribute` on the system-wide element is a question
    /// put to whichever app currently has focus, so its failure modes belong to
    /// that app as much as to us — which is what `AccessibilityProbe` separates.
    /// Everything except the call itself lives in `classify`.
    static func probeAccessibility() -> AccessibilityProbe {
        let systemWide = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedApplicationAttribute as CFString,
            &value,
        )
        return classify(err)
    }

    /// Whether this build uses the Accessibility grant at all, and the one
    /// place that decides it. The sandboxed App Store build does not: it never
    /// asks for the grant (`WatchingController`'s `requestAccessibility`
    /// default), offers no way to fix a missing one, and does not read the
    /// Teams roster (`ParticipantReader.readParticipants`), the grant's only
    /// consumer. Reporting it as denied there raised the red menu-bar badge and
    /// a notification about a permission the app itself never offers to fix.
    ///
    /// The compile-time flag only picks this production default; everything
    /// downstream takes the value as a parameter, so the tests exercise both
    /// answers in either variant of the suite.
    #if APPSTORE
        package static let accessibilityApplies = false
    #else
        package static let accessibilityApplies = true
    #endif

    static func checkAccessibilityLive(applies: Bool = accessibilityApplies) -> PermissionStatus {
        guard applies else { return .notApplicable }
        let trusted = AXIsProcessTrusted()
        if !trusted {
            debugLog("checkAccessibilityLive: trusted=false → denied")
            return .denied
        }
        let probe = probeAccessibility()
        let r = checkAccessibility(trusted: trusted, probe: probe)
        // The raw AXError is logged, not just the verdict. Without it the false
        // alarm above could only be diagnosed by noticing the timing, because a
        // `Bool` had already thrown away the one fact that explains it.
        debugLog("checkAccessibilityLive: trusted=true probe=\(probe.logToken) → \(r)")
        return r
    }

    // MARK: - Overall Health

    static func overallHealth(
        screenRecording: PermissionStatus,
        microphone: PermissionStatus,
        accessibility: PermissionStatus = .healthy,
    ) -> HealthCheckResult {
        HealthCheckResult(
            screenRecording: screenRecording,
            microphone: microphone,
            accessibility: accessibility,
        )
    }

    package static func runLive(
        probeHealthyMicrophone: Bool = true,
        microphoneCheck: @Sendable (_ probeIfAuthorized: Bool) async -> PermissionStatus = { probeIfAuthorized in
            await checkMicrophoneLive(probeIfAuthorized: probeIfAuthorized)
        },
    ) async -> HealthCheckResult {
        let sr = checkScreenRecordingLive()
        let mic = await microphoneCheck(probeHealthyMicrophone)
        let ax = checkAccessibilityLive()
        let result = overallHealth(screenRecording: sr, microphone: mic, accessibility: ax)
        if !result.isHealthy {
            logger.warning("Permission health check failed: \(result.logSummary, privacy: .public)")
        }
        return result
    }

    // MARK: - Debug Logging

    /// Appender for `/tmp/mt-permission.log` — independent of `os_log`, which is not visible
    /// for ad-hoc signed dev bundles. The log file is truncated on first write per process
    /// (via the one-shot `init` of the static instance) so it cannot grow unbounded across
    /// long-running sessions.
    private final class DebugLogFile: @unchecked Sendable {
        private let path: String
        private let formatter: ISO8601DateFormatter
        private let lock = NSLock()

        init(path: String) {
            self.path = path
            self.formatter = ISO8601DateFormatter()
            try? FileManager.default.removeItem(atPath: path)
        }

        func append(_ line: String) {
            lock.lock()
            defer { lock.unlock() }
            let payload = "[\(formatter.string(from: Date()))] \(line)\n"
            guard let data = payload.data(using: .utf8) else { return }
            let url = URL(fileURLWithPath: path)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    private static let debugLogFile = DebugLogFile(path: "/tmp/mt-permission.log")

    package static func debugLog(_ line: String) {
        debugLogFile.append(line)
    }
}
