@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// What the test recording is told by the app around it.
@MainActor
final class RecordingTestAppStateTests: XCTestCase {
    func testARunningRecordingRefusesTheTest() async throws {
        let state = try makeIsolatedAppState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        try await loop.startManualRecording(pid: 1234, appName: "Chrome", title: "Meeting")
        defer { loop.stop() }
        var test: RecordingTest?
        test = state.makeRecordingTest {
            XCTFail("the microphone is in use")
            // Before the sound: a test must neither play nor open anything.
            test?.cancel()
            return false
        }
        await test?.start()?.value
        XCTAssertEqual(test?.phase, .refused)
    }

    /// The test asks for the microphone, and the menu bar badge goes by the answer.
    func testTheAnswerForTheMicrophoneReachesThePermissionState() async throws {
        let state = try makeIsolatedAppState()
        state.permissions.handle(.allHealthy)
        var test: RecordingTest?
        test = state.makeRecordingTest {
            // Before the sound, as above.
            test?.cancel()
            return false
        }
        await test?.start()?.value
        XCTAssertEqual(state.permissions.health?.microphone, .denied)
    }

    /// A test that holds its devices, with a stand-in for the sound and the capture.
    private func runningTest(_ state: AppState) async -> (RecordingTest, FakeLiveCaptureSession) {
        let session = FakeLiveCaptureSession()
        let test = state.makeRecordingTest(
            ensureMicAccess: { true },
            playSound: { PlayingTestSound(pid: 4711) {} },
            makeSession: { _ in session },
        )
        test.start()
        await waitFor(test.phase != .preparing, timeout: .seconds(5))
        XCTAssertEqual(session.stops, 0)
        XCTAssertTrue(test.isRunning)
        return (test, session)
    }

    /// The watch loop starts the recorder it is handed in the same turn, for a
    /// detected recording and for one started by hand or over the API.
    func testTheDevicesAreFreeWhenTheLoopGetsItsRecorder() async throws {
        let state = try makeIsolatedAppState()
        let (test, session) = await runningTest(state)
        _ = await state.watching.makeRecorderFactory()()
        XCTAssertEqual(session.stops, 1)
        XCTAssertEqual(test.phase, .refused)
    }

    func testTheCaptionsOfTheAppEndTheTest() async throws {
        let state = try makeIsolatedAppState()
        let (test, session) = await runningTest(state)
        state.standaloneCaptions.willOpenDevices()
        XCTAssertEqual(session.stops, 1)
        XCTAssertEqual(test.phase, .refused)
    }
}
