@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

@MainActor
final class DiagnosticsSettingsViewTests: XCTestCase {
    /// What to do in view, and what the log is and where in the help.
    func testTheLoggingSectionSaysWhatToDoInOneText() throws {
        let pane = try SettingsCatalogPane(.diagnostics, DiagnosticsSettingsView(
            settings: makeIsolatedSettings(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
        ))
        let controls = Set(SettingID.allCases.filter { $0.entry.section == .logging }.map(\.name))
        let texts = try XCTUnwrap(pane.texts[.logging]).subtracting(controls).subtracting([SettingsSection.logging.title])
        XCTAssertEqual(texts, ["Off by default. For a bug report, turn it on, reproduce the problem and export the diagnostics."])
        let help = try pane.root.find(section: .logging).find(SettingsSectionHeader.self).find(HelpBadge.self).actualView().text
        XCTAssertEqual(help, SettingsHelp.logging)
        XCTAssertTrue(help.contains("the last 30 minutes"), help)
        XCTAssertFalse(help.contains("\u{2014}"), help)
        XCTAssertTrue(help.contains("30 days"), help)
        #if APPSTORE
            XCTAssertFalse(help.contains("~/Library/Logs/MeetingTranscriber"), help)
            XCTAssertTrue(help.contains("the app's log folder"), help)
            XCTAssertTrue(help.contains("Open Diagnostic Logs Folder"), help)
        #else
            XCTAssertTrue(help.contains("~/Library/Logs/MeetingTranscriber/"), help)
        #endif
        XCTAssertNoThrow(try pane.root.find(viewWithAccessibilityIdentifier: A11yID.diagnosticLogsFolderButton))
    }

    func testDiagnosticsShowsFfmpegStatus() throws {
        let view = try DiagnosticsSettingsView(
            settings: makeIsolatedSettings(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
        )
        XCTAssertNoThrow(try view.inspect().find(section: .tools).find(text: "ffmpeg"))
    }
}
