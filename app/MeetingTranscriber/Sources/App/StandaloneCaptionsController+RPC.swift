import Core
import Foundation
import Pipeline

/// `/v1/captions` and `/state` status + action handling for
/// `StandaloneCaptionsController`, separated for `type_body_length`.
@MainActor
extension StandaloneCaptionsController {
    /// Why captions are off, and what gets them going again.
    struct Failure: Equatable {
        /// `/v1/captions` answers 412 for `change`, 503 for `retry`.
        enum Remedy {
            /// A setting, permission or app has to change first.
            case change
            /// Nothing has to change; the next start may work.
            case retry
        }

        let message: String
        let remedy: Remedy
    }

    /// The text of `lastFailure`, as the menu, Settings and the status show it.
    var failure: String? {
        lastFailure?.message
    }

    /// `POST /v1/captions`: applies `action` and says what it achieved once settled,
    /// or `.failed` when a start takes longer than `applyTimeout`.
    func apply(_ action: CaptionsAction) async -> CaptionsControlOutcome {
        let wanted = action == .toggle ? !isEnabled : action == .start
        let changes = wanted != isEnabled
        if changes { setEnabled(wanted) }
        // Also when already as asked: an earlier start or stop may still be applying.
        let applied = await settled(within: applyTimeout)
        // A stop with nothing capturing is done all the same: a start still waiting
        // rechecks `wantsCapture` and opens nothing, a flush has its devices closed.
        guard applied || !wanted && !isEnabled && !isCapturing else { return .failed }
        if isEnabled == wanted { return changes ? .changed : .unchanged }
        // A quit stopping a start still applying is the quit's refusal, not a conflict.
        if isQuitting {
            lastFailure = Failure(message: Self.quittingMessage, remedy: .change)
            return .refused
        }
        // A later start or stop reversed this one before it applied.
        switch lastFailure?.remedy {
        case nil: return .superseded
        case .change: return .refused
        case .retry: return .failed
        }
    }

    /// `settled()`, given up after `limit`: false then, or when the caller is cancelled.
    /// An unanswered microphone dialog holds a start, and every later change, for as
    /// long as it is open, and with it the request's connection. Giving up cancels
    /// nothing: the changes still apply once the dialog is answered. No task group,
    /// for the reason `WatchingController.joinStart` gives.
    private func settled(within limit: Duration) async -> Bool {
        let (answers, answer) = AsyncStream<Bool>.makeStream()
        Task {
            await settled()
            answer.yield(true)
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            answer.yield(false)
        }
        defer { timer.cancel() }
        var iterator = answers.makeAsyncIterator()
        return await iterator.next() ?? false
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
