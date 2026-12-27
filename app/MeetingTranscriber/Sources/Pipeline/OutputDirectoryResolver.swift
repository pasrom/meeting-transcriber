import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "OutputDirectoryResolver")

/// The folder a recording's output goes to, decided where that decision is
/// actually made: when a pipeline queue is built and before it starts a job
/// (`PipelineController.reachOutputFolder`), and when a record-only recording is
/// written (`WatchingController`'s destination closure, once per recording).
/// Nowhere else: a view body and the watch loop's poll read the pure
/// `AppSettings.effectiveOutputDir` and must keep doing so, because a read that
/// notifies would fire on every render or tick.
///
/// Those moments first `locate()` the folder, off the main actor and with its
/// volume mounted when macOS can, and pass the answer to `resolve(_:)`, which
/// tells the user when it is still away.
///
/// Why it exists: when the chosen folder's bookmark stops resolving (an
/// unplugged drive, an unmounted share, a deleted folder), `effectiveOutputDir`
/// quietly yields the default and recordings land in
/// `~/Downloads/MeetingTranscriber` with nothing saying so. The fallback is
/// right, a recording must never be blocked or lost over a missing folder, so
/// this keeps it and adds the telling.
///
/// Once per episode, not once per decision: the first fallback for a given
/// bookmark notifies, later ones stay quiet until the folder resolves again or
/// the user picks a different one. Same shape as `PermissionsController.handle`,
/// which re-notifies only on a changed problem set; `NotificationManager` has
/// no keyed dedup of its own. Owned by `PipelineController` and shared with
/// `WatchingController` so both seams share one memory.
///
/// Outside `AppSettings` because a settings model must not own notifications;
/// the notifier is injected the way `WatchLoop` takes it for record-only write
/// failures.
@MainActor
package final class OutputDirectoryResolver {
    static let unavailableTitle = "Output folder unavailable"
    /// How long output waits for a volume that does not answer before it takes
    /// the default folder. Chosen, not measured. The look itself goes on, and
    /// is not waited for a second time.
    package static let mountPatience: Duration = .seconds(15)

    private let settings: AppSettings
    private let notifier: any AppNotifying
    /// The bookmark the last notification was about; nil once the folder
    /// resolved again, so the next unavailability is news again.
    private var reportedUnavailableBookmark: Data?
    /// Finds the folder a bookmark is for without mounting anything, and mounts
    /// its volume. Both can block for as long as a server takes, so both run on
    /// a thread of their own.
    private let find: @Sendable (Data) -> URL?
    private let mount: @Sendable (Data) -> Void
    private let patience: Duration

    private struct Question: Hashable {
        let bookmark: Data
        let mounts: Bool
    }

    private struct Answer {
        /// Nil when the folder is away.
        let folder: URL?
    }

    private struct Look {
        let task: Task<URL?, Never>
        var wasGivenUp = false
    }

    /// The looks under way, one per question: a server that does not answer
    /// holds a thread, and a second look would only hold another.
    private var looks: [Question: Look] = [:]

    package init(
        settings: AppSettings, notifier: any AppNotifying,
        patience: Duration = OutputDirectoryResolver.mountPatience,
        mount: @escaping @Sendable (Data) -> Void = { AppSettings.mountVolume(ofOutputFolder: $0) },
        find: @escaping @Sendable (Data) -> URL? = { AppSettings.outputFolder(of: $0)?.url },
    ) {
        self.settings = settings
        self.notifier = notifier
        self.patience = patience
        self.find = find
        self.mount = mount
    }

    /// Where output goes now, with the volume of a folder that is away mounted
    /// if that works. Reports nothing. A folder that gives no answer within
    /// `patience` counts as away. `mounting: false` only looks.
    package func locate(mounting: Bool = true) async -> OutputDirectoryResolution {
        while let bookmark = settings.customOutputDirBookmark {
            let found = await folder(of: bookmark, mounting: mounting)
            // Another folder can have been chosen meanwhile.
            guard bookmark == settings.customOutputDirBookmark else { continue }
            return settings.outputDirectoryResolution(of: bookmark, found: found)
        }
        return .defaultLocation(settings.defaultOutputDir)
    }

    /// The folder a bookmark is for, nil when it is away or gives no answer.
    package func folder(of bookmark: Data, mounting: Bool = true) async -> URL? {
        guard let look = await answer(to: Question(bookmark: bookmark, mounts: false)) else { return nil }
        if let found = look.folder { return found }
        guard mounting else { return nil }
        return await answer(to: Question(bookmark: bookmark, mounts: true))?.folder
    }

    /// The answer, or nil when there is none in time.
    private func answer(to question: Question) async -> Answer? {
        if looks[question]?.wasGivenUp == true { return nil }
        let look = looks[question]?.task ?? start(question)
        let (answers, continuation) = AsyncStream.makeStream(of: Answer.self)
        Task {
            await continuation.yield(Answer(folder: look.value))
            continuation.finish()
        }
        let limit = Task { [patience] in
            guard await (try? Task.sleep(for: patience)) != nil else { return }
            continuation.finish()
        }
        defer { limit.cancel() }
        for await answer in answers {
            return answer
        }
        // A cancelled job ends the wait too, which says nothing about the server.
        if !Task.isCancelled { looks[question]?.wasGivenUp = true }
        return nil
    }

    private func start(_ question: Question) -> Task<URL?, Never> {
        let task = Task { [weak self, find, mount] in
            // Not on a thread of the cooperative pool, which has few.
            let found = await withCheckedContinuation { (done: CheckedContinuation<URL?, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    if question.mounts { mount(question.bookmark) }
                    done.resume(returning: find(question.bookmark))
                }
            }
            self?.looks[question] = nil
            return found
        }
        looks[question] = Look(task: task)
        return task
    }

    /// The directory to write into now. Never nil and never a refusal: a
    /// folder that cannot be reached is reported, and the default is returned.
    package func resolve(_ resolution: OutputDirectoryResolution) -> URL {
        switch resolution {
        case let .defaultLocation(url), let .custom(url):
            reportedUnavailableBookmark = nil
            return url

        case let .fallback(url, configuredPath):
            reportIfNew(configuredPath: configuredPath, fallback: url)
            return url
        }
    }

    /// The directory `resolve(_:)` would return, without reporting anything:
    /// for a caller that writes nothing there, such as a retention pass, and for
    /// a queue being built, whose controller looks for the folder afterwards.
    package var current: URL {
        settings.outputDirectoryResolution.url
    }

    /// Whether `folder` is the default folder only standing in for a chosen one,
    /// which cannot be reached, or can again while a queue is still on the
    /// default one. Nobody asked for the recordings there to be deleted, so
    /// retention and Compress Existing Recordings leave them alone.
    package func isStandIn(_ folder: URL) -> Bool {
        let key = RecordingRetentionPolicy.pathKey(folder)
        guard settings.customOutputDirBookmark != nil,
              RecordingRetentionPolicy.pathKey(settings.defaultOutputDir) == key else { return false }
        return switch settings.outputDirectoryResolution {
        case .fallback: true
        case let .custom(chosen): RecordingRetentionPolicy.pathKey(chosen) != key
        case .defaultLocation: false
        }
    }

    private func reportIfNew(configuredPath: String?, fallback: URL) {
        let bookmark = settings.customOutputDirBookmark
        guard bookmark != reportedUnavailableBookmark else { return }
        reportedUnavailableBookmark = bookmark

        let home = FileManager.default.homeDirectoryForCurrentUser
        let chosen = configuredPath.map { path in
            OutputSettingsLogic.displayPath(for: URL(fileURLWithPath: path), home: home)
        } ?? "The chosen output folder"
        let standIn = OutputSettingsLogic.displayPath(for: fallback, home: home)
        // Paths are the user's own folders, shown in Settings anyway; the log
        // line stays path-free because os_log lines can leave the machine.
        logger.error("Chosen output folder cannot be reached; output goes to the default folder instead")
        notifier.notify(
            title: Self.unavailableTitle,
            body: "\(chosen) cannot be reached right now. Recordings and meeting notes are going to \(standIn) instead. "
                + "Reconnect it, or choose another folder in Settings.",
        )
    }
}
