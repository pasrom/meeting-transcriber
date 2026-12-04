import AudioTapLib
@testable import MeetingTranscriber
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
}
