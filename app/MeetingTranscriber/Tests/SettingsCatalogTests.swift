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

    /// Without this a condition the situations never leave alone would pass the
    /// test above unchecked: each setting must be shown somewhere, and each of
    /// its needs must somewhere be the only one that fails.
    func testTheSituationsDecideEveryNeed() async throws {
        let situations = try await SettingsCatalogSituation.all(self)
        for setting in SettingID.allCases {
            let failing = situations.map { situation in setting.entry.needs.filter { !situation.meets($0) } }
            XCTAssertTrue(failing.contains([]), "no situation shows \(setting)")
            for need in setting.entry.needs {
                XCTAssertTrue(failing.contains([need]), "no situation where \(setting) lacks only \(need)")
            }
        }
    }

    func testEveryShownSettingIsNamedInItsSection() async throws {
        for situation in try await SettingsCatalogSituation.all(self) {
            let texts = try situation.panes.map(\.texts).reduce(into: [:]) { all, pane in
                all.merge(pane) { $0.union($1) }
            }
            for setting in SettingID.allCases where setting.entry.needs.allSatisfy(situation.meets) {
                // With a colon where the control follows on the same line.
                XCTAssertFalse(
                    texts[setting.entry.section, default: []].isDisjoint(with: [setting.name, setting.name + ":"]),
                    "\(situation.name): \"\(setting.name)\" is not shown in \(setting.entry.section.title)",
                )
            }
        }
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
            for missing in ["Claude", "Homebrew"] {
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
        XCTAssertEqual(CaptionsSettingsView.followsTranscriptionNote, "Captions use the engine and language set in Transcription.")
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
