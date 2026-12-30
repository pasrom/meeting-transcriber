import AppKit
import Core
import Pipeline
import ProtocolGen
import SwiftUI

/// Settings → Meeting Notes: who writes the notes and what they contain.
struct MeetingNotesSettingsView: View {
    @Bindable var settings: AppSettings

    #if !APPSTORE
        @State private var claudeBinaries: [String] = ["claude"]
    #endif
    @State private var testingConnection = false
    @State private var connectionTestResult: ConnectionTestResult?
    @State private var availableModels: [String] = []
    @State private var didAttemptConnectionTest = false
    /// What the Meeting Notes Templates section shows, over the templates
    /// folder this view was handed.
    @StateObject private var templates: ProtocolTemplatesModelHolder
    static let fieldWidth: CGFloat = 260
    /// The API key, endpoint, header name and model fields type into these, not into
    /// the Keychain or the settings.
    @StateObject private var apiKeyDrafts: ProtocolAPIKeyDrafts

    /// `templateStore` is the templates folder; tests hand in a temp folder.
    init(
        settings: AppSettings,
        templateStore: ProtocolTemplateStore = .production,
        // swiftlint:disable:next unneeded_escaping
        apiKeyDrafts: @autoclosure @escaping () -> ProtocolAPIKeyDrafts? = nil,
    ) {
        self.settings = settings
        // Built once, by `StateObject`; see `ProtocolTemplatesModelHolder`.
        _templates = StateObject(wrappedValue: ProtocolTemplatesModelHolder(store: templateStore, settings: settings))
        _apiKeyDrafts = StateObject(wrappedValue: apiKeyDrafts() ?? ProtocolAPIKeyDrafts(settings: settings))
    }

    var body: some View {
        Form {
            RecordOnlyHint(settings: settings, tab: .meetingNotes)

            providerSection

            if settings.protocolProvider == .openAICompatible, settings.activeOpenAIConnection != nil {
                OpenAIConnectionSection(settings: settings, openAIKey: apiKeyDrafts.openAI, drafts: apiKeyDrafts.connection)
            }

            meetingNotesSections
        }
        .formStyle(.grouped)
        .onAppear {
            #if !APPSTORE
                claudeBinaries = ClaudeCLIProtocolGenerator.availableClaudeBinaries()
            #endif
        }
        // A hidden Settings window and a quit reach neither a focus change nor
        // `onDisappear`, so an edited key is handed over here as well.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            apiKeyDrafts.settingsWindowWillClose(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            apiKeyDrafts.commitPending()
            settings.finishSavingAPIKeysBeforeQuit()
        }
    }

    private var meetingNotesSection: some View {
        Section(.meetingNotes) {
            NotesLanguagePicker(settings: settings)

            SettingToggle(.includeFullTranscript, isOn: $settings.includeFullTranscriptInProtocol)
            SettingToggle(.saveRawTranscript, isOn: $settings.saveRawTranscriptSeparately)
            HelpfulToggle(
                .aiTitleForFilenames,
                help: SettingsHelp.aiTitleForFilenames,
                isOn: $settings.useAITitleForFilenames,
            )
            HelpfulToggle(
                .addFrontmatter,
                help: SettingsHelp.addFrontmatterToNotes,
                isOn: $settings.addFrontmatterToNotes,
            )
            SettingToggle(.notifyOnNotesFailure, isOn: $settings.notifyOnMeetingNotesFailure)
        }
    }

    private var providerSection: some View {
        Section(.aiProvider, help: providerHelp) {
            NotesProviderPicker(settings: settings)

            providerConfigView
        }
    }

    @ViewBuilder
    private var providerConfigView: some View { // swiftlint:disable:this attributes
        switch settings.protocolProvider {
        #if !APPSTORE
            case .claudeCLI:
                SettingPicker(.claudeBinary, selection: $settings.claudeBin) {
                    ForEach(claudeBinaries, id: \.self) { bin in
                        Text(bin).tag(bin)
                    }
                }

                APIKeyRow(setting: .claudeAPIKey, identifier: A11yID.claudeAPIKeyField, key: apiKeyDrafts.claude)

                // In view rather than in the help popover: it is what saves a surprise bill.
                Text("A key set here is billed separately from your subscription.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(A11yID.claudeAPIKeyBillingNote)
        #endif

        case .openAICompatible:
            OpenAIConnectionControls(settings: settings, switchConnection: switchConnection)
            if settings.activeOpenAIConnection != nil { modelRow }

        case .none:
            EmptyView()
        }
    }

    private var providerHelp: String {
        switch settings.protocolProvider {
        #if !APPSTORE
            case .claudeCLI: SettingsHelp.claudeCLIProvider
        #endif

        case .openAICompatible: SettingsHelp.openAIProvider

        case .none: SettingsHelp.noProvider
        }
    }

    private var modelRow: some View {
        HStack {
            if !availableModels.isEmpty {
                Picker(selection: $settings.openAIModel) {
                    ForEach(modelPickerOptions, id: \.self) { model in
                        Text(model).tag(model)
                    }
                } label: {
                    modelLabel
                }
                .accessibilityIdentifier(A11yID.openAIModelField)
            } else {
                modelLabel
                Spacer()
                modelField
            }

            let fetchTitle = availableModels.isEmpty ? "Fetch Models" : "Refresh Models"
            Button {
                apiKeyDrafts.connection.commit()
                apiKeyDrafts.openAI.commit()
                apiKeyDrafts.openAI.retryRefusedRead()
                testConnection()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(testingConnection)
            .help(fetchTitle)
            .accessibilityLabel(fetchTitle)
            .accessibilityIdentifier(A11yID.openAIRefreshModelsButton)
        }
        .settingRow(.openAIModel)
        .onAppear {
            if availableModels.isEmpty && !didAttemptConnectionTest && !settings.replacedUnreadableConnection {
                testConnection()
            }
        }
    }

    private var modelLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(.openAIModel)
            if testingConnection {
                Text("Checking\u{2026}")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let result = connectionTestResult {
                switch result {
                case let .success(msg):
                    Label(msg, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)

                case let .failure(msg):
                    Label(msg, systemImage: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    // MARK: - Helpers

    /// What was typed is handed to the connection being left before the change,
    /// and the key field then shows the selected connection's key.
    private func switchConnection(_ change: () -> Void) {
        apiKeyDrafts.commitPending()
        change()
        apiKeyDrafts.openAI.show(settings.storedOpenAIKey)
        availableModels = []
        connectionTestResult = nil
        testingConnection = false
    }

    private func testConnection() {
        Task { await fetchModels() }
    }

    /// Fetches the server's list of models, which also tests the connection.
    func fetchModels() async {
        guard settings.activeOpenAIConnection != nil else { return }
        didAttemptConnectionTest = true
        guard let endpoint = settings.usedOpenAIEndpoint else {
            availableModels = []
            connectionTestResult = .failure(ProtocolError.unusableEndpoint.localizedDescription)
            return
        }
        testingConnection = true
        connectionTestResult = nil
        let connectionID = settings.activeOpenAIConnectionID
        let key = await apiKeyDrafts.openAI.savedKey()
        guard settings.activeOpenAIConnectionID == connectionID else { return }
        // The key was read for the address of before.
        guard settings.usedOpenAIEndpoint == endpoint else {
            testingConnection = false
            return
        }
        // Asked without its key, the server would only answer that it wants one.
        guard key != .failed else {
            testingConnection = false
            availableModels = []
            connectionTestResult = .failure("The saved key could not be read.")
            return
        }
        let result = await OpenAIProtocolGenerator.testConnection(
            endpoint: settings.openAIEndpoint,
            model: settings.openAIModel,
            apiKey: key.value,
            apiKeyPlacement: settings.openAIAPIKeyPlacement,
            apiKeyHeaderName: settings.openAIAPIKeyHeaderName,
        )
        // Another connection was selected meanwhile: its model must not be
        // replaced by this one's list.
        guard settings.activeOpenAIConnectionID == connectionID else { return }
        testingConnection = false
        switch result {
        case let .success(models):
            availableModels = models
            if let first = models.first {
                // The picker takes the field's place. An edit left behind
                // would replace the model at the next commit.
                apiKeyDrafts.connection.commit(\.openAIModel)
                // Opening the pane is enough to get here, and a list can leave
                // out a model that works, so one that was chosen stays.
                let saved = settings.openAIModel.trimmingCharacters(in: .whitespaces)
                if !Self.lists(models, saved), saved.isEmpty || saved == AppSettings.defaultOpenAIModel {
                    settings.openAIModel = first
                }
            }
            connectionTestResult = .connected(modelCount: models.count)

        case let .failure(error):
            availableModels = []
            connectionTestResult = .failure(error.localizedDescription)
        }
    }
}

// Outside the struct body, which is at its length limit.
private extension MeetingNotesSettingsView {
    /// The notes options and, with a provider chosen, the templates: without
    /// one no notes are made, so there is no template to pick.
    @ViewBuilder var meetingNotesSections: some View {
        meetingNotesSection
        if settings.protocolProvider != .none {
            ProtocolTemplatesSettingsView(model: templates.model)
        }
    }

    var modelField: some View {
        @Bindable var drafts = apiKeyDrafts.connection
        return DraftTextField("", value: settings.openAIModel, draft: $drafts[\.openAIModel]) { _ in drafts.commit(\.openAIModel) }
            .frame(width: Self.fieldWidth)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel(.openAIModel)
            .accessibilityIdentifier(A11yID.openAIModelField)
    }

    /// Ollama lists a model with its tag and takes a name without one for ":latest".
    static func lists(_ models: [String], _ name: String) -> Bool {
        models.contains(name) || models.contains(name + ":latest")
    }

    var modelPickerOptions: [String] {
        OutputSettingsLogic.mergePickerOptions(available: availableModels, selected: settings.openAIModel)
    }
}
