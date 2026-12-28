import Foundation
import os

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "InstanceLock")

/// Keeps a second copy of the app off the data folder of the first. Two copies
/// read the same `pipeline_queue.json`, so the second would run the jobs the
/// first is in the middle of, both would record the same meeting, and the last
/// one to write would win.
///
/// The lock is a `flock` on a file in the data folder. The kernel drops it when
/// the process ends, however it ends, so nothing stale survives a crash and a
/// reused process ID cannot be mistaken for the app. The file itself stays: a
/// copy that deleted it could delete the one another copy has just locked. Its
/// text, the holder's process ID and whether that one is quitting, is only read
/// while the lock is held.
///
/// One file per bundle identifier, as for `LivenessMarker`: the dev and the
/// release build share the data folder and may run side by side. A copy with
/// another home folder has another data folder and so another file.
package final class InstanceLock: Sendable {
    /// Who holds the lock; no `pid` while its text cannot be read.
    struct Holder: Equatable {
        var pid: pid_t?
        var isQuitting = false
    }

    enum Attempt: Equatable {
        case taken
        case held(Holder)
        /// The file cannot be opened or locked at all. An app that does not
        /// start over that would be worse than two copies.
        case unavailable
    }

    /// What a starting copy does.
    enum Decision: Equatable {
        case start
        /// The other copy runs and goes on running: this one ends.
        case yield(to: pid_t)
    }

    struct Limits {
        /// For a holder that has not said it is quitting. Killed or crashed just
        /// now, or not yet told of the quit it was sent, it is gone in a moment.
        var grace: Duration = .seconds(3)
        /// For one that is quitting, or that macOS does not list as a running app
        /// of this bundle, so that there is nothing to point the user at. More than a quit may take: `TerminationFlush` and the API key
        /// save have about 14 s together.
        var quit: Duration = .seconds(20)
        var poll: Duration = .milliseconds(100)
    }

    /// The lock of this process, nil where `AppLauncher.main()` has not run, as in tests.
    @MainActor package internal(set) static var ofThisProcess: InstanceLock?

    private let url: URL
    private let descriptor: Int32
    private let isOwned = OSAllocatedUnfairLock(initialState: false)

    init(at url: URL) {
        self.url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Close on exec: a program the app started shares the open file, and
        // one that outlives the app would hold the lock on.
        descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, mode_t(FileManager.ownerOnlyPermissions))
        if descriptor < 0 { logger.error("instance_lock_open_failed errno=\(errno, privacy: .public)") }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    func attempt() -> Attempt {
        guard descriptor >= 0 else { return .unavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) != 0 else {
            becomeOwner()
            return .taken
        }
        guard errno == EWOULDBLOCK else {
            logger.error("instance_lock_failed errno=\(errno, privacy: .public)")
            return .unavailable
        }
        return .held(readHolder())
    }

    /// Tell a copy that starts now to wait for this one to be gone. A quit is
    /// never taken back, so there is no way to unsay it.
    package func noteQuitting() {
        guard isOwned.withLock(\.self) else { return }
        write("\(getpid()) quitting\n")
    }

    /// Decide whether this copy starts, waiting for a holder that is about to be gone.
    /// `isRunningApp` says whether a process ID is a running app of this bundle.
    func claim(
        limits: Limits = Limits(),
        isRunningApp: (pid_t) -> Bool = LivenessMarker.isRunningInstance,
        now: () -> ContinuousClock.Instant = { .now },
        sleep: (Duration) -> Void = { Thread.sleep(forTimeInterval: $0 / .seconds(1)) },
    ) -> Decision {
        let start = now()
        while true {
            switch attempt() {
            case .taken, .unavailable:
                return .start

            case let .held(holder):
                let waited = now() - start
                if waited >= limits.quit {
                    logger.error("instance_lock_not_released pid=\(holder.pid ?? 0, privacy: .public), starting without it")
                    takeOnceReleased()
                    return .start
                }
                if waited >= limits.grace, !holder.isQuitting, let pid = holder.pid, isRunningApp(pid) {
                    return .yield(to: pid)
                }
            }
            sleep(limits.poll)
        }
    }

    /// Claim the data folder for this process, or point the user at the copy that
    /// has it. False means this one must end, before it has touched anything.
    @MainActor
    package static func claimForThisProcess(at url: URL = AppPaths.instanceLock) -> Bool {
        claimForThisProcess(at: url, limits: Limits(), isRunningApp: LivenessMarker.isRunningInstance, pointTo: pointUser)
    }

    @MainActor
    static func claimForThisProcess(
        at url: URL, limits: Limits, isRunningApp: (pid_t) -> Bool, pointTo: (pid_t) -> Void,
    ) -> Bool {
        let lock = InstanceLock(at: url)
        switch lock.claim(limits: limits, isRunningApp: isRunningApp) {
        case .start:
            ofThisProcess = lock
            return true

        case let .yield(pid):
            logger.notice("another_instance_running pid=\(pid, privacy: .public), ending this one")
            pointTo(pid)
            return false
        }
    }

    static let alreadyRunningTitle = "Meeting Transcriber is already running"
    /// Activity Monitor, because the Force Quit window is for apps with a Dock icon.
    static let alreadyRunningText = "Its icon is in the menu bar. If it does not respond, quit it in Activity Monitor, "
        + "then open Meeting Transcriber again."

    /// Always says so, not only when the other copy hangs: nothing tells that
    /// apart reliably from here, and without a word the user would open the app
    /// and see nothing happen. The system shows the notice, so this process
    /// neither waits for an answer nor starts an app of its own; it goes away
    /// after a minute.
    private static func pointUser(to pid: pid_t) {
        // For whoever started the binary or `open -W` from a terminal.
        fputs("\(alreadyRunningTitle) (pid \(pid)), ending this copy.\n", stderr)
        let status = CFUserNotificationDisplayNotice(
            60, kCFUserNotificationNoteAlertLevel, nil, nil, nil,
            alreadyRunningTitle as CFString, alreadyRunningText as CFString, nil,
        )
        if status != 0 { logger.error("another_instance_notice_failed status=\(status, privacy: .public)") }
    }

    /// This copy runs without the lock, beside one that is stuck. Take it when
    /// that one is gone, so that a third copy finds this one. A thread of its
    /// own, since the wait can last as long as the process.
    private func takeOnceReleased() {
        Thread.detachNewThread { [self] in
            while flock(descriptor, LOCK_EX) != 0 {
                guard errno == EINTR else { return }
            }
            becomeOwner()
        }
    }

    private func becomeOwner() {
        write("\(getpid())\n")
        isOwned.withLock { $0 = true }
    }

    private func write(_ text: String) {
        let bytes = Array(text.utf8)
        let isWritten = pwrite(descriptor, bytes, bytes.count, 0) == bytes.count
            && ftruncate(descriptor, off_t(bytes.count)) == 0
        if !isWritten { logger.error("instance_lock_write_failed errno=\(errno, privacy: .public)") }
    }

    /// The first line only: a writer replaces the text before it cuts off what
    /// is left of a longer one.
    private func readHolder() -> Holder {
        guard let line = try? String(contentsOf: url, encoding: .utf8).split(separator: "\n").first else { return Holder() }
        let words = line.split(separator: " ")
        return Holder(pid: words.first.flatMap { pid_t($0) }, isQuitting: words.last == "quitting")
    }
}
