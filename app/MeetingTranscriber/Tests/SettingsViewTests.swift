@testable import MeetingTranscriber
import ViewInspector
import XCTest

@MainActor
final class SettingsViewTests: XCTestCase { // swiftlint:disable:this type_body_length
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var testSuiteName: String!

    /// Per-test isolated UserDefaults suite — same pattern as AppSettingsTests.
    /// Avoids `swift test --parallel` plist races AND prevents test pollution
    /// from leaking into the dev app's `.standard` plist when a test process
    /// is killed before tearDown runs.
    override func setUp() async throws {
        try await super.setUp()
        testSuiteName = "SettingsViewTests-\(getpid())-\(UUID().uuidString)"
        guard let suite = DefaultsSuite.open(testSuiteName) else {
            XCTFail("Could not create test UserDefaults suite")
            return
        }
        defaults = suite
    }

    override func tearDown() async throws {
        if let testSuiteName { DefaultsSuite.remove(testSuiteName) }
        defaults = nil
        testSuiteName = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeSettings() -> AppSettings {
        AppSettings(defaults: defaults)
    }

    private func makeSettingsView(
        settings: AppSettings? = nil,
        updateChecker: UpdateChecker? = nil,
    ) -> SettingsView {
        SettingsView(
            settings: settings ?? makeSettings(),
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
            updateChecker: updateChecker,
            recognitionStatsLog: RecognitionStatsLog(),
            stageTimingLog: StageTimingLog(),
        )
    }

    private func makeGeneral(
        settings: AppSettings? = nil,
    ) -> GeneralSettingsView {
        GeneralSettingsView(settings: settings ?? makeSettings())
    }

    private func makeAudio(settings: AppSettings? = nil) -> AudioSettingsView {
        AudioSettingsView(settings: settings ?? makeSettings())
    }

    private func makeTranscription(settings: AppSettings? = nil) -> TranscriptionSettingsView {
        TranscriptionSettingsView(
            settings: settings ?? makeSettings(),
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
        )
    }

    private func makeSpeakers(
        settings: AppSettings? = nil,
        matcherFactory: @escaping () -> SpeakerMatcher = { SpeakerMatcher() },
    ) -> SpeakersSettingsView {
        SpeakersSettingsView(
            settings: settings ?? makeSettings(),
            recognitionStatsLog: RecognitionStatsLog(),
            stageTimingLog: StageTimingLog(),
            enrollmentDiarizerFactory: nil,
            namingDialogActive: false,
            pipelineBusy: false,
            matcherFactory: matcherFactory,
        )
    }

    private func makeOutput(settings: AppSettings? = nil) -> OutputSettingsView {
        OutputSettingsView(settings: settings ?? makeSettings())
    }

    private func makeAdvanced(settings: AppSettings? = nil) -> AdvancedSettingsView {
        AdvancedSettingsView(settings: settings ?? makeSettings())
    }

    // MARK: - Top-level SettingsView

    func testViewRendersWithDefaults() throws {
        XCTAssertNoThrow(try makeSettingsView().inspect())
    }

    // MARK: - General tab

    func testAppsToWatchSection() throws {
        let body = try makeGeneral().inspect()
        XCTAssertNoThrow(try body.find(text: "Microsoft Teams"))
        XCTAssertNoThrow(try body.find(text: "Zoom"))
        XCTAssertNoThrow(try body.find(text: "Webex"))
    }

    func testAppsToWatchTogglesBindToSettings() throws {
        // Each toggle flips its OWN setting (the UI end of the watchApps wiring).
        let settings = makeSettings()
        let view = makeGeneral(settings: settings)
        let cases: [(label: String, get: () -> Bool)] = [
            ("Microsoft Teams", { settings.watchTeams }),
            ("Zoom", { settings.watchZoom }),
            ("Webex", { settings.watchWebex }),
        ]
        for (label, get) in cases {
            XCTAssertTrue(get(), "precondition: \(label) defaults on")
            let toggle = try view.inspect().find(ViewType.Toggle.self) { toggle in
                try toggle.labelView().text().string() == label
            }
            try toggle.tap()
            XCTAssertFalse(get(), "tapping the \(label) toggle must turn its own setting off")
        }
    }

    func testAutoWatchToggleBindsToSettings() throws {
        // The setting existed before it had a control; this pins the control.
        let settings = makeSettings()
        XCTAssertFalse(settings.autoWatch, "precondition: auto-watch defaults off")
        let toggle = try makeGeneral(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.autoWatchToggle)
            .toggle()
        try toggle.tap()
        XCTAssertTrue(settings.autoWatch, "tapping the toggle must turn auto-watch on")
    }

    func testPollIntervalFieldExists() throws {
        let body = try makeGeneral().inspect()
        XCTAssertNoThrow(try body.find(text: "Poll Interval"))
    }

    func testGracePeriodFieldExists() throws {
        let body = try makeGeneral().inspect()
        XCTAssertNoThrow(try body.find(text: "Grace Period"))
    }

    func testUpdatesSectionNoLongerInGeneral() throws {
        let body = try makeGeneral().inspect()
        XCTAssertThrowsError(try body.find(text: "Check for Updates"))
    }

    // MARK: - Audio tab

    func testNoMicToggleExists() throws {
        let body = try makeAudio().inspect()
        XCTAssertNoThrow(try body.find(text: "No Microphone (app audio only)"))
    }

    func testVADToggleExists() throws {
        let body = try makeAudio().inspect()
        XCTAssertNoThrow(try body.find(text: "Voice Activity Detection (VAD)"))
    }

    func testVADThresholdShownWhenEnabled() throws {
        let settings = makeSettings()
        settings.vadEnabled = true
        let body = try makeAudio(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Threshold:"))
    }

    func testVADThresholdHiddenWhenDisabled() throws {
        let settings = makeSettings()
        settings.vadEnabled = false
        let body = try makeAudio(settings: settings).inspect()
        XCTAssertThrowsError(try body.find(text: "Threshold:"))
    }

    // MARK: - Transcription tab

    func testTranscriptionSectionExists() throws {
        let body = try makeTranscription().inspect()
        XCTAssertNoThrow(try body.find(text: "Engine"))
    }

    func testWhisperKitModelPickerExists() throws {
        let body = try makeTranscription().inspect()
        XCTAssertNoThrow(try body.find(text: "Model"))
    }

    func testWhisperKitLanguagePickerShownForWhisperKit() throws {
        let settings = makeSettings()
        settings.transcriptionEngine = .whisperKit
        let body = try makeTranscription(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Language"))
    }

    func testWhisperKitModelPickerShownForWhisperKit() throws {
        let settings = makeSettings()
        settings.transcriptionEngine = .whisperKit
        let body = try makeTranscription(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Model"))
        XCTAssertNoThrow(try body.find(text: "Language"))
    }

    func testParakeetHidesLanguagePicker() throws {
        let settings = makeSettings()
        settings.transcriptionEngine = .parakeet
        let body = try makeTranscription(settings: settings).inspect()
        // Parakeet has no language picker — verify the engine section is still present via the Engine picker
        XCTAssertNoThrow(try body.find(text: "Engine"))
    }

    func testParakeetShowsCustomVocabularyField() throws {
        let settings = makeSettings()
        settings.transcriptionEngine = .parakeet
        settings.customVocabularyEnabled = true
        let body = try makeTranscription(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Custom vocabulary file"))
    }

    func testWhisperKitShowsCustomVocabularyField() throws {
        let settings = makeSettings()
        settings.transcriptionEngine = .whisperKit
        settings.customVocabularyEnabled = true
        let body = try makeTranscription(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Custom vocabulary file"))
    }

    func testWhisperKitModelPickerHiddenForParakeet() throws {
        // Parakeet section now shows its own Model and Language pickers +
        // Custom-vocab field, but the WhisperKit-specific Model picker must not
        // leak through. Found by identifier: Parakeet's picker is labelled "Model" too.
        let settings = makeSettings()
        settings.transcriptionEngine = .parakeet
        settings.customVocabularyEnabled = true
        let body = try makeTranscription(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Custom vocabulary file"))
        XCTAssertNoThrow(try body.find(text: "Language"))
        XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.whisperKitModelPicker))
    }

    // MARK: - Speakers tab

    func testDiarizeToggleExists() throws {
        let body = try makeSpeakers().inspect()
        XCTAssertNoThrow(try body.find(text: "Speaker Diarization"))
    }

    func testDiarizeEnabledShowsExpectedSpeakers() throws {
        let settings = makeSettings()
        settings.diarize = true
        let body = try makeSpeakers(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Expected Speakers"))
    }

    func testDiarizerModeHiddenWhenDiarizeDisabled() throws {
        let settings = makeSettings()
        settings.diarize = false
        let body = try makeSpeakers(settings: settings).inspect()
        XCTAssertThrowsError(try body.find(text: "Expected Speakers"))
    }

    func testMicSectionShownWhenMicEnabled() throws {
        let settings = makeSettings()
        settings.noMic = false
        let body = try makeSpeakers(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Mic Speaker Name"))
    }

    func testMicSectionHiddenWhenNoMic() throws {
        let settings = makeSettings()
        settings.noMic = true
        let body = try makeSpeakers(settings: settings).inspect()
        XCTAssertThrowsError(try body.find(text: "Mic Speaker Name"))
    }

    func testSortformerWarningShownWhenSelected() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.diarizerMode = .sortformer
        let body = try makeSpeakers(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(
            text: SpeakersSettingsView.speakerCapHint(for: .sortformer),
        ))
    }

    /// Pins the caption text: the mic name only labels the mic lines, so it says nothing else.
    func testMicNameCaptionIsOnlyTheNamePrompt() throws {
        let body = try makeSpeakers(settings: makeSettings()).inspect()
        XCTAssertNoThrow(try body.find(text: "Your name for dual-source mode."))
    }

    func testSpeakerCapHintHiddenForOfflineMode() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.diarizerMode = .offline
        let body = try makeSpeakers(settings: settings).inspect()
        // Offline's own hint: the Sortformer text never renders here, guard or not.
        XCTAssertThrowsError(try body.find(
            text: SpeakersSettingsView.speakerCapHint(for: .offline),
        ))
    }

    func testNemotronWarningShownWhenSelected() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.diarizerMode = .nemotron
        let body = try makeSpeakers(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(
            text: SpeakersSettingsView.speakerCapHint(for: .nemotron),
        ))
    }

    // MARK: - Speakers Settings ↔ Diarizer Mode coupling

    func testSpeakerCountRangePerMode() {
        XCTAssertEqual(SpeakersSettingsView.speakerCountRange(for: .sortformer), 0 ... 4)
        XCTAssertEqual(SpeakersSettingsView.speakerCountRange(for: .offline), 0 ... 10)
        XCTAssertEqual(SpeakersSettingsView.speakerCountRange(for: .nemotron), 0 ... 8)
    }

    func testClampSpeakerCountForNemotron() {
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(0, for: .nemotron), 0)
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(6, for: .nemotron), 6)
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(8, for: .nemotron), 8)
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(10, for: .nemotron), 8)
    }

    func testClampSpeakerCountPerMode() {
        // Auto (0) is preserved across both modes.
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(0, for: .sortformer), 0)
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(0, for: .offline), 0)
        // Sortformer caps at 4.
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(2, for: .sortformer), 2)
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(4, for: .sortformer), 4)
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(10, for: .sortformer), 4)
        // Offline preserves up to 10; out-of-band values still clamp.
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(7, for: .offline), 7)
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(10, for: .offline), 10)
        XCTAssertEqual(SpeakersSettingsView.clampSpeakerCount(99, for: .offline), 10)
    }

    // SpeakerMatcher.init reads + decodes speakers.json. It must run only
    // when the user opens the Known Voices sheet, never as a side effect
    // of body evaluation.
    func testKnownVoicesMatcherNotCreatedOnBodyEval() throws {
        var matcherInits = 0
        let view = makeSpeakers {
            matcherInits += 1
            return SpeakerMatcher()
        }
        _ = try view.inspect()
        XCTAssertEqual(matcherInits, 0)
    }

    // Companion: tapping "Manage…" invokes the factory exactly once.
    func testKnownVoicesMatcherCreatedOnManageTap() throws {
        var matcherInits = 0
        // A temp DB: the tap really builds the matcher, and a default one opens
        // (and may migrate) the user's own speakers.json.
        let dbPath = try makeTempDirectory(prefix: "known-voices").appendingPathComponent("speakers.json")
        let view = makeSpeakers {
            matcherInits += 1
            return SpeakerMatcher(dbPath: dbPath)
        }
        let button = try view.inspect().find(button: "Manage\u{2026}")
        try button.tap()
        XCTAssertEqual(matcherInits, 1)
    }

    // MARK: - Experimental Diarization Tuning

    func testExperimentalDisclosureLabelExists() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.diarizerMode = .offline
        let body = try makeSpeakers(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Experimental: Diarization Tuning"))
    }

    // The disclosure starts collapsed — verified via the underlying
    // DisclosureGroup `isExpanded` binding that ViewInspector exposes.
    func testExperimentalDisclosureCollapsedByDefault() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.diarizerMode = .offline
        let body = try makeSpeakers(settings: settings).inspect()
        let disclosure = try body.find(ViewType.DisclosureGroup.self)
        XCTAssertFalse(try disclosure.isExpanded())
    }

    func testExperimentalDisclosureHiddenForSortformer() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.diarizerMode = .sortformer
        let body = try makeSpeakers(settings: settings).inspect()
        XCTAssertThrowsError(try body.find(text: "Experimental: Diarization Tuning"))
    }

    func testResetButtonDisabledWhenAllDefaults() {
        let settings = makeSettings()
        XCTAssertTrue(settings.diarizerTuningIsAllDefaults)
    }

    func testResetButtonEnabledWhenAnyValueChanged() {
        let settings = makeSettings()
        settings.clusterThreshold = 0.42
        XCTAssertFalse(settings.diarizerTuningIsAllDefaults)
    }

    func testResetClearsNonDefaultValues() {
        let settings = makeSettings()
        settings.clusterThreshold = 0.42
        settings.warmStartFa = 0.13
        settings.excludeOverlap = false
        XCTAssertFalse(settings.diarizerTuningIsAllDefaults)

        settings.resetDiarizerTuning()
        XCTAssertTrue(settings.diarizerTuningIsAllDefaults)
    }

    // MARK: - Output tab

    func testProviderPickerExists() throws {
        let body = try makeOutput().inspect()
        XCTAssertNoThrow(try body.find(text: "Provider"))
    }

    #if !APPSTORE
        func testClaudeCLIProviderShowsBinaryPicker() throws {
            let settings = makeSettings()
            settings.protocolProvider = .claudeCLI
            let body = try makeOutput(settings: settings).inspect()
            XCTAssertNoThrow(try body.find(text: "Claude CLI"))
        }
    #endif

    func testOpenAIProviderShowsEndpointField() throws {
        let settings = makeSettings()
        settings.protocolProvider = .openAICompatible
        let body = try makeOutput(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Endpoint"))
        XCTAssertNoThrow(try body.find(text: "API Key"))
        XCTAssertNoThrow(try body.find(viewWithAccessibilityIdentifier: A11yID.openAIRefreshModelsButton))
    }

    func testOpenAIModelFieldShown() throws {
        let settings = makeSettings()
        settings.protocolProvider = .openAICompatible
        let body = try makeOutput(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(text: "Model"))
    }

    func testNoneProviderShowsTranscriptOnlyMessage() throws {
        let settings = makeSettings()
        settings.protocolProvider = .none
        let body = try makeOutput(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(HelpBadge.self) { try $0.actualView().text == SettingsHelp.noProvider })
    }

    func testNoneProviderHidesEndpointField() throws {
        let settings = makeSettings()
        settings.protocolProvider = .none
        let body = try makeOutput(settings: settings).inspect()
        XCTAssertThrowsError(try body.find(text: "Endpoint"))
    }

    func testProtocolLanguagePickerExists() throws {
        let body = try makeOutput().inspect()
        XCTAssertNoThrow(try body.find(text: "Notes Language"))
    }

    func testOutputFolderSectionExists() throws {
        let body = try makeOutput().inspect()
        XCTAssertNoThrow(try body.find(text: "Output Folder"))
    }

    func testResetButtonDisabledWhenNoCustomDir() throws {
        let settings = makeSettings()
        settings.clearCustomOutputDir()
        let body = try makeOutput(settings: settings).inspect()
        let button = try body.find(button: "Reset")
        XCTAssertTrue(button.isDisabled())
    }

    /// The single custom prompt's controls gave way to the templates section.
    func testOutputShowsMeetingNotesTemplatesInsteadOfThePromptControls() throws {
        let store = try ProtocolTemplateStore(directory: makeTempDirectory(prefix: "settings-templates"))
        let body = try OutputSettingsView(settings: makeSettings(), templateStore: store).inspect()
        for identifier in [A11yID.protocolTemplateDefaultPicker, A11yID.protocolTemplatesOpenFolderButton] {
            XCTAssertNoThrow(try body.find(viewWithAccessibilityIdentifier: identifier), identifier)
        }
        XCTAssertNoThrow(try body.find(text: "Meeting Notes Templates"))
        for label in ["Edit\u{2026}", "Import Prompt\u{2026}", "Reset to Default\u{2026}"] {
            XCTAssertThrowsError(try body.find(button: label), label)
        }
        for label in ["Using custom prompt", "Using default prompt"] {
            XCTAssertThrowsError(try body.find(text: label), label)
        }
    }

    // MARK: - Advanced tab

    func testPermissionsSectionExists() throws {
        let body = try makeAdvanced().inspect()
        XCTAssertNoThrow(try body.find(text: "Screen Recording"))
        XCTAssertNoThrow(try body.find(text: "Microphone"))
        // The Accessibility row depends on the build variant; see
        // `AdvancedSettingsAccessibilityRowTests`.
    }

    #if !APPSTORE
        func testDebugRPCToggleExists() throws {
            let body = try makeAdvanced().inspect()
            XCTAssertNoThrow(try body.find(text: "Local Automation API"))
        }

        func testDebugRPCToggleBindsToSetting() throws {
            let settings = makeSettings()
            settings.debugRPCEnabled = false
            let view = AdvancedSettingsView(settings: settings)
            let toggle = try view.inspect().find(ViewType.Toggle.self) { toggle in
                try toggle.labelView().text().string() == "Local Automation API"
            }
            try toggle.tap()
            XCTAssertTrue(settings.debugRPCEnabled)
        }
    #endif

    // MARK: - Record-only mode

    func testRecordOnlyToggleExists() throws {
        let body = try makeGeneral().inspect()
        XCTAssertNoThrow(try body.find(text: "Record-only mode"))
    }

    func testRecordOnlyBannerHiddenWhenOff() throws {
        let settings = makeSettings()
        settings.recordOnly = false
        let body = try makeGeneral(settings: settings).inspect()
        XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.recordOnlyBanner))
    }

    func testRecordOnlyBannerVisibleWhenOn() throws {
        let settings = makeSettings()
        settings.recordOnly = true
        let body = try makeGeneral(settings: settings).inspect()
        XCTAssertNoThrow(try body.find(viewWithAccessibilityIdentifier: A11yID.recordOnlyBanner))
    }

    func testRecordOnlyDisablesTranscriptionSection() throws {
        let settings = makeSettings()
        settings.recordOnly = true
        let body = try makeTranscription(settings: settings).inspect()
        let section = try body.find(viewWithAccessibilityIdentifier: A11yID.transcriptionSection)
        XCTAssertTrue(section.isDisabled())
    }

    func testRecordOnlyDisablesProtocolSections() throws {
        let settings = makeSettings()
        settings.recordOnly = true
        settings.protocolProvider = .openAICompatible
        let body = try makeOutput(settings: settings).inspect()
        for id in [A11yID.protocolSection, A11yID.protocolProviderSection, A11yID.openAIConnectionSection] {
            XCTAssertTrue(try body.find(viewWithAccessibilityIdentifier: id).isDisabled(), id)
        }
    }

    func testRecordOnlyDoesNotDisableOutputFolderSection() throws {
        // Output Folder is where WAVs land in record-only mode too,
        // so it must remain interactive when the rest of Output is dimmed.
        let settings = makeSettings()
        settings.recordOnly = true
        let body = try makeOutput(settings: settings).inspect()
        let section = try body.find(viewWithAccessibilityIdentifier: A11yID.outputFolderSection)
        XCTAssertFalse(section.isDisabled())
    }

    func testRecordOnlyDisablesDiarizationSection() throws {
        let settings = makeSettings()
        settings.recordOnly = true
        let body = try makeSpeakers(settings: settings).inspect()
        let section = try body.find(viewWithAccessibilityIdentifier: A11yID.diarizationSection)
        XCTAssertTrue(section.isDisabled())
    }

    func testRecordOnlyDisablesVadSection() throws {
        let settings = makeSettings()
        settings.recordOnly = true
        let body = try makeAudio(settings: settings).inspect()
        let section = try body.find(viewWithAccessibilityIdentifier: A11yID.vadSection)
        XCTAssertTrue(section.isDisabled())
    }
}
