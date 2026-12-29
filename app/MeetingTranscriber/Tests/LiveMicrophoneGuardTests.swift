@preconcurrency import AVFoundation
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// `LiveMicrophoneGuard` stands in this process, and refuses. Neither test
/// reaches the microphone or a prompt when it does not.
@MainActor
final class LiveMicrophoneGuardTests: XCTestCase {
    /// How often the guard failed the test.
    private let refusals = OSAllocatedUnfairLock(initialState: 0)

    private func expectTheGuardToFailThisTest() {
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { [refusals] issue in
            guard issue.compactDescription.contains(LiveMicrophoneGuard.message) else { return false }
            refusals.withLock { $0 += 1 }
            return true
        }
        XCTExpectFailure("the guard fails the test that asks", options: options)
    }

    func testTheLivePermissionCheckFailsTheTestAndOpensNothing() async {
        expectTheGuardToFailThisTest()
        let openings = OSAllocatedUnfairLock(initialState: 0)
        let probe: @Sendable () async -> MicProbeOutcome = {
            openings.withLock { $0 += 1 }
            return .didNotAnswer
        }
        let status = await PermissionHealthCheck.checkMicrophoneLive(
            probeIfAuthorized: true, lastAnswered: OSAllocatedUnfairLock(initialState: nil), probe: probe,
        )
        XCTAssertEqual(status, .denied)
        XCTAssertEqual(openings.withLock { $0 }, 0)
    }

    func testAskingForAccessFailsTheTestAndPromptsNobody() async {
        expectTheGuardToFailThisTest()
        // Without the guard, asking raises the prompt unless access is denied.
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .denied else {
            XCTFail("the guard is not installed")
            return
        }
        let isGranted = await AVCaptureDevice.requestAccess(for: .audio)
        XCTAssertFalse(isGranted)
        XCTAssertEqual(refusals.withLock { $0 }, 2)
    }
}
