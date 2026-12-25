import AppKit
import AudioTapLib
@testable import Core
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

    func testTurningOnCapturesTheChosenAppAndTheMicForTheSinksAlone() async throws {
        let (controller, settings) = make()
        settings.standaloneCaptionsIncludeMic = true

        controller.setEnabled(true)
        await controller.settled()

        let configuration = try XCTUnwrap(configurations.first)
        XCTAssertEqual(configurations.count, 1)
        XCTAssertNil(configuration.appOutputURL, "no audio file")
        XCTAssertNil(configuration.micOutputURL, "no audio file")
        XCTAssertEqual(configuration.pids, [100])
        XCTAssertEqual(configuration.liveOnlyChannels, [.app, .mic])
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
        XCTAssertEqual(configuration.pids, [42, 43])
        XCTAssertEqual(configuration.liveOnlyChannels, .app)
        XCTAssertNil(configuration.micLiveSink)
    }

    /// With no app chosen, captions refuse to start — even when "Include microphone"
    /// is on or a recording is running — and neither load models nor open a capture.
    func testNoAppChosenRefusesToStartEvenWithMicIncluded() async {
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, settings) = make(settings: fixture.makeSettings(appBundleID: nil), coordinator: coordinator)
        settings.standaloneCaptionsIncludeMic = true

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertTrue(configurations.isEmpty)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)
        XCTAssertEqual(coordinator.warmup, .idle, "no model loaded when unconfigured")

        stage.recording = true
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isWaitingForRecording)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)
    }

    /// Clearing the chosen app to None stops a running capture (or a queued wait)
    /// and says why; picking an app again clears that failure.
    func testClearingTheChosenAppStopsCaptionsAndPickingOneClearsTheFailure() async throws {
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, settings) = make(coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(controller.isCapturing)

        settings.standaloneCaptionsAppBundleID = nil
        for _ in 0 ..< 50 where controller.isEnabled || controller.isCapturing {
            await Task.yield()
            await controller.settled()
        }

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 1)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)
        XCTAssertEqual(coordinator.warmup, .idle)

        settings.standaloneCaptionsAppBundleID = StandaloneCaptionsFixture.defaultAppBundleID
        for _ in 0 ..< 50 where controller.failure != nil {
            await Task.yield()
        }
        XCTAssertNil(controller.failure)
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
        let settings = fixture.makeSettings(appBundleID: "com.example.player")
        stage.runningPIDs = ["com.example.player": [42], "com.example.browser": [99]]
        let switchApp: @MainActor () -> Void = { settings.standaloneCaptionsAppBundleID = "com.example.browser" }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, onBuild: switchApp)
        let (controller, _) = make(settings: settings, coordinator: coordinator)

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(try XCTUnwrap(configurations.first).pids, [99])
    }

    /// Clearing the chosen app mid-prepare refuses cleanly without opening a tap or leaving a transcript file.
    func testClearingTheChosenAppWhileTheCaptionsPrepareRefusesWithoutLeavingAFile() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = fixture.makeSettings(appBundleID: "com.example.player")
        stage.runningPIDs = ["com.example.player": [42]]
        let clearApp: @MainActor () -> Void = { settings.standaloneCaptionsAppBundleID = nil }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, transcriptFile: folder, onBuild: clearApp)
        let (controller, _) = make(settings: settings, coordinator: coordinator)

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertTrue(configurations.isEmpty)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)
        XCTAssertEqual(Self.files(in: folder), [])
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
            settings: fixture.makeSettings(),
            coordinator: fixture.makeCoordinator(),
            isRecording: { false },
            captionsAvailable: { true },
            needsModelDownload: { true },
            makeCaptureSession: { [stage] _ in
                let session = FakeLiveCaptureSession()
                stage.sessions.append(session)
                return session
            },
            resolveAppPIDs: { [stage] bundleID in
                ChromiumHelperFilter.Selection(kept: stage.runningPIDs[bundleID] ?? [])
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
        let settings = fixture.makeSettings()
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
            resolveAppPIDs: { [stage] bundleID in
                ChromiumHelperFilter.Selection(kept: stage.runningPIDs[bundleID] ?? [])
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
        let settings = fixture.makeSettings()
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
        let settings = fixture.makeSettings()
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
        // Held: left to itself the flush can be done before the test looks at it.
        let (flushed, finishFlush) = AsyncStream<Void>.makeStream()
        addTeardownBlock { finishFlush.finish() }
        let (controller, _) = fixture.make(coordinator: coordinator) {
            Task { for await _ in flushed {} }
        }
        controller.setEnabled(true)
        await controller.settled()

        controller.setEnabled(false)
        let settled = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
            await controller.settled()
        }, onTimeout: { finishFlush.finish() })

        XCTAssertTrue(settled, "turned off with the flush still held")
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
        XCTAssertNil(configurations.last?.micLiveSink, "No microphone restarts without the mic")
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

        settings.standaloneCaptionsAppBundleID = StandaloneCaptionsFixture.defaultAppBundleID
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
        addTeardownBlock {
            for continuation in releases {
                continuation.resume()
            }
            releases.removeAll()
        }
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
            let startSettled = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
                await controller.settled()
            }, onTimeout: {
                releases.forEach { $0.resume() }
                releases.removeAll()
            })
            XCTAssertTrue(startSettled, "start settled without hanging on a flush")
            controller.setEnabled(false)
            let stopSettled = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
                await controller.settled()
            }, onTimeout: {
                releases.forEach { $0.resume() }
                releases.removeAll()
            })
            XCTAssertTrue(stopSettled, "stop settled without hanging on a flush")
        }
        for _ in 0 ..< 50 where releases.count < 2 {
            await Task.yield()
        }
        XCTAssertEqual(flushes, 2)
        guard releases.count == 2 else { return }

        releases[0].resume()
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertTrue(controller.isFlushing, "the second flush still runs")

        releases[1].resume()
        releases.removeAll()
        for _ in 0 ..< 50 where controller.isFlushing {
            await Task.yield()
        }
        XCTAssertFalse(controller.isFlushing)
    }
}
