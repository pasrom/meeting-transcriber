@testable import Core
@testable import SpeechProcessing
import XCTest

/// When a requested Parakeet checkpoint is taken, as a value type: no engine,
/// no model, no waiting.
final class ParakeetCheckpointSwitchTests: XCTestCase {
    private var checkpoint = ParakeetCheckpointSwitch()

    func testStartsOnV3() {
        XCTAssertEqual(checkpoint.current, .v3)
    }

    func testARequestWithNothingDecodingIsTakenAtOnce() {
        XCTAssertTrue(checkpoint.request(.ultra))
        XCTAssertEqual(checkpoint.current, .ultra)
    }

    func testRequestingTheCurrentCheckpointChangesNothing() {
        XCTAssertFalse(checkpoint.request(.v3))
    }

    func testARequestDuringADecodeIsTakenWhenItEnds() {
        checkpoint.beginDecode()
        XCTAssertFalse(checkpoint.request(.ultra))
        XCTAssertEqual(checkpoint.current, .v3)

        XCTAssertTrue(checkpoint.endDecode())
        XCTAssertEqual(checkpoint.current, .ultra)
    }

    /// A caption chunk can decode beside a queue job.
    func testOverlappingDecodesHoldTheSwitchUntilTheLastOneEnds() {
        checkpoint.beginDecode()
        checkpoint.beginDecode()
        _ = checkpoint.request(.ultra)

        XCTAssertFalse(checkpoint.endDecode())
        XCTAssertEqual(checkpoint.current, .v3, "taken while the other decode was still running")

        XCTAssertTrue(checkpoint.endDecode())
        XCTAssertEqual(checkpoint.current, .ultra)
    }

    func testARequestTakenBackDuringADecodeChangesNothing() {
        checkpoint.beginDecode()
        _ = checkpoint.request(.ultra)
        _ = checkpoint.request(.v3)

        XCTAssertFalse(checkpoint.endDecode())
        XCTAssertEqual(checkpoint.current, .v3)
    }

    func testADecodeEndingWithoutARequestChangesNothing() {
        checkpoint.beginDecode()
        XCTAssertFalse(checkpoint.endDecode())
        XCTAssertEqual(checkpoint.current, .v3)
    }
}
