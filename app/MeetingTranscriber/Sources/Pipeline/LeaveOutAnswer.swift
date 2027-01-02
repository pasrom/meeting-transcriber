import Foundation

/// A confirm that leaves voices out of the transcript and the notes. Kept on
/// the job from the confirm until the saved job says that the transcript is
/// without them (`PipelineJob.voicesLeftOut`). It is final: until then the job
/// is either at work on it or in `.error`, where Retry goes on with it.
package struct LeaveOutAnswer: Codable, Equatable {
    /// Diarization labels, never shown names: names collide.
    package let voices: Set<String>
    /// Label to confirmed name, for the voices that stay.
    package let names: [String: String]
    /// The transcript the labels belong to (`TranscriptSource.id`).
    package let transcriptID: UUID

    /// Nil when `voices` has none of `data`'s, or `data` has no segments to
    /// leave them out of. A voice that is left out loses its name here, once
    /// for everything that is made from the answer.
    package init?(leavingOut voices: Set<String>, names: [String: String], of data: PipelineQueue.SpeakerNamingData) {
        let known = voices.intersection(data.mapping.keys)
        guard !known.isEmpty, let transcript = data.transcript else { return nil }
        self.voices = known
        self.names = names.filter { !known.contains($0.key) }
        transcriptID = transcript.id
    }

    /// The name of every voice that stays: the confirmed one, else the one in `suggested`.
    func allNames(suggested: [String: String]) -> [String: String] {
        suggested.filter { !voices.contains($0.key) }.merging(names.filter { !$0.value.isEmpty }) { _, confirmed in confirmed }
    }
}

/// Why an answer is not finished, as the error of its job: what is true of the
/// transcript at that moment, and what the user can do. "May" where the app
/// cannot tell, because it ended or failed after the transcript was written.
enum LeaveOutFailure: String, Error {
    case answerNotSaved = """
    The voices you left out may still be in the transcript: your answer could not be saved. Check the disk, then retry.
    """
    case namingDataUnreadable = """
    The voices you left out may still be in the transcript: the speaker data of this meeting cannot be read. \
    Check that the drive with its output folder is connected, then retry. If the data is gone, import the recording again.
    """
    case transcriptUnreadable = """
    The voices you left out may still be in the transcript: it was not found or cannot be read. \
    Check that the drive with its output folder is connected, then retry. If the file is gone, import the recording again.
    """
    case transcriptChanged = """
    The voices you left out may still be in the transcript: it was changed after the app wrote it, \
    and your changes would be lost. To start over, import the recording again.
    """
    case transcriptNotWritten = """
    The voices you left out are still in the transcript: it could not be saved without them. Check the disk, then retry.
    """
    case notRecorded = """
    The voices you left out are out of the transcript, but the meeting could not be saved, so no notes were made. \
    Check the disk, then retry.
    """
    case finishedTranscriptUnreadable = """
    The voices you left out are out of the transcript, but it was not found or cannot be read, so no notes were made. \
    Check that the drive with its output folder is connected, then retry. If the file is gone, import the recording again.
    """
}

package extension PipelineJob {
    /// The transcript as others may read it: none while it may still have
    /// voices the user left out.
    var publishedTranscriptPath: URL? {
        leaveOutAnswer == nil ? transcriptPath : nil
    }

    /// The user left voices out of this meeting, so nothing runs it again from
    /// its audio: that would bring them back.
    internal var hasVoicesLeftOut: Bool {
        leaveOutAnswer != nil || voicesLeftOut == true
    }
}
