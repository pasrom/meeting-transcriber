@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import ViewInspector
import XCTest

@MainActor
final class OutputSettingsViewTests: XCTestCase {
    // MARK: - OutputSettingsLogic.displayPath

    func testDisplayPathAbbreviatesHomePrefix() {
        let home = URL(fileURLWithPath: "/Users/alice")
        let url = URL(fileURLWithPath: "/Users/alice/Documents/Meetings")
        XCTAssertEqual(
            OutputSettingsLogic.displayPath(for: url, home: home),
            "~/Documents/Meetings",
        )
    }

    func testDisplayPathReturnsFullPathOutsideHome() {
        let home = URL(fileURLWithPath: "/Users/alice")
        let url = URL(fileURLWithPath: "/Volumes/External/Meetings")
        XCTAssertEqual(
            OutputSettingsLogic.displayPath(for: url, home: home),
            "/Volumes/External/Meetings",
        )
    }

    func testDisplayPathExactlyHomeReturnsTilde() {
        let home = URL(fileURLWithPath: "/Users/alice")
        XCTAssertEqual(OutputSettingsLogic.displayPath(for: home, home: home), "~")
    }

    func testDisplayPathDifferentUserHomeReturnsFull() {
        let home = URL(fileURLWithPath: "/Users/alice")
        let url = URL(fileURLWithPath: "/Users/bob/Documents")
        XCTAssertEqual(
            OutputSettingsLogic.displayPath(for: url, home: home),
            "/Users/bob/Documents",
        )
    }

    /// Regression guard: a naive `hasPrefix` match treats `/Users/alicebob/foo`
    /// as inside `/Users/alice` and yields `~bob/foo`. Boundary must be a path
    /// component (`/` or end-of-string).
    func testDisplayPathDoesNotMatchAcrossComponentBoundary() {
        let home = URL(fileURLWithPath: "/Users/alice")
        let url = URL(fileURLWithPath: "/Users/alicebob/foo")
        XCTAssertEqual(
            OutputSettingsLogic.displayPath(for: url, home: home),
            "/Users/alicebob/foo",
        )
    }

    // MARK: - OutputSettingsLogic.retentionDaysLabel

    func testRetentionDaysLabelSpellsOutZeroAndSingular() {
        XCTAssertEqual(OutputSettingsLogic.retentionDaysLabel(0), "0 days (right away)")
        XCTAssertEqual(OutputSettingsLogic.retentionDaysLabel(1), "1 day")
        XCTAssertEqual(OutputSettingsLogic.retentionDaysLabel(30), "30 days")
    }

    // MARK: - OutputSettingsLogic.mergePickerOptions

    func testMergePickerOptionsPrependsSelectedWhenAbsent() {
        let result = OutputSettingsLogic.mergePickerOptions(
            available: ["gpt-4", "gpt-3.5"], selected: "custom-tag:latest",
        )
        XCTAssertEqual(result, ["custom-tag:latest", "gpt-4", "gpt-3.5"])
    }

    func testMergePickerOptionsKeepsListUnchangedWhenSelectedPresent() {
        let result = OutputSettingsLogic.mergePickerOptions(
            available: ["gpt-4", "gpt-3.5"], selected: "gpt-4",
        )
        XCTAssertEqual(result, ["gpt-4", "gpt-3.5"])
    }

    func testMergePickerOptionsKeepsListUnchangedForEmptySelected() {
        let result = OutputSettingsLogic.mergePickerOptions(
            available: ["gpt-4"], selected: "",
        )
        XCTAssertEqual(result, ["gpt-4"])
    }

    func testMergePickerOptionsEmptyAvailableYieldsJustSelected() {
        let result = OutputSettingsLogic.mergePickerOptions(
            available: [], selected: "gpt-4",
        )
        XCTAssertEqual(result, ["gpt-4"])
    }

    func testMergePickerOptionsEmptyAvailableAndEmptySelectedYieldsEmpty() {
        let result = OutputSettingsLogic.mergePickerOptions(available: [], selected: "")
        XCTAssertTrue(result.isEmpty)
    }

    // MARK: - Protocol language list

    func testProtocolLanguagesContainNoDuplicates() {
        // The picker uses the names as ForEach ids, so a repeat would collide.
        let languages = AppSettings.protocolLanguages
        XCTAssertEqual(languages.count, Set(languages).count)
    }

    // MARK: - Render

    func testViewRendersWithDefaultSettings() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let view = OutputSettingsView(settings: settings)
        XCTAssertNoThrow(try view.inspect())
    }

    func testOpenAIProviderExplainsConnectionsAndTheirSettingsInHelp() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        settings.protocolProvider = .openAICompatible
        let body = try OutputSettingsView(settings: settings).inspect()
        let helpTexts = try body.findAll(HelpBadge.self).map { try $0.actualView().text }

        XCTAssertTrue(helpTexts.contains(SettingsHelp.openAIProvider))
        XCTAssertTrue(helpTexts.contains(SettingsHelp.openAIConnection))
        XCTAssertNoThrow(try body.find(text: "Connection Settings"))
    }

    func testAdvancedIsCollapsedForAValidHeaderName() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        settings.protocolProvider = .openAICompatible
        settings.openAIAPIKeyPlacement = .customHeader
        settings.openAIAPIKeyHeaderName = "x-api-key"
        let body = try OutputSettingsView(settings: settings).inspect()

        // The Advanced row renders, so the missing picker is not a failed lookup.
        XCTAssertNoThrow(try body.find(viewWithAccessibilityIdentifier: A11yID.openAIAdvancedToggle))
        XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.openAIAPIKeyPlacementPicker))
    }

    func testAnInvalidHeaderNameKeepsAdvancedOpen() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        settings.protocolProvider = .openAICompatible
        settings.openAIAPIKeyPlacement = .customHeader
        settings.openAIAPIKeyHeaderName = "Content-Type"
        let body = try OutputSettingsView(settings: settings).inspect()

        XCTAssertNoThrow(try body.find(viewWithAccessibilityIdentifier: A11yID.openAIAPIKeyHeaderNameWarning))
    }

    // MARK: - Recording storage

    func testCompressToggleWritesTheSetting() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let body = try OutputSettingsView(settings: settings, keptRecordingCodec: .available).inspect()

        let toggle = try body.find(viewWithAccessibilityIdentifier: A11yID.compressKeptRecordingsToggle)
        XCTAssertFalse(toggle.isDisabled())
        try toggle.find(ViewType.Toggle.self).tap()

        XCTAssertTrue(settings.compressKeptRecordings)
    }

    func testCompressToggleIsDisabledWithAReasonWithoutFLAC() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let body = try OutputSettingsView(settings: settings, keptRecordingCodec: .unavailable(reason: "notNativeFLAC")).inspect()

        XCTAssertTrue(try body.find(viewWithAccessibilityIdentifier: A11yID.compressKeptRecordingsToggle).isDisabled())
        let reason = try body.find(viewWithAccessibilityIdentifier: A11yID.compressKeptRecordingsUnavailable).text().string()
        XCTAssertTrue(reason.contains("notNativeFLAC"), reason)
    }

    /// Switched on before FLAC went away (an OS update): it can still be
    /// switched off.
    func testCompressToggleOnWithoutFLACCanBeSwitchedOff() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        settings.compressKeptRecordings = true
        let body = try OutputSettingsView(settings: settings, keptRecordingCodec: .unavailable(reason: "notNativeFLAC")).inspect()

        let toggle = try body.find(viewWithAccessibilityIdentifier: A11yID.compressKeptRecordingsToggle)
        XCTAssertFalse(toggle.isDisabled())
        try toggle.find(ViewType.Toggle.self).tap()
        XCTAssertFalse(settings.compressKeptRecordings)
    }

    func testKeepCombinedToggleWritesTheSetting() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let body = try OutputSettingsView(settings: settings, keptRecordingCodec: .available).inspect()

        try body.find(viewWithAccessibilityIdentifier: A11yID.keepCombinedRecordingToggle).find(ViewType.Toggle.self).tap()

        XCTAssertFalse(settings.keepCombinedRecording, "on by default, so one tap switches it off")
    }

    func testTheProbeStillRunningLeavesTheToggleUsable() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let body = try OutputSettingsView(settings: settings).inspect()

        XCTAssertFalse(try body.find(viewWithAccessibilityIdentifier: A11yID.compressKeptRecordingsToggle).isDisabled())
        XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.compressKeptRecordingsUnavailable))
    }

    /// The file-name toggle says which line of the notes names the files.
    func testUseAITitleForFilenamesToggleExplainsTheHeadingRule() throws {
        let toggle = try OutputSettingsView(settings: AppSettings(defaults: makeIsolatedDefaults())).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.useAITitleForFilenamesToggle)

        XCTAssertEqual(try toggle.find(HelpBadge.self).actualView().text, SettingsHelp.aiTitleForFilenames)
    }

    /// The templates section's model is not made in the Output tab's init,
    /// where every rebuild of the tab would list the folder again: a template
    /// written between the init and the first draw is already listed. That
    /// SwiftUI then keeps it is `StateObject`'s promise, not tested here.
    func testTheTemplatesModelIsNotMadeInTheViewsInit() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let store = try ProtocolTemplateStore(directory: makeTempDirectory(prefix: "output-templates"))
        let view = OutputSettingsView(settings: settings, templateStore: store)
        try "Board template".write(to: store.fileURL(named: "Board"), atomically: true, encoding: .utf8)

        XCTAssertNoThrow(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateEdit(0)))
    }

    /// Without a provider no notes are made, so there is no template to pick.
    func testNoneProviderHidesTheTemplatesSection() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let store = try ProtocolTemplateStore(directory: makeTempDirectory(prefix: "output-templates"))
        settings.protocolProvider = .none
        let hidden = try OutputSettingsView(settings: settings, templateStore: store).inspect()
        // The language picker renders, so the missing section is not a failed lookup.
        XCTAssertNoThrow(try hidden.find(text: "Notes Language"))
        XCTAssertThrowsError(try hidden.find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateDefaultPicker))

        settings.protocolProvider = .openAICompatible
        let shown = try OutputSettingsView(settings: settings, templateStore: store).inspect()
        XCTAssertNoThrow(try shown.find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateDefaultPicker))
    }

    #if !APPSTORE
        func testClaudeCLIProviderExplainsItselfInHelpAndKeepsTheBillingNoteInView() throws {
            let settings = AppSettings(defaults: makeIsolatedDefaults())
            settings.protocolProvider = .claudeCLI
            let body = try OutputSettingsView(settings: settings).inspect()
            XCTAssertNoThrow(try body.find(HelpBadge.self) { try $0.actualView().text == SettingsHelp.claudeCLIProvider })
            XCTAssertNoThrow(try body.find(viewWithAccessibilityIdentifier: A11yID.claudeAPIKeyBillingNote))
        }

        func testClaudeCLIProviderHidesConnectionSettings() throws {
            let settings = AppSettings(defaults: makeIsolatedDefaults())
            settings.protocolProvider = .claudeCLI
            let body = try OutputSettingsView(settings: settings).inspect()
            // The binary picker renders, so the missing section is not a failed lookup.
            XCTAssertNoThrow(try body.find(text: "Claude CLI"))
            XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionSection))
        }
    #endif

    // MARK: - Helpers

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "OutputSettingsViewTests-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suite) }
        guard let defaults = DefaultsSuite.open(suite) else {
            fatalError("Could not create test UserDefaults suite")
        }
        return defaults
    }
}
