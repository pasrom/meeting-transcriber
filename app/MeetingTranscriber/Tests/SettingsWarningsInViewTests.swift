@testable import Core
@testable import MeetingTranscriber
@testable import ProtocolGen
import SwiftUI
import ViewInspector
import XCTest

/// What costs privacy or work is said in the pane, not only behind an info button.
@MainActor
final class SettingsWarningsInViewTests: XCTestCase {
    private func note(_ id: String, in view: some View) -> String? {
        try? view.inspect().find(viewWithAccessibilityIdentifier: id).text().string()
    }

    // MARK: - Where transcripts go

    private func destination(_ settings: AppSettings) -> String? {
        note(A11yID.transcriptDestinationNote, in: MeetingNotesSettingsView(settings: settings))
    }

    func testMeetingNotesNamesTheServerThatGetsTheTranscripts() throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        for (endpoint, expected) in [
            ("https://api.example.com/v1/chat/completions", "Meeting transcripts are sent to api.example.com."),
            ("http://192.168.1.20:1234/v1", "Meeting transcripts are sent to 192.168.1.20."),
            ("https://localhost.example.com/v1", "Meeting transcripts are sent to localhost.example.com."),
            ("http://localhost:1234/v1", "Meeting transcripts are sent to localhost, a server on this Mac."),
            ("http://LOCALHOST:1234/v1", "Meeting transcripts are sent to LOCALHOST, a server on this Mac."),
            ("http://127.0.0.1:1234/v1", "Meeting transcripts are sent to 127.0.0.1, a server on this Mac."),
            ("http://[::1]:1234/v1", "Meeting transcripts are sent to ::1, a server on this Mac."),
            ("http://key@/v1", "Meeting transcripts are sent to the server set as Endpoint."),
            ("api.example.com/v1", "Meeting transcripts are sent to the server set as Endpoint."),
        ] {
            settings.openAIEndpoint = endpoint
            XCTAssertEqual(destination(settings), expected, endpoint)
        }
    }

    /// With no usable endpoint the notes go to the default one.
    func testMeetingNotesNamesTheServerTheNotesReallyGoTo() throws {
        let controller = try makeIsolatedPipelineController()
        let settings = controller.settings
        settings.protocolProvider = .openAICompatible
        settings.openAIEndpoint = ""
        let stored = try XCTUnwrap(controller.makeProtocolGenerator() as? StoredKeyProtocolGenerator)
        let generator = try XCTUnwrap(stored.generator(nil) as? OpenAIProtocolGenerator)
        XCTAssertEqual(generator.endpoint.host(), "localhost")
        XCTAssertEqual(destination(settings), "Meeting transcripts are sent to localhost, a server on this Mac.")
    }

    func testMeetingNotesSaysNothingAboutSendingWithoutAProvider() throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .none
        XCTAssertNil(destination(settings))
    }

    /// Clicking None has to count as a choice, so the picker has no choice selected until then.
    func testNoneCanBeChosenWhileTheChosenProviderIsMissing() throws {
        let defaults = InMemoryDefaults()
        defaults.set("providerOfALaterVersion", forKey: "protocolProvider")
        let settings = AppSettings(defaults: defaults, keychain: StandInKeychain().access)
        let view = MeetingNotesSettingsView(settings: settings)
        let picker = { try view.inspect().find(viewWithAccessibilityIdentifier: SettingID.notesProvider.id).picker() }
        XCTAssertEqual(
            note(A11yID.unknownNotesProviderNote, in: view),
            "The provider chosen before is not available in this version of the app. No meeting notes are made until you choose another.",
        )
        XCTAssertNil(settings.chosenProtocolProvider)
        XCTAssertNoThrow(try picker().find(text: "Not Available"))

        try picker().select(value: ProtocolProvider?.some(.none))

        XCTAssertEqual(defaults.string(forKey: "protocolProvider"), "none")
        XCTAssertEqual(settings.chosenProtocolProvider, ProtocolProvider?.some(.none))
        XCTAssertNil(note(A11yID.unknownNotesProviderNote, in: view))
        XCTAssertThrowsError(try picker().find(text: "Not Available"))
        XCTAssertNil(destination(settings))
    }

    #if !APPSTORE
        func testMeetingNotesSaysWhereTheClaudeCLISendsTranscripts() throws {
            let settings = try makeIsolatedSettings()
            settings.protocolProvider = .claudeCLI
            XCTAssertEqual(
                destination(settings),
                "Meeting transcripts are sent to the AI service the Claude CLI is set up for, normally Anthropic.",
            )
        }
    #endif

    // MARK: - Notion

    func testNotionExportSaysWhatExportingAgainOverwrites() throws {
        let settings = try makeIsolatedSettings()
        for isOn in [false, true] {
            settings.notionExportEnabled = isOn
            let text = note(A11yID.notionOverwriteNote, in: Form { NotionExportSettingsView(settings: settings) })
            let warning = "Exporting a meeting again, as after naming speakers, overwrites changes to its title, date, tags and text in Notion."
            XCTAssertEqual(text, isOn ? warning : nil)
        }
    }

    // MARK: - Microphone mute

    func testAudioSaysThatMicrophoneOnlyRecordingsStartUnmuted() throws {
        let settings = try makeIsolatedSettings()
        XCTAssertEqual(
            note(A11yID.micOnlyStartsUnmutedNote, in: AudioSettingsView(settings: settings)),
            "Microphone-only recordings always start unmuted.",
        )
    }
}
