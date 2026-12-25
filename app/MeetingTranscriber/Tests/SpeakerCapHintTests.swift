@testable import Core
@testable import MeetingTranscriber
import XCTest

/// What is said about each mode's speaker limit in Settings and in the naming dialog. A dual-source
/// recording diarizes the app track and the microphone track separately, so a
/// mode's cap holds per input. The texts are spelled out here; the view tests
/// check that each view shows what these functions return.
@MainActor
final class SpeakerCapHintTests: XCTestCase {
    func testSettingsSayWhatEachModeIsFor() throws {
        let settings = try makeIsolatedSettings()
        settings.diarize = true
        for (mode, line) in [
            (.offline, "Any number of speakers, or as many as you set below."),
            (.sortformer, "Counts the speakers itself, up to 4 per track."),
            (.nemotron, "Counts the speakers itself, up to 8 per track. Downloads about 200 MB before its first use."),
        ] as [(DiarizerMode, String)] {
            settings.diarizerMode = mode
            let texts = try speakersPane(settings).texts[.diarization]
            XCTAssertEqual(texts?.contains(line), true, "\(mode)")
        }
    }

    /// The limits per track and what the speaker counts do take a paragraph
    /// each, so they wait behind the help button of the section.
    func testTheHelpExplainsTheLimitsAndTheSpeakerCounts() throws {
        let settings = try makeIsolatedSettings()
        settings.diarize = true
        let help = try speakersPane(settings).root.findAll(HelpBadge.self).compactMap { try? $0.actualView().text }
        XCTAssertTrue(help.contains(SettingsHelp.diarization))
        XCTAssertTrue(SettingsHelp.diarization.contains("Sortformer finds up to 4 speakers per track and Nemotron 3 up to 8."))
    }

    private func speakersPane(_ settings: AppSettings) throws -> SettingsCatalogPane {
        try SettingsCatalogPane(.speakers, SpeakersSettingsView(settings: settings, namingDialogActive: false, pipelineBusy: false))
    }

    func testNamingHintStatesTheCapPerTrackForADualSourceJob() {
        XCTAssertEqual(
            SpeakerNamingView.capHint(for: .sortformer, isDualSource: true),
            "Sortformer caps at 4 speakers in the call audio and 4 on your microphone. "
                + "Offline has no such limit when it detects the count; switch to it for larger meetings.",
        )
        XCTAssertEqual(
            SpeakerNamingView.capHint(for: .nemotron, isDualSource: true),
            "Nemotron 3 caps at 8 speakers in the call audio and 8 on your microphone. "
                + "Offline has no such limit when it detects the count; switch to it for larger meetings.",
        )
    }

    /// A single-source job has one input, so its hint keeps the plain wording.
    func testNamingHintKeepsThePlainWordingForASingleSourceJob() {
        XCTAssertEqual(
            SpeakerNamingView.capHint(for: .sortformer, isDualSource: false),
            "Sortformer caps at 4 speakers. "
                + "Offline has no such limit when it detects the count; switch to it for larger meetings.",
        )
    }
}
