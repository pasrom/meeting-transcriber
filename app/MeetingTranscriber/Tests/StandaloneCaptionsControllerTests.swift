import AppKit
import AudioTapLib
import Foundation
@testable import MeetingTranscriber
import XCTest

/// Live captions without a recording: what the capture is opened
/// with, and when it starts, stops and restarts.
@MainActor
final class StandaloneCaptionsControllerTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: StandaloneCaptionsFixture!
    private var stage: StandaloneCaptionsFixture.Stage {
        fixture.stage
    }

    private var defaults: UserDefaults {
        fixture.defaults
    }

    private var workspaceCenter: NotificationCenter {
        fixture.workspaceCenter
    }

    private var sessions: [FakeLiveCaptureSession] {
        stage.sessions
    }

    private var configurations: [AudioCaptureConfiguration] {
        stage.configurations
    }

    override func setUp() async throws {
        try await super.setUp()
        fixture = try StandaloneCaptionsFixture("StandaloneCaptionsControllerTests")
    }

    override func tearDown() async throws {
        fixture?.remove()
        fixture = nil
        try await super.tearDown()
    }

    private func make(
        settings: AppSettings? = nil, coordinator: LiveTranscriptionCoordinator? = nil,
        silenceHintDelay: Duration = .seconds(20),
    ) -> (StandaloneCaptionsController, AppSettings) {
        fixture.make(settings: settings, coordinator: coordinator, silenceHintDelay: silenceHintDelay)
    }

    func testTurningOnCapturesAllSystemAudioAndTheMicForTheSinksAlone() async throws {
        let (controller, settings) = make()
        settings.standaloneCaptionsIncludeMic = true

        controller.setEnabled(true)
        await controller.settled()

        let configuration = try XCTUnwrap(configurations.first)
        XCTAssertEqual(configurations.count, 1)
        XCTAssertNil(configuration.appOutputURL, "no audio file")
        XCTAssertNil(configuration.micOutputURL, "no audio file")
        XCTAssertEqual(configuration.liveOnlyChannels, [.app, .mic])
        XCTAssertEqual(configuration.appTapScope, .systemWide)
        XCTAssertNotNil(configuration.appLiveSink)
        XCTAssertNotNil(configuration.micLiveSink)
        XCTAssertTrue(controller.isCapturing)
    }

    func testAChosenAppIsTappedByItsPIDsAndTheMicCanBeLeftOut() async throws {
        let (controller, settings) = make()
        settings.standaloneCaptionsAppBundleID = "com.example.player"
        settings.standaloneCaptionsIncludeMic = false
        stage.runningPIDs = ["com.example.player": [42, 43]]

        controller.setEnabled(true)
        await controller.settled()

        let configuration = try XCTUnwrap(configurations.first)
        XCTAssertEqual(configuration.appTapScope, .processes)
        XCTAssertEqual(configuration.pids, [42, 43])
        XCTAssertEqual(configuration.liveOnlyChannels, .app)
        XCTAssertNil(configuration.micLiveSink)
    }

    func testNoMicLeavesTheMicOutEvenWhenIncluded() async throws {
        let (controller, settings) = make()
        settings.standaloneCaptionsIncludeMic = true
        settings.noMic = true

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(try XCTUnwrap(configurations.first).liveOnlyChannels, .app)
    }

    func testAChosenAppThatIsNotRunningTurnsTheToggleOffWithAReason() async {
        let (controller, settings) = make()
        settings.standaloneCaptionsAppBundleID = "com.example.absent"

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertTrue(configurations.isEmpty)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.failure?.hasSuffix("is not running."), true)
    }

    func testAStartThatThrowsTurnsTheToggleOffWithAReason() async {
        let (controller, _) = make()
        stage.nextStartError = FakeLiveCaptureSession.StartFailed()

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertEqual(controller.failure, "Live captions could not start: no tap")
    }

    /// Nothing flushes a capture that never started, so the start releases the model itself.
    func testAStartThatThrowsReleasesTheModel() async {
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, _) = make(coordinator: coordinator)
        stage.nextStartError = FakeLiveCaptureSession.StartFailed()

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(coordinator.warmup, .idle)
    }

    /// A source change while the captions prepare finds no capture to restart,
    /// so the start reads the source after preparing.
    func testASourceChangeWhileTheCaptionsPrepareIsTheOneCaptured() async throws {
        let settings = AppSettings(defaults: defaults)
        settings.standaloneCaptionsAppBundleID = "com.example.player"
        stage.runningPIDs = ["com.example.player": [42]]
        let chooseAllAudio: @MainActor () -> Void = { settings.standaloneCaptionsAppBundleID = nil }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, onBuild: chooseAllAudio)
        let (controller, _) = make(settings: settings, coordinator: coordinator)

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(try XCTUnwrap(configurations.first).appTapScope, .systemWide)
    }

    /// A restart asked for while a start prepares (a source or backend change)
    /// is applied once that start has opened its capture.
    func testARestartAskedForDuringAStartIsApplied() async throws {
        var controller: StandaloneCaptionsController?
        let restart: @MainActor () -> Void = { controller?.restartIfCapturing() }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, onBuild: restart)
        controller = make(coordinator: coordinator).0

        controller?.setEnabled(true)
        await controller?.settled()

        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 1)
    }

    func testCaptionsThatCannotRunRefuseTheToggle() async {
        stage.available = false
        let (controller, _) = make()

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(configurations.isEmpty)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.unavailableMessage)
    }

    func testTurningOffStopsTheCapture() async throws {
        let (controller, _) = make()
        controller.setEnabled(true)
        await controller.settled()

        controller.setEnabled(false)
        await controller.settled()

        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 1)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertFalse(controller.holdsCaptions, "the flush finished too")
    }

    func testAQuickOffAndOnLeavesOneCaptureRunning() async {
        let (controller, _) = make()
        controller.setEnabled(true)
        controller.setEnabled(false)
        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(sessions.filter { $0.stops == 0 }.count, 1)
        XCTAssertTrue(controller.isCapturing)
    }

    func testStopForQuitStopsTheCapture() async throws {
        let (controller, _) = make()
        controller.setEnabled(true)
        await controller.settled()

        await controller.stopForQuit().value

        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 1)
        XCTAssertFalse(controller.isEnabled)
    }

    /// The quit waits on other work after this stop; nothing may restart them meanwhile.
    func testAfterTheQuitsStopTheyStayOff() async {
        let (controller, _) = make()
        await controller.stopForQuit().value

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertTrue(configurations.isEmpty)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.quittingMessage)
    }

    /// Standalone captions load the caption model themselves and drop it once off.
    func testTheyRunWithoutCaptionRecordingsAndReleaseTheModelAfter() async {
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, _) = make(coordinator: coordinator)
        XCTAssertEqual(coordinator.warmup, .idle)

        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(controller.isCapturing)
        XCTAssertNotEqual(coordinator.warmup, .idle)

        controller.setEnabled(false)
        await controller.settled()
        XCTAssertEqual(coordinator.warmup, .idle)
    }

    /// The menu cannot show the download alert, so it sends the user to Settings.
    func testTheMenuRefusesBeforeTheModelDownloadWasAgreedTo() async {
        let controller = StandaloneCaptionsController(
            settings: AppSettings(defaults: defaults),
            coordinator: fixture.makeCoordinator(),
            isRecording: { false },
            captionsAvailable: { true },
            needsModelDownload: { true },
            makeCaptureSession: { [stage] _ in
                let session = FakeLiveCaptureSession()
                stage.sessions.append(session)
                return session
            },
        )

        controller.setEnabled(true)
        await controller.settled()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.downloadMessage)

        controller.setEnabled(true, downloadConsented: true)
        await controller.settled()
        XCTAssertTrue(controller.isEnabled)
    }

    func testCaptionsThatStopBeingAvailableTurnOff() async throws {
        let settings = AppSettings(defaults: defaults)
        settings.liveTranscriptionEnabled = true
        let controller = StandaloneCaptionsController(
            settings: settings,
            coordinator: fixture.makeCoordinator(),
            isRecording: { false },
            captionsAvailable: { settings.liveTranscriptionEnabled },
            makeCaptureSession: { [stage] _ in
                let session = FakeLiveCaptureSession()
                stage.sessions.append(session)
                return session
            },
        )
        controller.setEnabled(true)
        await controller.settled()

        settings.liveTranscriptionEnabled = false
        for _ in 0 ..< 20 where controller.isEnabled {
            await Task.yield()
        }
        await controller.settled()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 1)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.turnedOffMessage)
    }
}

/// Standalone captions reacting to changes while they run: the chosen app
/// quitting, and settings that restart the capture.
extension StandaloneCaptionsControllerTests {
    func testTheChosenAppQuittingTurnsThemOffWithAReason() async throws {
        // Any app with a bundle ID stands in for the chosen one (xctest has none); only
        // the notification is posted, the app itself is untouched.
        let current = try XCTUnwrap(NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
        let bundleID = try XCTUnwrap(current.bundleIdentifier)
        stage.runningPIDs[bundleID] = [42]
        let (controller, settings) = make()
        settings.standaloneCaptionsAppBundleID = bundleID
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(controller.isCapturing)

        workspaceCenter.post(
            name: NSWorkspace.didTerminateApplicationNotification, object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: current],
        )
        await controller.settled()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 1)
        XCTAssertEqual(controller.failure, "\(current.localizedName ?? bundleID) quit.")
    }

    /// A tap without its permission hears only zeros, with no error (#524).
    func testOnlySilenceShowsAHintUntilSoundArrives() async throws {
        let (controller, _) = make(silenceHintDelay: .milliseconds(20))
        controller.setEnabled(true)
        await controller.settled()
        let sink = try XCTUnwrap(configurations.first?.appLiveSink)

        sink(LiveAudioBuffer(samples: [0, 0, 0], channelCount: 1, sampleRate: 16000, hostTime: 0))
        for _ in 0 ..< 500 where controller.silenceHint == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.silenceHint, StandaloneCaptionsController.silenceMessage)

        sink(LiveAudioBuffer(samples: [0, 0.1], channelCount: 1, sampleRate: 16000, hostTime: 0))
        for _ in 0 ..< 50 where controller.silenceHint != nil {
            await Task.yield()
        }
        XCTAssertNil(controller.silenceHint)
    }

    /// Waits for observation callbacks, which hop through a task, to reach the controller.
    private func waitForCaptures(_ count: Int, _ controller: StandaloneCaptionsController) async {
        for _ in 0 ..< 50 where configurations.count < count {
            await Task.yield()
            await controller.settled()
        }
    }

    func testChangingTheSourceOrMicRestartsTheCapture() async {
        stage.runningPIDs["com.example.player"] = [42]
        let (controller, settings) = make()
        controller.setEnabled(true)
        await controller.settled()

        settings.standaloneCaptionsAppBundleID = "com.example.player"
        await waitForCaptures(2, controller)
        XCTAssertEqual(configurations.last?.pids, [42])

        settings.standaloneCaptionsIncludeMic = true
        await waitForCaptures(3, controller)
        XCTAssertEqual(configurations.count, 3)
        XCTAssertNotNil(configurations.last?.micLiveSink)
        XCTAssertEqual(sessions.filter { $0.stops == 0 }.count, 1, "one capture at a time")
    }

    /// A re-warm deferred while capturing would otherwise wait until captions stop.
    func testAnEngineOrLanguageChangeRestartsTheCapture() async {
        let settings = AppSettings(defaults: defaults)
        let language: () -> String? = { [settings] in settings.parakeetLanguage }
        let coordinator = fixture.makeCoordinator(engineLanguage: language)
        let (controller, _) = make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()

        settings.parakeetLanguage = settings.parakeetLanguage == "de" ? "en" : "de"
        await waitForCaptures(2, controller)

        XCTAssertEqual(configurations.count, 2)
        XCTAssertTrue(controller.isCapturing)
        XCTAssertFalse(coordinator.needsRewarmWhenIdle, "the re-warm ran between stop and start")
    }

    /// With captions saved to a file, the restart still waits for the stop's flush.
    func testAChangeWhileSavingCaptionsRestartsAfterTheReWarm() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = AppSettings(defaults: defaults)
        let language: () -> String? = { [settings] in settings.parakeetLanguage }
        let coordinator = fixture.makeCoordinator(engineLanguage: language, transcriptFile: folder)
        let (controller, _) = make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(coordinator.hasOpenTranscriptFile)

        settings.parakeetLanguage = settings.parakeetLanguage == "de" ? "en" : "de"
        await waitForCaptures(2, controller)

        XCTAssertFalse(coordinator.needsRewarmWhenIdle, "the re-warm ran between stop and start")
    }

    /// With captions saved, the stop's flush is held for a quit to wait on.
    func testTurningOffWhileSavingCaptionsLeavesTheFlushForAQuit() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let coordinator = fixture.makeCoordinator(transcriptFile: folder)
        let (controller, _) = make(coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()

        controller.setEnabled(false)
        await controller.settled()

        XCTAssertTrue(controller.isFlushing)
        XCTAssertFalse(coordinator.transcriptEnds.isEmpty)
    }

    func testTheChosenMicDeviceIsOpenedAndAChangeRestarts() async {
        let (controller, settings) = make()
        settings.standaloneCaptionsIncludeMic = true
        settings.micDeviceUID = "dev-A"
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertEqual(configurations.last?.micDeviceUID, "dev-A")

        settings.micDeviceUID = "dev-B"
        await waitForCaptures(2, controller)
        XCTAssertEqual(configurations.last?.micDeviceUID, "dev-B")

        settings.noMic = true
        await waitForCaptures(3, controller)
        XCTAssertNil(configurations.last?.micLiveSink, "No Microphone restarts without the mic")
    }

    func testAnotherAppQuittingLeavesThemRunning() async throws {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier != nil }
        let chosen = try XCTUnwrap(apps.first)
        let other = try XCTUnwrap(apps.first { $0.bundleIdentifier != chosen.bundleIdentifier })
        let bundleID = try XCTUnwrap(chosen.bundleIdentifier)
        stage.runningPIDs[bundleID] = [42]
        let (controller, settings) = make()
        settings.standaloneCaptionsAppBundleID = bundleID
        controller.setEnabled(true)
        await controller.settled()

        workspaceCenter.post(
            name: NSWorkspace.didTerminateApplicationNotification, object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: other],
        )
        await controller.settled()

        XCTAssertTrue(controller.isCapturing)
        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 0)
    }

    /// A start that fails leaves no live transcript holding only its `start` line.
    func testAFailedStartLeavesNoTranscriptFile() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (controller, settings) = make(coordinator: fixture.makeCoordinator(transcriptFile: folder))
        settings.standaloneCaptionsAppBundleID = "com.example.gone"
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertEqual(Self.files(in: folder), [], "the chosen app is not running")

        settings.standaloneCaptionsAppBundleID = nil
        stage.nextStartError = FakeLiveCaptureSession.StartFailed()
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertNotNil(controller.failure)
        XCTAssertEqual(Self.files(in: folder), [], "the capture did not start")
    }

    private static func files(in folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    /// An earlier stop's flush that ends after a later stop leaves that later flush held.
    func testAnEarlierFlushEndingLateLeavesTheLaterOneFlushing() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var releases: [CheckedContinuation<Void, Never>] = []
        var flushes = 0
        // With captions saved a stop does not wait for its flush, so two can overlap.
        let coordinator = fixture.makeCoordinator(transcriptFile: folder)
        let (controller, _) = fixture.make(coordinator: coordinator) {
            flushes += 1
            return Task { @MainActor in
                await withCheckedContinuation { releases.append($0) }
            }
        }
        for _ in 0 ..< 2 {
            controller.setEnabled(true)
            await controller.settled()
            controller.setEnabled(false)
            await controller.settled()
        }
        for _ in 0 ..< 50 where releases.count < 2 {
            await Task.yield()
        }
        XCTAssertEqual(flushes, 2)

        releases[0].resume()
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertTrue(controller.isFlushing, "the second flush still runs")

        releases[1].resume()
        for _ in 0 ..< 50 where controller.isFlushing {
            await Task.yield()
        }
        XCTAssertFalse(controller.isFlushing)
    }

    /// `/v1/captions` reports the silence hint, and a start the caption models were
    /// not ready for as `.failed` (503) with its reason.
    func testTheStatusCarriesTheSilenceHint() async throws {
        let (controller, _) = make(silenceHintDelay: .milliseconds(20))
        controller.setEnabled(true)
        await controller.settled()
        let sink = try XCTUnwrap(configurations.first?.appLiveSink)

        sink(LiveAudioBuffer(samples: [0, 0, 0], channelCount: 1, sampleRate: 16000, hostTime: 0))
        for _ in 0 ..< 500 where controller.status.silenceHint == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.status.silenceHint, StandaloneCaptionsController.silenceMessage)
    }

    func testAStartBeforeTheCaptionModelsAreReadyFails() async {
        let (controller, _) = make(coordinator: fixture.makeCoordinator(engineSupportsLive: false))

        let outcome = await controller.apply(.start)

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(controller.status.failure, StandaloneCaptionsController.notReadyMessage)
        XCTAssertTrue(sessions.isEmpty)
    }
}
