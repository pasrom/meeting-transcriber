@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

@MainActor
final class VoiceEnrollmentTextTests: XCTestCase {
    func testThePickFileStageSaysWhatHappensInPlainWords() throws {
        let dbPath = try makeTempDirectory(prefix: "VoiceEnrollmentTextTests").appendingPathComponent("speakers.json")
        let view = VoiceEnrollmentView(
            matcher: SpeakerMatcher(dbPath: dbPath), diarizerFactory: { MockDiarization() }, onClose: {}, initialStage: .pickFile,
        )
        XCTAssertNoThrow(try view.inspect().find(
            text: "The app finds the speakers in the file and you name them. "
                + "Their voices are then recognized in later meetings.",
        ))
    }
}
