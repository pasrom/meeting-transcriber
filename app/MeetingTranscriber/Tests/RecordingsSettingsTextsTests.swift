@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import SwiftUI
import ViewInspector
import XCTest

/// What Settings → Recordings says without being asked, and what waits behind
/// the help buttons.
@MainActor
final class RecordingsSettingsTextsTests: XCTestCase {
    private func makePane() throws -> SettingsCatalogPane {
        try SettingsCatalogPane(.recordings, RecordingsSettingsView(
            settings: makeIsolatedSettings(), keptRecordingCodec: .available, combinedRecordingExport: CombinedRecordingExport(),
        ))
    }

    /// Whoever switches one of these on must not have to open a help popover
    /// to learn that it deletes something, and when.
    func testWhatDeletesARecordingSaysSoInView() throws {
        let texts = try makePane().texts
        let deleting = { (section: SettingsSection) in texts[section, default: []].filter { $0.contains("delete") } }
        // The period and the storage limit, each on its own.
        XCTAssertEqual(deleting(.recordingRetention).count, 2)
        XCTAssertTrue(deleting(.recordingRetention).contains { $0.contains("24 hours") }, "when the storage limit deletes")
        XCTAssertEqual(deleting(.recordingStorage).count, 1, "what switching the combined recording off does")
    }

    func testTheExactRulesAreInTheHelp() throws {
        let pane = try makePane()
        let help = Set(pane.root.findAll(HelpBadge.self).compactMap { try? $0.actualView().text })
        XCTAssertEqual(help, [
            SettingsHelp.compressKeptRecordings, SettingsHelp.keepCombinedRecording, SettingsHelp.exportCombinedRecording,
            SettingsHelp.recordingRetention, SettingsHelp.recordingStorageLimit,
        ])
    }

    /// Two lines of the pane at its narrowest; what needs more goes into the help.
    func testNoTextInViewIsLongerThanTwoLines() throws {
        for text in try makePane().texts.values.joined() {
            XCTAssertLessThanOrEqual(text.count, 170, text)
        }
    }
}
