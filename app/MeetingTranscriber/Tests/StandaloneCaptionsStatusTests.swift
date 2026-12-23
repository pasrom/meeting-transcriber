import AudioTapLib
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// `/v1/captions` controller outcomes and status fields (`silenceHint`, not-ready).
@MainActor
final class StandaloneCaptionsStatusTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: StandaloneCaptionsFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try StandaloneCaptionsFixture("StandaloneCaptionsStatusTests")
    }

    override func tearDown() async throws {
        fixture?.remove()
        fixture = nil
        try await super.tearDown()
    }

    /// `/v1/captions` reports the silence hint once only zeros arrive past the delay.
    func testTheStatusCarriesTheSilenceHint() async throws {
        let (controller, _) = fixture.make(silenceHintDelay: .milliseconds(20))
        controller.setEnabled(true)
        await controller.settled()
        let sink = try XCTUnwrap(fixture.stage.configurations.first?.appLiveSink)

        sink(LiveAudioBuffer(samples: [0, 0, 0], channelCount: 1, sampleRate: 16000, hostTime: 0))
        for _ in 0 ..< 500 where controller.status.silenceHint == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.status.silenceHint, StandaloneCaptionsController.silenceMessage)
    }

    /// A start the caption models were not ready for reports `.failed` (503) with its reason.
    func testAStartBeforeTheCaptionModelsAreReadyFails() async {
        let noLive = { false }
        let (controller, _) = fixture.make(coordinator: fixture.makeCoordinator(engineSupportsLive: noLive))

        let outcome = await controller.apply(.start)

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(controller.status.failure, StandaloneCaptionsController.notReadyMessage)
        XCTAssertTrue(fixture.stage.sessions.isEmpty)
    }

    /// Every reason captions can be off says whether a change or a retry helps, so
    /// the status code does not follow from the message text.
    func testTheRemedyPicksTheOutcome() async {
        let stage = fixture.stage
        let (controller, settings) = fixture.make()

        stage.nextStartError = FakeLiveCaptureSession.StartFailed()
        let captureFailed = await controller.apply(.start)
        XCTAssertEqual(captureFailed, .failed)
        XCTAssertEqual(controller.lastFailure?.remedy, .retry)

        stage.nextStartError = nil
        settings.standaloneCaptionsIncludeMic = true
        stage.micAccessGranted = false
        let denied = await controller.apply(.start)
        XCTAssertEqual(denied, .refused)
        XCTAssertEqual(controller.status.failure, StandaloneCaptionsController.micDeniedMessage)
        XCTAssertEqual(controller.lastFailure?.remedy, .change)
    }

    /// With the microphone dialog unanswered, a start and a stop sent meanwhile both
    /// answer instead of holding their connections: the start gave up without being
    /// cancelled, the stop is done, as nothing captures and the toggle is off.
    func testRequestsGiveUpWhileTheMicrophoneDialogIsOpen() async {
        let dialog = MicDialog()
        addTeardownBlock { @MainActor in dialog.answer(false) }
        fixture.stage.onEnsureMicAccess = dialog.ask
        let settings = fixture.makeSettings()
        settings.standaloneCaptionsIncludeMic = true
        let (controller, _) = fixture.make(settings: settings, applyTimeout: .milliseconds(50))

        let start = await controller.apply(.start)
        XCTAssertEqual(start, .failed)
        XCTAssertTrue(controller.status.on, "still waiting for the answer")
        XCTAssertFalse(controller.status.capturing)
        XCTAssertNil(controller.status.failure)

        let stop = await controller.apply(.stop)
        XCTAssertEqual(stop, .changed)
        XCTAssertFalse(controller.status.on)
        let repeated = await controller.apply(.stop)
        XCTAssertEqual(repeated, .unchanged)

        controller.setEnabled(true)
        dialog.answer(true)
        await controller.settled()
        XCTAssertTrue(controller.status.capturing, "the answer still starts them")
    }

    /// A stop is done as well while a start that already prepared the captions waits:
    /// allowing the microphone afterwards opens nothing.
    func testAStopDuringTheLateMicrophoneDialogIsDone() async {
        let dialog = MicDialog()
        addTeardownBlock { @MainActor in dialog.answer(false) }
        fixture.stage.onEnsureMicAccess = dialog.ask
        let settings = fixture.makeSettings()
        let turnOnMic: @MainActor () -> Void = { settings.standaloneCaptionsIncludeMic = true }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, onBuild: turnOnMic)
        let (controller, _) = fixture.make(
            settings: settings, coordinator: coordinator, applyTimeout: .milliseconds(50),
        )
        controller.setEnabled(true)
        await waitFor({ dialog.isOpen }, timeout: .seconds(5))
        XCTAssertTrue(dialog.isOpen)

        let stop = await controller.apply(.stop)
        XCTAssertEqual(stop, .changed)

        dialog.answer(true)
        await controller.settled()
        XCTAssertTrue(fixture.stage.sessions.isEmpty)
        XCTAssertFalse(controller.status.on)
    }

    /// Nor does a stop fail because the last captions take longer than the limit to
    /// decode: the devices are closed by then. A start sent meanwhile still gives up.
    func testAStopIsDoneWhileItsCaptionsStillFlush() async throws {
        let (flushed, finishFlush) = AsyncStream<Void>.makeStream()
        addTeardownBlock { finishFlush.finish() }
        let (controller, _) = fixture.make(applyTimeout: .milliseconds(50)) {
            Task { for await _ in flushed {} }
        }
        controller.setEnabled(true)
        await controller.settled()
        let session = try XCTUnwrap(fixture.stage.sessions.first)

        let stop = await controller.apply(.stop)
        XCTAssertEqual(stop, .changed)
        XCTAssertTrue(controller.isFlushing, "the captions are still being decoded")
        XCTAssertEqual(session.stops, 1)

        let start = await controller.apply(.start)
        XCTAssertEqual(start, .failed)
    }

    /// A denial after a stop is not that stop's failure, nor the start's: the stop reversed it.
    func testADenialAfterAStopFailsNeitherRequest() async {
        let dialog = MicDialog()
        fixture.stage.onEnsureMicAccess = dialog.ask
        let settings = fixture.makeSettings()
        settings.standaloneCaptionsIncludeMic = true
        let (controller, _) = fixture.make(settings: settings)

        await assertAStopOverridesTheDenial(controller, dialog)
    }

    /// The same when the microphone was turned on only while the captions were prepared.
    func testALateDenialAfterAStopFailsNeitherRequest() async {
        let dialog = MicDialog()
        fixture.stage.onEnsureMicAccess = dialog.ask
        let settings = fixture.makeSettings()
        // Built during `prepareSinks`, after the first microphone check.
        let turnOnMic: @MainActor () -> Void = { settings.standaloneCaptionsIncludeMic = true }
        let coordinator = fixture.makeCoordinator(captionRecordings: false, onBuild: turnOnMic)
        let (controller, _) = fixture.make(settings: settings, coordinator: coordinator)

        await assertAStopOverridesTheDenial(controller, dialog)
    }

    /// Nor is it their failure when the caption models turn out not to be ready after the stop.
    func testNotReadyAfterAStopFailsNeitherRequest() async {
        var stop: (() -> Void)?
        let noLiveAfterAStop: () -> Bool = {
            stop?()
            stop = nil
            return false
        }
        let (controller, _) = fixture.make(coordinator: fixture.makeCoordinator(engineSupportsLive: noLiveAfterAStop))
        stop = { controller.setEnabled(false) }

        let start = await controller.apply(.start)
        XCTAssertNil(stop, "the stop landed while the captions were prepared")
        XCTAssertEqual(start, .superseded)
        XCTAssertNil(controller.status.failure)
    }

    private func assertAStopOverridesTheDenial(
        _ controller: StandaloneCaptionsController, _ dialog: MicDialog, line: UInt = #line,
    ) async {
        let start = Task { await controller.apply(.start) }
        await waitFor({ dialog.isOpen }, timeout: .seconds(5))
        XCTAssertTrue(dialog.isOpen, line: line)
        let stop = Task { await controller.apply(.stop) }
        await waitFor({ !controller.isEnabled }, timeout: .seconds(5))
        dialog.answer(false)

        let outcomes = await (start.value, stop.value)
        XCTAssertEqual(outcomes.0, .superseded, line: line)
        XCTAssertEqual(outcomes.1, .changed, line: line)
        XCTAssertNil(controller.status.failure, line: line)
    }
}

/// A microphone permission dialog that stays open until the test answers it.
@MainActor
private final class MicDialog {
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    var isOpen: Bool {
        !waiting.isEmpty
    }

    func ask() async -> Bool {
        await withCheckedContinuation { waiting.append($0) }
    }

    func answer(_ granted: Bool) {
        let answered = waiting
        waiting = []
        for continuation in answered {
            continuation.resume(returning: granted)
        }
    }
}
