import AppKit
import Core
import SpeechProcessing
import SwiftUI
import UniformTypeIdentifiers

struct TranscriptionSettingsView: View {
    @Bindable var settings: AppSettings
    var whisperKitEngine: WhisperKitEngine
    var parakeetEngine: ParakeetEngine
    var cohereEngine: CohereEngine

    /// What is being typed into the custom model fields. Kept out of `settings`
    /// until the field commits (see `DraftTextField`), because the engine observer
    /// acts on every settings write.
    @State private var customModelDrafts: WhisperKitCustomModelDrafts

    /// WhisperKit models earlier builds left in `Documents`. Nil leaves the row
    /// out, so a view built without one (as most view tests do) is never bound
    /// to the real `Documents` and Trash; `SettingsView` passes the live one.
    @State private var legacyModels: LegacyWhisperModelsState?

    init(
        settings: AppSettings,
        whisperKitEngine: WhisperKitEngine,
        parakeetEngine: ParakeetEngine,
        // Defaulted for the view tests; `SettingsView`, which the app builds,
        // requires it.
        cohereEngine: CohereEngine = CohereEngine(),
        legacyModels: LegacyWhisperModelsState? = nil,
    ) {
        self.settings = settings
        self.whisperKitEngine = whisperKitEngine
        self.parakeetEngine = parakeetEngine
        self.cohereEngine = cohereEngine
        // Created here, not as a default value: for an `@Observable` type the
        // default-value form creates the object only once the view is installed,
        // so a view inspected outside a hierarchy, as the view tests do, would get
        // a new object on every read and lose each edit.
        _customModelDrafts = State(initialValue: WhisperKitCustomModelDrafts())
        _legacyModels = State(initialValue: legacyModels)
    }

    /// Also the variants `LegacyWhisperModelsState` may offer to remove from the
    /// old location: the picker has offered exactly these since the app first
    /// downloaded into `Documents`. The first two are the same model: OpenAI's
    /// `v20240930` release is Large V3 Turbo, and the `_turbo` ending names a
    /// Core ML build of it. "Large V3" without Turbo is not offered.
    static let whisperKitModels: [(variant: String, label: String)] = [
        ("openai_whisper-large-v3-v20240930_turbo", "Large V3 Turbo (recommended)"),
        ("openai_whisper-large-v3-v20240930", "Large V3 Turbo (alternative build)"),
        ("openai_whisper-large-v2", "Large V2"),
        ("openai_whisper-small", "Small"),
        ("openai_whisper-base", "Base"),
        ("openai_whisper-tiny", "Tiny"),
    ]

    var body: some View {
        Form {
            RecordOnlyHint(settings: settings, tab: .transcription)

            transcriptionSection
            vocabularySection
            VoiceActivityDetectionSection(settings: settings)
            ModelStorageSection(settings: settings, legacyModels: legacyModels)
        }
        .formStyle(.grouped)
        // On appear, and again whenever the model settings change, so the list
        // never offers what just became the selected or picked model.
        .onAppear { legacyModels?.paneAppeared() }
        .task(id: LegacyWhisperModelsState.ScopeInputs(settings)) { await legacyModels?.refresh() }
    }

    /// Each group of controls is a named property rather than inline in
    /// `body`: inline, this section made `body` the slowest body in the app
    /// to type-check, close enough to the 300 ms limit CI enforces that a
    /// slow runner pushed it over. Each property stands for exactly one of the
    /// section's former direct children, in the same order: view tests reach
    /// some controls by their position in the section, so merging two of them
    /// into one property would move every control after it.
    private var transcriptionSection: some View {
        Section(.transcription) {
            enginePicker
            whisperKitPickers
            parakeetOrCohereRows
            engineStatusView
        }
        // Not while a removal runs: a model picked or loaded meanwhile could be
        // one whose old copy is on its way to the Trash.
        .disabled(legacyModels?.isRemoving == true)
    }

    private var enginePicker: some View {
        SettingPicker(.transcriptionEngine, selection: $settings.transcriptionEngine) {
            ForEach(TranscriptionEngineSetting.availableCases, id: \.self) { engine in
                Text(engine.label).tag(engine)
            }
        }
    }

    @ViewBuilder
    private var whisperKitPickers: some View { // swiftlint:disable:this attributes
        if settings.transcriptionEngine == .whisperKit {
            whisperKitModelPicker

            SettingPicker(.whisperKitLanguage, selection: $settings.whisperLanguage) {
                ForEach(PickerLanguages.whisperKit, id: \.code) { lang in
                    Text(lang.label).tag(lang.code)
                }
            }
        }
    }

    /// Its own property so that anything added next to the model choice grows
    /// this body rather than `whisperKitPickers`.
    @ViewBuilder
    private var whisperKitModelPicker: some View { // swiftlint:disable:this attributes
        SettingPicker(.whisperKitModel, selection: whisperKitModelPickerSelection) {
            ForEach(Self.whisperKitModels, id: \.variant) { model in
                Text(model.label).tag(model.variant)
            }
            Text("Custom model\u{2026}").tag(Self.customModelTag)
        }

        if settings.whisperKitCustomModelEnabled {
            customWhisperKitModelFields
        }
    }

    /// One child of the section for both engines, so Cohere's rows move no
    /// control the view tests reach by position.
    @ViewBuilder
    private var parakeetOrCohereRows: some View { // swiftlint:disable:this attributes
        if settings.transcriptionEngine == .parakeet {
            ParakeetPickers(settings: settings, engine: parakeetEngine)
        } else if settings.transcriptionEngine == .cohere {
            CohereSettingsRows(settings: settings)
        }
    }

    /// Picker tag of the custom-model entry. Never stored: `whisperKitModel` keeps
    /// the stock variant, which is what an unfinished custom model falls back to.
    static let customModelTag = "custom"

    private var whisperKitModelPickerSelection: Binding<String> {
        Binding(
            get: { settings.whisperKitCustomModelEnabled ? Self.customModelTag : settings.whisperKitModel },
            set: { tag in
                settings.whisperKitCustomModelEnabled = tag == Self.customModelTag
                if tag != Self.customModelTag { settings.whisperKitModel = tag }
            },
        )
    }

    /// Hoisted out of `body` to keep it inside the type-check budget.
    ///
    /// The three text fields commit on Return or when they are left; the folder buttons
    /// write at once, since a picked or cleared folder is a finished decision.
    @ViewBuilder private var customWhisperKitModelFields: some View {
        let drafts = Bindable(customModelDrafts)
        DraftTextField(
            SettingID.whisperKitCustomRepo.name,
            value: settings.whisperKitCustomRepo,
            draft: drafts.repo,
            prompt: Text("owner/name"),
        ) { settings.whisperKitCustomRepo = $0 }
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier(A11yID.whisperKitCustomRepoField)
            .settingRow(.whisperKitCustomRepo)
        DraftTextField(
            SettingID.whisperKitCustomVariant.name,
            value: settings.whisperKitCustomVariant,
            draft: drafts.variant,
            prompt: Text("folder in the repository"),
        ) { settings.whisperKitCustomVariant = $0 }
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier(A11yID.whisperKitCustomVariantField)
            .settingRow(.whisperKitCustomVariant)
        HStack {
            DraftTextField(
                SettingID.whisperKitCustomModelFolder.name,
                value: settings.whisperKitCustomModelFolderPath,
                draft: drafts.folder,
            ) { settings.setWhisperKitCustomModelFolderPath($0) }
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier(A11yID.whisperKitCustomModelFolderField)
            Button("Choose\u{2026}") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    customModelDrafts.chooseFolder(url, in: settings)
                }
            }
            .accessibilityIdentifier(A11yID.whisperKitCustomModelFolderChooseButton)
            Button("Clear") {
                customModelDrafts.clearFolder(in: settings)
            }
            .disabled(settings.whisperKitCustomModelFolderPath.isEmpty)
            .accessibilityIdentifier(A11yID.whisperKitCustomModelFolderClearButton)
        }
        .help(Self.customModelFolderHelpText)
        .settingRow(.whisperKitCustomModelFolder)
        Text(settings.whisperKitCustomModelValidation.message)
            .font(.caption)
            .foregroundStyle(.secondary)
            .onAppear { settings.refreshWhisperKitCustomModelValidation() }
            // Here because this line exists only while the fields do. Closing the
            // window hides it, so a pending edit would otherwise stay unapplied.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
                customModelDrafts.settingsWindowWillClose(notification, settings: settings)
            }
    }

    static let customModelFolderHelpText =
        "A WhisperKit model folder on disk, used instead of the repository when set. "
            + "It must contain AudioEncoder.mlmodelc, TextDecoder.mlmodelc, MelSpectrogram.mlmodelc, "
            + "tokenizer.json and tokenizer_config.json. The folder itself is never downloaded; "
            + "WhisperKit prefers a stock tokenizer it has already cached and reads the folder's "
            + "tokenizer otherwise, so the folder can load without a network. "
            + "Use Choose\u{2026} to pick the folder; a typed path works only outside the sandbox."

    private var activeEngine: any TranscribingEngine {
        switch settings.transcriptionEngine {
        case .parakeet: parakeetEngine
        case .whisperKit: whisperKitEngine
        case .cohere: cohereEngine
        }
    }

    @ViewBuilder
    private var engineStatusView: some View { // swiftlint:disable:this attributes
        let engine = activeEngine
        switch engine.modelState {
        case .downloading:
            ProgressView(value: engine.downloadProgress)
                .progressViewStyle(.linear)
            Text("Downloading model... \(Int(engine.downloadProgress * 100))%")
                .font(.caption)
                .foregroundStyle(.secondary)

        case .loading:
            HStack {
                ProgressView().controlSize(.small)
                Text("Loading model...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .loaded:
            Label("Model ready", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption)

        case .unloaded:
            if settings.unloadModelsWhenIdle {
                Text("Loads when needed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("Load Model") {
                if settings.transcriptionEngine == .whisperKit {
                    customModelDrafts.commitPending(to: settings)
                    let model = settings.whisperKitModelSelection
                    whisperKitEngine.applyModelVariant(model.variant, origin: model.origin)
                }
                Task { await engine.loadModel() }
            }
            .accessibilityIdentifier(A11yID.loadModelButton)
        }

        // Why the last load failed, next to the state it explains. The engine keeps
        // no reason while a model is loaded (a failed reload that keeps its pipe
        // keeps the requested model, since any model change drops the pipe), so
        // this shows only beside "Load Model".
        if let reason = engine.loadFailureReason {
            Text(reason)
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}

/// The Vocabulary section. An extension so the view's main body stays under
/// the type-length limit.
extension TranscriptionSettingsView {
    private var vocabularySection: some View {
        Section(.vocabulary) {
            customVocabularyToggle
            customVocabularyFileRows
            terminologyRules
        }
    }

    /// WhisperKit's help adds the experimental warning: it is the engine where the
    /// vocabulary can cost completeness.
    private var customVocabularyToggle: some View {
        HelpfulToggle(
            .customVocabulary,
            help: settings.transcriptionEngine == .whisperKit
                ? SettingsHelp.customVocabularyWhisperKit
                : SettingsHelp.customVocabulary,
            isOn: $settings.customVocabularyEnabled,
        )
        // The stored choice stays for the engines that read the file.
        .rowDisabled(!settings.transcriptionEngine.supportsCustomVocabulary)
    }

    /// Hidden while the switch is off, since no engine reads the file then.
    /// For an engine that reads no file, the note below the switch says why it is disabled.
    @ViewBuilder private var customVocabularyFileRows: some View {
        if !settings.transcriptionEngine.supportsCustomVocabulary {
            Text(Self.vocabularyHelpText(for: settings.transcriptionEngine))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(A11yID.cohereVocabularyNote)
        }
        if settings.customVocabularyEnabled {
            customVocabularyRow
                .rowDisabled(!settings.transcriptionEngine.supportsCustomVocabulary)
            customVocabularyValidation
        }
    }

    private var customVocabularyRow: some View {
        HStack {
            TextField(SettingID.customVocabularyFile.name, text: Binding(
                get: { settings.customVocabularyPath },
                set: { settings.setCustomVocabularyPath($0) },
            ))
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier(A11yID.customVocabularyPathField)
            Button("Choose\u{2026}") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.plainText]
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    settings.setCustomVocabularyFile(url)
                }
            }
            .accessibilityIdentifier(A11yID.customVocabularyChooseButton)
        }
        .help(Self.vocabularyHelpText(for: settings.transcriptionEngine))
        .settingRow(.customVocabularyFile)
    }

    private var customVocabularyValidation: some View {
        Text(settings.customVocabularyValidation.message)
            .font(.caption)
            .foregroundStyle(.secondary)
            .onAppear { settings.refreshCustomVocabularyValidation() }
            .onChange(of: settings.customVocabularyPath) { _, _ in
                settings.refreshCustomVocabularyValidation()
            }
    }
}

// MARK: - Terminology rules

private extension TranscriptionSettingsView {
    /// Checked with the pane and not with the rows: a closed group has to know
    /// that its rules file went missing in order to open.
    var terminologyRules: some View {
        SettingsFoldRows(
            fold: .preferredSpellings, settings: settings,
            needsAttention: settings.terminologyRulesValidation.needsAttention,
        ) { terminologyRulesEditor }
            .onAppear { settings.refreshTerminologyRulesValidation() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                settings.refreshTerminologyRulesValidation()
            }
    }

    var terminologyRulesEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(.terminologyRules)
            terminologyRulesFileRow
            terminologyRulesSource
            Text(
                "Corrects saved transcripts. One rule per line: "
                    + "Preferred spelling => heard variant | another variant. "
                    + "Only whole words or phrases are replaced.",
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Text(settings.terminologyRulesValidation.message)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .settingRow(.terminologyRules)
    }

    var terminologyRulesFileRow: some View {
        HStack {
            TextField("Spelling rules file (optional)", text: Binding(
                get: { settings.terminologyRulesFilePath },
                set: { settings.setTerminologyRulesFilePath($0) },
            ))
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier(A11yID.terminologyRulesFilePathField)
            Button("Choose\u{2026}") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.plainText]
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    settings.setTerminologyRulesFile(url)
                }
            }
            .accessibilityIdentifier(A11yID.terminologyRulesFileChooseButton)
        }
        .help("When a file is set, its rules are used instead of the text area and are read again at the start of each job.")
    }

    /// The text area while no rules file is set; otherwise the file's contents,
    /// read-only, as of the last read: on appearing, on a change of path, when
    /// the app becomes active and at each job start.
    @ViewBuilder
    var terminologyRulesSource: some View { // swiftlint:disable:this attributes
        if settings.usesTerminologyRulesFile {
            ScrollView {
                Text(settings.terminologyRulesFileContents)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 72)
            .accessibilityIdentifier(A11yID.terminologyRulesFilePreview)
        } else {
            TextEditor(text: $settings.terminologyRulesText)
                .font(.body.monospaced())
                .frame(minHeight: 72)
                .accessibilityIdentifier(A11yID.terminologyRulesEditor)
        }
    }
}
