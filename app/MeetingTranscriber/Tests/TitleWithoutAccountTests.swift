@testable import ProtocolGen
import XCTest

/// The title as it leaves the app: only a Teams account and its organisation
/// are cut, everything else stays, unlike in the title of the notes prompt.
final class TitleWithoutAccountTests: XCTestCase {
    private func assertCut(_ raw: String, _ expected: String?, line: UInt = #line) {
        XCTAssertEqual(ProtocolGenerator.titleWithoutAccount(raw), expected, line: line)
    }

    func testOrganisationAndAccountAreCut() {
        assertCut("Echo | Contoso | user@contoso.com", "Echo")
        assertCut("A | B | Contoso | user@contoso.com (Guest)", "A | B")
        assertCut("Echo |  | user@contoso.com", "Echo")
        assertCut("Echo\n| Contoso |\tuser@contoso.com", "Echo")
    }

    /// A personal account has no organisation. The part before it is cut when
    /// there is another one, and kept when it is all that is left.
    func testAPersonalAccountIsCut() {
        assertCut("A | B | user@example.com", "A")
        assertCut("Echo | user@example.com", "Echo")
    }

    func testATitleThatIsOnlyAnAccountIsNone() {
        assertCut("user@example.com", nil)
        assertCut(" user@example.com (Guest) ", nil)
        assertCut("a@example.com | Contoso | user@example.com", nil)
        assertCut(" | Contoso | user@example.com", nil)
        assertCut("", nil)
        assertCut(" \n ", nil)
    }

    /// What the prompt changes stays here: quotes, line breaks, generic
    /// titles, length, spaces and pipes that separate no account.
    func testEverythingElseIsPassedAsItIs() {
        let titles = [
            "Plan \"B\"\nsecond line", "Meeting", "  Weekly   planning ", "Channel | Meeting", "|Q3| Planning",
            "Sync with user@example.com", "a@b.com sync", String(repeating: "long ", count: 60), "\u{2066}Echo\u{2069}", "???",
        ]
        for title in titles {
            assertCut(title, title)
        }
        assertCut("Plan \"B\"\nsecond  line | Contoso | user@contoso.com", "Plan \"B\"\nsecond  line")
        assertCut("Cafe\u{301} \u{1F468}\u{200D}\u{1F469} | Contoso | user@contoso.com", "Cafe\u{301} \u{1F468}\u{200D}\u{1F469}")
    }
}
