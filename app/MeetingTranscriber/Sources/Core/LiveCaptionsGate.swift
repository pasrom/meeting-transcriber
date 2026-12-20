/// Pure decision logic for whether live captions run, and which per-channel
/// streaming backend they use. Shared single source of truth between
/// `AppState.shouldShowLiveCaptions` (overlay-window visibility),
/// `LiveTranscriptionCoordinator` (whether to build + arm the controller), and
/// `LiveTranscriptionController` (which pipeline each channel gets) so all three
/// agree. Pure + value-typed → unit-testable as a truth table without
/// constructing the actors.
///
/// **Master toggle (`liveEnabled`) still gates the pipeline** — off means no
/// captions, regardless of the other inputs. `overlayEnabled` only gates
/// `overlayVisible` and `captionsPaused` here, never the backend strategy.
///
/// **The backend follows the active engine's EXPLICITLY configured language**
/// (not auto-detect): trained non-English languages → Nemotron, English → Parakeet
/// EOU streaming. Both streaming sessions drive their FluidAudio models directly
/// and never touch the active `TranscribingEngine`, so they are available even
/// for engines without the re-transcribe hook. Auto-detect (nil language) and
/// languages outside `LiveCaptionLanguages` use the engine-driven `.reTranscribe`
/// fallback when supported, otherwise captions are off.
package enum LiveCaptionsGate {
    /// Which per-channel pipeline strategy to build, or none.
    package enum Strategy: Equatable {
        /// Low-latency streaming session via Nemotron multilingual (an explicitly
        /// configured, trained non-English language). FluidAudio auto-selects the Latin or
        /// full multilingual model variant from the language. Engine-independent.
        case nemotronStreaming
        /// Low-latency English streaming session (Parakeet EOU). Engine-independent.
        case englishStreaming
        /// VAD + re-transcribe via the active engine.
        case reTranscribe
        /// Captions are off — build nothing.
        case none // swiftlint:disable:this discouraged_none_name
    }

    /// Resolve the active strategy from the gate inputs.
    ///
    /// English routes to the English-optimized EOU path; table-covered non-English
    /// languages route to Nemotron multilingual. Auto-detect (nil) and unsupported
    /// explicit languages fall back to engine-driven re-transcription when available.
    ///
    /// - Parameters:
    ///   - liveEnabled: master live-captions toggle.
    ///   - engineLanguage: the active engine's explicitly configured language
    ///     (ISO 639-1, e.g. `de`/`en`), or `nil` for auto-detect.
    ///   - engineSupportsLive: whether the active engine implements the
    ///     in-memory `transcribeSamples` re-transcribe hook.
    package static func strategy(
        liveEnabled: Bool,
        engineLanguage: String?,
        engineSupportsLive: Bool,
    ) -> Strategy {
        guard liveEnabled else { return .none }
        guard let engineLanguage else { return engineSupportsLive ? .reTranscribe : .none }
        guard let tag = LiveCaptionLanguages.canonicalTag(for: engineLanguage) else { return engineSupportsLive ? .reTranscribe : .none }
        return tag.hasPrefix("en-") ? .englishStreaming : .nemotronStreaming
    }

    /// Whether live captions are available at all (any non-`none` strategy).
    /// Drives the coordinator's eligibility gate. Overlay-window visibility is
    /// `overlayVisible`, which ANDs this with recording + the overlay toggle.
    package static func captionsAvailable(
        liveEnabled: Bool,
        engineLanguage: String?,
        engineSupportsLive: Bool,
    ) -> Bool {
        strategy(
            liveEnabled: liveEnabled,
            engineLanguage: engineLanguage,
            engineSupportsLive: engineSupportsLive,
        ) != .none
    }

    /// Whether the click-through caption bar should be on screen. Calls
    /// `captionsAvailable` (pipeline gate unchanged), then ANDs recording and
    /// the overlay toggle; `overlayEnabled` never changes the backend `strategy`.
    package static func overlayVisible(
        liveEnabled: Bool,
        engineLanguage: String?,
        engineSupportsLive: Bool,
        isRecording: Bool,
        overlayEnabled: Bool,
    ) -> Bool {
        captionsAvailable(
            liveEnabled: liveEnabled,
            engineLanguage: engineLanguage,
            engineSupportsLive: engineSupportsLive,
        ) && isRecording && overlayEnabled
    }

    /// Whether a recording's captions pause: they run only while something shows
    /// them, the caption bar or the recording's live transcript file.
    package static func captionsPaused(overlayEnabled: Bool, transcriptFileOpen: Bool) -> Bool {
        !overlayEnabled && !transcriptFileOpen
    }
}
