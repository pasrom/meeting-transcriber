import AppKit
import Core
import Pipeline
import ProtocolGen
import SwiftUI

/// Settings → Meeting Notes: what the notes contain and who writes them.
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
    /// The API key fields type into these, not into the Keychain.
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
            meetingNotesSections
            providerSection

            if settings.protocolProvider == .openAICompatible {
                OpenAIConnectionSection(settings: settings, apiKeyDrafts: apiKeyDrafts)
                    .recordOnlyDisabled(settings.recordOnly)
            }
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
            apiKeyDrafts.settingsWindowWillClose(notification, settings: settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            apiKeyDrafts.commitPending(to: settings)
        }
    }

    private var meetingNotesSection: some View {
        Section(.meetingNotes) {
            SettingPicker(.notesLanguage, selection: $settings.protocolLanguage) {
                ForEach(languagePickerOptions, id: \.self) { lang in
                    Text(lang).tag(lang)
                }
            }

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
        .recordOnlyDisabled(settings.recordOnly)
    }

    private var providerSection: some View {
        Section(.aiProvider, help: providerHelp) {
            SettingPicker(.notesProvider, selection: $settings.protocolProvider) {
                ForEach(ProtocolProvider.allCases, id: \.self) { provider in
                    Text(provider.label).tag(provider)
                }
            }

            providerConfigView
        }
        .recordOnlyDisabled(settings.recordOnly)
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

                HStack {
                    Text(.claudeAPIKey)
                    Spacer()
                    DraftTextField("", value: apiKeyDrafts.savedClaude, draft: $apiKeyDrafts.claude, secure: true) { key in
                        apiKeyDrafts.commitClaude(key, to: settings)
                    }
                    .frame(width: Self.fieldWidth)
                    .accessibilityIdentifier(A11yID.claudeAPIKeyField)
                }

                // In view rather than in the help popover: it is what saves a surprise bill.
                Text("A key set here is billed separately from your subscription.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(A11yID.claudeAPIKeyBillingNote)
        #endif

        case .openAICompatible:
            OpenAIConnectionControls(settings: settings, switchConnection: switchConnection)
            modelRow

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
                TextField("", text: $settings.openAIModel)
                    .frame(width: Self.fieldWidth)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier(A11yID.openAIModelField)
            }

            let fetchTitle = availableModels.isEmpty ? "Fetch Models" : "Refresh Models"
            Button {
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
        .onAppear {
            if availableModels.isEmpty && !didAttemptConnectionTest {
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

    /// A typed key is handed to the connection being left before the change,
    /// and the key field then shows the selected connection's key.
    private func switchConnection(_ change: () -> Void) {
        apiKeyDrafts.commitPending(to: settings)
        change()
        apiKeyDrafts.reloadOpenAI(from: settings)
        availableModels = []
        connectionTestResult = nil
        testingConnection = false
    }

    func testConnection() {
        testingConnection = true
        didAttemptConnectionTest = true
        connectionTestResult = nil
        let connectionID = settings.activeOpenAIConnectionID
        Task {
            let apiKey = settings.openAIAPIKey.isEmpty ? nil : settings.openAIAPIKey
            let result = await OpenAIProtocolGenerator.testConnection(
                endpoint: settings.openAIEndpoint,
                model: settings.openAIModel,
                apiKey: apiKey,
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
                if !models.isEmpty {
                    if !models.contains(settings.openAIModel) {
                        settings.openAIModel = models[0]
                    }
                    connectionTestResult = .success("Connected (\(models.count) models)")
                } else {
                    connectionTestResult = .success("Connected")
                }

            case let .failure(error):
                availableModels = []
                connectionTestResult = .failure(error.localizedDescription)
            }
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
                .recordOnlyDisabled(settings.recordOnly)
        }
    }

    var languagePickerOptions: [String] {
        OutputSettingsLogic.mergePickerOptions(available: AppSettings.protocolLanguages, selected: settings.protocolLanguage)
    }

    var modelPickerOptions: [String] {
        OutputSettingsLogic.mergePickerOptions(available: availableModels, selected: settings.openAIModel)
    }
}
