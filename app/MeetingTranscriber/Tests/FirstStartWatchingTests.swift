@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Start Watching of the welcome window on a real controller.
@MainActor
final class FirstStartWatchingTests: XCTestCase {
    /// A start by hand, so the optional permission for the names in Teams is asked for too.
    func testItStartsAsTheMenuDoesAndNeverStops() async throws {
        var asked: [String] = []
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "FirstStartWatchingTests"),
            ensureMicAccess: {
                asked.append("microphone")
                return true
            },
            requestScreenRecording: { asked.append("screen") },
            requestAccessibility: { asked.append("accessibility") },
        )
        let offered = controller.forFirstStart
        XCTAssertFalse(offered.isOn)
        XCTAssertTrue(offered.canStart)
        offered.start()
        await waitFor(controller.isWatching, timeout: .seconds(5))
        XCTAssertEqual(asked, ["microphone", "screen", "accessibility"])
        XCTAssertTrue(controller.forFirstStart.isOn)

        // Pressed on a window drawn before watching began by itself.
        offered.start()
        XCTAssertTrue(controller.isWatching)
        controller.toggleWatching()
    }

    func testARecordingStartedByHandHoldsItBack() async throws {
        let controller = try makeWatchingController(logDir: makeTempDirectory(prefix: "FirstStartWatchingTests"))
        let (loop, _) = makeTestWatchLoop()
        controller.watchLoop = loop
        try await loop.startManualRecording(pid: 1234, appName: "Chrome", title: "Meeting")
        defer { loop.stop() }
        XCTAssertFalse(controller.forFirstStart.canStart)
    }
}
