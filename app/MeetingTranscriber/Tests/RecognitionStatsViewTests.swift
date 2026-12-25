@testable import MeetingTranscriber
@testable import SpeechProcessing
import ViewInspector
import XCTest

@MainActor
final class RecognitionStatsViewTests: XCTestCase {
    func testViewRendersEmpty() throws {
        let tmp = makeTempFile(suffix: ".jsonl")

        let view = try RecognitionStatsView(settings: makeIsolatedSettings(), log: RecognitionStatsLog(path: tmp))
        XCTAssertNoThrow(try view.inspect())
    }
}
