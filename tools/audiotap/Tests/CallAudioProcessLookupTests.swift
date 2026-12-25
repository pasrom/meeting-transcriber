@testable import AudioTapLib
import CoreAudio
import XCTest

/// The processes outside an app that carry its call audio (issue #1148): found
/// by bundle ID at every tap build, added to the app's own, and reached from
/// the configuration a recording starts with.
@available(macOS 14.2, *)
final class CallAudioProcessLookupTests: XCTestCase {
    private let daemon = AudioProcessObject(objectID: 90, pid: 9, bundleID: "com.example.daemon")
    private let other = AudioProcessObject(objectID: 70, pid: 7, bundleID: "com.example.other")
    private let bundleless = AudioProcessObject(objectID: 60, pid: 6, bundleID: nil)

    private func lookup(_ list: [AudioProcessObject]) -> CallAudioProcessLookup {
        CallAudioProcessLookup(bundleIDs: ["com.example.daemon"]) { list }
    }

    func testAddsTheMatchAfterTheAppsOwnProcesses() {
        let own = [TappedProcess(pid: 1, audioObjectID: 10)]
        XCTAssertEqual(
            lookup([bundleless, daemon, other]).adding(to: own),
            own + [TappedProcess(pid: 9, audioObjectID: 90)],
            "the app comes first, since it names the aggregate device, and no other process joins",
        )
    }

    func testAMissingProcessLeavesTheAppsOwn() {
        let own = [TappedProcess(pid: 1, audioObjectID: 10)]
        XCTAssertEqual(lookup([other]).adding(to: own), own)
    }

    /// Automatic detection hands the recorder the daemon itself as the root.
    func testAProcessAlreadyTappedIsNotAddedTwice() {
        let own = [TappedProcess(pid: 9, audioObjectID: 90)]
        XCTAssertEqual(lookup([daemon]).adding(to: own), own)
    }

    func testWithoutABundleIDTheProcessListIsNotEvenRead() {
        let lookup = CallAudioProcessLookup(bundleIDs: []) {
            XCTFail("no app but the ones with an entry may cost a HAL read")
            return []
        }
        XCTAssertEqual(lookup.live(), [])
    }

    /// `startCapture` builds the tap from exactly this list. The app's own pid
    /// has no process object here, so what comes back is the daemon alone, and
    /// a capture that dropped the lookup would throw instead.
    func testTheTapTargetsHoldTheProcess() throws {
        let capture = AppAudioCapture(
            pids: [999_999], outputFileDescriptor: nil, attemptBody: nil,
            callAudio: CallAudioProcessWatch(lookup: lookup([daemon])),
        )
        XCTAssertEqual(try capture.translatePIDs(), [TappedProcess(pid: 9, audioObjectID: 90)])
    }

    /// An option lost between the configuration and the capture would leave
    /// every real recording without the daemon.
    func testTheConfigurationReachesTheCapture() {
        let capture = AudioCaptureSession.makeAppCapture(
            AudioCaptureConfiguration(
                pids: [1], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
                callAudioBundleIDs: ["com.example.daemon"],
            ),
            fileDescriptor: nil, attemptBody: { nil }, eventLog: CaptureEventLog(),
        )
        XCTAssertEqual(capture.callAudio.lookup.bundleIDs, ["com.example.daemon"])
    }

    /// The real list, read only: every entry is a process that can be asked.
    func testTheLiveListReadsWithoutADevice() {
        for process in AudioProcessObject.all() {
            XCTAssertGreaterThan(process.pid, 0)
            XCTAssertNotEqual(process.bundleID, "", "a process without a bundle reads as nil")
        }
    }
}
