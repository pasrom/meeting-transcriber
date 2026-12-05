import AudioTapLib
import Foundation
@testable import MeetingTranscriber
import XCTest

/// What standalone caption tests build a controller from: fake captures, a
/// coordinator whose caption controller loads no model, and its own defaults.
@MainActor
final class StandaloneCaptionsFixture {
    /// Default source app configured by `make()` so tests that exercise
    /// running captions start without boilerplate.
    nonisolated static let defaultAppBundleID = "com.example.default"

    /// What the controller's seams read and the sessions it opened.
    final class Stage {
        var sessions: [FakeLiveCaptureSession] = []
        var configurations: [AudioCaptureConfiguration] = []
        var nextStartError: (any Error)?
        var recording = false
        var available = true
        var runningPIDs: [String: [pid_t]] = [StandaloneCaptionsFixture.defaultAppBundleID: [100]]
        /// The controller's `holdsCaptions`, which the app counts as audio in use.
        var holdsCaptions: () -> Bool = { false }
    }

    var stage = Stage()
    /// Each test posts its own workspace notifications.
    let workspaceCenter = NotificationCenter()
    let defaults: UserDefaults
    private let suiteName: String

    init(_ name: String) throws {
        suiteName = "\(name)-\(getpid())-\(UUID().uuidString)"
        defaults = try XCTUnwrap(DefaultsSuite.open(suiteName))
    }

    func remove() {
        DefaultsSuite.remove(suiteName)
    }

    /// `recorderStarted` says whether a recording's start went through,
    /// `captionRecordings` is `liveTranscriptionEnabled`, `onBuild` runs as the
    /// caption controller is built, `transcriptFile` saves captions to a file there
    /// (while `transcriptFileEnabled`, when given),
    /// and `engineSupportsLive` false leaves no caption backend to build.
    func makeCoordinator(
        recorderStarted: Bool = true, captionRecordings: Bool = true, engineSupportsLive: Bool = true,
        engineLanguage: @escaping () -> String? = { nil },
        transcriptFile: URL? = nil, transcriptFileEnabled: (() -> Bool)? = nil,
        onBuild: @escaping @MainActor () -> Void = {},
    ) -> LiveTranscriptionCoordinator {
        let coordinator = LiveTranscriptionCoordinator(
            captions: LiveCaptionsState(),
            liveEnabled: { captionRecordings },
            engineSupportsLive: { engineSupportsLive },
            engineLanguage: engineLanguage,
            verboseDiagnostics: { false },
            transcriptFileEnabled: transcriptFileEnabled ?? { transcriptFile != nil },
            transcriptDirectory: transcriptFile ?? AppPaths.liveTranscriptsDir,
            recorderStarted: { _ in recorderStarted },
            makeController: { engine, captions, language, _ in
                onBuild()
                return LiveTranscriptionController(
                    engine: engine,
                    vad: FluidVAD(threshold: 0.5),
                    captions: captions,
                    speakerMatcher: FakeLiveSpeakerMatcher(),
                    engineLanguage: language,
                    eouSessionFactory: { MockEouManager(loadError: nil) },
                    nemotronPipelineFactory: { _, _, _ in throw FakeLiveCaptureSession.StartFailed() },
                    verboseDiagnostics: { false },
                )
            },
        )
        coordinator.beginPrewarm(
            engineProvider: { MockStreamingEngine() },
            isRecording: { [stage] in stage.recording || stage.holdsCaptions() },
        )
        return coordinator
    }

    func makeSettings(appBundleID: String? = defaultAppBundleID) -> AppSettings {
        let settings = AppSettings(defaults: defaults)
        settings.standaloneCaptionsAppBundleID = appBundleID
        return settings
    }

    func make(
        settings: AppSettings? = nil, coordinator: LiveTranscriptionCoordinator? = nil,
        silenceHintDelay: Duration = .seconds(20),
        beginFinishingCaptions: (@MainActor () -> Task<Void, Never>)? = nil,
    ) -> (StandaloneCaptionsController, AppSettings) {
        let settings = settings ?? makeSettings()
        let controller = StandaloneCaptionsController(
            settings: settings,
            coordinator: coordinator ?? makeCoordinator(),
            isRecording: { [stage] in stage.recording },
            captionsAvailable: { [stage] in stage.available },
            makeCaptureSession: { [stage] configuration in
                stage.configurations.append(configuration)
                let session = FakeLiveCaptureSession()
                session.startError = stage.nextStartError
                stage.sessions.append(session)
                return session
            },
            resolveAppPIDs: { [stage] in stage.runningPIDs[$0] ?? [] },
            workspaceCenter: workspaceCenter,
            silenceHintDelay: silenceHintDelay,
            beginFinishingCaptions: beginFinishingCaptions,
        )
        stage.holdsCaptions = { [weak controller] in controller?.holdsCaptions == true }
        return (controller, settings)
    }
}
