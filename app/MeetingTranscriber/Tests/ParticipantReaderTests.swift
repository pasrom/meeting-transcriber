import ApplicationServices
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

final class ParticipantReaderTests: XCTestCase {
    // MARK: - Accessibility trust

    /// How many times `readParticipants` built the AX root to walk from.
    private func rootsMade(trusted: Bool, accessibilityApplies: Bool = true) -> Int {
        var made = 0
        _ = ParticipantReader.readParticipants(
            pid: getpid(),
            accessibilityApplies: accessibilityApplies,
            isTrusted: { trusted },
            makeRoot: { pid in
                made += 1
                return AXUIElementCreateApplication(pid)
            },
        )
        return made
    }

    /// Without the Accessibility grant every AX call fails and logs a
    /// warning, so the roster walk must not start at all. The trusted case is
    /// the control: the test process has no roster, so nothing is found
    /// either way, but the walk does start.
    func testUntrustedProcessWalksNoTree() {
        XCTAssertEqual(rootsMade(trusted: false), 0, "the AX tree was walked without the grant")
        XCTAssertEqual(rootsMade(trusted: true), 1)
    }

    /// A build that does not use the grant reports Accessibility as not
    /// applicable and shows no Settings row, so the reader must stay off there
    /// even when the process happens to be trusted. Otherwise the feature would
    /// run with no way to diagnose it.
    func testBuildWithoutTheGrantWalksNoTreeEvenWhenTrusted() {
        XCTAssertEqual(
            rootsMade(trusted: true, accessibilityApplies: false), 0,
            "the AX tree was walked in a build that does not use the grant",
        )
    }

    // MARK: - Basic Filtering

    func testFilterValidNames() {
        let input = ["Alice Smith", "Speaker C Jones", "Carol Lee"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice Smith", "Speaker C Jones", "Carol Lee"])
    }

    func testFilterRemovesEmptyAndShort() {
        let input = ["", " ", "A", "Alice"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice"])
    }

    func testFilterRemovesDuplicates() {
        let input = ["Alice", "Alice", "Speaker C"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice", "Speaker C"])
    }

    func testFilterRemovesYouSuffix() {
        let input = ["Alice Smith (you)"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice Smith"])
    }

    // MARK: - UI Label Filtering

    func testFilterRemovesKnownUILabels() {
        let input = ["Mute", "participants", "Alice", "Share"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice"])
    }

    /// A skip word only matches as a whole word: a name that merely begins
    /// with one ("Share", "More", "Guest", "Chat") is a name.
    func testFilterKeepsNamesThatOnlyBeginWithASkipWord() {
        let input = ["Sharelle", "Moreno", "Guestavo", "Chatura"]
        XCTAssertEqual(ParticipantReader.filterParticipantNames(input), input)
    }

    /// A skip word followed by more text, or in its plural, is still a label.
    func testFilterRemovesLabelsThatBeginWithASkipWord() {
        let input = ["Share screen", "More options", "Presenters", "Attendees (5)", "Guest user", "Alice"]
        XCTAssertEqual(ParticipantReader.filterParticipantNames(input), ["Alice"])
    }

    func testFilterRemovesTimestamps() {
        let input = ["10:30", "Alice", "2:45"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice"])
    }

    // MARK: - Screen Share Artifact Filtering

    func testFilterRemovesNavigationBreadcrumbs() {
        let input = [
            "Go to App → Settings → Connectors/Integrations → Connection:",
            "Alice Smith",
        ]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice Smith"])
    }

    func testFilterRemovesArrowSeparators() {
        let input = ["Home → Settings → Profile", "Speaker C"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Speaker C"])
    }

    func testFilterRemovesChevronSeparators() {
        let input = ["Home › Settings › Profile", "Carol"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Carol"])
    }

    func testFilterRemovesColonSuffix() {
        let input = ["Integration-Page::", "Connection:", "Alice"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice"])
    }

    func testFilterRemovesURLLikeStrings() {
        let input = ["example.ai", "example.com", "example.io", "Alice"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice"])
    }

    func testFilterRemovesHTTPUrls() {
        let input = ["https://example.com", "http://localhost", "Alice"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice"])
    }

    func testFilterRemovesLongStrings() {
        let longText = String(repeating: "a", count: 61)
        let input = [longText, "Alice"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice"])
    }

    func testFilterRemovesPathLikeStrings() {
        let input = ["Connectors/Integrations/Settings", "Alice"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice"])
    }

    func testFilterKeepsNameWithSingleSlash() {
        // Some corporate names might have a single slash
        let input = ["Team A/B", "Alice"]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Team A/B", "Alice"])
    }

    // MARK: - German Labels

    func testFiltersGermanLabels() {
        let result = ParticipantReader.filterParticipantNames(["Stummschalten", "Alice"])
        XCTAssertEqual(result, ["Stummschalten", "Alice"])
    }

    func testRealWorldTeamsRoster() {
        let texts = [
            "People", "In this meeting", "4",
            "Alice Johnson (you)", "Speaker C Smith", "Speaker D Brown", "Speaker E Prince",
            "Mute", "Camera", "Raise hand",
        ]
        let result = ParticipantReader.filterParticipantNames(texts)
        XCTAssertEqual(result, ["Alice Johnson", "Speaker C Smith", "Speaker D Brown", "Speaker E Prince"])
    }

    // MARK: - Realistic Screen Share Scenario

    func testFilterRealisticScreenShareArtifacts() {
        let input = [
            "Alice Smith",
            "Speaker C Jones",
            "Go to App → Settings → Connectors/Integrations → Connection:",
            "Integration-Page::",
            "https://id.example.com/manage-profile",
        ]
        let result = ParticipantReader.filterParticipantNames(input)
        XCTAssertEqual(result, ["Alice Smith", "Speaker C Jones"])
    }
}
