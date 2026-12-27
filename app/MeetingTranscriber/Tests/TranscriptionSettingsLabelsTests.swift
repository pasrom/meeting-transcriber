@testable import MeetingTranscriber
import XCTest

@MainActor
final class TranscriptionSettingsLabelsTests: XCTestCase {
    /// "v20240930" is OpenAI's release of Large V3 Turbo, with 4 decoder layers
    /// instead of 32. The "_turbo" ending names a build of it, not the model.
    func testEveryBuildOfLargeV3TurboIsLabelledTurbo() {
        let labels = TranscriptionSettingsView.whisperKitModels
            .filter { $0.variant.contains("large-v3-v20240930") }
            .map(\.label)
        XCTAssertEqual(labels, ["Large V3 Turbo (recommended)", "Large V3 Turbo (alternative build)"])
    }

    func testVadHelpSaysWhereItActsAndWhatHappensWithoutSpeech() {
        XCTAssertTrue(SettingsHelp.vad.contains("one audio track"))
        XCTAssertTrue(SettingsHelp.vad.contains("two tracks"))
        XCTAssertTrue(SettingsHelp.vad.contains("no speech is found"))
    }
}
