@testable import Core
@testable import Detection
import XCTest

/// Whether the process behind a power assertion is the app its name says, and
/// what the detector makes of one that is not.
final class UnknownProcessTests: XCTestCase {
    private static let teamsAssertion = "Microsoft Teams Call in progress"
    private static let ownPID: Int32 = 700
    private static let otherPID: Int32 = 701

    private static let microsoft = ProcessSigner.team(PowerAssertionFixture.microsoft)
    private static let zoom = ProcessSigner.team(PowerAssertionFixture.zoom)

    private var signers: [pid_t: ProcessSigner] = [:]
    private var startTime: TimeInterval = 1
    private var now = Date()
    private var assertions: [Int32: [[String: Any]]] = [:]
    private var checked: [pid_t] = []

    private func makeDetector() -> PowerAssertionDetector {
        let detector = PowerAssertionDetector(confirmationCount: 1)
        detector.windowListProvider = { [] }
        detector.assertionProvider = { [weak self] in self?.assertions ?? [:] }
        detector.nowProvider = { [weak self] in self?.now ?? Date() }
        detector.knownProcesses.reader = PowerAssertionFixture.reader(startTime: { [weak self] _ in self?.startTime }, { [weak self] pid in
            self?.checked.append(pid)
            return self?.signers[pid] ?? .nobody
        })
        return detector
    }

    private func holdTeamsCalls(_ pids: Int32...) {
        assertions = [:]
        for pid in pids {
            assertions.merge(PowerAssertionFixture.teamsCall(Int(pid), Int(pid) + 1000, pid: pid)) { first, _ in first }
        }
    }

    func testAnAppSignedByItsMakerIsKnown() throws {
        for (process, assertion, team) in [
            ("MSTeams", Self.teamsAssertion, PowerAssertionFixture.microsoft),
            ("zoom.us", "zoom call", PowerAssertionFixture.zoom),
            ("Webex", "Webex on a call", "DE8Y96K9QP"),
        ] {
            assertions = PowerAssertionFixture.assertions((Self.ownPID, process, assertion))
            signers = [Self.ownPID: .team(team)]
            let meeting = try XCTUnwrap(makeDetector().checkOnce(), process)
            XCTAssertFalse(meeting.pattern.isFromUnknownProcess, process)
            XCTAssertFalse(meeting.pattern.alwaysAsks, process)
        }
    }

    func testAnotherSignerOrNoneIsAskedAboutAtOnce() throws {
        holdTeamsCalls(Self.ownPID)
        for signer in [Self.zoom, .nobody] {
            signers[Self.ownPID] = signer
            let meeting = try XCTUnwrap(makeDetector().checkOnce(), "it is still found")
            XCTAssertTrue(meeting.pattern.isFromUnknownProcess, "\(signer)")
            XCTAssertTrue(meeting.pattern.alwaysAsks, "\(signer)")
            XCTAssertEqual(meeting.pattern.appName, "Microsoft Teams")
        }
    }

    func testAnUnreadableSignerIsReadAgainBeforeAnyoneIsAsked() throws {
        holdTeamsCalls(Self.ownPID)
        for (second, isUnknown) in [(Self.microsoft, false), (.unreadable(-1), true)] {
            checked = []
            signers[Self.ownPID] = .unreadable(-1)
            let detector = makeDetector()
            XCTAssertNil(detector.checkOnce())
            XCTAssertNil(detector.checkOnce())
            XCTAssertEqual(checked, [Self.ownPID])

            signers[Self.ownPID] = second
            now += KnownProcesses.retryDelay
            let meeting = try XCTUnwrap(detector.checkOnce(), "\(second)")
            XCTAssertEqual(meeting.pattern.isFromUnknownProcess, isUnknown, "\(second)")
            XCTAssertEqual(checked, [Self.ownPID, Self.ownPID])
        }
    }

    /// An app replaced on disk by an update cannot be checked while it runs on.
    func testAKnownProcessStaysKnownUntilItEnds() {
        let detector = makeDetector()
        signers[Self.ownPID] = Self.microsoft
        for signer in [Self.microsoft, .unreadable(-1), .nobody] {
            holdTeamsCalls(Self.ownPID)
            XCTAssertEqual(detector.checkOnce()?.pattern.isFromUnknownProcess, false)
            signers[Self.ownPID] = signer
            assertions = [:]
            _ = detector.checkOnce()
        }
        XCTAssertEqual(checked, [Self.ownPID])

        // Another process with the same ID.
        startTime = 2
        holdTeamsCalls(Self.ownPID)
        XCTAssertEqual(detector.checkOnce()?.pattern.isFromUnknownProcess, true)
    }

    func testAnUnknownProcessIsCheckedAgainForItsNextCall() {
        let detector = makeDetector()
        holdTeamsCalls(Self.ownPID)
        for _ in 0 ..< 3 {
            XCTAssertEqual(detector.checkOnce()?.pattern.isFromUnknownProcess, true)
        }
        XCTAssertEqual(checked, [Self.ownPID])

        // Still there, but not in a call.
        assertions = PowerAssertionFixture.assertions((Self.ownPID, "MSTeams", "Playing audio"))
        _ = detector.checkOnce()
        signers[Self.ownPID] = Self.microsoft
        holdTeamsCalls(Self.ownPID)
        XCTAssertEqual(detector.checkOnce()?.pattern.isFromUnknownProcess, false)
    }

    /// While a recording runs, the loop only asks whether the meeting goes on.
    func testAProcessThatTookTheIDDuringARecordingIsNotTheApp() throws {
        let detector = makeDetector()
        signers[Self.ownPID] = Self.microsoft
        holdTeamsCalls(Self.ownPID)
        let meeting = try XCTUnwrap(detector.checkOnce())
        XCTAssertTrue(detector.isMeetingActive(meeting))

        startTime = 2
        signers[Self.ownPID] = .nobody
        XCTAssertFalse(detector.isMeetingActive(meeting))
    }

    func testARecordingGoesOnWhileAProcessOfTheAppCannotBeRead() throws {
        let detector = makeDetector()
        signers = [Self.ownPID: Self.microsoft, Self.otherPID: .unreadable(-1)]
        holdTeamsCalls(Self.ownPID)
        let meeting = try XCTUnwrap(detector.checkOnce())
        holdTeamsCalls(Self.otherPID)
        XCTAssertTrue(detector.isMeetingActive(meeting))
    }

    /// The App Store build.
    func testWithoutAReaderEveryProcessIsTheApp() throws {
        #if APPSTORE
            XCTAssertNil(ProcessReader.standard)
        #else
            XCTAssertNotNil(ProcessReader.standard)
        #endif
        let detector = makeDetector()
        detector.knownProcesses.reader = nil
        holdTeamsCalls(Self.ownPID)
        let meeting = try XCTUnwrap(detector.checkOnce())
        XCTAssertFalse(meeting.pattern.isFromUnknownProcess)
        XCTAssertTrue(detector.isMeetingActive(meeting))
    }

    func testAPatternThatNamesNoSignerIsNotChecked() throws {
        assertions = PowerAssertionFixture.assertions((Self.ownPID, "Fjordfox", PowerAssertionFixture.webRTC))
        let meeting = try XCTUnwrap(makeDetector().checkOnce())
        XCTAssertFalse(meeting.pattern.isFromUnknownProcess)
        XCTAssertEqual(checked, [])
    }

    func testTheKnownProcessStandsForTheAppNextToAnUnknownOne() throws {
        holdTeamsCalls(Self.ownPID, Self.otherPID)
        // Whichever of the two the detector comes across first.
        for known in [Self.ownPID, Self.otherPID] {
            signers = [known: Self.microsoft]
            let meeting = try XCTUnwrap(makeDetector().checkOnce())
            XCTAssertFalse(meeting.pattern.isFromUnknownProcess)
            XCTAssertEqual(meeting.windowPID, known)
        }
    }

    func testOneProcessDoesNotKeepTheCallOfTheOtherAlive() throws {
        signers = [Self.ownPID: Self.microsoft]
        let detector = makeDetector()
        holdTeamsCalls(Self.otherPID)
        let unknown = try XCTUnwrap(detector.checkOnce())
        XCTAssertTrue(detector.isMeetingActive(unknown))
        XCTAssertEqual(detector.activeCalls(unknown), .ids(["701", "1701"]))

        holdTeamsCalls(Self.ownPID)
        XCTAssertFalse(detector.isMeetingActive(unknown))
        let known = try XCTUnwrap(detector.checkOnce())
        XCTAssertTrue(detector.isMeetingActive(known))

        holdTeamsCalls(Self.otherPID)
        XCTAssertFalse(detector.isMeetingActive(known))
    }

    func testACallThatRecordsWithoutAskingComesBeforeAnUnknownProcess() {
        signers = [20: Self.zoom]
        holdTeamsCalls(Self.otherPID)
        assertions.merge(PowerAssertionFixture.assertions((20, "zoom.us", "zoom call"))) { first, _ in first }
        XCTAssertEqual(makeDetector().checkOnce()?.pattern.appName, "Zoom")
    }

    func testAProcessThatDoesNotExistIsNotReadable() {
        if case .unreadable = ProcessSigner.of(pid_t.max) {} else { XCTFail("no such process") }
        XCTAssertNil(ProcessReader.system.startTime(pid_t.max))
    }
}
