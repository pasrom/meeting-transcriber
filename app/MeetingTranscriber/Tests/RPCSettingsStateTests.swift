@testable import Core

#if !APPSTORE
    @testable import MeetingTranscriber
    @testable import SpeechProcessing
    import XCTest

    /// Verifies that `rpcStateSnapshot().settings` (and the
    /// `AppSettings.rpcSettingsSnapshot()` projection behind it) mirrors the
    /// EFFECTIVE settings so E2E driver scripts can read back what the app
    /// actually resolved instead of trusting a blind `defaults write`. Also
    /// pins that secrets never reach the wire.
    @MainActor
    final class RPCSettingsStateTests: XCTestCase {
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var defaults: UserDefaults!
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var settings: AppSettings!
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var testSuiteName: String!

        override func setUp() async throws {
            try await super.setUp()
            testSuiteName = "RPCSettingsStateTests-\(getpid())-\(UUID().uuidString)"
            guard let suite = DefaultsSuite.open(testSuiteName) else {
                XCTFail("Could not create test UserDefaults suite")
                return
            }
            defaults = suite
            settings = AppSettings(defaults: defaults)
        }

        override func tearDown() async throws {
            settings = nil
            DefaultsSuite.remove(testSuiteName)
            defaults = nil
            testSuiteName = nil
            try await super.tearDown()
        }

        // MARK: - Snapshot mirrors defaults

        func test_snapshot_mirrorsDefaultSettings() {
            let s = settings.rpcSettingsSnapshot()

            // A representative default from each sub-object — enough to prove
            // the projection reads live values, not hardcoded zeros.
            XCTAssertTrue(s.detection.watchTeams)
            XCTAssertFalse(s.detection.autoWatch)
            XCTAssertEqual(s.detection.pollIntervalSeconds, 3.0)
            XCTAssertEqual(s.recording.endGraceSeconds, 15.0)
            XCTAssertFalse(s.recording.recordOnly)
            XCTAssertEqual(s.recording.micName, "Me")
            XCTAssertTrue(s.recording.perChannelIndicatorEnabled)
            XCTAssertTrue(s.recording.liveCaptionsOverlayEnabled)
            XCTAssertEqual(s.recording.liveCaptionsSize, "medium")
            XCTAssertEqual(s.recording.liveCaptionsTheme, "whiteOnDark")
            XCTAssertEqual(s.recording.liveCaptionsFontDesign, "rounded")
            XCTAssertEqual(s.recording.liveCaptionsBackgroundOpacity, 0.55)
            XCTAssertTrue(s.recording.liveCaptionsShowsSpeakerNames)
            XCTAssertTrue(s.recording.liveCaptionsShowsEngine)
            XCTAssertFalse(s.recording.liveTranscriptFileEnabled)
            XCTAssertEqual(s.recording.asymmetricSilenceWarningSeconds, 90.0)
            XCTAssertEqual(s.transcription.engine, "whisperKit")
            XCTAssertEqual(s.transcription.whisperLanguage, "de")
            XCTAssertFalse(s.transcription.customVocabularyEnabled)
            XCTAssertTrue(s.diarization.diarize)
            XCTAssertEqual(s.diarization.mode, "offline")
            XCTAssertEqual(s.diarization.numSpeakers, 0)
            XCTAssertEqual(s.diarization.minSpeakers, 0)
            XCTAssertEqual(s.diarization.maxSpeakers, 0)
            XCTAssertFalse(s.diarization.vadEnabled)
            XCTAssertEqual(s.diarization.clusterThreshold, AppSettings.DiarizerTuningDefaults.clusterThreshold)
            XCTAssertEqual(s.protocolGeneration.language, "German")
            XCTAssertTrue(s.updates.checkForUpdates)
            XCTAssertFalse(s.updates.includePreReleases)
        }

        // MARK: - Snapshot reflects flipped values (mutation-proof target)

        func test_snapshot_reflectsFlippedValues() {
            settings.autoWatch = true
            settings.recordOnly = true
            settings.liveTranscriptionEnabled = true
            settings.liveCaptionsOverlayEnabled = false
            settings.liveCaptionsSize = .small
            settings.liveCaptionsTheme = .darkOnLight
            settings.liveCaptionsFontDesign = .serif
            settings.liveCaptionsBackgroundOpacity = 0.8
            settings.liveCaptionsShowsSpeakerNames = false
            settings.liveCaptionsShowsEngine = false
            settings.liveTranscriptFileEnabled = true
            settings.noMic = true
            settings.endGrace = 42
            settings.micName = "Bob"
            settings.micDeviceUID = "AppleUSBAudioEngine:Test"
            settings.speakerRange = SpeakerCountRange(min: 3, max: 7)
            settings.vadEnabled = true
            settings.vadThreshold = 0.75
            settings.diarize = false
            settings.verboseDiagnostics = true
            settings.includePreReleases = true
            settings.customVocabularyEnabled = true
            settings.unloadModelsWhenIdle = false

            let s = settings.rpcSettingsSnapshot()

            XCTAssertTrue(s.detection.autoWatch)
            XCTAssertTrue(s.recording.recordOnly)
            XCTAssertTrue(s.recording.liveTranscriptionEnabled)
            XCTAssertFalse(s.recording.liveCaptionsOverlayEnabled)
            XCTAssertEqual(s.recording.liveCaptionsSize, "small")
            XCTAssertEqual(s.recording.liveCaptionsTheme, "darkOnLight")
            XCTAssertEqual(s.recording.liveCaptionsFontDesign, "serif")
            XCTAssertEqual(s.recording.liveCaptionsBackgroundOpacity, 0.8)
            XCTAssertFalse(s.recording.liveCaptionsShowsSpeakerNames)
            XCTAssertFalse(s.recording.liveCaptionsShowsEngine)
            XCTAssertTrue(s.recording.liveTranscriptFileEnabled)
            XCTAssertTrue(s.recording.noMic)
            XCTAssertEqual(s.recording.endGraceSeconds, 42)
            XCTAssertEqual(s.recording.micName, "Bob")
            XCTAssertEqual(s.recording.micDeviceUID, "AppleUSBAudioEngine:Test")
            XCTAssertEqual(s.diarization.minSpeakers, 3)
            XCTAssertEqual(s.diarization.maxSpeakers, 7)
            XCTAssertEqual(s.diarization.numSpeakers, 0, "a range that is not an exact count reports no exact count")
            XCTAssertTrue(s.diarization.vadEnabled)
            XCTAssertEqual(s.diarization.vadThreshold, 0.75)
            XCTAssertFalse(s.diarization.diarize)
            XCTAssertTrue(s.diagnostics.verboseDiagnostics)
            XCTAssertTrue(s.updates.includePreReleases)
            XCTAssertTrue(s.transcription.customVocabularyEnabled)
            XCTAssertFalse(s.transcription.unloadModelsWhenIdle)
        }

        // MARK: - Every watch switch is reported

        /// Every Apps to Watch switch in Settings > General reaches the wire
        /// with the value the user set, so a driver can assert a toggle through
        /// `/state` instead of the toggle's own AX value. Read from the encoded
        /// JSON, the shape a client sees. All of these default to off, and the
        /// custom list to empty. Each switch is turned on alone and checked
        /// against all the others, then turned off again: a projection that
        /// hardcodes the default fails, and so does one that reads a switch
        /// from another switch's setting.
        func test_snapshot_detection_reportsEveryWatchSwitch() throws {
            let switches: [(key: String, path: ReferenceWritableKeyPath<AppSettings, Bool>)] = [
                ("watchWeChat", \.watchWeChat),
                ("watchTencentMeeting", \.watchTencentMeeting),
                ("watchFaceTime", \.watchFaceTime),
                ("watchWhatsApp", \.watchWhatsApp),
                ("watchSlack", \.watchSlack),
                ("watchDiscord", \.watchDiscord),
                ("watchBrowserMeetings", \.watchBrowserMeetings),
            ]
            func detection() throws -> [String: Any] {
                let data = try JSONEncoder().encode(settings.rpcSettingsSnapshot())
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                return try XCTUnwrap(object["detection"] as? [String: Any])
            }

            let before = try detection()
            for (key, _) in switches {
                XCTAssertEqual(before[key] as? Bool, false, key)
            }
            XCTAssertEqual(before["watchCustomApps"] as? [String], [])

            let s: AppSettings = try XCTUnwrap(settings)
            for (onKey, path) in switches {
                s[keyPath: path] = true
                let reported = try detection()
                for (key, _) in switches {
                    XCTAssertEqual(reported[key] as? Bool, key == onKey, "\(key) with only \(onKey) on")
                }
                s[keyPath: path] = false
                XCTAssertEqual(try detection()[onKey] as? Bool, false, "\(onKey) turned off again")
            }

            settings.watchCustomApps = ["com.example.callapp", "com.example.other"]
            XCTAssertEqual(try detection()["watchCustomApps"] as? [String], ["com.example.callapp", "com.example.other"])

            XCTAssertEqual(before["watchCustomAppsOff"] as? [String], [])
            settings.watchCustomAppsOff = ["com.example.paused"]
            XCTAssertEqual(try detection()["watchCustomAppsOff"] as? [String], ["com.example.paused"])

            XCTAssertEqual(before["askBeforeRecordingApps"] as? [String], [])
            settings.askBeforeRecordingApps = ["WhatsApp"]
            XCTAssertEqual(try detection()["askBeforeRecordingApps"] as? [String], ["WhatsApp"])
        }

        func test_snapshot_cohereSettingsAreMirroredAsStored() {
            settings.transcriptionEngine = .cohere
            settings.cohereModel = .full
            settings.cohereLanguage = "sv"

            let s = settings.rpcSettingsSnapshot()

            XCTAssertEqual(s.transcription.engine, "cohere")
            XCTAssertEqual(s.transcription.cohereModel, "full")
            XCTAssertEqual(s.transcription.cohereModel, CohereModelVariant.full.rawValue)
            XCTAssertEqual(s.transcription.cohereLanguage, "sv", "as stored, even when Cohere does not support it")
        }

        // MARK: - Enum raw-value mapping is pinned

        func test_snapshot_enumRawValuesMatchSourceEnums() {
            settings.transcriptionEngine = .parakeet
            settings.parakeetLanguage = "fr"
            settings.parakeetModel = .ultra
            settings.diarizerMode = .sortformer
            settings.protocolProvider = .openAICompatible

            let s = settings.rpcSettingsSnapshot()

            // Wire value IS the enum raw value — pin the exact strings AND the
            // fact they equal the source enums' rawValues, so a case rename
            // that changes the JSON shape breaks here.
            XCTAssertEqual(s.transcription.engine, "parakeet")
            XCTAssertEqual(s.transcription.engine, TranscriptionEngineSetting.parakeet.rawValue)
            XCTAssertEqual(s.transcription.parakeetLanguage, "fr")
            XCTAssertEqual(s.transcription.parakeetModel, "ultra")
            XCTAssertEqual(s.diarization.mode, "sortformer")
            XCTAssertEqual(s.diarization.mode, DiarizerMode.sortformer.rawValue)
            XCTAssertEqual(s.protocolGeneration.provider, "openAICompatible")
            XCTAssertEqual(s.protocolGeneration.provider, ProtocolProvider.openAICompatible.rawValue)
        }

        func test_snapshot_openAISamplingOverrides() {
            XCTAssertNil(settings.rpcSettingsSnapshot().protocolGeneration.openAITemperature)
            XCTAssertNil(settings.rpcSettingsSnapshot().protocolGeneration.openAITopP)

            settings.openAITemperature = 0.3
            settings.openAITopP = 0.9
            let s = settings.rpcSettingsSnapshot()
            XCTAssertEqual(s.protocolGeneration.openAITemperature, 0.3)
            XCTAssertEqual(s.protocolGeneration.openAITopP, 0.9)
        }

        func test_snapshot_protocolProviderNone_mapsToNoneRawValue() {
            settings.protocolProvider = .none
            let s = settings.rpcSettingsSnapshot()
            XCTAssertEqual(s.protocolGeneration.provider, "none")
        }

        /// Neither "none", which the user did not choose, nor the stored text.
        func test_snapshot_unknownProtocolProvider_isNamedAsSuch() {
            let defaults = InMemoryDefaults()
            defaults.set("providerOfALaterVersion", forKey: "protocolProvider")
            let settings = AppSettings(defaults: defaults, keychain: StandInKeychain().access)
            XCTAssertEqual(settings.rpcSettingsSnapshot().protocolGeneration.provider, "unknown")
        }

        /// The endpoint would be one that nothing is sent to.
        func test_snapshot_noConnectionSelected_isSaid() {
            let defaults = InMemoryDefaults()
            defaults.set("openAICompatible", forKey: "protocolProvider")
            defaults.set("https://work.example/v1", forKey: "openAIEndpoint")
            defaults.set("not-an-id", forKey: "activeOpenAIConnectionID")
            let snapshot = AppSettings(defaults: defaults, keychain: StandInKeychain().access).rpcSettingsSnapshot()
            XCTAssertEqual(snapshot.protocolGeneration.provider, "openAICompatible, no connection selected")
            XCTAssertEqual(snapshot.protocolGeneration.openAIEndpoint, "")
        }

        // MARK: - Output projection

        /// `hasCustomPrompt` keeps its key and now says whether the default
        /// template is one of the user's own rather than the built-in one.
        func test_snapshot_output_hasCustomPromptFollowsTheDefaultTemplate() {
            XCTAssertFalse(settings.rpcSettingsSnapshot().output.hasCustomPrompt)

            settings.defaultProtocolTemplate = .file(name: "Board")

            XCTAssertTrue(settings.rpcSettingsSnapshot().output.hasCustomPrompt)
            XCTAssertEqual(
                AppSettings(defaults: defaults).defaultProtocolTemplate, .file(name: "Board"),
                "the default template did not persist",
            )
        }

        func test_snapshot_output_reflectsDefaultDirAndNoCustomBookmark() {
            let s = settings.rpcSettingsSnapshot()
            // Fresh suite → no custom bookmark → effective dir is the default.
            XCTAssertFalse(s.output.hasCustomDirectory)
            XCTAssertEqual(s.output.directory, AppPaths.downloadsProtocolsDir.path)
            XCTAssertTrue(s.output.includeFullTranscriptInProtocol)
            XCTAssertTrue(s.output.saveRawTranscriptSeparately)
            XCTAssertFalse(s.output.useAITitleForFilenames, "off by default: names keep their timestamp")
            XCTAssertFalse(s.output.compressKeptRecordings)
            settings.compressKeptRecordings = true
            XCTAssertTrue(settings.rpcSettingsSnapshot().output.compressKeptRecordings)
            XCTAssertTrue(s.output.keepCombinedRecording)
            settings.keepCombinedRecording = false
            XCTAssertFalse(settings.rpcSettingsSnapshot().output.keepCombinedRecording)
        }

        func test_snapshot_output_resolvesCustomBookmark() throws {
            let dir = try makeTempDirectory(prefix: "RPCSettingsOutput")
            // Plain (non-security-scoped) bookmark data resolves fine under the
            // snapshot's `.withoutUI/.withoutMounting` read-only options.
            settings.customOutputDirBookmark = try dir.bookmarkData()

            let s = settings.rpcSettingsSnapshot()

            XCTAssertTrue(s.output.hasCustomDirectory)
            let reported = try XCTUnwrap(s.output.directory)
            // Normalise /var vs /private/var so the symlinked temp dir compares.
            XCTAssertEqual(
                URL(fileURLWithPath: reported).resolvingSymlinksInPath().path,
                dir.resolvingSymlinksInPath().path,
            )
        }

        func test_snapshot_output_unresolvableBookmarkIsNilAndNotRepaired() {
            let garbage = Data([0xDE, 0xAD, 0xBE, 0xEF])
            settings.customOutputDirBookmark = garbage

            let s = settings.rpcSettingsSnapshot()

            XCTAssertTrue(s.output.hasCustomDirectory)
            XCTAssertNil(s.output.directory, "unresolvable custom dir must report null, not a wrong fallback")
            // Read-only guarantee: the snapshot must never rewrite the persisted
            // bookmark. The only writer is `repairStaleCustomOutputDirBookmark()`
            // at launch; `effectiveOutputDir` is a pure read.
            XCTAssertEqual(settings.customOutputDirBookmark, garbage)
        }

        // MARK: - Secrets never reach the wire

        /// The ONLY secret `AppSettings` holds is the OpenAI API key, stored in
        /// the user-scoped macOS Keychain. We deliberately do NOT write that
        /// Keychain account here: it holds the key the user configured in the
        /// app, so a test writing it would clobber a real credential and, since
        /// the item is owned by the app's code signature, block on an
        /// authorization prompt (`AppSettingsTests` injects a per-test account
        /// to avoid exactly that).
        /// Instead we pin the projection can never carry a secret — no
        /// secret-bearing field name or marker anywhere in the encoded JSON —
        /// while proving the guard isn't vacuous: the non-secret OpenAI fields
        /// that ARE exposed round-trip.
        func test_snapshot_neverEncodesSecrets() throws {
            settings.openAIEndpoint = "http://sentinel-endpoint.example/v1"
            settings.openAIModel = "sentinel-model-name"

            let snapshot = RPCStateSnapshot(
                pipeline: .init(
                    isProcessing: false, activeJobCount: 0,
                    waitingJobCount: 0, pendingNamingJobCount: 0,
                ),
                speakerDB: .init(count: 0, recentNames: [], knownSpeakerNames: []),
                pendingNamingJobs: [],
                settings: settings.rpcSettingsSnapshot(),
            )
            let json = try XCTUnwrap(String(bytes: snapshot.jsonData(), encoding: .utf8))

            // Non-secret exposed fields present → snapshot is non-vacuous.
            XCTAssertTrue(json.contains("sentinel-endpoint.example"))
            XCTAssertTrue(json.contains("sentinel-model-name"))

            // The one secret-bearing field name must never appear.
            XCTAssertFalse(json.contains("openAIAPIKey"), "secret field name leaked")
        }

        /// Exact key allowlist: the settings wire shape may only ever contain
        /// these leaf fields. Any new field must be consciously added here (and
        /// consciously judged non-secret); a secret slipping into the projection
        /// under ANY name fails this test, which generic substring scans can't
        /// guarantee.
        func test_snapshot_settingsKeysAreExactlyTheAllowlist() throws {
            // Optional fields are omitted while nil; set them so they are counted.
            settings.openAITemperature = 0.5
            settings.openAITopP = 0.5
            let data = try JSONEncoder().encode(settings.rpcSettingsSnapshot())
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

            var keys = Set<String>()
            func collect(_ dict: [String: Any], prefix: String) {
                for (key, value) in dict {
                    let path = prefix.isEmpty ? key : "\(prefix).\(key)"
                    if let nested = value as? [String: Any] {
                        collect(nested, prefix: path)
                    } else {
                        keys.insert(path)
                    }
                }
            }
            collect(object, prefix: "")

            let allowlist: Set = [
                "detection.watchTeams", "detection.watchZoom", "detection.watchWebex",
                "detection.watchWeChat", "detection.watchTencentMeeting", "detection.watchFaceTime",
                "detection.watchWhatsApp", "detection.watchSlack", "detection.watchDiscord",
                "detection.watchBrowserMeetings",
                "detection.watchCustomApps",
                "detection.watchCustomAppsOff",
                "detection.askBeforeRecordingApps",
                "detection.autoWatch", "detection.pollIntervalSeconds",
                "recording.endGraceSeconds", "recording.noMic", "recording.recordOnly",
                "recording.micDeviceUID", "recording.micName",
                "recording.perChannelIndicatorEnabled", "recording.liveTranscriptionEnabled",
                "recording.liveCaptionsOverlayEnabled", "recording.liveCaptionsSize",
                "recording.liveCaptionsTheme", "recording.liveCaptionsFontDesign",
                "recording.liveCaptionsBackgroundOpacity", "recording.liveCaptionsShowsSpeakerNames",
                "recording.liveCaptionsShowsEngine",
                "recording.liveTranscriptFileEnabled",
                "recording.asymmetricSilenceWarningSeconds",
                "transcription.engine", "transcription.whisperKitModel",
                "transcription.whisperLanguage", "transcription.parakeetLanguage",
                "transcription.parakeetModel",
                "transcription.cohereModel", "transcription.cohereLanguage",
                "transcription.customVocabularyEnabled", "transcription.customVocabularyPath",
                "transcription.unloadModelsWhenIdle",
                "diarization.diarize", "diarization.mode", "diarization.numSpeakers",
                "diarization.minSpeakers", "diarization.maxSpeakers",
                "diarization.vadEnabled", "diarization.vadThreshold",
                "diarization.clusterThreshold", "diarization.warmStartFa",
                "diarization.warmStartFb", "diarization.minSegmentDurationSeconds",
                "diarization.excludeOverlap",
                "protocolGeneration.provider", "protocolGeneration.language",
                "protocolGeneration.openAIEndpoint", "protocolGeneration.openAIModel",
                "protocolGeneration.openAITemperature", "protocolGeneration.openAITopP",
                "protocolGeneration.claudeBin",
                "output.directory", "output.hasCustomDirectory", "output.hasCustomPrompt",
                "output.includeFullTranscriptInProtocol", "output.saveRawTranscriptSeparately",
                "output.useAITitleForFilenames", "output.addFrontmatterToNotes",
                "output.compressKeptRecordings", "output.keepCombinedRecording",
                "diagnostics.verboseDiagnostics", "diagnostics.debugRPCEnabled",
                "updates.checkForUpdates", "updates.includePreReleases",
            ]
            XCTAssertEqual(keys, allowlist)
        }

        // MARK: - JSON round-trip

        func test_snapshot_settingsJSONRoundtrips() throws {
            settings.recordOnly = true
            settings.transcriptionEngine = .parakeet
            settings.speakerRange = .exactly(4)
            settings.diarizerMode = .sortformer

            let snapshot = RPCStateSnapshot(
                pipeline: .init(
                    isProcessing: false, activeJobCount: 0,
                    waitingJobCount: 0, pendingNamingJobCount: 0,
                ),
                speakerDB: .init(count: 0, recentNames: [], knownSpeakerNames: []),
                pendingNamingJobs: [],
                settings: settings.rpcSettingsSnapshot(),
            )
            let decoded = try JSONDecoder().decode(
                RPCStateSnapshot.self, from: snapshot.jsonData(),
            )

            XCTAssertTrue(decoded.settings.recording.recordOnly)
            XCTAssertEqual(decoded.settings.transcription.engine, "parakeet")
            XCTAssertEqual(decoded.settings.diarization.numSpeakers, 4)
            XCTAssertEqual(decoded.settings.diarization.minSpeakers, 4)
            XCTAssertEqual(decoded.settings.diarization.maxSpeakers, 4)
            XCTAssertEqual(decoded.settings.diarization.mode, "sortformer")
        }

        // MARK: - Wired through AppState

        /// End-to-end within the process: the snapshot AppState hands the RPC
        /// server carries the live settings, so `mt-cli state | jq .settings`
        /// against the running app reflects a runtime change.
        func test_appStateSnapshot_carriesLiveSettings() throws {
            settings.recordOnly = true
            settings.transcriptionEngine = .parakeet
            let state = try AppState(pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: settings)

            let s = state.rpcStateSnapshot().settings

            XCTAssertTrue(s.recording.recordOnly)
            XCTAssertEqual(s.transcription.engine, "parakeet")
        }
    }
#endif
