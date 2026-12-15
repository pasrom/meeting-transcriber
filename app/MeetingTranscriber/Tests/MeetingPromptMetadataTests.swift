@testable import MeetingTranscriber
import XCTest

final class MeetingPromptMetadataTests: XCTestCase {
    func testApplyVariablesUsesUnknownForMissingMeetingStart() {
        let result = ProtocolGenerator.applyVariables(
            "{LANGUAGE} {MEETING_DATE} {MEETING_TIME}",
            language: "German",
            metadata: nil,
        )

        XCTAssertEqual(result, "German Unknown Unknown")
    }

    func testBuildSystemPromptWithoutMeetingStartDoesNotAddAuthority() {
        let prompt = ProtocolGenerator.buildSystemPrompt(
            diarized: false,
            language: "German",
            meetingStartTime: nil,
            instructions: ProtocolInstructions(template: "Date: {MEETING_DATE}; Time: {MEETING_TIME}."),
        )

        XCTAssertEqual(prompt, "Date: Unknown; Time: Unknown.")
        XCTAssertFalse(prompt.localizedCaseInsensitiveContains("authoritative"))
    }

    // MARK: - Meeting title in the prompt

    func testPromptTitleKeepsOnlyTheSubjectOfAWindowTitle() {
        XCTAssertEqual(
            ProtocolGenerator.promptTitle(from: "acme budget review | Acme Corp | user@example.com"),
            "acme budget review",
        )
    }

    /// A title with pipes that has no account segment is kept whole: the cut is
    /// for the "Subject | Organisation | account" shape only. The first input is
    /// what the watch loop makes of a Teams channel meeting's window title.
    @MainActor
    func testPromptTitleKeepsATitleWithPipesThatIsNoAccountForm() {
        let channelMeeting = WatchLoop.cleanTitle("Channel | Meeting | Microsoft Teams")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: channelMeeting), "Channel | Meeting")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "A|B Test"), "A|B Test")
    }

    @MainActor
    func testPromptTitleCutsOrganisationAndAccount() {
        let teams = WatchLoop.cleanTitle("Echo | Contoso | user@contoso.com | Microsoft Teams")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: teams), "Echo")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "A | B | Contoso | user@contoso.com"), "A | B")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Echo | user@contoso.com"), "Echo")
    }

    /// An "@" alone does not make a segment the account: only an address-shaped
    /// segment after the subject is cut, so a typed title keeps its "@".
    func testPromptTitleKeepsAnAtThatIsNoAccount() {
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Standup @ Berlin office"), "Standup @ Berlin office")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Lunch @ noon | Contoso | user@contoso.com"), "Lunch @ noon")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Review | ops @ vendor"), "Review | ops @ vendor")
        // A subject that starts with an address is never taken for the account.
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "a@b.com sync | Contoso | user@contoso.com"), "a@b.com sync")
    }

    /// The account form: an address with or without a role after it, and a
    /// host without a dot.
    func testPromptTitleOfOnlyAnAccountIsNone() {
        for raw in ["user@contoso.com (Guest)", "user@contoso.com (Guest) | Contoso | user@contoso.com"] {
            XCTAssertNil(ProtocolGenerator.promptTitle(from: raw), raw)
        }
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Sub | Contoso | user@corp"), "Sub")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "a@b.com sync"), "a@b.com sync")
    }

    /// A title that is nothing but an address names a person, not the
    /// meeting; a subject that only mentions one is kept.
    func testPromptTitleOfOnlyAnAddressIsNone() {
        for raw in ["user@contoso.com", "|user@contoso.com", "user@contoso.com | Contoso | user@contoso.com"] {
            XCTAssertNil(ProtocolGenerator.promptTitle(from: raw), raw)
        }
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Sync with a@b.com"), "Sync with a@b.com")
    }

    /// An empty subject in front of " | " cannot be told from the empty
    /// subject of Teams' "Subject | Organisation | account" form, so the
    /// title gives none, account or not.
    func testPromptTitleThatStartsWithAnEmptySegmentIsNone() {
        for raw in [" | Contoso", " | Meeting | Contoso | u@x.com", " | Sub | Contoso | u@x.com"] {
            XCTAssertNil(ProtocolGenerator.promptTitle(from: raw), raw)
        }
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "|Q3| Planning"), "|Q3| Planning")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "A|B Test"), "A|B Test")
    }

    /// A generic word in front of the subject goes, the subject stays.
    func testPromptTitleDropsALeadingGenericSegment() {
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Meeting | Weekly Sync"), "Weekly Sync")
        XCTAssertNil(ProtocolGenerator.promptTitle(from: "Join meeting | Meeting"))
    }

    /// A guest or external account carries its role in parentheses after the
    /// address; it is still the account.
    func testPromptTitleCutsAnAccountWithARoleSuffix() {
        for account in ["user@contoso.com (Guest)", "user@contoso.com (Gast)", "user@contoso.com (External)"] {
            XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Echo | Contoso | \(account)"), "Echo", account)
        }
    }

    /// Any segment after the subject that starts with an address is the
    /// account, whatever follows the address, so no form of it the list of
    /// roles does not know reaches the prompt.
    func testPromptTitleCutsAnAccountWithAnyTextAfterTheAddress() {
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Echo | Contoso | user@contoso.com (Guest) (x)"), "Echo")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "Echo | user@contoso.com [external]"), "Echo")
    }

    /// The subject itself being an account is no title either, whatever
    /// follows it.
    func testPromptTitleWhoseSubjectIsAnAccountIsNone() {
        for raw in ["user@contoso.com | Contoso", "user@contoso.com (Guest) | Sync"] {
            XCTAssertNil(ProtocolGenerator.promptTitle(from: raw), raw)
        }
    }

    /// A pipe the user typed is part of the subject; only a subject that is
    /// gone once the account is cut gives none.
    func testPromptTitleKeepsAPipeTypedInTheSubject() {
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "|Q3| Planning"), "|Q3| Planning")
    }

    /// Nothing is left to name the meeting once the account is cut, or the
    /// title has no letter or digit at all.
    func testPromptTitleNeedsASubject() {
        XCTAssertNil(ProtocolGenerator.promptTitle(from: " | Contoso | user@contoso.com"))
        XCTAssertNil(ProtocolGenerator.promptTitle(from: #""""""#))
        XCTAssertNil(ProtocolGenerator.promptTitle(from: "-- ..."))
    }

    /// Digits alone are a subject, in any script.
    func testPromptTitleKeepsADigitsOnlyTitle() {
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "2027"), "2027")
        XCTAssertEqual(ProtocolGenerator.promptTitle(from: "\u{0662}\u{0660}\u{0662}\u{0667}"), "\u{0662}\u{0660}\u{0662}\u{0667}")
    }

    func testPromptTitleDropsGenericTitles() {
        for generic in [
            "Rejoindre la réunion | Réunion Microsoft Teams", "Join meeting", "New Recording 1", "WhatsApp Call",
            "30 Min Meeting", "Zoom Meeting", "Zoom Webinar", "  ", "",
        ] {
            XCTAssertNil(ProtocolGenerator.promptTitle(from: generic), generic)
        }
        XCTAssertNil(ProtocolGenerator.promptTitle(from: nil))
    }

    func testBuildSystemPromptCarriesTheTitleInTheMetadataBlock() throws {
        let prompt = ProtocolGenerator.buildSystemPrompt(
            diarized: false,
            language: "French",
            meetingStartTime: Date(timeIntervalSince1970: 0),
            instructions: ProtocolInstructions(template: "BODY"),
            title: "acme budget review | Acme Corp | user@example.com",
            timeZone: TimeZone(identifier: "UTC")!,
        )

        XCTAssertTrue(prompt.hasPrefix("Meeting metadata:\nDate: 1970-01-01\nTime: 00:00\nTitle: acme budget review\n"))
        XCTAssertFalse(prompt.contains("user@example.com"))
        XCTAssertTrue(prompt.hasSuffix("BODY"))
    }

    func testBuildSystemPromptWithGenericTitleIsUnchanged() {
        let withTitle = ProtocolGenerator.buildSystemPrompt(
            diarized: false, language: "French", meetingStartTime: nil,
            instructions: ProtocolInstructions(template: "BODY"), title: "New Recording 1",
        )
        let without = ProtocolGenerator.buildSystemPrompt(
            diarized: false, language: "French", meetingStartTime: nil,
            instructions: ProtocolInstructions(template: "BODY"),
        )

        XCTAssertEqual(withTitle, without)
        XCTAssertEqual(without, "BODY")
    }
}
