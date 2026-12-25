import Core
import SpeechProcessing
import SwiftUI

/// Settings → Captions: when live captions run, what standalone captions hear,
/// the caption bar and the live transcript file. The caption backend follows the
/// Transcription tab's engine and language.
struct CaptionsSettingsView: View {
    @Bindable var settings: AppSettings
    var whisperKitEngine: WhisperKitEngine
    var parakeetEngine: ParakeetEngine
    /// Defaulted for the view tests; `SettingsView`, which the app builds, passes
    /// the controller's engine.
    var cohereEngine = CohereEngine()
    var captionWarmup: LiveCaptionsWarmup = .idle

    var body: some View {
        Form {
            RecordOnlyHint(settings: settings, tab: .captions)
            captionSections
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var captionSections: some View {
        Section(.liveCaptions) {
            CaptionModeSettings(
                settings: settings, needsModelConsent: needsCaptionModelConsent, help: captionBackendFootnote,
            )
            CaptionWarmupStatus(warmup: captionWarmup)
            // With no caption backend at all (Cohere on auto-detect), hover help
            // alone would leave "During recordings" silently captionless.
            if Self.captionStrategy(for: settings) == .none {
                Self.footnote(captionBackendFootnote)
            }
            Self.footnote(Self.followsTranscriptionNote)
        }
        Section(.liveCaptionsSource) {
            StandaloneCaptionsSourceSettings(settings: settings)
        }
        Section(.captionOverlay) {
            captionOverlayToggle
            captionSizePicker
            CaptionStyleSettings(settings: settings)
            Self.footnote(Self.overlayHelp)
        }
        Section(.saveCaptions) {
            LiveTranscriptFileSettings(settings: settings)
            Self.footnote(Self.captionsFileNote)
            if !settings.recordOnly {
                Self.footnote(Self.fullTranscriptNote)
            }
        }
    }

    static let overlayHelp = "Captions run only while this bar is shown or they are saved to a file. "
        + "Hold \u{2325} (Option) to drag the bar; its position is remembered."

    static let followsTranscriptionNote = "Captions use the engine and language set in \(SettingID.transcriptionEngine.tab.label)."
    static let captionsFileNote = "Lets other apps read the captions as they appear."
    static let fullTranscriptNote = "Recordings get their full transcript either way."

    static func footnote(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    static let captionModelAlertTitle = "Download caption model?"
    static let captionModelAlertMessage =
        "Live captions in this language use a roughly 0.6 GB on-device model, downloaded once on first use."

    /// Applies to recordings and standalone captions alike, so it is never
    /// disabled. Hidden with no live transcript file open, it also pauses a
    /// recording's captions (`LiveTranscriptionCoordinator.applyPause`) and
    /// stops standalone captions' capture.
    private var captionOverlayToggle: some View {
        SettingToggle(.captionOverlay, isOn: $settings.liveCaptionsOverlayEnabled)
            .help(Self.overlayHelp)
    }

    /// Nested one level deeper than the overlay toggle: a hidden bar has no
    /// size, so the picker is disabled whenever the toggle is off or disabled.
    /// Segmented, since three named presets read better side by side than in
    /// a menu.
    private var captionSizePicker: some View {
        SettingPicker(.captionSize, selection: $settings.liveCaptionsSize) {
            ForEach(LiveCaptionsSize.allCases, id: \.self) { size in
                Text(size.label).tag(size)
            }
        }
        .pickerStyle(.segmented)
        .rowDisabled(!settings.liveCaptionsOverlayEnabled)
    }

    /// The backend live captions would use if enabled, from the one routing rule.
    static func captionStrategy(for settings: AppSettings) -> LiveCaptionsGate.Strategy {
        LiveCaptionsGate.strategy(
            liveEnabled: true,
            engineLanguage: settings.activeEngineLanguageOrNil,
            engineSupportsLive: settings.transcriptionEngine.supportsLiveTranscription,
        )
    }

    /// True when enabling captions would trigger the first-use Nemotron download:
    /// the active language routes to Nemotron and no model variant is on disk yet.
    static func needsCaptionModelConsent(strategy: LiveCaptionsGate.Strategy, modelDownloaded: Bool) -> Bool {
        strategy == .nemotronStreaming && !modelDownloaded
    }

    private var needsCaptionModelConsent: Bool {
        Self.needsCaptionModelConsent(for: settings)
    }

    /// Whether turning captions on now would start the first-use download.
    static func needsCaptionModelConsent(
        for settings: AppSettings, modelDownloaded: Bool = nemotronModelDownloaded,
    ) -> Bool {
        needsCaptionModelConsent(strategy: captionStrategy(for: settings), modelDownloaded: modelDownloaded)
    }

    /// Whether any Nemotron multilingual model variant is already on disk.
    static var nemotronModelDownloaded: Bool {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask,
        ).first else { return false }
        let dir = base.appendingPathComponent("FluidAudio/Models/nemotron-multilingual")
        return FileManager.default.fileExists(atPath: dir.path)
    }

    private var captionBackendFootnote: String {
        Self.captionBackendFootnote(
            strategy: Self.captionStrategy(for: settings),
            languageIsSet: settings.activeEngineLanguageOrNil != nil,
            detectsLanguage: activeEngine.supportsCaptionLanguageDetection,
        )
    }

    /// Describes the backend `LiveCaptionsGate` selects for the current transcription
    /// language: English → Parakeet EOU, a language Nemotron was trained on → Nemotron
    /// streaming, any other language → the standard re-transcribe engine; auto-detect too, unless the engine detects English first.
    static func captionBackendFootnote(
        strategy: LiveCaptionsGate.Strategy,
        languageIsSet: Bool,
        detectsLanguage: Bool,
    ) -> String {
        switch strategy {
        case .englishStreaming:
            "Caption backend follows your transcription language. English uses the "
                + "low-latency Parakeet streaming model."

        case .nemotronStreaming:
            "Caption backend follows your transcription language. It uses the low-latency "
                + "Nemotron multilingual streaming model (~0.6-0.7 GB, downloads on first use)."

        // Only an engine without the re-transcribe hook (Cohere) gets here, with
        // auto-detect or a language that has no streaming caption model.
        case .none:
            "Caption backend follows your transcription language. Cohere Transcribe has no live caption "
                + "path of its own, so with auto-detect or this language there are no live captions. "
                + "English and the languages of the Nemotron streaming model still get captions."

        case .reTranscribe:
            if languageIsSet {
                "Caption backend follows your transcription language. This language has no "
                    + "low-latency streaming model, so captions use the standard re-transcribe engine."
            } else if detectsLanguage {
                "Caption backend follows your transcription language. Auto-detect listens to the first few seconds of speech: "
                    + "English then streams through the low-latency Parakeet model; other languages use the standard re-transcribe engine."
            } else {
                "Caption backend follows your transcription language. Auto-detect uses the "
                    + "standard re-transcribe engine; set a specific language for low-latency streaming captions."
            }
        }
    }

    private var activeEngine: any TranscribingEngine {
        switch settings.transcriptionEngine {
        case .parakeet: parakeetEngine
        case .whisperKit: whisperKitEngine
        case .cohere: cohereEngine
        }
    }
}
