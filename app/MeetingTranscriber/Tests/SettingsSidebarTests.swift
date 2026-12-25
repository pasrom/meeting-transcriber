@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

@MainActor
final class SettingsSidebarTests: XCTestCase {
    private func makeView(_ settings: AppSettings) -> SettingsView {
        SettingsView(
            settings: settings, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
        )
    }

    /// Every pane has a row, each group is named above its own, and General
    /// comes first without one.
    func testTheSidebarListsEveryPaneUnderItsGroup() throws {
        let list = try makeView(makeIsolatedSettings()).inspect().find(ViewType.List.self)
        let rows = SettingsTab.allCases.map(A11yID.settingsTab)
        XCTAssertEqual(list.findAll(ViewType.Label.self).compactMap { try? $0.accessibilityIdentifier() }, rows)

        let groups = try list.findAll(ViewType.Section.self).map { section in
            try [section.header().find(ViewType.Text.self).string()]
                + section.findAll(ViewType.Label.self).map { try $0.title().text().string() }
        }
        XCTAssertEqual(groups, [
            ["Capture", "Meetings", "Audio"],
            ["Transcript", "Transcription", "Captions", "Speakers"],
            ["Results", "Recordings", "Meeting Notes", "Integrations"],
            ["App", "Diagnostics", "About"],
        ])
    }
}
