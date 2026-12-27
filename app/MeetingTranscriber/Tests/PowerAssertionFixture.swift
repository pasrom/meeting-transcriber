@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import XCTest

/// Shared fixtures for the power-assertion detector suites.
///
/// Extracted because the assertion-dictionary shape was hand-maintained in
/// three test files, which is the same two-copies-drift failure mode this
/// feature just removed from production.
enum PowerAssertionFixture {
    static let webRTC = "WebRTC has active PeerConnections"

    /// A browser name that appears nowhere in Sources, so no allowlist
    /// implementation can pass a test that uses it.
    static let unknownBrowser = "Fjordfox"

    /// The two assertion types a meeting client is observed to hold. Only
    /// patterns that set `assertionTypes` read this field, so `assertions`
    /// pins the display-sleep one and a test spells both out when it
    /// reproduces a measured mixture.
    static let displaySleep = "PreventUserIdleDisplaySleep"
    static let systemSleep = "PreventUserIdleSystemSleep"

    /// The teams the real apps are signed with.
    static let microsoft = "UBF8T346G9"
    static let zoom = "BJ4HAAB9B3"

    /// Stands in for the real one, which would read whatever process has the
    /// ID a test made up.
    static func reader(
        startTime: @escaping (pid_t) -> TimeInterval? = { _ in 1 }, _ signer: @escaping (pid_t) -> ProcessSigner,
    ) -> ProcessReader {
        ProcessReader(signer: signer, startTime: startTime)
    }

    static func signed(by team: String = microsoft) -> ProcessReader {
        reader { _ in .team(team) }
    }

    /// Assertions from one or more processes in a single poll. Variadic so a
    /// test can pin which browser a shared-keying implementation would have
    /// picked arbitrarily.
    static func assertions(
        _ entries: (pid: Int32, processName: String, assertName: String)...,
    ) -> [Int32: [[String: Any]]] {
        typedAssertions(entries.map { (pid: $0.pid, processName: $0.processName, assertName: $0.assertName, assertType: Self.displaySleep) })
    }

    /// Same, with the assertion type spelled out per entry. Entries sharing a
    /// pid accumulate rather than overwrite: one process holding several
    /// assertions at once is the shape a real client produces during a call,
    /// and it was the one shape this fixture could not express.
    static func typedAssertions(
        _ entries: [(pid: Int32, processName: String, assertName: String, assertType: String)],
    ) -> [Int32: [[String: Any]]] {
        var out: [Int32: [[String: Any]]] = [:]
        for entry in entries {
            out[entry.pid, default: []].append([
                "Process Name": entry.processName,
                "AssertName": entry.assertName,
                "AssertType": entry.assertType,
            ])
        }
        return out
    }

    /// Stamps `id` as the IOKit `AssertionId` on every entry; nil leaves the
    /// key out, the shape of an assertion that cannot be told apart.
    static func identified(_ assertions: [Int32: [[String: Any]]], id: Int?) -> [Int32: [[String: Any]]] {
        assertions.mapValues { entries in
            entries.map { entry in
                var stamped = entry
                stamped["AssertionId"] = id
                return stamped
            }
        }
    }

    /// A Teams call as measured (issue #765): `MSTeams` holds one idle-sleep
    /// and one display-sleep "Call in progress" assertion, each with its own
    /// ID, and the next call gets new ones.
    static func teamsCall(_ idleID: Int?, _ displayID: Int?, pid: Int32 = 1234) -> [Int32: [[String: Any]]] {
        let name = "Microsoft Teams Call in progress"
        let idle = identified(typedAssertions([(pid, "MSTeams", name, "NoIdleSleepAssertion")]), id: idleID)
        let display = identified(typedAssertions([(pid, "MSTeams", name, "NoDisplaySleepAssertion")]), id: displayID)
        return idle.merging(display) { first, second in first + second }
    }

    static func assertionDict(processName: String, assertName: String) -> [Int32: [[String: Any]]] {
        assertions((1, processName, assertName))
    }

    /// A detector watching the browser category (and whatever else `watching`
    /// names), with the window list stubbed empty so a test opts in to titles
    /// explicitly.
    static func browserDetector(
        watching: [String] = [AppMeetingPattern.browserMeetings.appName],
        confirmationCount: Int = 1,
    ) -> PowerAssertionDetector {
        let detector = PowerAssertionDetector(
            patterns: PowerAssertionDetector.patterns(watching: watching),
            confirmationCount: confirmationCount,
        )
        detector.windowListProvider = { [] }
        detector.knownProcesses.reader = signed()
        return detector
    }

    static func browserPattern() throws -> PowerAssertionDetector.AssertionPattern {
        try XCTUnwrap(
            PowerAssertionDetector.defaultPatterns
                .first { $0.appName == AppMeetingPattern.browserMeetings.appName },
        )
    }
}
