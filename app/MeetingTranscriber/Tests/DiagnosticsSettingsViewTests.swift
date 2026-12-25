@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

@MainActor
final class DiagnosticsSettingsViewTests: XCTestCase {
    func testDiagnosticsShowsFfmpegStatus() throws {
        let view = try DiagnosticsSettingsView(
            settings: makeIsolatedSettings(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
        )
        XCTAssertNoThrow(try view.inspect().find(section: .tools).find(text: "ffmpeg"))
    }
}
