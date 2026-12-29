@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// A notes provider this build does not have, stored by a newer version before a
/// downgrade or by the other build variant. The transcripts must not go to a
/// provider nobody picked for them.
final class UnknownStoredProviderTests: XCTestCase {
    private let defaults = InMemoryDefaults()

    func testItMeansNoNotes() {
        let unknown: [Any] = ["providerOfALaterVersion", "", ["claudeCLI"]]
        for stored in unknown {
            defaults.set(stored, forKey: "protocolProvider")
            XCTAssertEqual(AppSettings(defaults: defaults).protocolProvider, .none, "\(stored)")
        }
    }

    #if APPSTORE
        func testTheClaudeCLIMeansNoNotesInTheAppStoreBuild() {
            defaults.set("claudeCLI", forKey: "protocolProvider")
            XCTAssertEqual(AppSettings(defaults: defaults).protocolProvider, .none)
        }
    #endif

    /// So that the version that knows it finds the choice again.
    func testItStaysStoredUntilAnotherIsChosen() {
        defaults.set("providerOfALaterVersion", forKey: "protocolProvider")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "protocolProvider"), "providerOfALaterVersion")

        settings.protocolProvider = .openAICompatible
        XCTAssertEqual(defaults.string(forKey: "protocolProvider"), "openAICompatible")
    }

    func testTheDefaultStaysForWhoeverStoredNone() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertNotEqual(settings.protocolProvider, .none)
        XCTAssertFalse(settings.isStoredProviderUnknown)
    }
}
