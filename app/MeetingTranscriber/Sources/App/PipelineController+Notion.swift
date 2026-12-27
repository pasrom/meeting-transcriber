import Foundation
import Pipeline

extension PipelineController {
    /// Brings saved jobs back at launch when none of them would start working
    /// by itself: a meeting waiting for speaker names, a failed job, a failed
    /// or interrupted export, meeting notes to retry. The first queue is
    /// otherwise built by a user action, and until then nothing would show
    /// them. With a job among them that would run, they all wait for that
    /// action: building the queue would resume it.
    ///
    /// The restore also finishes what the last quit left open: a wait for names
    /// that is over takes the automatic names and makes the meeting notes, and
    /// a waiting job without its naming data, or a failed one without its
    /// audio, is given up. So it needs the folders those are in. While one is
    /// missing, on a drive not mounted yet say, nothing is restored: the app
    /// calls this again when a volume is mounted, and a user action builds the
    /// queue in any case.
    ///
    /// Does nothing once something else has built the queue.
    func restoreSavedJobsAtLaunch(mounting: Bool = true) {
        // Also with no job to restore. A queue built below asks again, which
        // moves nothing twice.
        moveRecordingsLeftInStaging()
        guard queue.engine == nil,
              let saved = try? PipelineSnapshot.load(from: queueEnvironment.logDir),
              saved.contains(where: { $0.state != .done || $0.isHeldAfterCompletion }),
              saved.allSatisfy({ $0.state.isTerminal || $0.state == .speakerNamingPending }) else { return }
        if case .fallback = settings.outputDirectoryResolution {
            guard mounting else { return }
            Task { [weak self] in
                guard let self, case .custom = await outputDirectory.locate() else { return }
                restoreSavedJobsAtLaunch()
            }
            return
        }
        guard foldersExist(for: saved) else { return }
        // Recovering a crashed recording starts processing it, so that waits
        // for the user action too: see `stagedRecoveryIsDue`.
        rebuild(recoversStagedRecordings: false)
    }

    /// Recordings an earlier move left in the staging folder go to the chosen
    /// output folder, and stay while that cannot be reached: not to the default
    /// one, where nobody would look for them. The user is told, because they
    /// turn up there without anything having been clicked. One whose meeting
    /// has its output falls under the retention period from now on.
    func moveRecordingsLeftInStaging() {
        queue.moveRecordingsLeftInStaging(to: { [settings] in
            switch settings.outputDirectoryResolution {
            case let .defaultLocation(url): LeftoverDestination(root: url, mustExist: false)
            case let .custom(url): LeftoverDestination(root: url, mustExist: true)
            case .fallback: nil
            }
        }, report: { [notifier, recordingRetention] moved in
            for recording in moved.recordings {
                guard let output = recording.output else { continue }
                recordingRetention.registry.registerMovedLate(recording.files, root: moved.root, output: output, at: Date())
            }
            guard moved.completed > 0 else { return }
            notifier.notify(
                title: "Recordings Moved", body: PipelineQueue.leftoversMovedMessage(count: moved.completed, root: moved.root),
            )
        })
    }

    /// Whether every folder the saved jobs depend on exists.
    private func foldersExist(for saved: [PipelineJob]) -> Bool {
        saved.flatMap(\.foldersNeededByRestore).allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }
}
