import Core
import Foundation
import os.log
import SpeechProcessing

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "SpeakerNamingSession")

/// A confirm that leaves voices out of the transcript and the notes. It is
/// final, and one operation that can be repeated finishes it: the same after
/// the confirm, after a restart and on Retry. Nothing is changed before the
/// answer is on disk, and nothing learned, deleted or made into notes before
/// the saved job says that the voices are out.
extension SpeakerNamingSession {
    /// Take `answer`, or say why not with nothing changed. Checked here and not
    /// only in the dialog, whose Return key does not go through its buttons.
    func confirm(_ answer: LeaveOutAnswer, jobID: UUID, data: SpeakerNamingData) -> SpeakerNamingRefusal? {
        guard let delegate, let job = delegate.job(withID: jobID) else { return .notAwaitingNaming }
        do {
            _ = try transcript(of: job, without: answer, data: data)
        } catch {
            return error
        }
        delegate.setLeaveOutAnswer(id: jobID, answer)
        finishLeavingOut(jobID: jobID)
        return nil
    }

    /// Finish the answer of the job, from wherever it stopped.
    func finishLeavingOut(jobID: UUID) {
        guard let delegate else { return }
        // Saves the answer with it, and takes the job out of the dialog.
        delegate.updateJobState(id: jobID, to: .generatingProtocol)
        startLateWork(jobID: jobID) { await self.leaveVoicesOut(jobID: jobID, delegate: delegate) }
    }

    private func leaveVoicesOut(jobID: UUID, delegate: any SpeakerNamingSessionDelegate) async {
        guard let job = delegate.job(withID: jobID), let answer = job.leaveOutAnswer else { return }
        let data: SpeakerNamingData
        let names: [String: String]
        let rewritten: RewrittenTranscript
        do throws(LeaveOutFailure) {
            // A save that is only slow can still land, so this is no refusal:
            // the answer stays, whichever of the two happens.
            let isSaved = await delegate.jobsAreOnDisk()
            guard delegate.isStillQueued(jobID) else { return }
            guard isSaved else { throw .answerNotSaved }
            guard let stored = speakerNamingDataByJob[jobID] else { throw .namingDataUnreadable }
            data = stored
            names = answer.allNames(suggested: data.mapping)
            rewritten = try write(job, without: answer, data: data)
            delegate.recordVoicesLeftOut(id: jobID, speakerNames: Array(names.values))
            let isRecorded = await delegate.jobsAreOnDisk()
            guard delegate.isStillQueued(jobID) else { return }
            guard isRecorded else { throw .notRecorded }
        } catch {
            logger.error("[\(job.shortID, privacy: .public)] leave_out_failed reason=\(String(describing: error), privacy: .public)")
            delegate.setLeaveOutAnswer(id: jobID, answer)
            delegate.updateJobState(id: jobID, to: .error, error: error.rawValue)
            return
        }

        // Only now, so that no repetition counts a voice twice. Only the dialog
        // can give such an answer.
        recordRecognition(
            jobID: jobID, title: data.meetingTitle, userMapping: answer.names, fallback: data.mapping,
            source: .dialog, leftOut: answer.voices,
        )
        teachVoices(of: job, as: names, from: data)
        // The files hold the words of the voices, and nothing needs them now.
        removeNamingData(jobID: jobID, slug: job.namingSlug)
        do {
            try await delegate.generateProtocol(
                jobID: jobID, transcript: rewritten.text, title: job.meetingTitle,
                protocolsDir: rewritten.url.deletingLastPathComponent(), speakerNames: Array(names.values),
            )
        } catch {
            // Cancelled with its job.
            return
        }
        delegate.updateJobState(id: jobID, to: .done)
    }

    private struct RewrittenTranscript {
        let url: URL
        let text: String
        /// The file is without the voices already.
        let isWritten: Bool
    }

    /// The transcript of `job` without the voices of `answer`. Rendered from
    /// its segments, and only when they render to exactly what the file holds:
    /// then no line is lost that they do not know of. Compared as bytes, since
    /// two strings are also equal when they only look the same.
    private func transcript(
        of job: PipelineJob, without answer: LeaveOutAnswer, data: SpeakerNamingData,
    ) throws(SpeakerNamingRefusal) -> RewrittenTranscript {
        guard let source = data.transcript, source.id == answer.transcriptID else { throw .leaveOutOtherTranscript }
        let remaining = source.segments.leavingOut(answer.voices, naming: answer.names)
        guard remaining.holdsSpokenText else { throw .leaveOutNothingLeft }
        guard let url = job.transcriptPath, let saved = try? Data(contentsOf: url) else {
            throw .leaveOutTranscriptMissing
        }
        func render(_ segments: [TimestampedSegment]) -> String {
            LabeledTranscript(
                segments: segments, note: job.trackViability?.transcriptNote, micMuted: job.micMuteSpansOnTranscript,
            ).text
        }
        let text = render(remaining)
        let isWritten = saved == Data(text.utf8)
        guard isWritten || saved == Data(render(source.segments).utf8) else { throw .leaveOutTranscriptChanged }
        return RewrittenTranscript(url: url, text: text, isWritten: isWritten)
    }

    private func write(
        _ job: PipelineJob, without answer: LeaveOutAnswer, data: SpeakerNamingData,
    ) throws(LeaveOutFailure) -> RewrittenTranscript {
        let rewritten: RewrittenTranscript
        do {
            rewritten = try transcript(of: job, without: answer, data: data)
        } catch {
            switch error {
            case .leaveOutTranscriptChanged: throw .transcriptChanged

            case .leaveOutTranscriptMissing: throw .transcriptUnreadable

            // Checked at the confirm: the naming data is not the one from then.
            default: throw .namingDataUnreadable
            }
        }
        guard !rewritten.isWritten else { return rewritten }
        do {
            // Written like the original save in saveTranscript.
            try FileManager.default.writeForOwnerOnly(rewritten.text, to: rewritten.url)
        } catch {
            throw .transcriptNotWritten
        }
        return rewritten
    }
}
