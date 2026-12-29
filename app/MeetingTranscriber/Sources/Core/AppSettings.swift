// swiftlint:disable file_length
//
// A settings registry grows by one documented property per feature, so the
// 600-line cap measures how many features the app has rather than whether this
// file does too much. Suppressed rather than split because the honest split is
// to move the three enums below into their own file, and two open pull requests
// are editing this one; that move is worth doing on a quiet tree, not folded
// into a feature branch.
import SwiftUI

// SwiftFormat strips redundant raw values matching their case name, which then
// trips SwiftLint's `raw_value_for_camel_cased_codable_enum`; the rawValues
// already match (the rule is a stability hint, not a behavioral requirement),
// so disable the lint here rather than fight the formatter.
package enum TranscriptionEngineSetting: String, CaseIterable, Codable {
    // swiftlint:disable:next raw_value_for_camel_cased_codable_enum
    case whisperKit
    case parakeet
    case cohere

    package var label: String {
        switch self {
        case .whisperKit: "WhisperKit (Whisper)"
        case .parakeet: "Parakeet (NVIDIA)"
        case .cohere: "Cohere Transcribe 2.0 (Beta)"
        }
    }

    /// Whether this engine is available on the current platform. Every current
    /// engine runs everywhere the app does; kept as a capability hook for
    /// engines with stricter OS floors.
    var isAvailable: Bool {
        switch self {
        case .whisperKit, .parakeet, .cohere: true
        }
    }

    /// Cases available on the current platform. Used in UI pickers instead of allCases.
    package static var availableCases: [Self] {
        allCases.filter(\.isAvailable)
    }

    /// Whether the engine implements `transcribeSamples([Float])` so the
    /// live-transcription pipeline can feed it VAD-bounded windows. Cohere does
    /// not: its captions come only from the engine-independent streaming
    /// sessions an explicit language selects (`LiveCaptionsGate`).
    package var supportsLiveTranscription: Bool {
        switch self {
        case .whisperKit, .parakeet: true
        case .cohere: false
        }
    }

    /// Whether the engine reads the custom vocabulary file. Cohere Transcribe
    /// has no prompt or boosting API; Settings disables the controls for it.
    package var supportsCustomVocabulary: Bool {
        switch self {
        case .whisperKit, .parakeet: true
        case .cohere: false
        }
    }
}

package enum DiarizerMode: String, CaseIterable, Codable {
    // RawValues are implicit (= case name). Future case renames must
    // either keep the rawValue stable (`case foo = "offline"`) or add a
    // migration step — `AppSettingsTests.testDiarizerModeRawValuesPinJSONShape`
    // is the regression gate that surfaces the need.
    case offline
    case sortformer
    case nemotron

    package var label: String {
        switch self {
        case .offline: "Offline (Clustering)"
        case .sortformer: "Sortformer (Overlap-aware)"
        case .nemotron: "Nemotron 3 (8 speakers)"
        }
    }

    /// Name without the qualifier, for the places that are too narrow for
    /// `label` (the naming dialog's re-run picker) or that already state the
    /// qualifier themselves (the speaker-cap hints).
    package var shortLabel: String {
        switch self {
        case .offline: "Offline"
        case .sortformer: "Sortformer"
        case .nemotron: "Nemotron 3"
        }
    }

    /// Maximum selectable speaker count for this mode. Sortformer's cap
    /// is a hard architectural limit (`SortformerConfig.numSpeakers = 4`
    /// in FluidAudio), and so is Nemotron 3's (`Nemotron3Config.numSpeakers
    /// = 8`, the checkpoint's eight output slots). Offline's cap is only the
    /// largest bound the menus offer: its clustering has no hard limit,
    /// and automatic detection (no bound set) is not capped at all. Surfaced
    /// as a single source of truth so the speaker menus in Settings, the
    /// SpeakerNamingView re-run UI and the cap-hint labels all agree.
    package var speakerCap: Int {
        switch self {
        case .offline: 20
        case .sortformer: 4
        case .nemotron: 8
        }
    }
}

package enum ProtocolProvider: String, CaseIterable {
    #if !APPSTORE
        case claudeCLI
    #endif
    case openAICompatible
    case none // swiftlint:disable:this discouraged_none_name

    package var label: String {
        switch self {
        #if !APPSTORE
            case .claudeCLI: "Claude CLI"
        #endif

        case .openAICompatible: "OpenAI-Compatible API"

        case .none: "None (Transcript Only)"
        }
    }
}

// Codable for `OpenAIConnection`; the raw values are what UserDefaults already holds.
// swiftlint:disable raw_value_for_camel_cased_codable_enum
package enum OpenAIAPIKeyPlacement: String, CaseIterable, Codable {
    case bearerToken
    case customHeader
    // swiftlint:enable raw_value_for_camel_cased_codable_enum

    /// The header name a fresh install starts with.
    package static let defaultHeaderName = "api-key"

    package var label: String {
        switch self {
        case .bearerToken: "Bearer token"
        case .customHeader: "Custom header"
        }
    }
}

/// A sampling parameter the user may override for the OpenAI-compatible
/// provider. The raw value is the field name in the chat-completions body. An
/// override that is not set is left out of the request entirely, so the server
/// applies its own default (LM Studio and Ollama keep a per-model one) rather
/// than one invented here.
package enum OpenAISamplingParameter: String, CaseIterable {
    case temperature
    case topP = "top_p"

    /// Value an override starts at when the user switches it on: the OpenAI
    /// API's documented default for both. Local servers often default lower
    /// (Ollama and LM Studio ship around 0.7 to 0.8 for temperature), so
    /// switching an override on is itself a change for them.
    package static let initialOverride = 1.0

    package var label: String {
        switch self {
        case .temperature: "Temperature"
        case .topP: "Top P"
        }
    }

    /// UserDefaults key the override is stored under.
    var defaultsKey: String {
        switch self {
        case .temperature: "openAITemperature"
        case .topP: "openAITopP"
        }
    }

    /// The range the OpenAI API accepts for this parameter.
    package var range: ClosedRange<Double> {
        switch self {
        case .temperature: 0 ... 2
        case .topP: 0 ... 1
        }
    }

    /// Clamp a value into `range`, rounded to two decimals so stepping by
    /// hundredths never sends float residue like 0.7000000000000001.
    /// Non-finite input yields nil (no override): JSON cannot carry it.
    func normalized(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        return (clamped * 100).rounded() / 100
    }
}

@Observable
package final class AppSettings { // swiftlint:disable:this type_body_length
    /// Backing store. Production callers pass nothing → `.standard`. Tests
    /// inject a scratch suite (`DefaultsSuite.open` in the tests) so parallel test
    /// processes don't race on the shared on-disk plist.
    @ObservationIgnored private let defaults: UserDefaults

    /// The engine-side checks the WhisperKit and Cohere fields validate with;
    /// see `SpeechSettingsSupport`.
    @ObservationIgnored let speechSupport: SpeechSettingsSupport

    /// Keychain account backing `openAIAPIKey`. Production callers pass
    /// nothing → the real account. Tests inject a unique account so they never
    /// touch the key the user configured in the app: the Keychain is scoped
    /// per user, not per process, and the production item belongs to the app's
    /// code signature, so a test binary reading it raises an authorization
    /// prompt that blocks the run.
    @ObservationIgnored private let apiKeyAccount: String

    /// Keychain account backing `claudeAPIKey`, same injection reasoning as
    /// `apiKeyAccount` above. Deliberately its own account name, distinct
    /// from any Keychain item an external tool on the same machine might
    /// use for its own Anthropic key — the user opts a key into this app
    /// specifically, rather than reusing a credential another tool manages.
    @ObservationIgnored private let claudeAPIKeyAccount: String

    /// Keychain account backing `notionAPIKey`, same injection reasoning as above.
    @ObservationIgnored private let notionAPIKeyAccount: String

    /// Where the keys of these accounts are kept: the Keychain, or a stand-in in tests.
    @ObservationIgnored private let apiKeys: APIKeyStore

    /// Defaults read in more than one place.
    enum Defaults {
        static let pollInterval = 3.0
        static let endGrace = 15.0
        static let vadThreshold: Float = 0.5
        static let captionsSize = LiveCaptionsSize.medium
    }

    // MARK: - Apps to Watch

    package var watchTeams: Bool {
        didSet { defaults.set(watchTeams, forKey: "watchTeams") }
    }

    package var watchZoom: Bool {
        didSet { defaults.set(watchZoom, forKey: "watchZoom") }
    }

    package var watchWebex: Bool {
        didSet { defaults.set(watchWebex, forKey: "watchWebex") }
    }

    /// Watch for browser-based meetings, issue #503: Chromium browsers by their
    /// WebRTC power assertion, Safari by its WebKit GPU process holding the mic
    /// (`MicInputDetector.safariPatterns`), Firefox by its main process doing so
    /// (`MicInputDetector.firefoxPatterns`).
    /// Off by default — opt-in, and browser meetings prompt before recording
    /// (the WebRTC signal isn't meeting-exclusive). Native apps ask only when
    /// listed in `askBeforeRecordingApps`.
    package var watchBrowserMeetings: Bool {
        didSet { defaults.set(watchBrowserMeetings, forKey: "watchBrowserMeetings") }
    }

    /// Apps the user answered "Never for this app" about on a browser-meeting
    /// consent prompt (see `ConsentDenyList`). Starts empty: there is nothing
    /// to seed, because an app the user has approved is treated exactly like one
    /// never seen (both still get the per-meeting prompt), so only refusals are
    /// worth persisting.
    package var consentDeniedApps: [String] {
        didSet { defaults.set(consentDeniedApps, forKey: "consentDeniedApps") }
    }

    /// Native call apps whose calls wait for a yes before they are recorded, as
    /// browser meetings always do: a built-in app by the name it is watched
    /// under, an added one by bundle ID (`AppMeetingPattern.identity`).
    /// Empty by default: every native app records on its own.
    package var askBeforeRecordingApps: [String] {
        didSet { defaults.set(askBeforeRecordingApps, forKey: "askBeforeRecordingApps") }
    }

    /// Mic-input-detected call apps (see `MicInputDetector`). Off by default —
    /// additive opt-in so existing installs see no new auto-recording behavior.
    package var watchWeChat: Bool {
        didSet { defaults.set(watchWeChat, forKey: "watchWeChat") }
    }

    package var watchTencentMeeting: Bool {
        didSet { defaults.set(watchTencentMeeting, forKey: "watchTencentMeeting") }
    }

    package var watchFaceTime: Bool {
        didSet { defaults.set(watchFaceTime, forKey: "watchFaceTime") }
    }

    package var watchWhatsApp: Bool {
        didSet { defaults.set(watchWhatsApp, forKey: "watchWhatsApp") }
    }

    package var watchSlack: Bool {
        didSet { defaults.set(watchSlack, forKey: "watchSlack") }
    }

    package var watchDiscord: Bool {
        didSet { defaults.set(watchDiscord, forKey: "watchDiscord") }
    }

    package var watchCustomApps: [String] {
        didSet { defaults.set(watchCustomApps, forKey: "watchCustomApps") }
    }

    /// Added apps set to Off: still listed in Settings, not watched. Kept apart
    /// from `watchCustomApps`, so that whatever reads that list, an older version
    /// included, never records one of them.
    package var watchCustomAppsOff: [String] {
        didSet { defaults.set(watchCustomAppsOff, forKey: "watchCustomAppsOff") }
    }

    /// Auto-start watching on app launch.
    package var autoWatch: Bool {
        didSet { defaults.set(autoWatch, forKey: "autoWatch") }
    }

    // MARK: - Recording

    /// Applied to stored values too: a poll interval of zero, or one that is
    /// not a number, would have the watch loop poll without a pause, and one
    /// beyond any use would never let it poll again.
    private static func usableSeconds(_ value: Double?, or standard: Double) -> Double {
        guard let value, value.isFinite else { return standard }
        return min(max(value, 1), 3600)
    }

    package var pollInterval: Double {
        didSet {
            let usable = Self.usableSeconds(pollInterval, or: Defaults.pollInterval)
            if pollInterval != usable { pollInterval = usable }
            defaults.set(pollInterval, forKey: "pollInterval")
        }
    }

    package var endGrace: Double {
        didSet {
            let usable = Self.usableSeconds(endGrace, or: Defaults.endGrace)
            if endGrace != usable { endGrace = usable }
            defaults.set(endGrace, forKey: "endGrace")
        }
    }

    package var noMic: Bool {
        didSet { defaults.set(noMic, forKey: "noMic") }
    }

    /// When true, skip the entire post-recording pipeline (VAD, transcription,
    /// diarization, protocol generation) and write a `<slug>_meta.json` sidecar
    /// next to the WAVs for an external pipeline to consume.
    package var recordOnly: Bool {
        didSet { defaults.set(recordOnly, forKey: "recordOnly") }
    }

    /// CoreAudio device UID for mic selection. Empty string = system default.
    package var micDeviceUID: String {
        didSet { defaults.set(micDeviceUID, forKey: "micDeviceUID") }
    }

    /// Switch for the per-channel menu-bar tint, and for nothing else. The
    /// ~10 Hz poller runs while recording either way, because the capture-failure
    /// notifications it feeds must not depend on a preference about an icon.
    /// Default: on.
    package var perChannelIndicatorEnabled: Bool {
        didSet { defaults.set(perChannelIndicatorEnabled, forKey: "perChannelIndicatorEnabled") }
    }

    /// Rebuild the app-audio tap when its track has sat at exact zeros for a
    /// minute while the meeting app still reports audio output (issue #672).
    /// Default: off. Whether a rebuild restores a tap that went silent is
    /// unmeasured, each rebuild costs a moment of audio and is exposed to the
    /// restart wedge of issue #588, and a far end that is genuinely silent can
    /// trip it. Read when a recording starts, like the other capture options.
    /// Whether app recordings begin with the microphone muted in the recording.
    package var startRecordingsMicMuted: Bool {
        didSet { defaults.set(startRecordingsMicMuted, forKey: "startRecordingsMicMuted") }
    }

    /// The shortcut that toggles the mute while a recording runs. Off when nil.
    package var micMuteHotkey: GlobalHotkey? {
        didSet { defaults.set(micMuteHotkey.flatMap { try? JSONEncoder().encode($0) }, forKey: "micMuteHotkey") }
    }

    /// Whether recordings lift the built-in mic when another app's voice
    /// processing leaves it in its quiet raw array state (issue #1090).
    /// Default on. Read when a recording starts, like the other capture options.
    package var boostQuietBuiltInMic: Bool {
        didSet { defaults.set(boostQuietBuiltInMic, forKey: "boostQuietBuiltInMic") }
    }

    /// The raw-array boost's earned gain per input device, kept in these
    /// defaults between recordings (issue #1090). Not a setting the user sees.
    package var micRawArrayGainStore: MicRawArrayGainStore {
        MicRawArrayGainStore(defaults: defaults)
    }

    /// Not a setting the user sees either.
    package var appAudioHeardStore: AppAudioHeardStore {
        AppAudioHeardStore(defaults: defaults)
    }

    package var silentTrackWatchdogEnabled: Bool {
        didSet { defaults.set(silentTrackWatchdogEnabled, forKey: "silentTrackWatchdogEnabled") }
    }

    /// When on, recording audio is also fed to a live caption pipeline,
    /// shown in the caption overlay. Which backend runs is `LiveCaptionsGate`'s
    /// decision from the engine's configured language; both engines support it.
    /// Default: off.
    package var liveTranscriptionEnabled: Bool {
        didSet { defaults.set(liveTranscriptionEnabled, forKey: "liveTranscriptionEnabled") }
    }

    /// When on, each recording with live captions also writes its finalized lines
    /// to a JSON Lines file under `AppPaths.liveTranscriptsDir`, for a local agent
    /// to follow. Settings → Captions. Default: off.
    package var liveTranscriptFileEnabled: Bool {
        didSet { defaults.set(liveTranscriptFileEnabled, forKey: "liveTranscriptFileEnabled") }
    }

    /// The bundle ID of the app standalone live captions hear, nil until one is
    /// chosen. Settings → Captions.
    package var standaloneCaptionsAppBundleID: String? {
        didSet { defaults.set(standaloneCaptionsAppBundleID, forKey: "standaloneCaptionsAppBundleID") }
    }

    /// Whether standalone live captions also hear the microphone. Default: off.
    package var standaloneCaptionsIncludeMic: Bool {
        didSet { defaults.set(standaloneCaptionsIncludeMic, forKey: "standaloneCaptionsIncludeMic") }
    }

    /// Whether `LiveCaptionsOverlay` is shown during recordings with live
    /// captions. Hiding it while no live transcript file is open also pauses
    /// the recording's caption pipeline (`LiveTranscriptionCoordinator.applyPause`).
    /// Default on, so existing users keep seeing the bar. Missing UserDefaults
    /// key reads as true (`defaults.bool(forKey:default: true)`).
    package var liveCaptionsOverlayEnabled: Bool {
        didSet { defaults.set(liveCaptionsOverlayEnabled, forKey: "liveCaptionsOverlayEnabled") }
    }

    /// Size preset of the caption bar (font + panel, see `LiveCaptionsSize`).
    /// Default `.medium` is the pre-preset geometry, so an upgrade changes
    /// nothing; an unknown stored value also reads as `.medium`.
    package var liveCaptionsSize: LiveCaptionsSize {
        didSet { defaults.set(liveCaptionsSize.rawValue, forKey: "liveCaptionsSize") }
    }

    /// Caption bar colours, typeface, backing opacity and labels (see `LiveCaptionsStyle`).
    /// Defaults reproduce the bar as it shipped before these options existed.
    package var liveCaptionsTheme: LiveCaptionsTheme {
        didSet { defaults.set(liveCaptionsTheme.rawValue, forKey: "liveCaptionsTheme") }
    }

    package var liveCaptionsFontDesign: LiveCaptionsFontDesign {
        didSet { defaults.set(liveCaptionsFontDesign.rawValue, forKey: "liveCaptionsFontDesign") }
    }

    /// Clamped to `LiveCaptionsStyle.backgroundOpacityRange` on write.
    package var liveCaptionsBackgroundOpacity: Double {
        didSet {
            let clamped = LiveCaptionsStyle.clampedOpacity(liveCaptionsBackgroundOpacity)
            if clamped != liveCaptionsBackgroundOpacity { liveCaptionsBackgroundOpacity = clamped }
            defaults.set(clamped, forKey: "liveCaptionsBackgroundOpacity")
        }
    }

    package var liveCaptionsShowsSpeakerNames: Bool {
        didSet { defaults.set(liveCaptionsShowsSpeakerNames, forKey: "liveCaptionsShowsSpeakerNames") }
    }

    package var liveCaptionsShowsEngine: Bool {
        didSet { defaults.set(liveCaptionsShowsEngine, forKey: "liveCaptionsShowsEngine") }
    }

    package var liveCaptionsStyle: LiveCaptionsStyle {
        LiveCaptionsStyle(
            theme: liveCaptionsTheme,
            fontDesign: liveCaptionsFontDesign,
            backgroundOpacity: liveCaptionsBackgroundOpacity,
            showsSpeakerNames: liveCaptionsShowsSpeakerNames,
            showsEngine: liveCaptionsShowsEngine,
        )
    }

    /// Seconds of continuous asymmetric silence before the indicator + notification
    /// fire. Clamped to [30, 300] on write — short enough to surface a dead channel
    /// inside a meeting, long enough not to trigger on normal speaking pauses.
    package var asymmetricSilenceWarningSeconds: Double {
        didSet {
            // Conditional reassignment to avoid infinite didSet recursion under @Observable.
            if asymmetricSilenceWarningSeconds < 30 {
                asymmetricSilenceWarningSeconds = 30
            } else if asymmetricSilenceWarningSeconds > 300 {
                asymmetricSilenceWarningSeconds = 300
            }
            defaults.set(asymmetricSilenceWarningSeconds, forKey: "asymmetricSilenceWarningSeconds")
        }
    }

    /// Label for the local mic speaker in dual-source mode.
    /// Default "Me". Only a label; it does not decide whether the mic track
    /// is diarized. Stored as typed; `PipelineQueue` resolves an empty or
    /// whitespace-only name, and the reserved "Remote", to "Me".
    package var micName: String {
        didSet { defaults.set(micName, forKey: "micName") }
    }

    // MARK: - Settings window

    /// The pane the Settings window shows, kept so that it opens where it was
    /// left. A stored value this build does not know reads as General.
    package var settingsPane: SettingsTab {
        didSet { defaults.set(settingsPane.rawValue, forKey: "settingsPane") }
    }

    // MARK: - Transcription

    package var unloadModelsWhenIdle: Bool {
        didSet { defaults.set(unloadModelsWhenIdle, forKey: "unloadModelsWhenIdle") }
    }

    package var transcriptionEngine: TranscriptionEngineSetting {
        didSet { defaults.set(transcriptionEngine.rawValue, forKey: "transcriptionEngine") }
    }

    /// Which Cohere Transcribe 2.0 checkpoint the Cohere engine loads.
    package var cohereModel: CohereModelVariant {
        didSet { defaults.set(cohereModel.rawValue, forKey: "cohereModel") }
    }

    /// Cohere's language as an ISO 639-1 code, empty for detection. Kept as
    /// stored even when Cohere does not support it; `cohereLanguageSelection`
    /// says what the engine makes of it.
    package var cohereLanguage: String {
        didSet { defaults.set(cohereLanguage, forKey: "cohereLanguage") }
    }

    /// The stock variant picked in Settings. Stays a stock variant while a custom
    /// model is in use, and is what an unfinished custom model falls back to.
    package var whisperKitModel: String {
        didSet { defaults.set(whisperKitModel, forKey: "whisperKitModel") }
    }

    /// Load `whisperKitCustomRepo`/`whisperKitCustomVariant` or the custom model
    /// folder instead of `whisperKitModel`. Resolved by `whisperKitModelSelection`.
    package var whisperKitCustomModelEnabled: Bool {
        didSet { defaults.set(whisperKitCustomModelEnabled, forKey: "whisperKitCustomModelEnabled") }
    }

    /// Hugging Face repository of the custom model, `owner/name`.
    package var whisperKitCustomRepo: String {
        didSet {
            defaults.set(whisperKitCustomRepo, forKey: "whisperKitCustomRepo")
            refreshWhisperKitRepositoryValidation()
        }
    }

    /// Variant folder inside `whisperKitCustomRepo`.
    package var whisperKitCustomVariant: String {
        didSet {
            defaults.set(whisperKitCustomVariant, forKey: "whisperKitCustomVariant")
            refreshWhisperKitRepositoryValidation()
        }
    }

    /// A model folder on disk; when set, it is used instead of the repository.
    package private(set) var whisperKitCustomModelFolderPath: String {
        didSet { defaults.set(whisperKitCustomModelFolderPath, forKey: "whisperKitCustomModelFolderPath") }
    }

    package private(set) var whisperKitCustomModelFolderBookmark: Data? {
        didSet { defaults.set(whisperKitCustomModelFolderBookmark, forKey: "whisperKitCustomModelFolderBookmark") }
    }

    /// Not persisted: derived from the fields above and the folder's contents.
    package var whisperKitCustomModelValidation: WhisperKitCustomModelValidation

    /// Whisper transcription language. Empty string = auto-detect (maps to nil on WhisperKitEngine).
    package var whisperLanguage: String {
        didSet { defaults.set(whisperLanguage, forKey: "whisperLanguage") }
    }

    /// Parakeet language hint (ISO 639-1 code). Empty string = auto-detect.
    /// FluidAudio's v3 TDT decoder uses this for script-aware token filtering;
    /// auto-detect can drift Cyrillic ↔ Latin on multi-script audio.
    /// Default is empty (auto-detect): FluidAudio's auto-ID works well on
    /// monolingual audio, unlike `whisperLanguage="de"` which had to be a
    /// concrete default for historical reasons (and hurt non-DE users in #256).
    package var parakeetLanguage: String {
        didSet { defaults.set(parakeetLanguage, forKey: "parakeetLanguage") }
    }

    /// Parakeet checkpoint (see `ParakeetModelSetting`). Default `.v3`; an
    /// unknown stored value falls back to it too.
    package var parakeetModel: ParakeetModelSetting {
        didSet { defaults.set(parakeetModel.rawValue, forKey: "parakeetModel") }
    }

    package private(set) var customVocabularyPath: String {
        didSet { defaults.set(customVocabularyPath, forKey: "customVocabularyPath") }
    }

    package private(set) var customVocabularyBookmark: Data? {
        didSet { defaults.set(customVocabularyBookmark, forKey: "customVocabularyBookmark") }
    }

    /// Whether any engine reads the vocabulary file: Parakeet's CTC boosting and
    /// WhisperKit's experimental prompt, which can reduce transcript completeness.
    package var customVocabularyEnabled: Bool {
        didSet { defaults.set(customVocabularyEnabled, forKey: "customVocabularyEnabled") }
    }

    /// Upgrade value for `customVocabularyEnabled`: what the engine in use did
    /// before the one switch. Only WhisperKit was gated, by its own prompt flag.
    static func initialCustomVocabularyEnabled(
        whisperKitPromptEnabled: Bool,
        hasVocabularyFile: Bool,
        whisperKit: Bool,
    ) -> Bool {
        whisperKit ? whisperKitPromptEnabled : hasVocabularyFile
    }

    func updateWhisperKitCustomModelFolder(path: String, bookmark: Data?) {
        whisperKitCustomModelFolderPath = path
        whisperKitCustomModelFolderBookmark = bookmark
        refreshWhisperKitCustomModelValidation()
    }

    func updateCustomVocabularySelection(path: String, bookmark: Data?) {
        customVocabularyPath = path
        customVocabularyBookmark = bookmark
    }

    package var terminologyRulesText: String {
        didSet {
            defaults.set(terminologyRulesText, forKey: "terminologyRulesText")
            guard terminologyRulesFilePath.isEmpty else { return }
            terminologyRulesValidation = .rules(TerminologyNormalizer(rulesText: terminologyRulesText).diagnostics)
        }
    }

    /// Optional rules file that replaces the text area as the source of the
    /// terminology rules. Like the vocabulary file, the plain path is for
    /// display; reads go through the bookmark.
    package private(set) var terminologyRulesFilePath: String {
        didSet { defaults.set(terminologyRulesFilePath, forKey: "terminologyRulesFilePath") }
    }

    private(set) var terminologyRulesFileBookmark: Data? {
        didSet { defaults.set(terminologyRulesFileBookmark, forKey: "terminologyRulesFileBookmark") }
    }

    func updateTerminologyRulesFileSelection(path: String, bookmark: Data?) {
        terminologyRulesFilePath = path
        terminologyRulesFileBookmark = bookmark
    }

    /// Every persisted bookmark's stale repair, for the one launch-time call
    /// in `AppState`. `customVocabularyFile` also repairs from its getter; the
    /// others rely on this call, for the reason given there.
    package func repairStaleBookmarks() {
        repairStaleCustomOutputDirBookmark()
        repairStaleCustomVocabularyBookmark()
        repairStaleTerminologyRulesFileBookmark()
        repairStaleWhisperKitCustomModelFolderBookmark()
    }

    package var terminologyRulesValidation: TerminologyRulesStatus

    /// Ephemeral read-only preview of the selected rules file, refreshed with
    /// its status. Empty while the text area is the source.
    package var terminologyRulesFileContents: String

    /// Ephemeral UI status; recalculated when the selected vocabulary changes.
    package var customVocabularyValidation: CustomVocabularyValidation

    package var diarize: Bool {
        didSet { defaults.set(diarize, forKey: "diarize") }
    }

    /// How long a meeting may wait for its speaker names before the next
    /// launch accepts the automatic names for it. One day by default, which is
    /// what the cleanup has always used, so an existing install keeps it. A stored
    /// value this build does not know counts as `.never` and stays stored: the
    /// cleanup deletes speaker data, and the wait chosen may be a longer one.
    package var staleNamingTimeout: StaleNamingTimeout {
        didSet {
            defaults.set(staleNamingTimeout.rawValue, forKey: "staleNamingTimeout")
            isStoredNamingTimeoutUnknown = false
        }
    }

    package private(set) var isStoredNamingTimeoutUnknown: Bool

    /// What the picker selects, nil for the reason `chosenProtocolProvider` has.
    package var chosenStaleNamingTimeout: StaleNamingTimeout? {
        get { isStoredNamingTimeoutUnknown ? nil : staleNamingTimeout }
        set { if let newValue { staleNamingTimeout = newValue } }
    }

    /// When the first launch of a new install was. An install from before this was
    /// stored has none.
    package static let newInstallSinceKey = "newInstallSince"

    /// The wait the cleanup goes by, nil when it has to leave every meeting alone.
    ///
    /// A meeting can be older than a new install: its preferences were deleted and
    /// the meetings were not. Its wait counts from the first launch then, or that
    /// launch would delete its speaker data on a default the user has not seen.
    /// Until the install is as old as the wait, no meeting can have waited that long.
    /// A first launch further ahead than the wait was stored by a wrong clock and
    /// does not count. One less far ahead does, since a clock put back a little must
    /// not end the wait at once.
    package var staleNamingMaxAge: TimeInterval? {
        guard let maxAge = staleNamingTimeout.maxAge else { return nil }
        guard let since = defaults.object(forKey: Self.newInstallSinceKey) as? Date else { return maxAge }
        return abs(Date().timeIntervalSince(since)) > maxAge ? maxAge : nil
    }

    package var vadEnabled: Bool {
        didSet { defaults.set(vadEnabled, forKey: "vadEnabled") }
    }

    package var vadThreshold: Float {
        didSet { defaults.set(vadThreshold, forKey: "vadThreshold") }
    }

    /// Remove the far end from the microphone audio before transcription
    /// (`EchoRemedy.cancellation`). Off by default: it has been measured on an
    /// archive with synthetic loudspeaker echo, never in the field, and it wins
    /// over the transcript dedup wherever both are on.
    package var echoCancellationEnabled: Bool {
        didSet { defaults.set(echoCancellationEnabled, forKey: "echoCancellationEnabled") }
    }

    /// Leave the far end out of the transcript when the microphone only picked
    /// it up from the loudspeaker.
    ///
    /// Off by default, deliberately, and not because the repair is optional:
    /// duplicated remote speech is wrong output, so repairing it is the state
    /// this should end up in. It ships off because the thresholds it decides by
    /// come from a single recording, and no one has yet watched the repair work
    /// on a real call — this same feature once passed every gate while doing
    /// nothing in the field, which is exactly the failure a default of on would
    /// hide.
    ///
    /// Since measured, and the answer was not the one that was hoped for: under
    /// the alignment production actually uses, a local speaker who only ever
    /// speaks while the far end does is taken for the echo and dropped
    /// (`EchoSegmentClassifierTests` pins it as an expected failure). The
    /// default is therefore no longer waiting on a measurement, it is waiting
    /// on a repair, and the repair the project took is the acoustic
    /// cancellation a layer up rather than a better threshold here.
    package var echoDedupEnabled: Bool {
        didSet { defaults.set(echoDedupEnabled, forKey: "echoDedupEnabled") }
    }

    package var diarizerMode: DiarizerMode {
        didSet { defaults.set(diarizerMode.rawValue, forKey: "diarizerMode") }
    }

    /// Open the "Name Speakers" window by itself when a meeting is ready to be
    /// named, after processing and again on launch for meetings still waiting.
    /// On by default, which is how the app has always behaved. Off, the
    /// meeting still waits for its names, a "Name Speakers" notification says
    /// so (when it starts waiting, and on launch for meetings that already
    /// were), and the user opens the window from the menu bar
    /// ("Name Speakers...") when it suits them. The stale cleanup
    /// (`staleNamingTimeout`) applies either way.
    package var autoOpenSpeakerNaming: Bool {
        didSet { defaults.set(autoOpenSpeakerNaming, forKey: "autoOpenSpeakerNaming") }
    }

    /// Bounds on the speaker count for the Offline diarizer; `.auto` detects
    /// it. Persisted as `minSpeakers` and `maxSpeakers`, 0 for an unset bound.
    /// Sortformer and Nemotron 3 ignore it.
    package var speakerRange: SpeakerCountRange {
        didSet {
            defaults.set(speakerRange.min ?? 0, forKey: Self.minSpeakersKey)
            defaults.set(speakerRange.max ?? 0, forKey: Self.maxSpeakersKey)
        }
    }

    static let minSpeakersKey = "minSpeakers"
    static let maxSpeakersKey = "maxSpeakers"
    /// The exact count earlier versions stored (0 = auto). Read only while
    /// neither range key exists, and never removed, so a downgrade still
    /// finds the value it wrote.
    static let legacyNumSpeakersKey = "numSpeakers"

    /// The stored range, or the legacy exact count as an exact range when no
    /// range has been stored yet, within Offline's cap.
    static func loadSpeakerRange(from defaults: UserDefaults) -> SpeakerCountRange {
        let lower = defaults.object(forKey: minSpeakersKey) as? Int
        let upper = defaults.object(forKey: maxSpeakersKey) as? Int
        let stored = if lower == nil, upper == nil {
            SpeakerCountRange.exactly(defaults.object(forKey: legacyNumSpeakersKey) as? Int ?? 0)
        } else {
            SpeakerCountRange(min: lower, max: upper)
        }
        // A bound above the cap (written by hand or by a script) would have
        // no entry in the menus, which would then show nothing while every
        // run asked for it.
        return stored.clamped(toCap: DiarizerMode.offline.speakerCap)
    }

    // MARK: - Experimental: Diarization Tuning

    /// Defaults mirroring `OfflineDiarizerConfig.Clustering.community` and `Embedding.community`,
    /// except `minSegmentDurationSeconds` (see `OfflineDiarizerTuning.defaults`).
    /// Source of truth for both `resetDiarizerTuning()` and tests.
    enum DiarizerTuningDefaults {
        static let clusterThreshold: Double = 0.6
        static let warmStartFa: Double = 0.1
        static let warmStartFb: Double = 0.8
        static let minSegmentDurationSeconds: Double = 0.0
        static let excludeOverlap: Bool = true
    }

    /// Euclidean distance threshold for unit-normalized embeddings (FluidAudio: clustering.threshold).
    package var clusterThreshold: Double {
        didSet { defaults.set(clusterThreshold, forKey: "diarizerClusterThreshold") }
    }

    /// VBx warm-start Fa parameter — controls precision (FluidAudio: clustering.warmStartFa).
    package var warmStartFa: Double {
        didSet { defaults.set(warmStartFa, forKey: Self.warmStartFaKey) }
    }

    static let warmStartFaKey = "diarizerWarmStartFa"

    /// VBx warm-start Fb parameter — controls recall (FluidAudio: clustering.warmStartFb).
    package var warmStartFb: Double {
        didSet { defaults.set(warmStartFb, forKey: "diarizerWarmStartFb") }
    }

    /// Speaker turns shorter than this are discarded from the offline result
    /// (FluidAudio: embedding.minSegmentDurationSeconds). Despite the name it
    /// skips no embedding: FluidAudio embeds a speaker in a window only with at
    /// least 20% of the window (about 2 s) of speech, and only above that does
    /// this value pick whether overlapped frames are used for the embedding.
    package var minSegmentDurationSeconds: Double {
        didSet { defaults.set(minSegmentDurationSeconds, forKey: Self.minSegmentDurationKey) }
    }

    static let minSegmentDurationKey = "diarizerMinSegmentDuration"

    /// Mask out frames where multiple speakers overlap during embedding extraction
    /// (FluidAudio: embedding.excludeOverlap).
    package var excludeOverlap: Bool {
        didSet { defaults.set(excludeOverlap, forKey: "diarizerExcludeOverlap") }
    }

    /// Reset all 5 experimental diarization tuning knobs to their defaults.
    package func resetDiarizerTuning() {
        clusterThreshold = DiarizerTuningDefaults.clusterThreshold
        warmStartFa = DiarizerTuningDefaults.warmStartFa
        warmStartFb = DiarizerTuningDefaults.warmStartFb
        minSegmentDurationSeconds = DiarizerTuningDefaults.minSegmentDurationSeconds
        excludeOverlap = DiarizerTuningDefaults.excludeOverlap
    }

    /// True when all 5 tuning knobs are at their default values.
    package var diarizerTuningIsAllDefaults: Bool {
        clusterThreshold.isSameSetting(as: DiarizerTuningDefaults.clusterThreshold)
            && warmStartFa.isSameSetting(as: DiarizerTuningDefaults.warmStartFa)
            && warmStartFb.isSameSetting(as: DiarizerTuningDefaults.warmStartFb)
            && minSegmentDurationSeconds.isSameSetting(as: DiarizerTuningDefaults.minSegmentDurationSeconds)
            && excludeOverlap == DiarizerTuningDefaults.excludeOverlap
    }

    // MARK: - Protocol Generation

    /// `.none` while the stored value is one this build does not know
    /// (`isStoredProviderUnknown`).
    package var protocolProvider: ProtocolProvider {
        didSet {
            defaults.set(protocolProvider.rawValue, forKey: "protocolProvider")
            isStoredProviderUnknown = false
        }
    }

    /// Whether a provider is stored that this build does not have: chosen in a
    /// newer version, or in the other build variant. No notes are made then, since
    /// any other provider could send transcripts to a service the user never picked.
    /// The stored value stays until another provider is chosen, so that the version
    /// that knows it finds it again.
    package private(set) var isStoredProviderUnknown: Bool

    /// What the picker selects: nothing while the stored provider is unknown. With None
    /// selected then, a click on None would change nothing, and nobody could choose it.
    package var chosenProtocolProvider: ProtocolProvider? {
        get { isStoredProviderUnknown ? nil : protocolProvider }
        set { if let newValue { protocolProvider = newValue } }
    }

    /// For `/state` and the diagnostics export. Never the stored text of an unknown
    /// provider, which can be anything.
    package var protocolProviderReport: String {
        if isStoredProviderUnknown { return "unknown" }
        return protocolProvider.rawValue + (isNotesProviderUnavailable ? ", no connection selected" : "")
    }

    package var protocolLanguage: String {
        didSet { defaults.set(protocolLanguage, forKey: "protocolLanguage") }
    }

    /// Post a notification when the meeting notes for a meeting could not be
    /// generated (the provider failed), instead of the plain "Transcript Saved".
    /// On by default: a failure that only shows as a warning in the menu went
    /// unnoticed for weeks when the Claude CLI was signed out.
    package var notifyOnMeetingNotesFailure: Bool {
        didSet { defaults.set(notifyOnMeetingNotesFailure, forKey: "notifyOnMeetingNotesFailure") }
    }

    /// The template a job is stamped with when it enters the queue. May name a
    /// file that is gone: a job is stamped with it all the same and falls back
    /// with a warning when its notes are made, and the Settings picker shows it
    /// marked missing. Neither changes the setting, so restoring the file
    /// restores the default.
    package var defaultProtocolTemplate: ProtocolTemplateID {
        didSet { defaults.set(defaultProtocolTemplate.storedValue, forKey: Self.defaultProtocolTemplateKey) }
    }

    /// Stored as `ProtocolTemplateID.storedValue`. Shared with
    /// `ProtocolTemplateMigration`, which sets it when it is absent.
    package static let defaultProtocolTemplateKey = "defaultProtocolTemplate"

    /// The app meeting-notes templates open in, by bundle identifier: the one
    /// last chosen under Open With or Other… in Settings → Meeting Notes. Absent until
    /// one is chosen, which means the Mac's default app for Markdown files
    /// (`TemplateEditor.resolve`).
    package var templateEditorBundleIdentifier: String? {
        didSet { defaults.set(templateEditorBundleIdentifier, forKey: "templateEditorBundleIdentifier") }
    }

    /// Append the verbatim transcript to generated Markdown meeting minutes.
    /// Defaults to `true` to preserve the output format used before this option
    /// was introduced.
    package var includeFullTranscriptInProtocol: Bool {
        didSet { defaults.set(includeFullTranscriptInProtocol, forKey: "includeFullTranscriptInProtocol") }
    }

    /// Keep the raw transcript as a separate `.txt` artefact after processing.
    /// It remains while needed and is removed only after success with a saved protocol.
    package var saveRawTranscriptSeparately: Bool {
        didSet { defaults.set(saveRawTranscriptSeparately, forKey: "saveRawTranscriptSeparately") }
    }

    /// Format output filenames using the AI-generated meeting title in snake_case without timestamps.
    package var useAITitleForFilenames: Bool {
        didSet { defaults.set(useAITitleForFilenames, forKey: "useAITitleForFilenames") }
    }

    #if !APPSTORE
        /// The programs the user added, in that order. Every change is saved and
        /// told to `onHooksChanged` here, so no way of changing the list can
        /// leave a program running that lost its consent.
        package internal(set) var hooks: [HookConfiguration] {
            didSet {
                defaults.set(try? JSONEncoder().encode(hooks), forKey: "hooks")
                onHooksChanged?()
            }
        }

        /// The hooks that come with the app and the user set up, under a key of
        /// their own, so that a version without them leaves them alone.
        package internal(set) var builtInHooks: BuiltInHookList {
            didSet {
                builtInHooks.store(in: defaults)
                onHooksChanged?()
            }
        }

        @ObservationIgnored package var onHooksChanged: (() -> Void)?
        /// Called after the list has changed, when a `BuiltInHook.instance` is no
        /// longer used.
        @ObservationIgnored package var onHookInstanceRetired: ((_ instance: UUID) -> Void)?
        /// The last change of each hook that is under way.
        @ObservationIgnored var builtInHookChanges: [UUID: Task<Result<Void, BuiltInHookProblem>, Never>] = [:]
    #endif

    /// Write YAML frontmatter with what the app knows about the meeting above the notes in the local file.
    package var addFrontmatterToNotes: Bool {
        didSet { defaults.set(addFrontmatterToNotes, forKey: "addFrontmatterToNotes") }
    }

    /// Delete the audio the app recorded and moved into the output folder once
    /// its outputs are written and `recordingRetentionDays` have passed since
    /// the recording date. Off by default; imports are never touched.
    package var recordingRetentionEnabled: Bool {
        didSet { defaults.set(recordingRetentionEnabled, forKey: "recordingRetentionEnabled") }
    }

    /// Convert the tracks of a finished recording in the output folder to
    /// lossless FLAC after its job is done (`RecordingCompaction`). Off by
    /// default. Capture, staging, record-only output and imports stay WAV.
    package var compressKeptRecordings: Bool {
        didSet { defaults.set(compressKeptRecordings, forKey: "compressKeptRecordings") }
    }

    /// Keep the combined recording (`_mix`) of a finished two-track recording
    /// in the output folder. On by default. Off, a compaction run removes it
    /// once a rebuild from the app and mic tracks and the sidecar's delay
    /// matched it exactly (`KeptMixProof`); the two tracks and the sidecar
    /// stay. Single-track recordings, imports and record-only output always
    /// keep every file.
    package var keepCombinedRecording: Bool {
        didSet { defaults.set(keepCombinedRecording, forKey: "keepCombinedRecording") }
    }

    /// Days a recording is kept after its recording date; 0 deletes it as soon
    /// as its outputs are written. Never negative.
    package var recordingRetentionDays: Int {
        didSet {
            if recordingRetentionDays < 0 { recordingRetentionDays = 0 }
            defaults.set(recordingRetentionDays, forKey: "recordingRetentionDays")
        }
    }

    /// Cap on the disk space the tracked recordings may take. Off by default;
    /// over it, the oldest deletable recordings go after a grace period.
    /// Off forgets the warning at once rather than on the next pass, which
    /// may never come before a queue is built with the age rule off too; a
    /// stale warning would skip the grace period when switched on again.
    package var recordingStorageLimitEnabled: Bool {
        didSet {
            defaults.set(recordingStorageLimitEnabled, forKey: "recordingStorageLimitEnabled")
            if !recordingStorageLimitEnabled { recordingStorageAlarm.save(nil) }
        }
    }

    /// The storage limit in gigabytes (10^9 bytes). Never below 1.
    package var recordingStorageLimitGB: Int {
        didSet {
            if recordingStorageLimitGB < 1 { recordingStorageLimitGB = 1 }
            defaults.set(recordingStorageLimitGB, forKey: "recordingStorageLimitGB")
        }
    }

    /// The warning given when the recordings went over the storage limit, nil
    /// while under it. State, not a setting.
    package var recordingStorageAlarm: RecordingStorageAlarm {
        .defaults(defaults)
    }

    /// What the last storage-limit pass found, for Settings; nil until one
    /// runs or while the limit is off. Not persisted.
    package var recordingStorageStatus: RecordingStorageStatus?

    package static let protocolLanguages = [
        "German", "English", "French", "Spanish", "Italian",
        "Dutch", "Portuguese", "Japanese", "Chinese", "Korean",
        "Russian", "Arabic", "Turkish", "Hindi", "Indonesian",
        "Swedish", "Danish", "Finnish", "Polish", "Czech",
        "Greek", "Hungarian", "Romanian",
    ]

    #if !APPSTORE
        package var claudeBin: String {
            didSet { defaults.set(claudeBin, forKey: "claudeBin") }
        }
    #endif

    /// Default OpenAI-compatible endpoint — Ollama's base URL. Both the base
    /// form (`.../v1`) and a full chat-completions URL are accepted on read
    /// (see `OpenAIProtocolGenerator.apiBaseURL`); the base form is canonical.
    package static let defaultOpenAIEndpoint = "http://localhost:11434/v1"
    package static let defaultOpenAIModel = "llama3.1"

    package var openAIEndpoint: String {
        didSet {
            defaults.set(openAIEndpoint, forKey: "openAIEndpoint")
            storeLiveValuesInActiveConnection()
        }
    }

    package var openAIModel: String {
        didSet {
            defaults.set(openAIModel, forKey: "openAIModel")
            storeLiveValuesInActiveConnection()
        }
    }

    /// Sampling overrides for the OpenAI-compatible provider. Nil (the
    /// default) leaves the key out of the request so the server's own default
    /// applies; a set value is clamped into the API's range on write.
    package var openAITemperature: Double? {
        didSet { storeSamplingOverride(\.openAITemperature, .temperature) }
    }

    package var openAITopP: Double? {
        didSet { storeSamplingOverride(\.openAITopP, .topP) }
    }

    /// Normalize a just-written sampling override and persist it (nil removes
    /// the key). Reassigns only on change, because under @Observable the write
    /// re-enters the observer and an unconditional one would recurse forever.
    /// Persists here either way, so storage does not depend on that re-entry.
    private func storeSamplingOverride(
        _ keyPath: ReferenceWritableKeyPath<AppSettings, Double?>,
        _ parameter: OpenAISamplingParameter,
    ) {
        let normalized = self[keyPath: keyPath].flatMap(parameter.normalized)
        if normalized != self[keyPath: keyPath] { self[keyPath: keyPath] = normalized }
        defaults.set(normalized, forKey: parameter.defaultsKey)
        storeLiveValuesInActiveConnection()
    }

    private static func loadSamplingOverride(
        _ defaults: UserDefaults, _ parameter: OpenAISamplingParameter,
    ) -> Double? {
        (defaults.object(forKey: parameter.defaultsKey) as? Double).flatMap(parameter.normalized)
    }

    package var openAIAPIKeyPlacement: OpenAIAPIKeyPlacement {
        didSet {
            defaults.set(openAIAPIKeyPlacement.rawValue, forKey: "openAIAPIKeyPlacement")
            storeLiveValuesInActiveConnection()
        }
    }

    package var openAIAPIKeyHeaderName: String {
        didSet {
            defaults.set(openAIAPIKeyHeaderName, forKey: "openAIAPIKeyHeaderName")
            storeLiveValuesInActiveConnection()
        }
    }

    /// API key of the selected connection. Waits for the Keychain, both ways;
    /// `storedOpenAIKey` does not. The same goes for the two keys below.
    package var openAIAPIKey: String {
        get { storedOpenAIKey.blockingValue }
        set { save(newValue, to: storedOpenAIKey) }
    }

    package var storedOpenAIKey: StoredAPIKey {
        storedKey(activeOpenAIKeyAccount)
    }

    func storedKey(_ account: String) -> StoredAPIKey {
        StoredAPIKey(account: account, store: apiKeys)
    }

    private func save(_ value: String, to key: StoredAPIKey) {
        key.save(value)
        apiKeys.finishSaves()
    }

    /// Waits until the keys handed over so far are in the Keychain. For a quit,
    /// which would lose them, but which a question by macOS must not hold up for
    /// good. `reserve` is what this call leaves of the seconds a quit has for it.
    package func finishSavingAPIKeysBeforeQuit(reserve: TimeInterval = 0) {
        apiKeys.finishSavesBeforeQuit(reserve: reserve)
    }

    /// Saved OpenAI-compatible connections; empty only when what is stored has
    /// none this build can read. The selected one's entry is written with every
    /// change of a live `openAI*` value, so that choosing it again does not pair its
    /// key with an older address. An entry that was behind when the selection became
    /// unreadable still has the older one (see `AppSettings+OpenAIConnections.swift`).
    package var openAIConnections: [OpenAIConnection] {
        didSet {
            defaults.set(try? JSONEncoder().encode(openAIConnections), forKey: "openAIConnections")
        }
    }

    package var activeOpenAIConnectionID: UUID {
        didSet { defaults.set(activeOpenAIConnectionID.uuidString, forKey: "activeOpenAIConnectionID") }
    }

    /// Whether a connection was chosen in place of an unreadable one since the
    /// launch. Its entry can hold an address the user has not seen for long, so
    /// Settings does not send its key there by itself.
    package internal(set) var replacedUnreadableConnection = false

    /// Keychain account holding a connection's API key. Derived from the
    /// injected `apiKeyAccount`, so tests never reach the production items.
    func openAIKeyAccount(for connection: OpenAIConnection) -> String {
        connection.usesOriginalKeychainItem ? apiKeyAccount : "\(apiKeyAccount).\(connection.id.uuidString)"
    }

    private var activeOpenAIKeyAccount: String {
        // With none selected an account that holds nothing, not another connection's.
        activeOpenAIConnection.map(openAIKeyAccount(for:)) ?? "\(apiKeyAccount).\(activeOpenAIConnectionID.uuidString)"
    }

    #if !APPSTORE
        /// API key for the Claude CLI protocol generator, entered by the user
        /// in Settings → Meeting Notes → AI Provider. Empty means use the CLI's own
        /// `claude login` session; this is never populated automatically.
        package var claudeAPIKey: String {
            get { storedClaudeKey.blockingValue }
            set { save(newValue, to: storedClaudeKey) }
        }

        package var storedClaudeKey: StoredAPIKey {
            storedKey(claudeAPIKeyAccount)
        }
    #endif

    // MARK: - Notion Export

    package var notionExportEnabled: Bool {
        didSet { defaults.set(notionExportEnabled, forKey: "notionExportEnabled") }
    }

    package var notionDatabaseID: String {
        didSet { defaults.set(notionDatabaseID, forKey: "notionDatabaseID") }
    }

    package var notionSkipLocalMarkdownOnSuccess: Bool {
        didSet { defaults.set(notionSkipLocalMarkdownOnSuccess, forKey: "notionSkipLocalMarkdownOnSuccess") }
    }

    package var notionSpeakerTagsEnabled: Bool {
        didSet { defaults.set(notionSpeakerTagsEnabled, forKey: "notionSpeakerTagsEnabled") }
    }

    package var notionAPIKey: String {
        get { storedNotionKey.blockingValue }
        set { save(newValue, to: storedNotionKey) }
    }

    package var storedNotionKey: StoredAPIKey {
        storedKey(notionAPIKeyAccount)
    }

    // MARK: - Output Directory

    /// Security-scoped output-dir bookmark. Stored so `@Observable` can track it.
    /// Everything derived from it lives in `AppSettings+OutputDirectory.swift`.
    package var customOutputDirBookmark: Data? {
        didSet { defaults.set(customOutputDirBookmark, forKey: "customOutputDirBookmark") }
    }

    /// Where output goes when no folder is chosen or the chosen one cannot be
    /// reached: `~/Downloads/MeetingTranscriber` in production. Injected, like
    /// `defaults`, so a test can exercise the fallback without resolving to the
    /// user's real Downloads folder, which is one step from writing into it.
    package let defaultOutputDir: URL

    // MARK: - Diagnostics

    /// Enables verbose diagnostic logging across **all** pipelines: audio
    /// capture (process/device identity, periodic RMS), transcription
    /// (segment counts, input RMS, sample-rate validation), VAD (segment
    /// boundaries, round-trip checks), diarization, speaker matching
    /// (top-2 candidates + margins), and protocol generation. Off by
    /// default. Logs go to `com.meetingtranscriber` and
    /// `com.meetingtranscriber.audiotap`. Use the "Export Diagnostics"
    /// button in Settings → Diagnostics to attach a log to a bug report.
    package var verboseDiagnostics: Bool {
        didSet { defaults.set(verboseDiagnostics, forKey: "verboseDiagnostics") }
    }

    #if !APPSTORE
        package var debugRPCEnabled: Bool {
            didSet { defaults.set(debugRPCEnabled, forKey: "debugRPCEnabled") }
        }
    #endif

    // MARK: - Updates

    package var checkForUpdates: Bool {
        didSet { defaults.set(checkForUpdates, forKey: "checkForUpdates") }
    }

    package var includePreReleases: Bool {
        didSet { defaults.set(includePreReleases, forKey: "includePreReleases") }
    }

    // MARK: - Init

    // Callers above the settings layer use the convenience init in
    // `AppSettings+SpeechSupport.swift`, which passes the engines' checks;
    // `speechSupport` is required here so no instance is built without them.
    // swiftlint:disable:next function_body_length
    package init(
        speechSupport: SpeechSettingsSupport,
        defaults: UserDefaults = .standard,
        apiKeyAccount: String = "openAIAPIKey",
        claudeAPIKeyAccount: String = "claudeAPIKey",
        notionAPIKeyAccount: String = "notionAPIKey",
        keychain: KeychainAccess = .live,
        defaultOutputDir: URL = AppPaths.downloadsProtocolsDir,
    ) {
        self.speechSupport = speechSupport
        self.defaults = defaults
        self.apiKeyAccount = apiKeyAccount
        self.claudeAPIKeyAccount = claudeAPIKeyAccount
        self.notionAPIKeyAccount = notionAPIKeyAccount
        apiKeys = APIKeyStore(keychain: keychain)
        self.defaultOutputDir = defaultOutputDir

        watchTeams = defaults.bool(forKey: "watchTeams", default: true)
        watchZoom = defaults.bool(forKey: "watchZoom", default: true)
        watchWebex = defaults.bool(forKey: "watchWebex", default: true)
        watchBrowserMeetings = defaults.bool(forKey: "watchBrowserMeetings", default: false)
        consentDeniedApps = defaults.stringArray(forKey: "consentDeniedApps") ?? []
        askBeforeRecordingApps = defaults.stringArray(forKey: "askBeforeRecordingApps") ?? []
        watchWeChat = defaults.bool(forKey: "watchWeChat", default: false)
        watchTencentMeeting = defaults.bool(forKey: "watchTencentMeeting", default: false)
        watchFaceTime = defaults.bool(forKey: "watchFaceTime", default: false)
        watchWhatsApp = defaults.bool(forKey: "watchWhatsApp", default: false)
        watchSlack = defaults.bool(forKey: "watchSlack", default: false)
        watchDiscord = defaults.bool(forKey: "watchDiscord", default: false)
        watchCustomApps = defaults.stringArray(forKey: "watchCustomApps") ?? []
        watchCustomAppsOff = defaults.stringArray(forKey: "watchCustomAppsOff") ?? []
        autoWatch = defaults.bool(forKey: "autoWatch", default: false)

        pollInterval = Self.usableSeconds(defaults.object(forKey: "pollInterval") as? Double, or: Defaults.pollInterval)
        endGrace = Self.usableSeconds(defaults.object(forKey: "endGrace") as? Double, or: Defaults.endGrace)
        noMic = defaults.bool(forKey: "noMic", default: false)
        recordOnly = defaults.bool(forKey: "recordOnly", default: false)
        micDeviceUID = defaults.object(forKey: "micDeviceUID") as? String ?? ""
        micName = defaults.object(forKey: "micName") as? String ?? "Me"
        perChannelIndicatorEnabled = defaults.bool(forKey: "perChannelIndicatorEnabled", default: true)
        startRecordingsMicMuted = defaults.bool(forKey: "startRecordingsMicMuted", default: false)
        micMuteHotkey = defaults.data(forKey: "micMuteHotkey").flatMap { try? JSONDecoder().decode(GlobalHotkey.self, from: $0) }
        silentTrackWatchdogEnabled = defaults.bool(forKey: "silentTrackWatchdogEnabled", default: false)
        boostQuietBuiltInMic = defaults.bool(forKey: "boostQuietBuiltInMic", default: true)
        liveTranscriptionEnabled = defaults.bool(forKey: "liveTranscriptionEnabled", default: false)
        liveTranscriptFileEnabled = defaults.bool(forKey: "liveTranscriptFileEnabled", default: false)
        liveCaptionsOverlayEnabled = defaults.bool(forKey: "liveCaptionsOverlayEnabled", default: true)
        standaloneCaptionsAppBundleID = defaults.string(forKey: "standaloneCaptionsAppBundleID")
            .flatMap { $0.isEmpty ? nil : $0 }
        standaloneCaptionsIncludeMic = defaults.bool(forKey: "standaloneCaptionsIncludeMic", default: false)
        liveCaptionsSize = defaults.string(forKey: "liveCaptionsSize")
            .flatMap(LiveCaptionsSize.init(rawValue:)) ?? Defaults.captionsSize
        liveCaptionsTheme = defaults.string(forKey: "liveCaptionsTheme")
            .flatMap(LiveCaptionsTheme.init(rawValue:)) ?? .whiteOnDark
        liveCaptionsFontDesign = defaults.string(forKey: "liveCaptionsFontDesign")
            .flatMap(LiveCaptionsFontDesign.init(rawValue:)) ?? .rounded
        liveCaptionsBackgroundOpacity = LiveCaptionsStyle.clampedOpacity(
            defaults.object(forKey: "liveCaptionsBackgroundOpacity") as? Double ?? LiveCaptionsStyle.defaultBackgroundOpacity,
        )
        liveCaptionsShowsSpeakerNames = defaults.bool(forKey: "liveCaptionsShowsSpeakerNames", default: true)
        liveCaptionsShowsEngine = defaults.bool(forKey: "liveCaptionsShowsEngine", default: true)
        asymmetricSilenceWarningSeconds = max(30, min(300, defaults.object(forKey: "asymmetricSilenceWarningSeconds") as? Double ?? 90))

        settingsPane = defaults.string(forKey: "settingsPane").flatMap(SettingsTab.init(rawValue:)) ?? .general
        unloadModelsWhenIdle = defaults.bool(forKey: "unloadModelsWhenIdle", default: true)
        transcriptionEngine = (defaults.string(forKey: "transcriptionEngine")
            .flatMap(TranscriptionEngineSetting.init(rawValue:))) ?? .whisperKit
        whisperKitModel = defaults.object(forKey: "whisperKitModel") as? String
            ?? "openai_whisper-large-v3-v20240930_turbo"
        whisperKitCustomModelEnabled = defaults.bool(forKey: "whisperKitCustomModelEnabled", default: false)
        whisperKitCustomRepo = defaults.string(forKey: "whisperKitCustomRepo") ?? ""
        whisperKitCustomVariant = defaults.string(forKey: "whisperKitCustomVariant") ?? ""
        whisperKitCustomModelFolderPath = defaults.string(forKey: "whisperKitCustomModelFolderPath") ?? ""
        whisperKitCustomModelFolderBookmark = defaults.data(forKey: "whisperKitCustomModelFolderBookmark")
        whisperKitCustomModelValidation = .notConfigured
        let storedWhisperLanguage = Self.whisperLanguage(stored: defaults.object(forKey: "whisperLanguage") as? String)
        whisperLanguage = storedWhisperLanguage
        parakeetLanguage = defaults.object(forKey: "parakeetLanguage") as? String ?? ""
        parakeetModel = defaults.string(forKey: "parakeetModel").flatMap(ParakeetModelSetting.init(rawValue:)) ?? .v3
        cohereModel = defaults.string(forKey: "cohereModel").flatMap(CohereModelVariant.init(rawValue:)) ?? .nano
        if let stored = defaults.string(forKey: "cohereLanguage") {
            cohereLanguage = stored
        } else {
            // Written once, so the choice stays put when the WhisperKit language changes later.
            let initial = Self.initialCohereLanguage(whisperLanguage: storedWhisperLanguage, supportedBy: speechSupport.cohereSupports)
            cohereLanguage = initial
            defaults.set(initial, forKey: "cohereLanguage")
        }
        customVocabularyPath = defaults.string(forKey: "customVocabularyPath") ?? ""
        customVocabularyBookmark = defaults.data(forKey: "customVocabularyBookmark")
        if let stored = defaults.flag(forKey: "customVocabularyEnabled") {
            customVocabularyEnabled = stored
        } else {
            let storedEngine = defaults.string(forKey: "transcriptionEngine")
                .flatMap(TranscriptionEngineSetting.init(rawValue:)) ?? .whisperKit
            let derived = Self.initialCustomVocabularyEnabled(
                whisperKitPromptEnabled: defaults.bool(forKey: "whisperKitVocabularyPromptEnabled", default: false),
                hasVocabularyFile: !(defaults.string(forKey: "customVocabularyPath") ?? "").isEmpty,
                whisperKit: storedEngine == .whisperKit,
            )
            customVocabularyEnabled = derived
            defaults.set(derived, forKey: "customVocabularyEnabled")
        }
        let savedTerminologyRules = defaults.string(forKey: "terminologyRulesText") ?? ""
        terminologyRulesText = savedTerminologyRules
        terminologyRulesFilePath = defaults.string(forKey: "terminologyRulesFilePath") ?? ""
        terminologyRulesFileBookmark = defaults.data(forKey: "terminologyRulesFileBookmark")
        terminologyRulesValidation = .rules(TerminologyNormalizer(rulesText: savedTerminologyRules).diagnostics)
        terminologyRulesFileContents = ""
        customVocabularyValidation = .notConfigured
        diarize = defaults.bool(forKey: "diarize", default: true)
        let storedNamingTimeout = defaults.string(forKey: "staleNamingTimeout").flatMap(StaleNamingTimeout.init(rawValue:))
        let isNamingTimeoutUnknown = storedNamingTimeout == nil && defaults.object(forKey: "staleNamingTimeout") != nil
        isStoredNamingTimeoutUnknown = isNamingTimeoutUnknown
        staleNamingTimeout = storedNamingTimeout
            ?? (isNamingTimeoutUnknown ? .never : .oneDay)
        vadEnabled = defaults.bool(forKey: "vadEnabled", default: false)
        vadThreshold = defaults.object(forKey: "vadThreshold") as? Float ?? Defaults.vadThreshold
        echoCancellationEnabled = defaults.bool(forKey: "echoCancellationEnabled", default: false)
        echoDedupEnabled = defaults.bool(forKey: "echoDedupEnabled", default: false)
        diarizerMode = (defaults.string(forKey: "diarizerMode")
            .flatMap(DiarizerMode.init(rawValue:))) ?? .offline
        autoOpenSpeakerNaming = defaults.bool(forKey: "autoOpenSpeakerNaming", default: true)
        speakerRange = Self.loadSpeakerRange(from: defaults)

        let t = Self.loadDiarizerTuning(from: defaults)
        (clusterThreshold, warmStartFa, warmStartFb, minSegmentDurationSeconds, excludeOverlap) =
            (t.clusterThreshold, t.warmStartFa, t.warmStartFb, t.minSegmentDuration, t.excludeOverlap)

        let storedProvider = defaults.string(forKey: "protocolProvider")
            .flatMap(ProtocolProvider.init(rawValue:))
        let isProviderUnknown = storedProvider == nil && defaults.object(forKey: "protocolProvider") != nil
        isStoredProviderUnknown = isProviderUnknown
        #if APPSTORE
            protocolProvider = storedProvider ?? (isProviderUnknown ? .none : .openAICompatible)
        #else
            protocolProvider = storedProvider ?? (isProviderUnknown ? .none : .claudeCLI)
            claudeBin = defaults.object(forKey: "claudeBin") as? String ?? "claude"
        #endif
        protocolLanguage = defaults.string(forKey: "protocolLanguage") ?? "German"
        notifyOnMeetingNotesFailure = defaults.bool(forKey: "notifyOnMeetingNotesFailure", default: true)
        defaultProtocolTemplate = ProtocolTemplateID(storedValue: defaults.string(forKey: Self.defaultProtocolTemplateKey) ?? "")
        templateEditorBundleIdentifier = defaults.string(forKey: "templateEditorBundleIdentifier")
        includeFullTranscriptInProtocol = defaults.bool(forKey: "includeFullTranscriptInProtocol", default: true)
        saveRawTranscriptSeparately = defaults.bool(forKey: "saveRawTranscriptSeparately", default: true)
        useAITitleForFilenames = defaults.bool(forKey: "useAITitleForFilenames", default: false)
        addFrontmatterToNotes = defaults.bool(forKey: "addFrontmatterToNotes", default: false)
        recordingRetentionEnabled = defaults.bool(forKey: "recordingRetentionEnabled", default: false)
        compressKeptRecordings = defaults.bool(forKey: "compressKeptRecordings", default: false)
        keepCombinedRecording = defaults.bool(forKey: "keepCombinedRecording", default: true)
        recordingRetentionDays = max(0, defaults.object(forKey: "recordingRetentionDays") as? Int ?? 30)
        recordingStorageLimitEnabled = defaults.bool(forKey: "recordingStorageLimitEnabled", default: false)
        recordingStorageLimitGB = max(1, defaults.object(forKey: "recordingStorageLimitGB") as? Int ?? 10)

        openAIEndpoint = defaults.object(forKey: "openAIEndpoint") as? String
            ?? Self.defaultOpenAIEndpoint
        openAIModel = defaults.object(forKey: "openAIModel") as? String ?? Self.defaultOpenAIModel
        openAITemperature = Self.loadSamplingOverride(defaults, .temperature)
        openAITopP = Self.loadSamplingOverride(defaults, .topP)
        openAIAPIKeyPlacement = defaults.string(forKey: "openAIAPIKeyPlacement")
            .flatMap(OpenAIAPIKeyPlacement.init(rawValue:)) ?? .bearerToken
        openAIAPIKeyHeaderName = defaults.string(forKey: "openAIAPIKeyHeaderName") ?? OpenAIAPIKeyPlacement.defaultHeaderName
        let storedList = defaults.object(forKey: "openAIConnections")
        let decodedList = (storedList as? Data).map(OpenAIConnection.decodeList)
        // The next write drops what this build cannot read; keep the first such list.
        if let storedList, decodedList?.complete != true, defaults.object(forKey: "openAIConnectionsUnreadable") == nil {
            defaults.set(storedList, forKey: "openAIConnectionsUnreadable")
        }
        let storedConnections = decodedList?.connections ?? []
        openAIConnections = storedConnections
        let storedSelection = defaults.object(forKey: "activeOpenAIConnectionID")
        let selected = (storedSelection as? String).flatMap(UUID.init(uuidString:))
        let connection = storedConnections.first { $0.id == selected }
        // Missing means the default server, unless the connection has another.
        let canReadEndpoint = defaults.object(forKey: "openAIEndpoint").map { $0 is String }
            ?? (connection == nil || connection?.endpoint == Self.defaultOpenAIEndpoint)
        // Otherwise an ID that no connection has, so none is selected.
        activeOpenAIConnectionID = connection.flatMap { canReadEndpoint ? $0.id : nil } ?? UUID()
        customOutputDirBookmark = defaults.data(forKey: "customOutputDirBookmark")
        notionExportEnabled = defaults.object(forKey: "notionExportEnabled") as? Bool ?? false
        notionDatabaseID = defaults.string(forKey: "notionDatabaseID") ?? ""
        notionSkipLocalMarkdownOnSuccess = defaults.object(forKey: "notionSkipLocalMarkdownOnSuccess") as? Bool ?? false
        notionSpeakerTagsEnabled = defaults.object(forKey: "notionSpeakerTagsEnabled") as? Bool ?? false

        // Migrate legacy "audioDebugLogging" key (renamed to "verboseDiagnostics" 2026-05-04).
        // New key wins if both are set; legacy value seeds the new key on first launch.
        if let new = defaults.flag(forKey: "verboseDiagnostics") {
            verboseDiagnostics = new
        } else if let legacy = defaults.flag(forKey: "audioDebugLogging") {
            verboseDiagnostics = legacy
            defaults.set(legacy, forKey: "verboseDiagnostics")
        } else {
            verboseDiagnostics = false
        }
        // Drop legacy key once the new key is populated, so a future second
        // migration pass can't resurrect a stale value.
        if defaults.object(forKey: "audioDebugLogging") != nil,
           defaults.object(forKey: "verboseDiagnostics") != nil {
            defaults.removeObject(forKey: "audioDebugLogging")
        }
        #if !APPSTORE
            debugRPCEnabled = defaults.bool(forKey: "debugRPCEnabled", default: false)
            hooks = HookConfiguration.load(from: defaults)
            builtInHooks = BuiltInHookList(from: defaults)
        #endif
        checkForUpdates = defaults.bool(forKey: "checkForUpdates", default: true)
        includePreReleases = defaults.bool(forKey: "includePreReleases", default: false)
        refreshCustomVocabularyValidation()
        refreshTerminologyRulesValidation()
        refreshWhisperKitCustomModelValidation()
        if storedList == nil, storedSelection == nil, canReadEndpoint { migrateToOpenAIConnections() }
        // Earlier versions wrote the entry only when another was selected. Not
        // over a list that would lose what this build cannot read, and not with a
        // default that stands in for a live value it cannot read.
        if decodedList?.complete == true, Self.canReadLiveConnection(in: defaults) { storeLiveValuesInActiveConnection() }
    }

    /// Whether each stored value of the live connection is missing or readable.
    private static func canReadLiveConnection(in defaults: UserDefaults) -> Bool {
        func isFine(_ key: String, _ isReadable: (Any) -> Bool) -> Bool {
            defaults.object(forKey: key).map(isReadable) ?? true
        }
        return isFine("openAIEndpoint") { ($0 as? String).flatMap(usableEndpoint) != nil }
            && isFine("openAIModel") { $0 is String }
            && isFine(OpenAISamplingParameter.temperature.defaultsKey) { $0 is Double }
            && isFine(OpenAISamplingParameter.topP.defaultsKey) { $0 is Double }
            && isFine("openAIAPIKeyPlacement") { ($0 as? String).flatMap(OpenAIAPIKeyPlacement.init(rawValue:)) != nil }
            && isFine("openAIAPIKeyHeaderName") { $0 is String }
    }

    /// Before connections existed: the one configured connection becomes
    /// "Default" and keeps the Keychain item its key is already in.
    private func migrateToOpenAIConnections() {
        let migrated = OpenAIConnection(
            id: UUID(), name: "Default", endpoint: openAIEndpoint, model: openAIModel,
            temperature: openAITemperature, topP: openAITopP,
            apiKeyPlacement: openAIAPIKeyPlacement, apiKeyHeaderName: openAIAPIKeyHeaderName,
            usesOriginalKeychainItem: true,
        )
        openAIConnections = [migrated]
        activeOpenAIConnectionID = migrated.id
    }

    /// Bag of values used during init to read all 5 tuning knobs in one go.
    /// Keeps the init body under the lint length budget without duplicating
    /// the lookup pattern five times.
    private struct LoadedDiarizerTuning {
        let clusterThreshold: Double
        let warmStartFa: Double
        let warmStartFb: Double
        let minSegmentDuration: Double
        let excludeOverlap: Bool
    }

    /// Loads a tuning knob whose default has changed. Loading never stores a
    /// default, but Reset to defaults did, which looks the same as a user
    /// picking that value. Once per installation a stored
    /// `oldDefault` is taken for the default and removed, so the user reads the
    /// current one; any other value is kept. The marker keeps the same value
    /// picked after this from being removed on the next launch.
    ///
    /// Reads the key once and never after the removal: a `UserDefaults` read
    /// right after a write can still return the value from before it.
    private static func loadTuningValue(
        forKey key: String, default current: Double, movedFrom oldDefault: Double,
        marker: String, in defaults: UserDefaults,
    ) -> Double {
        let stored = defaults.object(forKey: key) as? Double
        guard !defaults.bool(forKey: marker) else { return stored ?? current }
        defaults.set(true, forKey: marker)
        guard stored == oldDefault else { return stored ?? current }
        defaults.removeObject(forKey: key)
        return current
    }

    private static func loadDiarizerTuning(from defaults: UserDefaults) -> LoadedDiarizerTuning {
        LoadedDiarizerTuning(
            clusterThreshold: defaults.object(forKey: "diarizerClusterThreshold") as? Double
                ?? DiarizerTuningDefaults.clusterThreshold,
            warmStartFa: loadTuningValue(
                forKey: warmStartFaKey, default: DiarizerTuningDefaults.warmStartFa, movedFrom: 0.07,
                marker: "diarizerWarmStartFaDefaultMigrated", in: defaults,
            ),
            warmStartFb: defaults.object(forKey: "diarizerWarmStartFb") as? Double
                ?? DiarizerTuningDefaults.warmStartFb,
            minSegmentDuration: loadTuningValue(
                forKey: minSegmentDurationKey, default: DiarizerTuningDefaults.minSegmentDurationSeconds, movedFrom: 1.0,
                marker: "diarizerMinSegmentDurationDefaultMigrated", in: defaults,
            ),
            excludeOverlap: defaults.bool(forKey: "diarizerExcludeOverlap", default: DiarizerTuningDefaults.excludeOverlap),
        )
    }
}
