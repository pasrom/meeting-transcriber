import AppKit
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
        let root = try makePane().root
        // By a phrase of each, so that a text at the wrong setting is found.
        for (setting, phrase) in [
            (SettingID.compressKeptRecordings, "is converted to FLAC"), (.keepCombinedRecording, "loses its combined file"),
            (.recordingRetention, "Counted from the recording date"), (.recordingStorageLimit, "before the notification"),
        ] {
            let help = try root.helpText(of: setting)
            XCTAssertTrue(help.contains(phrase), "\(setting): \(help)")
        }
        let export = try root.find(viewWithAccessibilityIdentifier: SettingID.exportCombinedRecording.id)
            .find(ViewType.HStack.self, relation: .parent).find(HelpBadge.self).actualView().text
        XCTAssertTrue(export.contains("Select the _app and _mic tracks"), export)
        XCTAssertEqual(root.findAll(HelpBadge.self).count, 5)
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

    /// At the narrowest the window gets, with the sidebar at its widest; what
    /// needs more goes into the help.
    func testNoTextInViewIsLongerThanTwoLines() throws {
        let settings = try makeIsolatedSettings()
        settings.recordingStorageLimitEnabled = true
        settings.recordingStorageStatus = RecordingStorageStatus(
            totalBytes: 123_400_000_000, keptBytes: 45_600_000_000, warning: .init(since: Date(), limitBytes: 1, root: nil),
        )
        let pane = RecordingsSettingsView(
            settings: settings, keptRecordingCodec: .available, combinedRecordingExport: CombinedRecordingExport(),
        )
        let width = try rowWidth(pane.environment(SettingsNavigator { _ in }), of: .recordingRetentionDays, paneWidth: 760 - 240)
        let font = NSFont.preferredFont(forTextStyle: .caption1)
        let height = { (text: String) in
            NSAttributedString(string: text, attributes: [.font: font]).boundingRect(
                with: NSSize(width: width, height: .infinity), options: .usesLineFragmentOrigin,
            ).height
        }
        for text in try SettingsCatalogPane(.recordings, pane).texts.values.joined() {
            XCTAssertLessThanOrEqual(height(text), height("1\n2"), "at \(width) points: \(text)")
        }
    }

    /// What the grouped form leaves a row of a pane that wide.
    private func rowWidth(_ pane: some View, of setting: SettingID, paneWidth: CGFloat) throws -> CGFloat {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: paneWidth, height: 1200), styleMask: [.titled], backing: .buffered, defer: false,
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: pane)
        addTeardownBlock { @MainActor in window.close() }
        let row = { window.contentView?.descendants(of: SettingRowAnchor.self).first { $0.setting == setting } }
        pump { (row()?.bounds.width ?? 0) > 0 }
        // The mark reaches 6 points past the row on both sides.
        return try XCTUnwrap(row()).bounds.width - 12
    }
}
