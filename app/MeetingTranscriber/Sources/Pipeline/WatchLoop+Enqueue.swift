import Audio
import Core

// Where a recording goes once it has stopped: the pipeline queue, or the
// record-only output folder. Split out of `WatchLoop.swift` to keep that file
// under the line cap; nothing here touches the loop's private state.
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoop")

extension WatchLoop {
    /// Stop `recorder` and enqueue what it recorded, with the file work off
    /// the main actor: the mix (`stopOffMain`) and, in record-only mode, the
    /// move into the output folder (`writeRecordOnlyOffMain`). Both take
    /// seconds at the end of a long recording (the mix about 17 s an hour in a
    /// debug build), which on the main actor froze the app and, during a
    /// quit, held the budget timer that is meant to bound it. Ending the
    /// capture session is the part that stays on the main actor.
    func stopAndEnqueue(
        _ recorder: any RecordingProvider,
        title: MeetingTitle,
        appName: String,
        trigger: RecordingSidecar.Trigger,
        participants: [String] = [],
    ) async throws {
        let recording: RecordingResult
        do {
            // Whether the stop returns or throws, and before the enqueue.
            defer { onRecorderStopped?(recorder) }
            recording = try await recorder.stopOffMain()
        }
        let outcome: FinishedRecording.Outcome
        if recordOnly() {
            guard let output = await writeRecordOnlyOffMain(
                title: title, appName: appName, recording: recording, trigger: trigger, participants: participants,
            ) else { return }
            outcome = .recordOnly(output)
        } else {
            guard let job = enqueueRecording(
                title: title, appName: appName, recording: recording, trigger: trigger, participants: participants,
            ) else { return }
            outcome = .queued(jobID: job)
        }
        onRecordingFinished?(FinishedRecording(
            title: title, appName: appName, capture: CaptureWindow(of: recording), outcome: outcome,
        ))
    }

    /// The new job's ID, nil without a queue to put it in.
    private func enqueueRecording(
        title: MeetingTitle,
        appName: String,
        recording: RecordingResult,
        trigger: RecordingSidecar.Trigger,
        participants: [String],
    ) -> UUID? {
        // Kept with the tracks for a later re-import; stage 3 moves it with them.
        RecordingSidecar.writeRecordingSidecar(
            for: recording, title: title, appName: appName, trigger: trigger, participants: participants,
        )
        let job = PipelineJob(
            meetingTitle: title.text,
            appName: appName,
            mixPath: recording.mixPath,
            appPath: recording.appPath,
            micPath: recording.micPath,
            micDelay: recording.micDelay,
            titleOrigin: title.origin,
            micMuteIntervals: recording.micMuteIntervals,
            participants: participants,
            meetingStartTime: recording.recordingStartDate,
            capture: CaptureWindow(of: recording),
        )
        guard let pipelineQueue else { return nil }
        pipelineQueue.enqueue(job)
        logger.info("Enqueued pipeline job for: \(title.text, privacy: .private)")
        return job.id
    }
}

private extension CaptureWindow {
    init(of recording: RecordingResult) {
        self.init(
            startedAt: recording.recordingStartDate, endedAt: recording.recordingStopDate,
            timelineStartedAt: recording.timelineStartDate,
        )
    }
}
