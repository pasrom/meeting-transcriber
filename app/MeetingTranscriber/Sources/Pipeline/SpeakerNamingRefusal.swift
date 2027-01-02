import Foundation

/// Why the naming session did not take an answer from the naming dialog. The
/// dialog shows `message` and stays usable, instead of treating the answer as
/// given and going dead until it is reopened.
package enum SpeakerNamingRefusal: Error, Equatable {
    /// The job is no longer waiting for names: a re-run or confirm for it is
    /// already under way, or it was cancelled or finished.
    case notAwaitingNaming
    /// A re-run needs the meeting's saved 16 kHz audio, and none of the folders
    /// the job wrote to holds it any more.
    case rerunAudioMissing
    /// A re-run needs a diarizer, and none is available right now.
    case rerunDiarizerUnavailable
    /// A re-run ran and failed; the dialog shows the naming it had before.
    case rerunFailed
    /// A re-run ran and found no voices it could name; the dialog shows the
    /// naming it had before.
    case rerunFoundNoVoices
    /// The transcript file is gone or cannot be read.
    case leaveOutTranscriptMissing
    /// The transcript file is not what the app wrote, so rebuilding it would
    /// throw somebody's changes away.
    case leaveOutTranscriptChanged
    /// Without the marked voices nothing that was said would remain.
    case leaveOutNothingLeft
    /// The marks belong to labels from before the transcript was made anew.
    case leaveOutOtherTranscript

    package var message: String {
        switch self {
        case .notAwaitingNaming:
            "This meeting is no longer waiting for speaker names."

        case .rerunAudioMissing:
            "Re-run is not possible: the saved audio for this meeting was not found."

        case .rerunDiarizerUnavailable:
            "Re-run is not possible: speaker diarization is not available right now."

        case .rerunFailed:
            "Re-run failed, so the speakers from before are shown."

        case .rerunFoundNoVoices:
            "Re-run found no voices to name, so the speakers from before are shown."

        case .leaveOutTranscriptMissing:
            "A voice cannot be left out: the saved transcript was not found or cannot be read."

        case .leaveOutTranscriptChanged:
            "A voice cannot be left out: the saved transcript was changed after the app wrote it, and your changes would be lost."

        case .leaveOutNothingLeft:
            "Nothing that was said would remain. Keep at least one voice."

        case .leaveOutOtherTranscript:
            "The voices you marked are still in the transcript: its speakers have changed since. Mark the voices again, then confirm."
        }
    }
}
