@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

/// What one result in the search of the Settings window says, to the eye and to
/// VoiceOver. The field and its keys are `SettingsSearchFieldTests`.
@MainActor
final class SettingsSearchResultTests: XCTestCase {
    private func sidebar(
        _ settings: AppSettings, _ search: SettingsSearchState,
    ) throws -> InspectableView<ViewType.ClassifiedView> {
        try AnyView(SettingsSidebar(
            settings: settings, search: search, navigator: SettingsNavigator { _ in }, hasLeftoverWhisperKitModels: false,
        ) { _ in }).inspect().classified()
    }

    /// Some settings are called what their section is.
    func testAResultDoesNotSayItsNameTwice() throws {
        let settings = try makeIsolatedSettings()
        let search = SettingsSearchState()
        let alike = SettingID.allCases.filter { ($0.entry.fold?.title ?? $0.entry.section.title) == $0.standaloneName }
        #if !APPSTORE
            XCTAssertTrue(alike.contains(.hooks), "test premise")
        #endif
        for setting in alike {
            search.query = setting.standaloneName
            let result = try sidebar(settings, search)
                .find(viewWithAccessibilityIdentifier: A11yID.settingsSearchResult(setting))
            XCTAssertEqual(try result.findAll(ViewType.Text.self).map { try $0.string() }, [setting.standaloneName])
            XCTAssertEqual(try result.accessibilityLabel().string(), "\(setting.standaloneName), \(setting.tab.label)")
        }
    }

    /// The pane is the heading over the result, and VoiceOver says it anyway.
    func testAResultDoesNotRepeatThePaneItIsListedUnder() throws {
        let settings = try makeIsolatedSettings()
        let search = SettingsSearchState()
        search.query = SettingID.transcriptionEngine.standaloneName
        let result = try sidebar(settings, search)
            .find(viewWithAccessibilityIdentifier: A11yID.settingsSearchResult(.transcriptionEngine))
        XCTAssertEqual(try result.findAll(ViewType.Text.self).map { try $0.string() }, ["Transcription engine"])
        XCTAssertEqual(try result.accessibilityLabel().string(), "Transcription engine, Transcription")
    }

    /// Without the second line a result has its name and pane alone.
    func testNoTwoResultsLookOrSoundTheSame() throws {
        let settings = try makeIsolatedSettings()
        let search = SettingsSearchState()
        var seen: [String: SettingID] = [:], heard: [String: SettingID] = [:]
        for setting in SettingID.allCases {
            search.query = setting.standaloneName
            guard let result = try? sidebar(settings, search)
                .find(viewWithAccessibilityIdentifier: A11yID.settingsSearchResult(setting)) else { continue }
            let texts = try result.findAll(ViewType.Text.self).map { try $0.string() }
            let look = ([setting.tab.label] + texts).joined(separator: "|")
            XCTAssertNil(seen.updateValue(setting, forKey: look), look)
            let sound = try result.accessibilityLabel().string()
            XCTAssertNil(heard.updateValue(setting, forKey: sound), sound)
        }
        XCTAssertGreaterThan(seen.count, 80)
    }
}
