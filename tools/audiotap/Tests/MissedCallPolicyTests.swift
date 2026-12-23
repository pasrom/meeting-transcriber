@testable import AudioTapLib
import CoreAudio
import XCTest

/// When a capture that has delivered nothing is taken to miss a call that
/// another process carries (issue #1148), and above all when not.
final class MissedCallPolicyTests: XCTestCase {
    private let call = RunningCall(process: .init(objectID: 90, pid: 9, bundleID: "com.example.caller"), appName: "Caller")
    private let otherCall = RunningCall(process: .init(objectID: 91, pid: 10, bundleID: "com.example.other"), appName: "Other")

    private func tapped(_ output: ProcessOutputState.Reading<Bool> = .value(false)) -> [ProcessOutputState] {
        [ProcessOutputState(process: TappedProcess(pid: 1, audioObjectID: 11), isRunningOutput: output, outputDevices: .value([]))]
    }

    private struct Activity {
        let calls: [RunningCall]
        var input: ProcessOutputState.Reading<Bool> = .value(false)
    }

    private func verdicts(_ readings: [([ProcessOutputState], Activity)]) -> [MissedCallPolicy.Verdict] {
        var policy = MissedCallPolicy()
        return readings.map { note($0.0, $0.1, in: &policy) }
    }

    private func note(
        _ tapped: [ProcessOutputState], _ activity: Activity, in policy: inout MissedCallPolicy, tap: AudioObjectID = 8,
    ) -> MissedCallPolicy.Verdict {
        policy.note(tap: tap, tapped: tapped, tappedInput: { [activity.input] }, untappedCalls: { activity.calls })
    }

    func testACallSeenTwiceInARowIsReportedOnce() {
        let reading = (tapped(), Activity(calls: [call]))
        XCTAssertEqual(verdicts([reading, reading, reading]), [.suspected([call]), .missed([call]), .quiet])
    }

    /// Two readings of two different processes are not one call.
    func testAnotherProcessAtTheSecondReadingStartsOver() {
        XCTAssertEqual(
            verdicts([(tapped(), Activity(calls: [call])), (tapped(), Activity(calls: [otherCall])), (tapped(), Activity(calls: [call, otherCall]))]),
            [.suspected([call]), .suspected([otherCall]), .missed([otherCall])],
        )
    }

    /// Neither do two readings with a gap: a short one was a dictation or a
    /// voice message.
    func testAGapBetweenTheReadingsStartsOver() {
        XCTAssertEqual(
            verdicts([(tapped(), Activity(calls: [call])), (tapped(), Activity(calls: [])), (tapped(), Activity(calls: [call]))]),
            [.suspected([call]), .quiet, .suspected([call])],
        )
    }

    /// The recorded app is ringing, or nobody is on the phone: nothing runs
    /// both, so nothing is said however long it lasts.
    func testWithoutAProcessThatRunsBothNothingIsReported() {
        XCTAssertEqual(verdicts(Array(repeating: (tapped(), Activity(calls: [])), count: 5)), Array(repeating: .quiet, count: 5))
    }

    /// A tap whose process renders and which delivers nothing is a broken
    /// tap, not a recording of the wrong app.
    func testATappedProcessThatRendersIsNotAMissedCall() {
        let reading = (tapped(.value(true)), Activity(calls: [call]))
        XCTAssertEqual(verdicts([reading, reading]), [.quiet, .quiet])
    }

    /// The recorded app holds the microphone: it is in a call or a lobby of
    /// its own, and the other process is somebody else's business.
    func testATappedProcessThatRunsInputIsNotAMissedCall() {
        let reading = (tapped(), Activity(calls: [call], input: .value(true)))
        XCTAssertEqual(verdicts([reading, reading]), [.quiet, .quiet])
    }

    func testWhatCouldNotBeReadCountsAgainstReporting() {
        let output = (tapped(.failed(-1)), Activity(calls: [call]))
        let input = (tapped(), Activity(calls: [call], input: .failed(-1)))
        let none = ([ProcessOutputState](), Activity(calls: [call]))
        for reading in [output, input, none] {
            XCTAssertEqual(verdicts([reading, reading]), [.quiet, .quiet])
        }
    }

    /// What the fault monitor goes by after the report: whether the evidence is
    /// gone, not that it was there once. One reading without it is a pause or a
    /// failed read, and would let "no buffers" through on top.
    func testAfterTheReportItStandsUntilTheEvidenceIsGoneTwiceInARow() {
        var policy = MissedCallPolicy()
        let missing = Activity(calls: [call])
        _ = note(tapped(), missing, in: &policy)
        XCTAssertEqual(policy.missing, [])
        _ = note(tapped(), missing, in: &policy)
        XCTAssertEqual(policy.missing, [call])
        XCTAssertEqual(note(tapped(), missing, in: &policy), .quiet)
        XCTAssertEqual(policy.missing, [call], "said once, still true")

        let without: [([ProcessOutputState], Activity)] = [
            (tapped(), Activity(calls: [])),
            (tapped(), Activity(calls: [otherCall])),
            (tapped(.failed(-1)), missing),
            (tapped(.value(true)), missing),
        ]
        for (index, reading) in without.enumerated() {
            _ = note(reading.0, reading.1, in: &policy)
            XCTAssertEqual(policy.missing, [call], "one reading without it, \(index)")
            _ = note(tapped(), missing, in: &policy)
            XCTAssertEqual(policy.missing, [call], "back again, \(index)")
        }

        _ = note(tapped(.value(true)), missing, in: &policy)
        _ = note(tapped(.value(true)), missing, in: &policy)
        XCTAssertEqual(policy.missing, [], "the recorded app plays, so this is about its own tap")
        _ = note(tapped(), missing, in: &policy)
        XCTAssertEqual(policy.missing, [call], "and back at one reading")
    }

    /// A rebuild can put minutes between two readings that follow each other.
    func testReadingsOfTwoTapsAreNotInARow() {
        var policy = MissedCallPolicy()
        let missing = Activity(calls: [call])
        XCTAssertEqual(note(tapped(), missing, in: &policy, tap: 8), .suspected([call]))
        XCTAssertEqual(note(tapped(), missing, in: &policy, tap: 9), .suspected([call]))
        XCTAssertEqual(note(tapped(), missing, in: &policy, tap: 9), .missed([call]))
    }

    /// Otherwise the first reading of a rebuilt tap would let "no buffers"
    /// through on top of a warning that is still true.
    func testAConfirmedCallNeedsOneReadingToBeThereStill() {
        var policy = MissedCallPolicy()
        let missing = Activity(calls: [call])
        _ = note(tapped(), missing, in: &policy)
        _ = note(tapped(), missing, in: &policy)
        _ = note(tapped(), missing, in: &policy, tap: 9)
        XCTAssertEqual(policy.missing, [call])

        _ = note(tapped(), Activity(calls: [call, otherCall]), in: &policy, tap: 9)
        XCTAssertEqual(policy.missing, [call], "another one still needs two")
        _ = note(tapped(), Activity(calls: [call, otherCall]), in: &policy, tap: 9)
        XCTAssertEqual(policy.missing, [call, otherCall])
    }

    /// The whole process list is walked only when the tapped processes leave
    /// the question open.
    func testAnAnsweredQuestionDoesNotCostAWalkOfTheProcessList() {
        for (output, input) in [(true, false), (false, true)] {
            var policy = MissedCallPolicy()
            _ = policy.note(tap: 8, tapped: tapped(.value(output)), tappedInput: { [.value(input)] }, untappedCalls: {
                XCTFail("walked the process list")
                return []
            })
        }
    }
}
