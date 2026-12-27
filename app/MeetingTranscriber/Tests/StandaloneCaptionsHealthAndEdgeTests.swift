import AppKit
import AudioTapLib
@testable import Core
import Foundation
@testable import MeetingTranscriber
import XCTest

/// Permission checks, session health flags, helper diagnostics, and start-race
/// edge cases for `StandaloneCaptionsController`.
@MainActor
final class StandaloneCaptionsHealthAndEdgeTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: StandaloneCaptionsFixture!
    private var stage: StandaloneCaptionsFixture.Stage {
        fixture.stage
    }

    private var sessions: [FakeLiveCaptureSession] {
        stage.sessions
    }

    private var configurations: [AudioCaptureConfiguration] {
        stage.configurations
    }

    override func setUp() async throws {
        try await super.setUp()
        fixture = try StandaloneCaptionsFixture("StandaloneCaptionsHealthAndEdgeTests")
    }

    override func tearDown() async throws {
        fixture?.remove()
        fixture = nil
        try await super.tearDown()
    }

    private func make(
        settings: AppSettings? = nil, coordinator: LiveTranscriptionCoordinator? = nil,
        notifier: any AppNotifying = SilentNotifier(),
        silenceHintDelay: Duration = .seconds(20),
        healthCheckInterval: Duration = .seconds(1),
    ) -> (StandaloneCaptionsController, AppSettings) {
        fixture.make(
            settings: settings, coordinator: coordinator, notifier: notifier,
            silenceHintDelay: silenceHintDelay, healthCheckInterval: healthCheckInterval,
        )
    }

    private static func files(in folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    /// Sound arriving before `silenceHintDelay` prevents the silence hint from firing afterwards.
    func testSoundBeforeDelaySuppressesSilenceHint() async throws {
        let (controller, _) = make(silenceHintDelay: .milliseconds(30))
        controller.setEnabled(true)
        await controller.settled()
        let sink = try XCTUnwrap(configurations.first?.appLiveSink)

        sink(LiveAudioBuffer(samples: [0.2], channelCount: 1, sampleRate: 16000, hostTime: 0))
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertNil(controller.silenceHint)
    }

    /// Microphone permission is requested only when Include microphone is active,
    /// and a denied permission refuses cleanly without opening a capture or file.
    func testMicPermissionCheckedOnlyWithMicAndRefusesWhenDenied() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, transcriptFile: folder)
        let (controller, settings) = make(coordinator: coordinator)

        stage.micAccessGranted = false
        settings.standaloneCaptionsIncludeMic = true
        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(stage.micAccessChecks, 1)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.micDeniedMessage)
        XCTAssertEqual(Self.files(in: folder), [])
        XCTAssertEqual(coordinator.warmup, .idle)

        settings.standaloneCaptionsIncludeMic = false
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertEqual(stage.micAccessChecks, 1)
        XCTAssertTrue(controller.isCapturing)
    }

    /// Turning off while waiting on the microphone permission prompt opens no capture.
    func testTurningOffWhileWaitingForMicPermissionOpensNothing() async {
        var releasePrompt: CheckedContinuation<Bool, Never>?
        addTeardownBlock { releasePrompt?.resume(returning: false) }
        stage.onEnsureMicAccess = {
            await withCheckedContinuation { releasePrompt = $0 }
        }
        let (controller, settings) = make()
        settings.standaloneCaptionsIncludeMic = true

        controller.setEnabled(true)
        for _ in 0 ..< 50 where releasePrompt == nil {
            await Task.yield()
        }
        controller.setEnabled(false)
        releasePrompt?.resume(returning: true)
        releasePrompt = nil
        await controller.settled()

        XCTAssertTrue(configurations.isEmpty)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertNil(controller.failure)
    }

    /// Left-out Chromium helpers from `resolveAppPIDs` reach the capture configuration.
    func testDroppedHelpersArePassedToCaptureConfiguration() async throws {
        let helper = DroppedHelper(pid: 777, name: "Google Chrome Helper (Renderer)", role: "Helper (Renderer)")
        stage.droppedHelpers[StandaloneCaptionsFixture.defaultAppBundleID] = [helper]
        let (controller, _) = make()

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(try XCTUnwrap(configurations.first).droppedHelpers, [helper])
    }

    /// Captions of Phone or FaceTime have to hear the daemon that carries the
    /// call, as a recording does (issue #1148).
    func testTheCallAudioProcessIsPassedToCaptureConfiguration() async throws {
        stage.callAudioBundleIDs[StandaloneCaptionsFixture.defaultAppBundleID] = ["com.example.daemon"]
        let (controller, _) = make()

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(try XCTUnwrap(configurations.first).callAudioBundleIDs, ["com.example.daemon"])
    }

    /// App capture giving up stops captions with a failure instead of leaving a dead capture on.
    func testAppCaptureGiveUpStopsCaptionsWithFailure() async throws {
        let (controller, _) = make(healthCheckInterval: .milliseconds(10))
        controller.setEnabled(true)
        await controller.settled()
        let session = try XCTUnwrap(sessions.first)

        session.appCaptureGaveUp = true
        await waitFor({ !controller.isCapturing && !controller.isEnabled }, timeout: .seconds(5))

        XCTAssertEqual(controller.failure, StandaloneCaptionsController.appGaveUpMessage)
        XCTAssertEqual(controller.lastFailure?.remedy, .retry)
        XCTAssertEqual(session.stops, 1)
    }

    /// App capture that never started stops captions with its own reason.
    func testAppCaptureThatNeverStartedStopsCaptionsWithItsReason() async throws {
        let (controller, _) = make(healthCheckInterval: .milliseconds(10))
        controller.setEnabled(true)
        await controller.settled()
        let session = try XCTUnwrap(sessions.first)

        session.appCaptureStartFailure = .error("Likely missing permission.")
        session.appCaptureGaveUp = true
        await waitFor({ !controller.isCapturing && !controller.isEnabled }, timeout: .seconds(5))

        XCTAssertEqual(controller.failure, "Live captions stopped. App audio could not be started. Likely missing permission.")
        XCTAssertEqual(controller.lastFailure?.remedy, .retry)
    }

    /// Mic give-up and raw-array flags surface in `silenceHint` (without being cleared by app sound).
    func testMicGiveUpAndRawArraySurfaceInHintsAndNotify() async throws {
        let notifier = RecordingNotifier()
        let (controller, settings) = make(notifier: notifier, healthCheckInterval: .milliseconds(10))
        settings.standaloneCaptionsIncludeMic = true
        controller.setEnabled(true)
        await controller.settled()
        let session = try XCTUnwrap(sessions.first)
        let sink = try XCTUnwrap(configurations.first?.appLiveSink)

        session.micEnteredRawArrayState = true
        session.micOnRawArray = true
        await waitFor({ controller.silenceHint == StandaloneCaptionsController.micRawArrayMessage }, timeout: .seconds(5))
        XCTAssertEqual(notifier.calls.last?.title, ChannelHealthController.micRawArrayAlert.title)

        // Switching back to 1ch clears the live raw-array hint without re-notifying.
        session.micOnRawArray = false
        await waitFor({ controller.silenceHint == nil }, timeout: .seconds(5))
        XCTAssertEqual(notifier.calls.count, 1)

        // App sound arrives first, then mic gives up: hint stays visible.
        sink(LiveAudioBuffer(samples: [0.3], channelCount: 1, sampleRate: 16000, hostTime: 0))
        session.micCaptureStartTimedOut = true
        session.micCaptureGaveUp = true
        await waitFor({ controller.silenceHint == StandaloneCaptionsController.micStartTimedOutMessage }, timeout: .seconds(5))

        controller.evaluateSessionHealth(session, includeMic: false)
        XCTAssertNil(controller.silenceHint)
    }

    /// Changing the pinned mic device or No microphone does not restart an app-only capture.
    func testMicDeviceOrNoMicChangeDoesNotRestartAppOnlyCapture() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (controller, settings) = make(coordinator: fixture.makeCoordinator(transcriptFile: folder))
        settings.standaloneCaptionsIncludeMic = false
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertEqual(sessions.count, 1)
        let filesBefore = Self.files(in: folder)
        XCTAssertEqual(filesBefore.count, 1)

        settings.micDeviceUID = "dev-B"
        settings.noMic = true
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        await controller.settled()

        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.stops, 0)
        XCTAssertEqual(Self.files(in: folder), filesBefore)
    }

    /// When `prepareSinks` returns nil (models unavailable), start fails cleanly with `notReadyMessage`.
    func testPrepareSinksNilFailsWithNotReadyMessage() async {
        let coordinator = fixture.makeCoordinator(
            captionRecordings: false,
            engineSupportsLive: { false },
            engineLanguage: { "id" },
        )
        let (controller, _) = make(coordinator: coordinator)

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.notReadyMessage)
        XCTAssertTrue(configurations.isEmpty)
    }

    /// Turning captions off while `prepareSinks` + follow-up mic check are in flight discards the
    /// newly opened transcript file and opens no capture session.
    func testTurningOffDuringPrepareSinksDiscardsTranscriptAndOpensNoCapture() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var controller: StandaloneCaptionsController?
        var settings: AppSettings?
        let turnOnMic: @MainActor () -> Void = { settings?.standaloneCaptionsIncludeMic = true }
        let coordinator = fixture.makeCoordinator(
            captionRecordings: false, transcriptFile: folder, onBuild: turnOnMic,
        )
        let built = make(coordinator: coordinator)
        controller = built.0
        settings = built.1
        stage.onEnsureMicAccess = {
            controller?.setEnabled(false)
            return true
        }

        built.0.setEnabled(true)
        await built.0.settled()

        XCTAssertTrue(configurations.isEmpty)
        XCTAssertFalse(built.0.isCapturing)
        XCTAssertEqual(Self.files(in: folder), [])
        XCTAssertEqual(coordinator.warmup, .idle)
    }

    /// Turning Include microphone on during `prepareSinks` still checks mic permission and refuses if denied.
    func testTurningMicOnDuringPrepareRefusesWhenDenied() async {
        let settings = fixture.makeSettings()
        settings.standaloneCaptionsIncludeMic = false
        let turnOnMic: @MainActor () -> Void = { settings.standaloneCaptionsIncludeMic = true }
        let coordinator = fixture.makeCoordinator(
            captionRecordings: false, onBuild: turnOnMic,
        )
        let (controller, _) = make(settings: settings, coordinator: coordinator)
        stage.micAccessGranted = false

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(stage.micAccessChecks, 1)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.micDeniedMessage)
        XCTAssertTrue(configurations.isEmpty, "the microphone never opens without permission")
    }

    /// The microphone switched on while the captions prepare asks for permission in a second
    /// dialog; `whileAsking` runs while that dialog is open, and the user then answers `granted`.
    private func startWithMicTurnedOnDuringPrepare(
        granted: Bool = true,
        whileAsking: @escaping @MainActor (AppSettings) -> Void,
    ) async -> StandaloneCaptionsController {
        let settings = fixture.makeSettings()
        settings.micDeviceUID = "dev-A"
        settings.standaloneCaptionsIncludeMic = false
        var preparing = false
        let turnOnMic: @MainActor () -> Void = {
            preparing = true
            settings.standaloneCaptionsIncludeMic = true
        }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, onBuild: turnOnMic)
        let (controller, _) = make(settings: settings, coordinator: coordinator)
        stage.onEnsureMicAccess = { [stage] in
            // The restart queued by the settings change may ask again.
            guard stage.micAccessChecks == 1 else { return granted }
            XCTAssertTrue(preparing, "test premise: the check before the preparation did not ask")
            whileAsking(settings)
            return granted
        }

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertGreaterThanOrEqual(stage.micAccessChecks, 1, "test premise: the late check asked")
        return controller
    }

    private func assertNoSessionHadTheMicrophone(line: UInt = #line) {
        XCTAssertFalse(configurations.isEmpty, "captions run on the app alone", line: line)
        for configuration in configurations {
            XCTAssertEqual(configuration.liveOnlyChannels, .app, line: line)
            XCTAssertNil(configuration.micLiveSink, line: line)
            XCTAssertNil(configuration.micDeviceUID, line: line)
        }
    }

    /// Include microphone switched off while the permission dialog is open: access is
    /// granted, but the microphone must not open, not even until a restart corrects it.
    func testTurningMicOffWhileAskingDuringPrepareOpensNoMicrophone() async {
        let controller = await startWithMicTurnedOnDuringPrepare { $0.standaloneCaptionsIncludeMic = false }

        XCTAssertTrue(controller.isCapturing)
        assertNoSessionHadTheMicrophone()
    }

    /// The same with No microphone picked in the Audio settings.
    func testPickingNoMicrophoneWhileAskingDuringPrepareOpensNoMicrophone() async {
        let controller = await startWithMicTurnedOnDuringPrepare { $0.noMic = true }

        XCTAssertTrue(controller.isCapturing)
        assertNoSessionHadTheMicrophone()
    }

    /// Another device picked while the dialog is open is the one that opens.
    func testChangingMicDeviceWhileAskingDuringPrepareOpensTheNewDevice() async {
        _ = await startWithMicTurnedOnDuringPrepare { $0.micDeviceUID = "dev-B" }

        XCTAssertEqual(configurations.first?.micDeviceUID, "dev-B")
        XCTAssertEqual(configurations.first?.liveOnlyChannels, [.app, .mic])
    }

    /// Refusing access for a microphone switched off meanwhile leaves captions on the app alone.
    func testRefusingAccessForAMicTurnedOffDuringPrepareKeepsCaptions() async {
        let controller = await startWithMicTurnedOnDuringPrepare(granted: false) { settings in
            settings.standaloneCaptionsIncludeMic = false
        }

        XCTAssertNil(controller.failure)
        XCTAssertTrue(controller.isCapturing)
        assertNoSessionHadTheMicrophone()
    }

    /// The first dialog, before the captions prepare, follows the same rules.
    func testTurningMicOffWhileAskingFirstOpensNoMicrophone() async {
        for granted in [true, false] {
            stage.sessions = []
            stage.configurations = []
            let settings = fixture.makeSettings()
            settings.micDeviceUID = "dev-A"
            settings.standaloneCaptionsIncludeMic = true
            let (controller, _) = make(settings: settings)
            stage.onEnsureMicAccess = {
                settings.standaloneCaptionsIncludeMic = false
                return granted
            }

            controller.setEnabled(true)
            await controller.settled()

            XCTAssertNil(controller.failure, "granted: \(granted)")
            XCTAssertTrue(controller.isCapturing, "granted: \(granted)")
            assertNoSessionHadTheMicrophone()
        }
    }

    /// Switched off while asking, refused, then switched on again during the preparation: the
    /// refused request does not count as asked, so the microphone is checked again.
    func testMicTurnedBackOnAfterARefusalIsCheckedAgain() async {
        let settings = fixture.makeSettings()
        settings.standaloneCaptionsIncludeMic = true
        let turnOnMic: @MainActor () -> Void = { settings.standaloneCaptionsIncludeMic = true }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, onBuild: turnOnMic)
        let (controller, _) = make(settings: settings, coordinator: coordinator)
        stage.onEnsureMicAccess = { [stage] in
            if stage.micAccessChecks == 1 { settings.standaloneCaptionsIncludeMic = false }
            return false
        }

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertEqual(stage.micAccessChecks, 2)
        XCTAssertTrue(configurations.isEmpty, "the microphone never opens without permission")
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.micDeniedMessage)
    }

    /// Clearing the chosen app before `startCapture` executes hits the start-of-`startCapture` guard.
    func testClearingAppBeforeQueuedStartCaptureExecutesRefusesWithoutCapture() async {
        var releaseFlush: CheckedContinuation<Void, Never>?
        addTeardownBlock { releaseFlush?.resume() }
        let (controller, settings) = fixture.make {
            Task { @MainActor in
                await withCheckedContinuation { releaseFlush = $0 }
            }
        }
        controller.setEnabled(true)
        await controller.settled()
        controller.setEnabled(false)
        for _ in 0 ..< 50 where releaseFlush == nil {
            await Task.yield()
        }

        // Queue a new start behind the held flush, then clear the app before it runs.
        controller.setEnabled(true)
        settings.standaloneCaptionsAppBundleID = nil
        releaseFlush?.resume()
        releaseFlush = nil
        await controller.settled()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)
        XCTAssertEqual(sessions.count, 1)
    }

    /// Direct checks on `runningAppSelection` and `appName` for running, installed, and unknown bundles.
    func testRunningAppSelectionAndAppNameHelpers() {
        XCTAssertTrue(StandaloneCaptionsController.runningAppSelection(bundleID: "com.example.not-running-app").kept.isEmpty)
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
            XCTAssertFalse(StandaloneCaptionsController.runningAppSelection(bundleID: "com.apple.finder").kept.isEmpty)
            XCTAssertEqual(StandaloneCaptionsController.appName(bundleID: "com.apple.finder"), finder.localizedName)
        }
        XCTAssertEqual(StandaloneCaptionsController.appName(bundleID: "com.example.unknown-bundle"), "com.example.unknown-bundle")
        if let textEditURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            let expected = FileManager.default.displayName(atPath: textEditURL.path).replacingOccurrences(of: ".app", with: "")
            XCTAssertEqual(StandaloneCaptionsController.appName(bundleID: "com.apple.TextEdit"), expected)
        }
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

        fixture.workspaceCenter.post(
            name: NSWorkspace.didTerminateApplicationNotification, object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: other],
        )
        await controller.settled()

        XCTAssertTrue(controller.isCapturing)
        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 0)
    }
}
