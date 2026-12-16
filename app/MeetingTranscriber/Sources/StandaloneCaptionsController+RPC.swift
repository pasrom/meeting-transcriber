import Foundation

/// `/v1/captions` and `/state` status + action handling for
/// `StandaloneCaptionsController`, separated for `type_body_length`.
@MainActor
extension StandaloneCaptionsController {
    /// `POST /v1/captions`: applies `action` and says what it achieved once settled.
    func apply(_ action: CaptionsAction) async -> CaptionsControlOutcome {
        let wanted = action == .toggle ? !isEnabled : action == .start
        let changes = wanted != isEnabled
        if changes { setEnabled(wanted) }
        // Also when already as asked: an earlier start or stop may still be applying.
        await settled()
        if isEnabled == wanted { return changes ? .changed : .unchanged }
        // A quit stopping a start still applying is the quit's refusal, not a conflict.
        if isQuitting {
            failure = Self.quittingMessage
            return .refused
        }
        // A later start or stop reversed this one before it applied.
        guard failure != nil else { return .superseded }
        let couldNotStart = failure == Self.notReadyMessage || failure?.hasPrefix(Self.startFailedPrefix) == true
        return couldNotStart ? .failed : .refused
    }

    /// The status `/v1/captions` and `/state` report.
    /// The source and microphone are the running capture's, so a change still
    /// restarting it does not show before it applies.
    var status: CaptionsStatusDTO {
        let opened: (bundleID: String?, mic: Bool) = activeCaptureInputs.map { inputs in
            (inputs.bundleID, inputs.includeMic)
        } ?? (settings.standaloneCaptionsAppBundleIDOrNil, includesMic)
        return CaptionsStatusDTO(
            on: isEnabled, capturing: isCapturing, waitingForRecording: isWaitingForRecording, paused: isPaused,
            source: opened.bundleID, includeMic: opened.mic,
            failure: failure, silenceHint: silenceHint,
        )
    }
}
