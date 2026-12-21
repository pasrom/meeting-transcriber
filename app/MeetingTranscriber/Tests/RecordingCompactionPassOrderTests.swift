@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// What waits for the compactor's next pass: the user's run and the kinds
/// automatic requests owe are kept apart, so neither swallows the other.
/// Pure: the queued requests are a plain list here.
final class RecordingCompactionPassOrderTests: XCTestCase {
    private typealias Request = RecordingCompactionPlan.Request

    private func drain(_ requests: [Request]) -> [[Request]] {
        var rest = requests
        var passes: [[Request]] = []
        while !rest.isEmpty {
            passes.append(RecordingCompactionPlan.nextPass(from: &rest))
        }
        return passes
    }

    func testTheUserRunGoesBeforeTheAutomaticFLACPassItCovers() {
        let queued = RecordingCompactionPlan.joined([.awaiting(.flac)], [.everyEntry])

        XCTAssertEqual(drain(queued), [[.everyEntry], [.awaiting(.flac)]])
    }

    /// A kind other than FLAC (dropping a mix the tracks rebuild) is owed
    /// on its own, is never merged into the user's run, and keeps its place
    /// ahead of every encode; each request runs once.
    func testEveryOwedKindKeepsItsOwnPassAndItsPlace() {
        var queued = RecordingCompactionPlan.joined([.everyEntry], [.awaiting(.flac)])
        queued = RecordingCompactionPlan.joined(queued, [.awaiting(.mixDrop)])
        queued = RecordingCompactionPlan.joined(queued, [.awaiting(.flac)])

        XCTAssertEqual(drain(queued), [[.awaiting(.mixDrop)], [.everyEntry], [.awaiting(.flac)]])
    }

    /// Without the user's run the automatic requests stay one pass, in their
    /// own order, as they ran before the user's run existed.
    func testTheAutomaticRequestsStayOnePass() {
        let queued = RecordingCompactionPlan.joined([], RecordingCompactionPlan.automaticRequests)

        XCTAssertEqual(drain(queued), [RecordingCompactionPlan.automaticRequests])
    }

    func testNoPassIsTakenFromAnEmptyQueue() {
        var empty: [Request] = []
        XCTAssertEqual(RecordingCompactionPlan.nextPass(from: &empty), [])
    }
}
