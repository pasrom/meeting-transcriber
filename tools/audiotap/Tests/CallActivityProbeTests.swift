@testable import AudioTapLib
import CoreAudio
import XCTest

/// Which processes `MissedCallPolicy` is shown as another app's call, and by
/// what name (issue #1148). Every lookup is scripted; the object ID is ten
/// times the pid.
final class CallActivityProbeTests: XCTestCase {
    private var paths: [pid_t: String] = [
        1: "/Applications/Caller.app/Contents/MacOS/Caller",
        2: "/Applications/Caller.app/Contents/Frameworks/Helper (Audio).app/Contents/MacOS/Helper",
        3: "/Applications/Other Caller.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper",
        4: "/usr/libexec/daemon",
        5: "/System/Library/Frameworks/Web.framework/GPU",
        6: "/usr/libexec/recordeddaemon",
        7: "/Applications/Recorder.app/Contents/MacOS/Recorder",
    ]
    private var responsible: [pid_t: pid_t] = [:]
    /// The processes that run each; the rest answer false.
    private var input: Set<AudioObjectID> = []
    private var output: Set<AudioObjectID> = []
    private var unreadable: Set<AudioObjectID> = []

    private func names(tapped: [pid_t] = [1]) -> [String?] {
        let (paths, responsible, input, output, unreadable) = (paths, responsible, input, output, unreadable)
        var probe = CallActivityProbe()
        probe.objectIDs = { paths.keys.sorted().map { AudioObjectID($0) * 10 } }
        probe.process = { AudioProcessObject(objectID: $0, pid: pid_t($0 / 10), bundleID: nil) }
        probe.isRunningInput = { unreadable.contains($0) ? .failed(-1) : .value(input.contains($0)) }
        probe.isRunningOutput = { .value(output.contains($0)) }
        probe.executablePath = { paths[$0] }
        probe.responsiblePID = { responsible[$0] ?? $0 }
        probe.ownPID = 7
        return probe.calls(outside: tapped.map { TappedProcess(pid: $0, audioObjectID: AudioObjectID($0) * 10) }).map(\.appName)
    }

    func testOnlyAProcessThatRunsBothIsACall() {
        input = [30]
        XCTAssertEqual(names(), [], "a dictation")
        (input, output) = ([], [30])
        XCTAssertEqual(names(), [], "music")
        input = [30]
        XCTAssertEqual(names(), ["Other Caller"], "named by the outer bundle, not the helper's")
        unreadable = [30]
        XCTAssertEqual(names(), [], "a read that failed")
    }

    /// A recording runs the microphone and the tap's aggregate itself.
    func testThisProcessAndTheTappedAreNoOtherCall() {
        (input, output) = ([10, 70], [10, 70])
        XCTAssertEqual(names(), [])
        XCTAssertEqual(names(tapped: [3]), ["Caller"], "the same process counts for a recording of another app")
    }

    /// A helper the recorded app launches when its call begins is not in the
    /// tap and runs both.
    func testAHelperOfTheRecordedAppIsNoOtherAppsCall() {
        (input, output) = ([20], [20])
        XCTAssertEqual(names(), [])
    }

    /// WebKit's audio process runs from outside Safari. Where macOS says whose
    /// it is, it counts as that app's, and otherwise as nobody's.
    func testAProcessOutsideAnyBundleBelongsToTheAppResponsibleForIt() {
        (input, output) = ([50], [50])
        XCTAssertEqual(names(), [nil])
        responsible = [5: 3]
        XCTAssertEqual(names(), ["Other Caller"])
        responsible = [5: 1]
        XCTAssertEqual(names(), [])
    }

    func testADaemonHasNoNameAndIsNotTakenForAnother() {
        (input, output) = ([40], [40])
        XCTAssertEqual(names(tapped: [6]), [nil], "two processes without a bundle have nothing in common")
    }
}
