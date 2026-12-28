import Audio
import AudioTapLib
import Core
import Foundation
import Observation
import os

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "RecordingTest")

/// A few seconds of recording, to find out before the first meeting whether both
/// sides of a call arrive.
///
/// It uses the capture a recording uses, with the settings a recording uses, but
/// for its levels alone: both channels are live-only, so nothing is written, and
/// it goes past the watch loop and the pipeline, so no job and no notes come of
/// it. The other side of the call is a sound a system process plays meanwhile
/// (`TestSoundPlayer`).
@Observable
@MainActor
final class RecordingTest {
    enum Track: CaseIterable {
        case microphone, app
    }

    struct Levels: Equatable {
        /// Nil while the microphone is not part of the test.
        var microphone: Double?
        var app: Double
    }

    struct Outcome: Equatable {
        let microphone: TrackVerdict
        let app: TrackVerdict

        subscript(track: Track) -> TrackVerdict {
            switch track {
            case .microphone: microphone
            case .app: app
            }
        }
    }

    enum Phase: Equatable {
        case idle
        /// From the click until audio is expected, which includes the time macOS
        /// waits for an answer to its questions.
        case preparing
        case listening(Levels)
        case finished(Outcome)
        /// A recording or captions use the audio devices.
        case refused
    }

    /// The parts that reach the Mac.
    struct Hooks {
        var makeSession: CaptureSessionFactory = { LiveCaptureSession.make($0) }
        var ensureMicAccess: @MainActor () async -> Bool
        var playSound: @MainActor () async throws -> PlayingTestSound = { try await TestSoundPlayer.play() }
        /// Whether a recording or captions hold the devices. One that begins during
        /// a test calls `giveWay()` instead.
        var isBusy: @MainActor () -> Bool
        /// Called with each reading once the test sound arrived, however loud.
        var onAppAudioHeard: @MainActor () -> Void = {}
        var now: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
        var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }

    /// The level speech has to reach (`SilentRecordingMonitor` uses the same).
    static let microphoneThresholdDBFS = -50.0
    /// The test sound is far louder than this wherever it arrives at all.
    static let appThresholdDBFS = -60.0

    static let shortest = Duration.seconds(4)
    static let longest = Duration.seconds(8)
    private static let pollInterval = Duration.milliseconds(100)

    private(set) var phase = Phase.idle
    /// The last two tests in a row did not hear the test sound.
    private(set) var isAppStillSilent = false

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let hooks: Hooks
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var wasAppSilent = false
    @ObservationIgnored private var sound: PlayingTestSound?
    @ObservationIgnored private var session: (any AudioCapturing)?

    init(settings: AppSettings, hooks: Hooks) {
        self.settings = settings
        self.hooks = hooks
    }

    var isRunning: Bool {
        switch phase {
        case .preparing, .listening: true
        case .idle, .finished, .refused: false
        }
    }

    @discardableResult
    func start() -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        guard !hooks.isBusy() else {
            phase = .refused
            return nil
        }
        phase = .preparing
        let previous = run
        let task = Task { [weak self] in
            // One that was cancelled may still be starting its sound.
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            let end = await conduct()
            if !Task.isCancelled { finish(as: end) }
        }
        run = task
        return task
    }

    private func finish(as end: Phase) {
        if case let .finished(outcome) = end {
            let isSilent = outcome.app.isSilentApp
            isAppStillSilent = isSilent && wasAppSilent
            wasAppSilent = isSilent
        }
        phase = end
    }

    /// Ends a running test without a verdict.
    func cancel() {
        end(as: .idle)
    }

    /// Ends a running test and forgets the last one: a window opened again another
    /// day must not show a verdict from then.
    func reset() {
        cancel()
        phase = .idle
        isAppStillSilent = false
        wasAppSilent = false
    }

    /// For a recording or captions about to open the same devices.
    func giveWay() {
        end(as: .refused)
    }

    /// The devices and the sound are free when this returns and not only once the
    /// test gets to run again: whoever takes them over opens them next, and at a
    /// quit it does not run again.
    private func end(as phase: Phase) {
        guard isRunning else { return }
        run?.cancel()
        stopSound()
        stopCapture()
        self.phase = phase
    }

    private func stopSound() {
        sound?.stop()
        sound = nil
    }

    private func stopCapture() {
        _ = session?.stop()
        session = nil
    }

    private func conduct() async -> Phase {
        do {
            let useMicrophone = !settings.noMic
            let isMicAllowed = useMicrophone ? await hooks.ensureMicAccess() : false
            try Task.checkCancellation()
            let pass = try await record(withMicrophone: isMicAllowed)
            let microphone: TrackVerdict = if !useMicrophone { .turnedOff } else if !isMicAllowed { .notAllowed } else { pass.microphone }
            logger.notice("Test recording: mic \(microphone.title, privacy: .public), app \(pass.app.title, privacy: .public)")
            return .finished(Outcome(microphone: microphone, app: pass.app))
        } catch {
            return .idle
        }
    }

    private struct Pass {
        var microphone: TrackVerdict
        var app: TrackVerdict
    }

    private func record(withMicrophone: Bool) async throws -> Pass {
        do {
            sound = try await hooks.playSound()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Test sound not played: \(error.logText, privacy: .public)")
        }
        defer { stopSound() }
        guard sound != nil || withMicrophone else {
            return Pass(microphone: .nothingArrived, app: .soundNotPlayed)
        }
        // The start can hold the main thread while macOS asks, so the window has
        // to show what is going on before it.
        try await pause()

        let session: any AudioCapturing
        do {
            session = try hooks.makeSession(configuration(soundPID: sound?.pid, withMicrophone: withMicrophone))
            try session.start()
        } catch {
            logger.error("Test recording did not start: \(error.logText, privacy: .public)")
            return Pass(microphone: .notStarted, app: sound == nil ? .soundNotPlayed : .notStarted)
        }
        self.session = session
        defer { stopCapture() }
        return try await listen(to: session, hasSound: sound != nil, withMicrophone: withMicrophone)
    }

    private func listen(to session: any AudioCapturing, hasSound: Bool, withMicrophone: Bool) async throws -> Pass {
        var microphone = TrackEvidence()
        var app = TrackEvidence()
        let began = hooks.now()
        var pass = Pass(microphone: .nothingArrived, app: .soundNotPlayed)
        while true {
            microphone.note(levelDBFS: session.micLevelDBFS, ages: session.micSignalAges)
            app.note(levelDBFS: session.appLevelDBFS, ages: session.appSignalAges)
            if app.gotSignal { hooks.onAppAudioHeard() }
            pass.microphone = microphone.verdict(threshold: Self.microphoneThresholdDBFS)
            if hasSound { pass.app = app.verdict(threshold: Self.appThresholdDBFS) }
            // Beside a Bluetooth microphone the tap is built after the start, which then cannot throw.
            if session.appCaptureStartFailure != nil { pass.app = .notStarted }
            phase = .listening(Levels(microphone: withMicrophone ? session.micLevelDBFS : nil, app: session.appLevelDBFS))

            let elapsed = began.duration(to: hooks.now())
            let isDecided = (pass.microphone == .recorded || !withMicrophone) && (pass.app == .recorded || !hasSound)
            if elapsed >= Self.longest || isDecided && elapsed >= Self.shortest { return pass }
            try await pause()
        }
    }

    /// Checked after the wait as well: a cancel can come once it is over and
    /// before this goes on.
    private func pause() async throws {
        try await hooks.sleep(Self.pollInterval)
        try Task.checkCancellation()
    }

    /// Without the test sound there is nothing to tap, and only the microphone opens.
    private func configuration(soundPID: pid_t?, withMicrophone: Bool) -> AudioCaptureConfiguration {
        var channels: LiveOnlyChannels = []
        if soundPID != nil { channels.insert(.app) }
        if withMicrophone { channels.insert(.mic) }
        // A live-only channel opens only with a sink. The levels are measured before it.
        let sink: LiveAudioSink = { _ in }
        return AudioCaptureConfiguration(
            pids: soundPID.map { [$0] } ?? [], appOutputURL: nil, micOutputURL: nil,
            sampleRate: DualSourceRecorder.defaultRecordRate,
            channels: DualSourceRecorder.defaultAppChannels,
            micDeviceUID: withMicrophone ? settings.micDeviceUIDOrNil : nil,
            debugLogging: settings.verboseDiagnostics,
            appLiveSink: sink,
            micLiveSink: withMicrophone ? sink : nil,
            boostQuietBuiltInMic: settings.boostQuietBuiltInMic,
            micRawArrayStartGains: settings.boostQuietBuiltInMic ? settings.micRawArrayGainStore.startGains : [:],
            liveOnlyChannels: channels,
        )
    }
}
