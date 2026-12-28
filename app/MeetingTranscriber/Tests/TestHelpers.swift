import AppKit
@testable import Audio
@preconcurrency import AVFoundation
@testable import Core
@testable import Detection
import enum FluidAudio.ASRError
import Foundation
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import UserNotifications
import XCTest

// MARK: - App Source Text

/// The text of an app source file under `Sources/`, for the few properties
/// only the source can show without touching the user's files: a default
/// argument that names one of the app's own folders, or a call in an
/// initialiser no test can build. `name` is the path below `Sources/`, layer
/// folder included (`Core/AppPaths.swift`).
func appSourceText(_ name: String, file: StaticString = #filePath) throws -> String {
    let url = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

// MARK: - Temp-Directory / Temp-File Helpers

extension XCTestCase {
    /// Make an existing file unreadable (mode 000), restoring it on teardown
    /// so the temp directory can be removed even when an assertion throws.
    /// Skips as root, which reads a mode-000 file regardless.
    func makeUnreadable(_ url: URL) throws {
        try XCTSkipIf(geteuid() == 0, "root reads a mode-000 file, so it is not unreadable")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        let path = url.path
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
    }

    /// Create a unique temp directory under `FileManager.default.temporaryDirectory`
    /// and register an automatic cleanup with `addTeardownBlock`. The dir is
    /// removed regardless of whether tearDown is async, sync, or absent.
    func makeTempDirectory(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    /// Reserve a unique temp file URL under `FileManager.default.temporaryDirectory`
    /// and register an automatic cleanup with `addTeardownBlock`. The file is
    /// NOT pre-created — only the URL is reserved.
    /// `suffix` typically includes the extension, e.g. `".wav"`.
    func makeTempFile(suffix: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString)\(suffix)")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }
}

// MARK: - Async Polling Helper

extension XCTestCase {
    /// Makes `path` read-only (0o500) for the rest of the test, so a write
    /// into it fails, and skips the test where it would not: as root, or on a
    /// volume that ignores permissions.
    func makeReadOnly(_ path: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
        try XCTSkipIf(
            FileManager.default.isWritableFile(atPath: path),
            "the folder is still writable here (root, or a volume that ignores permissions), so no write can fail",
        )
    }
}

@MainActor
extension XCTestCase {
    /// Yields repeatedly until `condition()` is true or `timeout` elapses.
    /// Needed for tests that await operations spawning a `Task { @MainActor in … }`
    /// (e.g. AppState's `withObservationTracking` re-arm, AVCaptureDevice
    /// permission prompts) — a single `Task.yield()` isn't always enough to
    /// drain the runloop before the assertion fires.
    func waitFor(
        _ condition: @autoclosure () -> Bool,
        timeout: Duration = .milliseconds(500),
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
        }
    }

    /// Async-condition overload for conditions that must `await` (e.g. reading
    /// actor-isolated test-double state). Polls with a short sleep instead of
    /// a bare yield so the awaited actor gets real scheduling windows.
    func waitFor(
        _ condition: () async -> Bool,
        timeout: Duration = .seconds(5),
    ) async {
        let deadline = ContinuousClock.now + timeout
        while await !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

// MARK: - Fixture URL Helper

extension XCTestCase {
    /// Resolve a fixture file in `Tests/Fixtures/` relative to TestHelpers.swift.
    /// All callers share the same Fixtures dir. The default `two_speakers_de.wav`
    /// is the canonical German two-speaker fixture used by ASR-engine E2E tests.
    func fixtureURL(_ name: String = "two_speakers_de.wav") -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(name)
    }
}

/// Decode a fixture WAV into a 16 kHz mono Float32 array via the
/// production `AudioMixer` helpers — exercising the same load+resample
/// path the batch pipeline uses, so a regression in either landing on
/// only-test code is unlikely. Free function (not an XCTestCase extension)
/// so `@MainActor`-isolated test classes can call it without sending a
/// non-Sendable `self` across the isolation boundary.
func loadFixtureAs16kMono(_ url: URL) async throws -> [Float] {
    let (raw, srcRate) = try await AudioMixer.loadAudioAsFloat32(url: url)
    guard srcRate != 16000 else { return raw }
    return AudioMixer.resample(raw, from: srcRate, to: 16000)
}

// MARK: - E2E Opt-In Gate

/// Skip in CI unless the dedicated `e2e.yml` workflow opted in via `E2E_ENABLED=1`.
/// Free function so the gate is unit-testable without an XCTestCase context.
func shouldSkipForE2EGate(env: [String: String]) -> Bool {
    let isCI = env["CI"] != nil
    let optedIn = env["E2E_ENABLED"] == "1"
    return isCI && !optedIn
}

extension XCTestCase {
    /// Path to a LocalVQE AEC .gguf model for the echo-cancellation seam
    /// tests. Goes through the production resolver so these tests run against
    /// the same decision the app makes; under xctest that reduces to the
    /// environment override, since the model ships in the release bundle and
    /// not in the repository.
    func requireLocalVQEModel() throws -> String {
        switch LocalVQEModel.resolve() {
        case let .found(path):
            path

        case let .overrideMissing(path):
            // The resolver knows the difference between unset and dangling, so
            // saying "set the variable" when it IS set would send you looking
            // in the wrong place.
            throw XCTSkip("\(LocalVQEModel.overrideEnvironmentKey) points at nothing: \(path)")

        case .absent:
            throw XCTSkip(
                "Set \(LocalVQEModel.overrideEnvironmentKey) to a LocalVQE .gguf to run "
                    + "(scripts/fetch-localvqe-model.sh prints one)",
            )
        }
    }

    func skipIfCIWithoutE2EOptIn(_ reason: String) throws {
        try XCTSkipIf(
            shouldSkipForE2EGate(env: ProcessInfo.processInfo.environment),
            "Skipping in CI: \(reason)",
        )
    }
}

// MARK: - Quality-Suite Helpers

extension XCTestCase {
    /// Skip unless the dedicated quality job opted in via `RUN_QUALITY_TESTS=1`.
    /// Quality tests pull production-size models (~1 GB) and are gated so a
    /// normal `swift test` on a dev machine doesn't pay that cost.
    func skipUnlessQualityRun() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["RUN_QUALITY_TESTS"] == "1",
            "Set RUN_QUALITY_TESTS=1 to run quality regression tests",
        )
    }

    /// App version recorded in `QualityResult` rows. Bundle's
    /// `CFBundleShortVersionString` when hosted in the app, "dev" under raw
    /// `swift test`.
    var qualityAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "dev"
    }

    /// Standard WER quality flow against a ground-truth fixture using an
    /// already-loaded engine. Computes WER, appends a `QualityResult` row to
    /// the shared writer, flushes eagerly so a later test crash doesn't lose
    /// data, then soft-asserts the WER is below `threshold`.
    ///
    /// Engine instantiation, model load, and `modelState` verification stay
    /// in the calling test method because each engine has different load
    /// semantics and configuration knobs (WhisperKit needs `modelVariant +
    /// language`; Parakeet auto-detects).
    @MainActor
    func runWERAgainstFixture(
        named fixture: String,
        engine: any TranscribingEngine,
        engineLabel: String,
        modelVariant: String?,
        threshold: Double,
    ) async throws {
        let truth = try GroundTruth.load(named: fixture)
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: truth.audioURL.path),
            "Audio fixture missing: \(truth.audioURL.path)",
        )

        let started = Date()
        let segments = try await engine.transcribeSegments(audioPath: truth.audioURL)
        let hypothesis = segments.map(\.text).joined(separator: " ")
        let breakdown = WERCalculator.werBreakdown(
            reference: truth.text,
            hypothesis: hypothesis,
        )

        let elapsed = Date().timeIntervalSince(started)
        QualityResultsWriter.shared.append(
            QualityResult(
                engine: engineLabel,
                fixture: fixture,
                modelVariant: modelVariant,
                wer: breakdown.wer,
                der: nil,
                werBreakdown: .init(breakdown),
                derBreakdown: nil,
                appVersion: qualityAppVersion,
                timestamp: ISO8601DateFormatter().string(from: started),
                durationSeconds: elapsed,
            ),
        )
        _ = try? QualityResultsWriter.shared.flush()

        XCTAssertLessThan(
            breakdown.wer,
            threshold,
            "\(engineLabel) WER too high: \(breakdown.wer) — hypothesis was: \(hypothesis)",
        )
    }
}

// MARK: - WatchLoop / AppState Helpers

/// Returns a MeetingDetector with no patterns — never matches any window.
func makeSilentDetector() -> MeetingDetector {
    MeetingDetector(patterns: [])
}

/// Creates a WatchLoop backed by a MockRecorder and a silent detector.
/// Assign the returned loop to `appState.watching.watchLoop` in tests that need
/// an active loop without calling toggleWatching() (which requires Permissions).
@MainActor
func makeTestWatchLoop(
    detector: any MeetingDetecting = makeSilentDetector(),
    pipelineQueue: PipelineQueue? = nil,
    recordOnly: @escaping () -> Bool = { false },
    recordOnlyOutputDir: @escaping () -> URL = { AppPaths.recordingsDir },
    notifier: any AppNotifying = SilentNotifier(),
    noMic: Bool = false,
    micDeviceUID: String? = nil,
) -> (WatchLoop, MockRecorder) {
    let recorder = makeMockRecorder()
    let loop = WatchLoop(
        detector: detector,
        recorderFactory: { recorder },
        pipelineQueue: pipelineQueue,
        pollInterval: 0.05,
        endGracePeriod: 0.1,
        noMic: { noMic },
        micDeviceUID: { micDeviceUID },
        recordOnly: recordOnly,
        recordOnlyDestination: { .unscoped(recordOnlyOutputDir()) },
        notifier: notifier,
    )
    loop.permissionChecker = { .allHealthy }
    return (loop, recorder)
}

// MARK: - TestClock for WatchLoop timing

/// Deterministic virtual clock for `WatchLoop` async timing tests. Inject
/// the `now`/`sleep` closures into `WatchLoop(..., now:, sleep:)` and the
/// timing-sensitive paths (`waitForMeetingEnd`, `monitorManualRecording`,
/// `watchLoop`) run instantly: every `sleep(_:)` resolves after a single
/// `Task.yield()` while advancing the virtual clock by the requested
/// interval. Tests assert on poll counts and `clock.now`'s elapsed delta
/// rather than wall-clock time.
///
/// Not thread-safe by design — designed for `@MainActor` callers (which
/// `WatchLoop` already is). Cross-actor use would need a lock.
@MainActor
final class TestClock {
    private(set) var now: Date

    init(start: Date = Date(timeIntervalSince1970: 1_000_000)) {
        self.now = start
    }

    /// Advance the virtual clock and yield once so any awaiting task gets
    /// a chance to resume. Doesn't throw, but the injection closure into
    /// `WatchLoop(..., sleep:)` (which is `async throws`) wraps the call
    /// — Swift accepts a non-throwing call inside a throwing closure body.
    func sleep(for interval: TimeInterval) async {
        now = now.addingTimeInterval(interval)
        await Task.yield()
    }
}

/// Tiny counter for tests that need to observe how many times a captured
/// closure was invoked. Class reference lets a non-Sendable closure mutate
/// the count without an `inout`/escaping-capture dance.
final class ManagedCounter {
    private(set) var value = 0
    func increment() -> Int {
        value += 1
        return value
    }
}

// MARK: - Shared Mock Classes

/// A `MeetingDetecting` stub that never detects a meeting and reports any given
/// meeting as inactive — so a `WatchLoop.handleMeeting(...)` ends immediately.
/// Shared so per-test files don't each redeclare it.
final class ImmediatelyInactiveDetector: MeetingDetecting {
    func checkOnce() -> DetectedMeeting? {
        nil
    }

    func isMeetingActive(_: DetectedMeeting) -> Bool {
        false
    }

    func reset(appName _: String?) {}
}

extension XCTestCase {
    /// Build a `Date` from local-time components in the Gregorian calendar,
    /// matching the app's filename formatter (pinned Gregorian/POSIX, current
    /// timezone). Using a fixed calendar keeps stamp assertions valid on
    /// contributor machines whose regional calendar isn't Gregorian.
    func localDate(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) throws -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        var c = DateComponents()
        c.year = y; c.month = mo; c.day = d; c.hour = h; c.minute = mi
        return try XCTUnwrap(cal.date(from: c))
    }
}

/// Mock diarization that returns pre-set segments. Set `throwOnPathSuffix`
/// to simulate per-track failure (e.g. silent mic on a Mac mini host) —
/// the run() call throws when the audio path ends with that string.
/// `@unchecked Sendable` because tests configure mutable state before
/// exercising the diarizer; XCTest serialises per class.
final class MockDiarization: DiarizationProvider, @unchecked Sendable {
    var isAvailable: Bool = true
    var mode: DiarizerMode = .offline
    var runCount = 0
    /// The speaker range passed to each `run` call, in order. Lets tests
    /// assert how the speaker count is threaded (e.g. a naming-dialog re-run).
    var receivedSpeakerRanges: [SpeakerCountRange] = []
    /// The audio each `run` call was handed, in order — lets a test say which
    /// folder a re-run read from.
    var receivedAudioPaths: [URL] = []
    var throwOnPathSuffix: String?
    var resultToReturn: DiarizationResult?
    /// Runs inside each call with that call's 1-based number.
    var onRun: ((Int) -> Void)?

    func run(audioPath: URL, speakers: SpeakerCountRange, meetingTitle _: String) throws -> DiarizationResult {
        runCount += 1
        onRun?(runCount)
        receivedSpeakerRanges.append(speakers)
        receivedAudioPaths.append(audioPath)
        if let suffix = throwOnPathSuffix, audioPath.lastPathComponent.hasSuffix(suffix) {
            throw NSError(
                domain: "MockDiarization", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "mock diarizer threw on \(audioPath.lastPathComponent)"],
            )
        }
        if let result = resultToReturn {
            return result
        }
        return DiarizationResult(
            segments: [
                .init(start: 0, end: 5, speaker: "SPEAKER_00"),
                .init(start: 5, end: 10, speaker: "SPEAKER_01"),
            ],
            speakingTimes: ["SPEAKER_00": 5.0, "SPEAKER_01": 5.0],
            autoNames: [:],
            embeddings: nil,
        )
    }
}

/// Mock transcription engine for pipeline tests.
@MainActor
class MockEngine: TranscribingEngine {
    var modelState: EngineModelState = .loaded
    var loadFailureReason: String?
    var downloadProgress: Double = 1.0
    var transcriptionProgress: Double = 1.0
    var providesTimestamps = true
    var segmentsToReturn: [TimestampedSegment] = []
    /// Per-track override, keyed on a filename suffix (e.g. "app_16k.wav").
    /// A dual-source test needs the two tracks to say different things once
    /// the far end falls silent, which one shared list cannot express.
    var segmentsByPathSuffix: [String: [TimestampedSegment]] = [:]
    var transcribeCallCount = 0
    /// Refuses every path with an unclassified, so engine-wide, error.
    /// `throwingPathSuffixes` is checked first.
    var shouldThrow = false
    /// Paths refused with Parakeet's per-file `ASRError.invalidAudioData`, so
    /// an empty-track test can tell the refusal came from the empty track.
    var throwingPathSuffixes: Set<String> = []
    /// Paths on which a model fails to load (engine-wide); others transcribe.
    var modelFailurePathSuffixes: Set<String> = []

    func loadModel() {
        modelState = .loaded
    }

    func transcribeSegments(audioPath: URL, choices _: TranscriptionChoices) throws -> [TimestampedSegment] {
        transcribeCallCount += 1
        if throwingPathSuffixes.contains(where: { audioPath.path.hasSuffix($0) }) {
            throw ASRError.invalidAudioData
        }
        if modelFailurePathSuffixes.contains(where: { audioPath.path.hasSuffix($0) }) {
            throw ASRError.modelLoadFailed
        }
        if shouldThrow {
            throw NSError(domain: "MockEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Mock transcription error"])
        }
        if let perTrack = segmentsByPathSuffix.first(where: { audioPath.path.hasSuffix($0.key) }) {
            return perTrack.value
        }
        return segmentsToReturn
    }
}

// MARK: - Test Audio Fixture

/// Create a minimal valid 16kHz Float32 mono WAV (0.5s of a constant signal).
/// Uses UUID in filename to avoid collisions across concurrent tests.
func createTestAudioFile(in dir: URL) throws -> URL {
    let audioPath = dir.appendingPathComponent("test_audio_\(UUID().uuidString).wav")
    var header = Data(count: 44)
    header[0] = 0x52; header[1] = 0x49; header[2] = 0x46; header[3] = 0x46 // RIFF
    let fileSize = UInt32(44 + 32000 - 8)
    header.replaceSubrange(4 ..< 8, with: withUnsafeBytes(of: fileSize.littleEndian) { Data($0) })
    header[8] = 0x57; header[9] = 0x41; header[10] = 0x56; header[11] = 0x45 // WAVE
    header[12] = 0x66; header[13] = 0x6D; header[14] = 0x74; header[15] = 0x20 // fmt
    header.replaceSubrange(16 ..< 20, with: withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
    header.replaceSubrange(20 ..< 22, with: withUnsafeBytes(of: UInt16(3).littleEndian) { Data($0) }) // Float
    header.replaceSubrange(22 ..< 24, with: withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) }) // mono
    header.replaceSubrange(24 ..< 28, with: withUnsafeBytes(of: UInt32(16000).littleEndian) { Data($0) }) // 16kHz
    header.replaceSubrange(28 ..< 32, with: withUnsafeBytes(of: UInt32(64000).littleEndian) { Data($0) }) // byte rate
    header.replaceSubrange(32 ..< 34, with: withUnsafeBytes(of: UInt16(4).littleEndian) { Data($0) }) // block align
    header.replaceSubrange(34 ..< 36, with: withUnsafeBytes(of: UInt16(32).littleEndian) { Data($0) }) // bits
    header[36] = 0x64; header[37] = 0x61; header[38] = 0x74; header[39] = 0x61 // data
    header.replaceSubrange(40 ..< 44, with: withUnsafeBytes(of: UInt32(32000).littleEndian) { Data($0) })
    var data = header
    data.append(Data(repeating: 0x3C, count: 32000)) // 0.01, because zeros would be reported as digital silence
    try data.write(to: audioPath)
    return audioPath
}

/// Write interleaved Float32 PCM as a raw `.tmp` blob (no header) — the format
/// the CATap IOProc emits and `DualSourceRecorder.buildRecording` reads back.
/// The headerless inverse of `createTestAudioFile` (which writes a WAV).
func writeRawFloat32(_ samples: [Float], to url: URL) throws {
    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    try data.write(to: url)
}

/// Write `samples` as a mono 32-bit float WAV at `sampleRate`.
///
/// The fixture for a loader that has to read every frame it asks for. One
/// `AVAudioFile.read(into:)` on such a file can return short without an error:
/// measured on macOS 27.2.1, 100,000 frames from the start read as 99,328, and
/// 16,384 frames from frame 50,000 as 15,536. The 16-bit files
/// `AudioMixer.saveWAV` writes read whole, so they cannot show the difference.
func writeMonoFloat32WAV(_ samples: [Float], to url: URL, sampleRate: Int = 16000) throws {
    let format = try XCTUnwrap(AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false,
    ))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
    buffer.frameLength = AVAudioFrameCount(samples.count)
    let channel = try XCTUnwrap(buffer.floatChannelData?[0])
    channel.update(from: samples, count: samples.count)
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}

// MARK: - EOU streaming mock

/// Minimal `EouStreamingAsrManaging` double for the live-transcription
/// controller/coordinator tests: it produces no captions and loads no CoreML.
/// Construct with `loadError` to make `loadModels()` throw — the path the
/// English-streaming fallback (re-transcribe / no captions) hinges on. Lives
/// here (not in a single test file) so both the coordinator and controller
/// suites reach for the same fixture; `EouStreamingCaptionSessionTests` keeps
/// its own richer scripted mock.
actor MockEouManager: EouStreamingAsrManaging {
    private(set) var loadModelsCount = 0
    private let loadError: (any Error)?

    init(loadError: (any Error)? = nil) {
        self.loadError = loadError
    }

    func loadModels() throws {
        loadModelsCount += 1
        if let loadError { throw loadError }
    }

    // swiftlint:disable:next unneeded_throws_rethrows
    func appendAudio(_: AVAudioPCMBuffer) throws {}
    // swiftlint:disable:next async_without_await
    func processBufferedAudio() async {}
    // swiftlint:disable:next async_without_await
    func finish() async -> String {
        ""
    }

    // swiftlint:disable:next async_without_await
    func reset() async {}
    func setPartialCallback(_: @Sendable (String) -> Void) {}
    func setEouCallback(_: @Sendable (String) -> Void) {}
    func getEouTimestampsMs() -> [Int] {
        []
    }
}

@MainActor
extension XCTestCase {
    /// Build an `AppState` over a per-call unique, volatile `UserDefaults` suite
    /// that is torn down after the test. Shared by the RPC-snapshot test classes
    /// (`RPCBadgeStateTests`, `RPCUpdateStatusTests`, `RPCManualRecordingStateTests`,
    /// …) to exercise `rpcStateSnapshot()` without touching the real defaults
    /// domain or leaking a preference domain across runs. Captures only the
    /// Sendable suite name in the teardown block.
    func makeRPCTestState() throws -> AppState {
        let suite = "RPCTestState-\(getpid())-\(UUID().uuidString)"
        guard let defaults = DefaultsSuite.open(suite) else {
            fatalError("Could not create test UserDefaults suite")
        }
        addTeardownBlock { DefaultsSuite.remove(suite) }
        return try AppState(pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: AppSettings(defaults: defaults))
    }
}

// MARK: - Run-Loop / View-Tree Helpers

extension XCTestCase {
    /// Pump the run loop until `condition` holds or the deadline passes, so a
    /// test waits on the state it needs instead of a fixed sleep. This turns the
    /// run loop, which is what an `NSHostingView` needs in order to lay out;
    /// `waitFor` only yields the task and so never drives AppKit.
    func pump(timeout: TimeInterval = 5, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }
}

extension NSView {
    /// Every descendant of the given type, the receiver included.
    func descendants<T: NSView>(of type: T.Type) -> [T] {
        var found: [T] = []
        if let match = self as? T { found.append(match) }
        for sub in subviews {
            found += sub.descendants(of: type)
        }
        return found
    }
}
