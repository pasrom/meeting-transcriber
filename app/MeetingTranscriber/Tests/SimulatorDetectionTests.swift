@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import XCTest

/// When a meeting of `tools/meeting-simulator` counts.
@MainActor
final class SimulatorDetectionTests: XCTestCase {
    func testTheSimulatorCountsOnlyInADebugBuildOrWithTheServerVariable() {
        XCTAssertTrue(WatchingController.detectsSimulator(inDebugBuild: true, withServerVariable: false))
        XCTAssertTrue(WatchingController.detectsSimulator(inDebugBuild: false, withServerVariable: true))
        XCTAssertFalse(WatchingController.detectsSimulator(inDebugBuild: false, withServerVariable: false))
    }

    func testTheProductionDetectorFindsTheSimulatorHere() throws {
        try XCTSkipUnless(WatchingController.isDebugBuild, "a release build leaves it out")
        let rig = try makeWatchChoicesRig { $0.watchTeams = false }
        let name = AppMeetingPattern.simulator.appName
        let simulator = try XCTUnwrap(PowerAssertionDetector.defaultPatterns.first { $0.appName == name })
        rig.assertions.assertionProvider = {
            PowerAssertionFixture.assertions((60, simulator.processNames[0], simulator.keywords[0]))
        }
        let meeting = try XCTUnwrap(confirm(rig.composite))
        XCTAssertEqual(meeting.pattern.appName, simulator.appName)
        XCTAssertFalse(meeting.pattern.alwaysAsks)
    }
}
