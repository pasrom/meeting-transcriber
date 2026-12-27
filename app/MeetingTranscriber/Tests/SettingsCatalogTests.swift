@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import XCTest

/// Holds the settings catalog (`SettingID`) against the Settings window: every
/// pane is drawn in the situations of `SettingsCatalogSituation.all`, and what
/// it shows must be what the catalog says, in both build variants.
///
/// A control behind a condition none of the situations meets is not drawn, so
/// these tests cannot see it. The lint rule `settings_control_name` catches the
/// usual form of that, a switch or picker whose name is a literal.
@MainActor
final class SettingsCatalogTests: XCTestCase {
    func testEveryControlBelongsToASettingOfItsSection() async throws {
        let owners = Self.owners
        for situation in try await SettingsCatalogSituation.all(self) {
            for control in try situation.panes.flatMap(\.controls) {
                guard let id = control.identifier.map(Self.firstRow) else {
                    XCTFail("\(situation.name): \(control) has no identifier; add its setting to SettingID")
                    continue
                }
                guard let setting = owners[id] else {
                    XCTFail("\(situation.name): \(control) \(id) belongs to no setting; add it to SettingID")
                    continue
                }
                XCTAssertEqual(setting.entry.section, control.section, "\(situation.name): \(id) of \(setting) sits in another section")
            }
        }
    }

    func testEverySettingIsShownExactlyWhenItsNeedsHold() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            let shown = try Set(situation.panes.flatMap(\.identifiers))
            for setting in SettingID.allCases {
                XCTAssertEqual(
                    shown.contains(setting.id), setting.entry.needs.allSatisfy(situation.meets),
                    "\(situation.name): \(setting) (\(setting.id)) needs \(setting.entry.needs)",
                )
            }
        }
    }

    /// The search says what a disabled row waits for, so it has to know.
    func testEveryShownSettingIsEnabledExactlyWhileTheCatalogSaysSo() async throws {
        // Buttons with nothing to do here: no old model ticked, no recording to compress.
        let waitForWork: Set<SettingID> = [.leftoverWhisperKitModels, .compressExistingRecordings]
        for situation in try await SettingsCatalogSituation.all(self) {
            let disabled = try Set(situation.panes.flatMap(\.disabledIdentifiers))
            for setting in SettingID.allCases where setting.entry.needs.allSatisfy(situation.meets) && !waitForWork.contains(setting) {
                XCTAssertEqual(
                    !disabled.contains(setting.id), setting.entry.enabledBy.allSatisfy(situation.meets),
                    "\(situation.name): \(setting) is enabled by \(setting.entry.enabledBy)",
                )
            }
        }
    }

    /// Without this a condition the situations never leave alone would pass the
    /// test above unchecked: each setting must be shown somewhere, and each of
    /// its needs must somewhere be the only one that fails.
    func testTheSituationsDecideEveryNeed() async throws {
        let situations = try await SettingsCatalogSituation.all(self)
        for setting in SettingID.allCases {
            let failing = situations.map { situation in setting.entry.requirements.filter { !situation.meets($0) } }
            XCTAssertTrue(failing.contains([]), "no situation shows and enables \(setting)")
            for need in setting.entry.requirements {
                XCTAssertTrue(failing.contains([need]), "no situation where \(setting) lacks only \(need)")
            }
        }
    }

    /// The search has to know without building a pane what the panes go by.
    func testTheSearchAnswersEveryNeedAsThePanesDo() async throws {
        let needs = Set(SettingID.allCases.flatMap(\.entry.requirements))
        for situation in try await SettingsCatalogSituation.all(self) {
            let conditions = searchConditions(situation)
            for need in needs {
                XCTAssertEqual(conditions.meets(need), situation.meets(need), "\(situation.name): \(need)")
            }
        }
    }

    /// Whatever the settings are, a name typed into the search finds its setting,
    /// and the result leads to a row that is in the window and can be used. Not
    /// found is only what nothing in Settings would bring.
    func testEverySettingIsFoundByItsNameAndLeadsToARowThatIsThere() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            let conditions = searchConditions(situation)
            let shown = try Set(situation.panes.flatMap(\.identifiers))
            for setting in SettingID.allCases {
                let unmet = setting.entry.requirements.filter { !situation.meets($0) }
                let hits = SettingsSearch.groups(for: setting.name, meets: conditions.meets).flatMap(\.hits)
                guard let hit = hits.first(where: { $0.setting == setting }) else {
                    XCTAssertTrue(unmet.contains { $0.remedy == nil }, "\(situation.name): \(setting) is not found")
                    continue
                }
                XCTAssertTrue(shown.contains(hit.destination.id), "\(situation.name): \(setting) leads nowhere")
                XCTAssertTrue(
                    hit.destination.entry.requirements.allSatisfy(situation.meets),
                    "\(situation.name): \(setting) leads to a disabled row",
                )
            }
        }
    }

    private func searchConditions(_ situation: SettingsCatalogSituation) -> SettingConditions {
        SettingConditions(
            settings: situation.settings, hasLeftoverWhisperKitModels: situation.leftoverModels != nil,
        ) { situation.notion.isNotionConnected }
    }

    func testEveryShownSettingIsNamedInItsSection() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            let texts = try situation.panes.map(\.texts).reduce(into: [:]) { all, pane in
                all.merge(pane) { $0.union($1) }
            }
            for setting in SettingID.allCases where setting.entry.needs.allSatisfy(situation.meets) {
                XCTAssertTrue(
                    texts[setting.entry.section, default: []].contains(setting.name),
                    "\(situation.name): \"\(setting.name)\" is not shown in \(setting.entry.section.title)",
                )
            }
        }
    }

    /// Headings and buttons in title case, every other setting in sentence case.
    func testNamesAreCapitalizedOneWay() async throws {
        let properNouns: Set = [
            "Phone", "Teams", "Meeting", "Hugging", "Face", "FLAC", "VAD", "AI", "YAML", "Notion", "API", "CLI", "Markdown", "Top", "P", "Fa", "Fb",
            // The answer in the notification, as it stands there.
            "Never",
            // Named after the pane of System Settings, and the name of a feature.
            "Recording", "Automation",
        ]
        let buttons = try await Set(SettingsCatalogSituation.all(self).flatMap { situation in
            try situation.panes.flatMap { pane in
                pane.root.findAll(ViewType.Button.self).flatMap { $0.findAll(ViewType.Text.self) }.compactMap { try? $0.string() }
            }
        })
        for setting in SettingID.allCases where !buttons.contains(setting.name) {
            let capitalized = Self.words(setting.name).dropFirst().filter { $0.first?.isUppercase == true }
            XCTAssertEqual(Set(capitalized).subtracting(properNouns), [], setting.name)
        }
        for title in SettingsSection.allCases.map(\.title) + SettingID.allCases.map(\.name).filter(buttons.contains) {
            let small = Self.words(title).filter { $0.first?.isLowercase == true }
            XCTAssertEqual(Set(small).subtracting(["to", "for", "and", "or", "of", "a", "the", "in"]), [], title)
        }
    }

    /// Issues, posts and habits name a setting as it was called before.
    func testRenamedSettingsAreFoundByTheirOldNames() {
        let oldNames: [SettingID: String] = [
            .watchBrowserMeetings: "Browser Web Meetings", .pollInterval: "Poll Interval", .gracePeriod: "Grace Period",
            .startRecordingsMicMuted: "Mic Muted", .micMuteHotkey: "Mute Mic Shortcut",
            .silentChannelIndicator: "Detect Silent Capture Channel", .silentTrackWatchdog: "Rebuild a Silent App-Audio Capture",
            .terminologyRules: "Canonical terminology", .micName: "Mic Speaker Name", .recognitionStats: "Window", .processingStats: "Window",
            .diarization: "Speaker Diarization", .diarizer: "Diarizer",
            .recordingRetentionDays: "Keep recordings for", .outputFolder: "Output Folder",
        ]
        for (setting, old) in oldNames {
            XCTAssertTrue(setting.searchWords.contains { $0.localizedCaseInsensitiveCompare(old) == .orderedSame }, old)
            XCTAssertFalse(setting.name.localizedCaseInsensitiveContains(old), old)
        }
    }

    /// A text built from a String shows Markdown as it is written.
    func testNoPaneShowsBackticks() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            for text in try situation.panes.flatMap(\.texts.values).joined() {
                XCTAssertFalse(text.contains("`"), "\(situation.name): \(text)")
            }
        }
    }

    private static func words(_ text: String) -> [String] {
        text.matches(of: /[\w-]+/).map { String($0.output) }
    }

    func testEveryPaneDrawsTheSectionsOfItsTab() async throws {
        var drawn: Set<SettingsSection> = []
        for situation in try await SettingsCatalogSituation.all(self) {
            for pane in try situation.panes {
                for section in pane.root.findAll(ViewType.Section.self) {
                    guard let header = SettingsCatalogPane.section(of: section) else {
                        XCTFail("a section in \(pane.tab) has no SettingsSection")
                        continue
                    }
                    drawn.insert(header)
                    XCTAssertEqual(header.tab, pane.tab, "\(header) is drawn in \(pane.tab)")
                    // It would hide the identifiers of the controls inside.
                    XCTAssertNil(try? section.accessibilityIdentifier(), "\(header) has an identifier on the Section")
                }
            }
        }
        XCTAssertEqual(drawn, Set(SettingsSection.allCases))
    }

    /// An entry naming a control that is gone would keep looking right.
    func testEveryPartOfASettingIsDrawnSomewhere() async throws {
        // Cancel buttons, drawn only while the run they stop is going.
        let onlyDuringARun: Set = [A11yID.compressExistingRecordingsCancelButton, A11yID.exportCombinedRecordingCancelButton]
        let drawn = try await Set(SettingsCatalogSituation.all(self).flatMap { try $0.panes.flatMap(\.identifiers) })
        let parts = Set(SettingID.allCases.flatMap(\.entry.parts))
        XCTAssertEqual(parts.subtracting(drawn), onlyDuringARun)
    }

    /// The name beside a field or stepper is a text of its own, so without a
    /// label VoiceOver says "text field" and "stepper" and not of what.
    func testEveryFieldAndStepperHasALabelForVoiceOver() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            for pane in try situation.panes {
                XCTAssertEqual(pane.unlabelledFields, [], "\(situation.name): \(pane.tab)")
            }
        }
    }

    func testNoIdentifierBelongsToTwoSettings() {
        let all = SettingID.allCases.flatMap { [$0.id] + $0.entry.parts }
        let repeated = Dictionary(grouping: all) { $0 }.filter { $1.count > 1 }.keys
        XCTAssertEqual(repeated.sorted(), [])
    }

    func testSearchWordsAddToTheName() {
        for setting in SettingID.allCases {
            XCTAssertFalse(setting.searchWords.isEmpty, "\(setting) has no search words")
            for word in setting.searchWords {
                XCTAssertFalse(setting.name.localizedCaseInsensitiveContains(word), "\(setting): \"\(word)\" is in its name already")
            }
        }
    }

    #if APPSTORE
        func testNoSearchWordNamesWhatThisBuildLacks() {
            let words = Set(SettingID.allCases.flatMap(\.searchWords))
            for missing in ["Claude", "Homebrew", "Safari", "update"] {
                XCTAssertFalse(words.contains { $0.localizedCaseInsensitiveContains(missing) }, missing)
            }
        }
    #endif

    /// The first two are saved with jobs, so moving their setting also needs the
    /// old wording in `PipelineQueue.earlierWarningTexts`; docs/automation-api.md
    /// quotes the pane.
    func testTextsSayWhereTheirSettingIs() {
        XCTAssertEqual(
            PipelineQueue.notionExportUnconfiguredWarning,
            "Notion export skipped: add an API token and choose a database in Settings → Integrations",
        )
        XCTAssertEqual(
            PipelineQueue.notesRetryNoProviderWarning,
            "Choose a meeting notes provider in Settings → Meeting Notes to make the meeting notes",
        )
        XCTAssertEqual(MeetingNotesFailure.noProvider.summary, "No meeting notes provider is chosen in Settings → Meeting Notes")
        XCTAssertEqual(
            PipelineController.notesProviderNoneNotice.body,
            "Choose a meeting notes provider in Settings → Meeting Notes first.",
        )
        XCTAssertEqual(SettingsSection.notionExport.location, "Settings → Integrations → Notion Database Export")
        XCTAssertEqual(SettingID.consentDeniedApps.tab.location, "Settings → Meetings")
        XCTAssertEqual(CaptionsSettingsView.followsTranscriptionNote, "Captioning depends on the engine and spoken language chosen in Transcription.")
    }

    /// The search leads to a setting by the mark behind its row.
    func testEveryShownSettingHasOneMark() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            for pane in try situation.panes {
                let marks = try pane.root.findAll(SettingRowMark.self).map { try $0.actualView().setting }
                let shown = Set(pane.identifiers)
                XCTAssertEqual(
                    marks.map(String.init(describing:)).sorted(),
                    SettingID.allCases.filter { shown.contains($0.id) }.map(String.init(describing:)).sorted(),
                    "\(situation.name): \(pane.tab)",
                )
            }
        }
    }

    /// With every group closed, as somebody finds the window, exactly the rows
    /// of the groups are out of sight, and each group has its row there.
    func testAClosedGroupHidesExactlyItsSettings() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            let shown = try Set(situation.panes(SettingsNavigator()).flatMap(\.identifiers))
            for setting in SettingID.allCases where setting.entry.needs.allSatisfy(situation.meets) {
                XCTAssertEqual(shown.contains(setting.id), setting.entry.fold == nil, "\(situation.name): \(setting)")
            }
            for fold in SettingsFold.allCases {
                let isPossible = fold.settings.isEmpty || fold.settings.contains { $0.entry.needs.allSatisfy(situation.meets) }
                XCTAssertEqual(shown.contains(A11yID.settingsFold(fold)), isPossible, "\(situation.name): \(fold)")
            }
        }
    }

    /// One order for the sections, so that a list made from the catalog goes
    /// down a pane the way the pane does.
    func testEachPaneShowsItsSectionsInTheOrderOfTheCatalog() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            for pane in try situation.panes {
                let shown = pane.sections
                XCTAssertEqual(shown, SettingsSection.allCases.filter(shown.contains), "\(situation.name): \(pane.tab)")
            }
        }
    }

    /// The restart scenario runs in a VM only; a control it looks for on the
    /// wrong tab would be found out there, as a timeout.
    func testTheRestartScenarioLooksOnTheTabOfEachSetting() throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("../../../scripts/e2e-settings-persist-scenario.sh")
        let rows = try String(contentsOf: script, encoding: .utf8)
            .matches(of: /(?m)^(?:CHANGES=")?(\w+);(\w+);(?:switch|popup|text);/)
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            let setting = Self.owners[String(row.2)]
            XCTAssertEqual(setting?.tab.rawValue, String(row.1), String(row.2))
        }
    }

    // MARK: - Helpers

    private static var owners: [String: SettingID] {
        var owners: [String: SettingID] = [:]
        for setting in SettingID.allCases {
            for id in [setting.id] + setting.entry.parts {
                owners[id] = setting
            }
        }
        return owners
    }

    /// The catalog lists the controls of a list by its first row.
    private static func firstRow(_ identifier: String) -> String {
        identifier.replacing(/\.\d+/, with: ".0")
    }
}
