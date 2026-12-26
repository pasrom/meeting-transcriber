#if !APPSTORE
    @testable import Automation
#endif
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
import XCTest

/// Rows a freshly built pane does not have, since they wait for an answer from
/// Notion, a file in the templates folder, an update or an opened group.
extension SettingsCatalogSituation {
    /// Everything of the kind that goes with `settings`, which must have Notion
    /// connected and the OpenAI-compatible provider selected.
    static func lateRows(_ settings: AppSettings, _ testCase: XCTestCase) throws -> [SettingsCatalogPane] {
        try notionRows(testCase) + updateRows(settings) + [
            advancedConnectionRows(settings),
            templateRows(testCase),
            SettingsCatalogPane(.meetings, MeetingsSettingsView(settings: settings, notificationVisibility: .unread)),
        ]
    }

    /// Connection Settings with its Advanced rows open.
    static func advancedConnectionRows(_ settings: AppSettings) throws -> SettingsCatalogPane {
        try SettingsCatalogPane(.meetingNotes, OpenAIConnectionSection(
            settings: settings,
            apiKeyDrafts: ProtocolAPIKeyDrafts(settings: settings),
            advanced: OpenAIAdvancedDisclosure(isOpen: true),
        ))
    }

    /// The Notion rows for each choice in the database menu. Over settings
    /// without a database, since a suggested one is confirmed only then.
    private static func notionRows(_ testCase: XCTestCase) throws -> [SettingsCatalogPane] {
        let settings = try testCase.makeIsolatedSettings()
        settings.notionExportEnabled = true
        settings.notionAPIKey = "test-key"

        func pane(_ choice: String, parentPage: String = "") throws -> SettingsCatalogPane {
            let client = StubNotionSettingsClient()
            let model = NotionExportSettingsModel(settings: settings) { _ in client }
            model.isNotionConnected = true
            model.selectedDatabaseTag = choice
            model.databaseSchemaStatus = client.schema
            model.availablePages = [NotionPageItem(id: StubNotionSettingsClient.parentID, title: "Team")]
            model.selectedParentPageID = parentPage
            return try SettingsCatalogPane(.integrations, NotionExportSettingsView(settings: settings, model: model))
        }
        return try [
            pane(StubNotionSettingsClient.databaseID),
            pane(NotionExportSettingsModel.customDatabaseTag),
            pane(NotionExportSettingsModel.createDatabaseTag, parentPage: NotionExportSettingsModel.manualParentTag),
        ]
    }

    private static func templateRows(_ testCase: XCTestCase) throws -> SettingsCatalogPane {
        let fixture = try ProtocolTemplatesFixture(testCase, templates: ["Standup"])
        return try SettingsCatalogPane(.meetingNotes, ProtocolTemplatesSettingsView(model: fixture.makeModel()))
    }

    /// An available update, for a Homebrew install and for one from the DMG.
    private static func updateRows(_ settings: AppSettings) throws -> [SettingsCatalogPane] {
        try [HomebrewCask.stable, nil].map { cask in
            let checker = UpdateChecker(provider: MockUpdateProvider(), installedCask: cask)
            checker.availableUpdate = try ReleaseInfo(
                tagName: "v1.0.0",
                name: "Release v1.0.0",
                prerelease: false,
                htmlURL: XCTUnwrap(URL(string: "https://example.com/v1.0.0")),
                dmgURL: URL(string: "https://example.com/app.dmg"),
            )
            return try SettingsCatalogPane(.about, AboutSettingsView(settings: settings, updateChecker: checker))
        }
    }
}

#if !APPSTORE
    extension SettingsCatalogSituation {
        /// The hooks of `settings`, each of whose runs fails at once.
        static func hooksModel(_ settings: AppSettings) -> HooksSettingsModel {
            let fail: HookDispatcher.Run = { _, _, _, _ in HookRun(outcome: .exited(1), errorOutput: "") }
            let dispatcher = HookDispatcher(hooks: { settings.hooks }, notifier: SilentNotifier(), run: fail)
            return HooksSettingsModel(settings: settings, dispatcher: dispatcher) { nil }
        }

        /// One hook with a failed run, which is when its row has every button.
        func addFailedHook(_ testCase: XCTestCase) async {
            settings.addHook(at: "/hooks/archive")
            for hook in settings.hooks {
                settings.setHook(hook.id, gets: HookPayload.Event.notesFinished.rawValue, true)
            }
            hooks.dispatcher.send(HookPayload(FinishedNotes(
                jobID: UUID(), title: MeetingTitle(text: "a", origin: .meeting), capture: nil,
                notesPath: URL(fileURLWithPath: "/notes/a.md"), transcriptPath: nil,
            )))
            await testCase.waitFor { hooks.dispatcher.counts.failed == 1 }
        }
    }
#endif
