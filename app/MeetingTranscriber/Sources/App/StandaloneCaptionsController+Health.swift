import AppKit
import Audio
import AudioTapLib
import Core
import Foundation
import Observation
import os

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "StandaloneCaptions")

/// Reader observation, capture health monitoring, and process/app lookups for
/// `StandaloneCaptionsController`, kept in a sibling file so the main class
/// stays under the 400-line type-body lint limit.
@MainActor
extension StandaloneCaptionsController {
    /// Turns the toggle off when the engine and language stop having captions,
    /// and drops the reason once they have captions again, leaving the toggle off.
    func observeAvailability() {
        withObservationTracking {
            _ = captionsAvailable()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.captionsAvailable() {
                    self.clearFailure(ifAny: [Self.unavailableMessage, Self.turnedOffMessage])
                } else if self.isEnabled {
                    self.fail(Self.turnedOffMessage, remedy: .change)
                    self.reconcile()
                }
                self.observeAvailability()
            }
        }
    }

    /// The caption bar or a caption file.
    var hasReader: Bool {
        settings.liveCaptionsOverlayEnabled || settings.liveTranscriptFileEnabled
    }

    /// Stops the capture when the bar is hidden with no caption file, and starts
    /// it again when either comes back.
    func observeReaders() {
        withObservationTracking {
            _ = hasReader
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.readersChanged()
                self?.observeReaders()
            }
        }
    }

    /// A caption file turned on mid-capture opens only at a start, so hiding the
    /// bar then restarts the capture to open it; with no reader left, the
    /// restart only stops.
    func readersChanged() {
        if !coordinator.hasOpenTranscriptFile {
            restartIfCapturing()
        } else {
            reconcile()
        }
    }

    /// Watches the active session's give-up and raw-array flags while capturing.
    func startHealthMonitor(for session: any AudioCapturing, includeMic: Bool) {
        healthTask?.cancel()
        evaluateSessionHealth(session, includeMic: includeMic)
        guard isCapturing, self.session === session else { return }
        let interval = healthCheckInterval
        healthTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.isCapturing, self.session === session {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, self.isCapturing, self.session === session else { break }
                self.evaluateSessionHealth(session, includeMic: includeMic)
            }
        }
    }

    nonisolated static func appStartFailedMessage(_ failure: AppStartFailure) -> String {
        "Live captions stopped. " + ChannelHealthController.appStartFailedMessage(failure)
    }

    /// Reads terminal app/mic give-up and raw-array flags from `session`.
    func evaluateSessionHealth(_ session: any AudioCapturing, includeMic: Bool) {
        if session.appCaptureGaveUp {
            if let failure = session.appCaptureStartFailure {
                // The capture layer has logged the error, in the form a log may carry.
                fail(Self.appStartFailedMessage(failure), remedy: .retry, logged: "app audio could not be started")
            } else {
                fail(Self.appGaveUpMessage, remedy: .retry)
            }
            reconcile()
            return
        }
        guard includeMic else {
            if micHealthHint != nil {
                micHealthHint = nil
                updateSilenceHint()
            }
            return
        }
        var nextMicHint: String?
        if session.micCaptureGaveUp {
            nextMicHint = session.micCaptureStartTimedOut ? Self.micStartTimedOutMessage : Self.micGaveUpMessage
            if !micGaveUpNoticed {
                micGaveUpNoticed = true
                logger.warning("Standalone live captions microphone gave up (timedOut=\(session.micCaptureStartTimedOut, privacy: .public))")
            }
        } else if session.micOnRawArray {
            nextMicHint = Self.micRawArrayMessage
        }
        if session.micEnteredRawArrayState, !micRawArrayNoticed {
            micRawArrayNoticed = true
            notifier.notify(
                title: ChannelHealthController.micRawArrayAlert.title,
                body: ChannelHealthController.micRawArrayAlert.body,
                urgency: .standard,
            )
        }
        if micHealthHint != nextMicHint {
            micHealthHint = nextMicHint
            updateSilenceHint()
        }
    }

    /// The tap PID selection (kept PIDs plus dropped Chromium helpers for
    /// silent-track diagnostics) of the running app with `bundleID`.
    static func runningAppSelection(bundleID: String) -> ChromiumHelperFilter.Selection {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            return .init(kept: [])
        }
        return DualSourceRecorder.resolveTapPIDs(rootPID: app.processIdentifier)
    }

    /// The display name of the app with `bundleID`, or the bundle ID when none is found.
    static func appName(bundleID: String) -> String {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first, let name = app.localizedName {
            return name
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
