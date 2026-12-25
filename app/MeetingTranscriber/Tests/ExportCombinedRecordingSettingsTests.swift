@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// The "Export Combined Recording" row: one wiring test per control, and
/// the status line. What the export does is `CombinedRecordingExportTests`'.
@MainActor
final class ExportCombinedRecordingSettingsTests: XCTestCase {
    private typealias FakePanels = FakeCombinedRecordingExportPanels

    func testTheButtonStartsAnExportFromTheOutputFolder() async throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let panels = FakePanels(picked: [], destination: nil)
        let asked = expectation(description: "open panel asked for")
        panels.onChooseRecording = { asked.fulfill() }
        let export = CombinedRecordingExport()
        let body = try RecordingsSettingsView(
            settings: settings, combinedRecordingExport: export, combinedRecordingExportPanels: panels,
        ).inspect()

        try body.find(viewWithAccessibilityIdentifier: A11yID.exportCombinedRecordingButton).find(ViewType.Button.self).tap()

        await fulfillment(of: [asked], timeout: 10)
        XCTAssertEqual(
            panels.foldersOffered.map(\.standardizedFileURL),
            [settings.effectiveOutputDir.appendingPathComponent("recordings", isDirectory: true).standardizedFileURL],
        )
        // Nothing picked: the export ends at once; it must not outlive the test.
        for _ in 0 ..< 100 where export.isExporting {
            await Task.yield()
        }
        XCTAssertFalse(export.isExporting)
        XCTAssertEqual(export.state, .idle)
    }

    /// Without the pipeline's export (as in other tests' views) there is no row.
    func testWithoutAnExportThereIsNoButton() throws {
        let body = try RecordingsSettingsView(settings: AppSettings(defaults: makeIsolatedDefaults())).inspect()
        XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.exportCombinedRecordingButton))
    }

    func testTheCancelButtonCancelsTheRunningExport() async throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let folder = try makeTempDirectory(prefix: "export_view")
        let stem = "20260311_140000"
        let app = folder.appendingPathComponent(stem + RecordingFileSuffix.app)
        let mic = folder.appendingPathComponent(stem + RecordingFileSuffix.mic)
        let mix = folder.appendingPathComponent(stem + RecordingFileSuffix.mix)
        try AudioMixer.saveWAV(samples: [0.1, 0.2], sampleRate: 16000, url: app)
        try AudioMixer.saveWAV(samples: [0.1, 0.2], sampleRate: 16000, url: mic)
        _ = try RecordingSidecar.writeTestRecordingSidecar(besideMix: mix, micDelay: 0)
        let started = expectation(description: "rebuild started")
        let release = DispatchSemaphore(value: 0)
        let export = CombinedRecordingExport { _, _, output, _ in
            started.fulfill()
            release.wait()
            try Data().write(to: output)
        }
        let target = try makeTempDirectory(prefix: "export_view_dest").appendingPathComponent("x_mix.wav")
        let task = export.run(panels: FakePanels(picked: [app, mic], destination: target), outputFolder: settings.effectiveOutputDir)
        await fulfillment(of: [started], timeout: 10)

        let body = try RecordingsSettingsView(settings: settings, combinedRecordingExport: export).inspect()
        XCTAssertTrue(try body.find(viewWithAccessibilityIdentifier: A11yID.exportCombinedRecordingButton).isDisabled())
        try body.find(viewWithAccessibilityIdentifier: A11yID.exportCombinedRecordingCancelButton).find(ViewType.Button.self).tap()

        // The rebuild cannot be interrupted: until it returns, the row says so
        // and a second export cannot start.
        let cancelling = try RecordingsSettingsView(settings: settings, combinedRecordingExport: export).inspect()
        XCTAssertNoThrow(try cancelling.find(text: "Cancelling..."))
        XCTAssertTrue(try cancelling.find(viewWithAccessibilityIdentifier: A11yID.exportCombinedRecordingButton).isDisabled())
        release.signal()
        await task?.value

        XCTAssertEqual(export.state, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    /// After an export the row shows its outcome under the button: here the
    /// refusal of one track without a mix, word for word.
    func testTheRowShowsHowTheLastExportEnded() async throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let folder = try makeTempDirectory(prefix: "export_view_status")
        let app = folder.appendingPathComponent("20260311_140000" + RecordingFileSuffix.app)
        try AudioMixer.saveWAV(samples: [0.1, 0.2], sampleRate: 16000, url: app)
        let export = CombinedRecordingExport()
        let before = try RecordingsSettingsView(settings: settings, combinedRecordingExport: export).inspect()
        XCTAssertThrowsError(try before.find(viewWithAccessibilityIdentifier: A11yID.exportCombinedRecordingStatus))

        await export.run(panels: FakePanels(picked: [app], destination: nil), outputFolder: settings.effectiveOutputDir)?.value

        let body = try RecordingsSettingsView(settings: settings, combinedRecordingExport: export).inspect()
        let status = try body.find(viewWithAccessibilityIdentifier: A11yID.exportCombinedRecordingStatus).find(ViewType.Text.self)
        XCTAssertEqual(try status.string(), CombinedRecordingExportPlan.Refusal.oneTrack(stem: "20260311_140000").message)
    }

    /// The help beside the button says that nothing is exported without a readable sidecar, the
    /// one refusal a user cannot work around by picking other files.
    func testTheHelpSaysASidecarIsNeeded() throws {
        let body = try RecordingsSettingsView(
            settings: AppSettings(defaults: makeIsolatedDefaults()), combinedRecordingExport: CombinedRecordingExport(),
        ).inspect()
        XCTAssertTrue(body.findAll(HelpBadge.self).contains { badge in
            (try? badge.actualView().text.contains("Without a readable _recording.json nothing is exported")) == true
        })
    }

    func testTheStatusLineSaysWhatHappened() {
        typealias State = CombinedRecordingExport.State
        XCTAssertNil(State.idle.statusText)
        XCTAssertNil(State.exporting(name: "x_mix.wav").statusText)
        XCTAssertNil(State.cancelling(name: "x_mix.wav").statusText, "the row says Cancelling... beside the spinner")
        XCTAssertEqual(State.saved(URL(fileURLWithPath: "/tmp/x_mix.wav")).statusText, "Saved x_mix.wav.")
        XCTAssertEqual(State.refused("reason").statusText, "reason")
        XCTAssertEqual(State.failed("failure").statusText, "failure")
        XCTAssertEqual(State.cancelled.statusText, "Export cancelled.")
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ExportCombinedRecordingSettingsTests-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suite) }
        guard let defaults = DefaultsSuite.open(suite) else {
            fatalError("Could not create test UserDefaults suite")
        }
        return defaults
    }
}
