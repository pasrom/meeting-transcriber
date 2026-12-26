@testable import Core
@testable import MeetingTranscriber
import XCTest

/// What the other tests rely on to leave the user's own keys alone.
@MainActor
final class IsolatedSettingsTests: XCTestCase {
    /// Asked of the accounts, and nothing is saved: a failure here must not be
    /// what writes a key.
    func testNoKeyIsKeptUnderAnAccountOfTheApp() throws {
        let settings = try makeIsolatedSettings()
        let accounts = Mirror(reflecting: settings).children.reduce(into: [String: String]()) { found, child in
            if let name = child.label, name.hasSuffix("KeyAccount") { found[name] = child.value as? String }
        }
        XCTAssertEqual(accounts.keys.sorted(), ["apiKeyAccount", "claudeAPIKeyAccount", "notionAPIKeyAccount"])
        XCTAssertEqual(Set(accounts.values).count, 3)
        for (name, account) in accounts {
            XCTAssertTrue(account.contains("IsolatedSettingsTests"), "\(name) is \(account)")
        }
    }
}
