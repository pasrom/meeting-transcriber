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

    /// Whether every folder the saved jobs depend on exists.
    private func foldersExist(for saved: [PipelineJob]) -> Bool {
        saved.flatMap(\.foldersNeededByRestore).allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }
}
