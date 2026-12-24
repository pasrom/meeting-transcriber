import Audio
import AudioTapLib
import Core
import Foundation
import Pipeline

/// Capture seams for `StandaloneCaptionsController` so `AppState` tests can
/// substitute fake sessions and running apps without touching Core Audio.
struct StandaloneCaptureHooks {
    var makeSession: CaptureSessionFactory = { try LiveCaptureSession.make($0) }
    var resolveAppPIDs: @MainActor (String) -> ChromiumHelperFilter.Selection = { bundleID in
        StandaloneCaptionsController.runningAppSelection(bundleID: bundleID)
    }

    var ensureMicAccess: @MainActor () async -> Bool = Permissions.ensureMicrophoneAccess
    static let production = Self()
}

/// What the live captions read off the recording and standalone captions.
extension AppState {
    /// True when the caption-bar overlay should be visible: captions are
    /// available per the shared gate (a captioned recording or standalone captions,
    /// and a backend for the engine and language) AND that audio runs AND the
    /// overlay toggle is on, unless the user stopped this recording's captions.
    /// A hidden bar can also pause the captions (`LiveTranscriptionCoordinator.applyPause`).
    var shouldShowLiveCaptions: Bool {
        !liveTranscription.recordingCaptionsStopped
            && LiveCaptionsGate.overlayVisible(
                // Capturing or captioning the recording, not just on: standalone captions
                // waiting for a recording that started uncaptioned have nothing to show.
                liveEnabled: settings.liveTranscriptionEnabled || standaloneCaptions.isCapturing
                    || standaloneCaptions.recordingIsCaptioned,
                engineLanguage: settings.activeEngineLanguageOrNil,
                engineSupportsLive: settings.transcriptionEngine.supportsLiveTranscription,
                isRecording: watching.isRecording || standaloneCaptions.isCapturing,
                overlayEnabled: settings.liveCaptionsOverlayEnabled,
            )
    }

    /// Whether audio feeds the captions now, which defers a caption re-warm.
    var capturesForCaptions: Bool {
        watching.isRecording || standaloneCaptions.holdsCaptions
    }

    /// Whether the engine must stay loaded: a recording or its caption tail. Not
    /// standalone captions, which queue no job: captions that transcribe with the
    /// engine keep it through `captionsUseEngine`, others leave it free to unload.
    var keepsEngineForCaptions: Bool {
        watching.isRecording || watching.captionFlushesInFlight > 0
    }

    /// The menu's live captions item, hoisted out of the menu body.
    var standaloneCaptionsMenuItem: StandaloneCaptionsMenuItem {
        StandaloneCaptionsMenuItem(
            standaloneCaptions,
            available: settings.liveCaptionsRoutable,
            hasSourceApp: settings.standaloneCaptionsAppBundleIDOrNil != nil,
            recordingCaptionsRunning: liveTranscription.recordingCaptionsRunning,
            recordingCaptionsStopped: liveTranscription.recordingCaptionsStopped,
        )
    }

    /// Whether the menu says the hidden bar paused the captions; not after the user stopped them.
    var showsCaptionsPausedLine: Bool {
        liveTranscription.captionsPaused && !liveTranscription.recordingCaptionsStopped
    }

    /// The menu item and Cmd-L: a captioned recording's captions first, else standalone captions.
    func toggleLiveCaptions() {
        if liveTranscription.recordingCaptionsStopped {
            liveTranscription.setRecordingCaptionsStopped(false)
        } else if liveTranscription.recordingCaptionsRunning {
            // Standalone captions stay on: they caption the next recording too.
            liveTranscription.setRecordingCaptionsStopped(true)
        } else {
            standaloneCaptions.setEnabled(!standaloneCaptions.isEnabled)
        }
    }

    /// Kept out of `init` for its type-check budget. `captionModelDownloaded` says
    /// whether the Nemotron model is on disk; a test supplies it.
    static func makeStandaloneCaptions(
        settings: AppSettings, coordinator: LiveTranscriptionCoordinator, watching: WatchingController,
        notifier: any AppNotifying = SilentNotifier(),
        capture: StandaloneCaptureHooks = .production,
        captionModelDownloaded: @escaping () -> Bool = { CaptionsSettingsView.nemotronModelDownloaded },
    ) -> StandaloneCaptionsController {
        StandaloneCaptionsController(
            settings: settings,
            coordinator: coordinator,
            isRecording: { [weak watching] in watching?.isRecording == true },
            captionsAvailable: { [settings] in settings.liveCaptionsRoutable },
            needsModelDownload: { [settings] in
                CaptionsSettingsView.needsCaptionModelConsent(for: settings, modelDownloaded: captionModelDownloaded())
            },
            makeCaptureSession: capture.makeSession,
            resolveAppPIDs: capture.resolveAppPIDs,
            ensureMicAccess: capture.ensureMicAccess,
            notifier: notifier,
        )
    }
}
