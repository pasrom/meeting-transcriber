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

    /// With no AI provider the saved transcript is enough, so none of them may
    /// promise that a recording without meeting notes stays.
    func testWhatIsDeletedDoesNotDependOnNotesAlone() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let status = RecordingStorageStatus(
            totalBytes: 2_000_000_000, keptBytes: 0, warning: .init(since: start, limitBytes: 1_000_000_000, root: nil),
        )
        for now in [start, start.addingTimeInterval(7 * 86400)] {
            let line = RecordingStorageLimitRows.statusLines(status, now: now)[1]
            XCTAssertTrue(line.contains("Recordings fully processed by then are"), line)
        }
        let body = PipelineController.storageLimitNotification(totalBytes: 2_000_000_000, limitBytes: 1_000_000_000).body
        XCTAssertEqual(
            body, "Recordings use 2 GB of the 1 GB limit. In 24 hours, the oldest fully processed recordings will be deleted until they fit.",
        )
        for help in [SettingsHelp.recordingRetention, SettingsHelp.recordingStorageLimit] {
            XCTAssertTrue(help.contains("transcript when no AI provider is set"), help)
        }
    }

    /// The list of what may be deleted has been kept since version 0.10, also
    /// while the setting was off.
    func testTheHelpNamesTheVersionTheListBeganWith() {
        XCTAssertTrue(SettingsHelp.recordingRetention.contains("processed before version 0.10 are never deleted"))
        XCTAssertFalse(SettingsHelp.recordingRetention.contains("earlier versions"))
    }

    /// Two lines of the pane at its narrowest; what needs more goes into the help.
    func testNoTextInViewIsLongerThanTwoLines() throws {
        for text in try makePane().texts.values.joined() {
            XCTAssertLessThanOrEqual(text.count, 170, text)
        }
    }
}
