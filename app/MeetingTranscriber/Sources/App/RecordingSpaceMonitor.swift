import Audio
import Core
import Foundation
import Observation

/// Warns while a recording runs when the disk will not hold much more of it.
///
/// Before audio is lost, where the "Audio Not Being Saved" notice comes after.
/// It never stops or refuses a recording. Two disks count: the Mac's own, where
/// a recording is captured and processed, and the output folder's when that is
/// another volume.
///
/// Each reading runs on a thread of its own, one at a time per disk, so a network
/// folder that does not answer holds up neither the main thread, nor the
/// recording, nor the reading of the other disk.
@Observable
@MainActor
final class RecordingSpaceMonitor {
    enum Disk: String, Sendable {
        case mac
        case outputFolder
    }

    /// The output folder as the settings name it. Resolved where it is read:
    /// a bookmark to a network folder can take as long as the folder itself.
    struct OutputFolder: Equatable, Sendable {
        let bookmark: Data?
        /// Used without a bookmark, or while it does not resolve.
        let standIn: URL
    }

    /// Reads one disk; nil when there is nothing to judge.
    typealias Read = @Sendable (Disk, OutputFolder) -> VolumeSpace?

    nonisolated static let interval: TimeInterval = 60
    /// How often a start looks whether the recorder runs.
    nonisolated static let recorderPoll: TimeInterval = 0.5
    nonisolated static let title = "Disk Almost Full"

    private struct Recording {
        let id = UUID()
        let channels: CapturedChannels
        let startedAt: Date
        /// False once the recorder stops, while the mix is still written.
        let isCapturing: @MainActor () -> Bool
        private var toldOfOutputFolder = false
        private var toldOfMac = false
        private var toldOfMacLast = false

        init(channels: CapturedChannels, startedAt: Date, isCapturing: @escaping @MainActor () -> Bool) {
            self.channels = channels
            self.startedAt = startedAt
            self.isCapturing = isCapturing
        }

        /// Each disk for itself. The Mac's own, the one that costs audio, may be
        /// told twice: early, and a last time in the end.
        mutating func takeNotice(of disk: Disk, left: TimeInterval) -> Bool {
            switch disk {
            case .outputFolder:
                guard !toldOfOutputFolder else { return false }
                toldOfOutputFolder = true

            case .mac:
                let isLast = left < RecordingSpaceNeed.lastWarningLead
                guard isLast ? !toldOfMacLast : !toldOfMac else { return false }
                toldOfMac = true
                toldOfMacLast = isLast
            }
            return true
        }
    }

    /// The disks that are short right now. Follows every reading, so it goes
    /// once space was freed.
    private var short: [Disk: String] = [:]

    /// The line for the menu, nil while there is room.
    var menuLine: String? {
        short[.mac] ?? short[.outputFolder]
    }

    @ObservationIgnored private var recording: Recording?
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// Outlives a recording: a reading that hangs must not get company from the
    /// next one.
    @ObservationIgnored private var reading: Set<Disk> = []

    private let notifier: any AppNotifying
    private let outputFolder: () -> OutputFolder
    private let recordOnly: () -> Bool
    private let read: Read
    private let now: () -> Date
    private let sleep: (TimeInterval) async throws -> Void
    private let log: any DiagnosticsLogging

    init(
        notifier: any AppNotifying,
        outputFolder: @escaping () -> OutputFolder,
        recordOnly: @escaping () -> Bool,
        read: @escaping Read,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        log: any DiagnosticsLogging = OSLogDiagnostics(category: "RecordingSpace"),
    ) {
        self.notifier = notifier
        self.outputFolder = outputFolder
        self.recordOnly = recordOnly
        self.read = read
        self.now = now
        self.sleep = sleep
        self.log = log
    }

    func start(channels: CapturedChannels, isCapturing: @escaping @MainActor () -> Bool) {
        stop()
        recording = Recording(channels: channels, startedAt: now(), isCapturing: isCapturing)
        timer = Task { [weak self, sleep] in
            // The recorder may still be built, and the state changes before it runs.
            // A check before that judges nothing.
            while self != nil, !isCapturing() {
                do { try await sleep(Self.recorderPoll) } catch { return }
            }
            while self != nil, !Task.isCancelled {
                self?.check(.mac)
                self?.check(.outputFolder)
                do { try await sleep(Self.interval) } catch { return }
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        recording = nil
        if !short.isEmpty { short = [:] }
    }

    private func check(_ disk: Disk) {
        guard let id = recording?.id, reading.insert(disk).inserted else { return }
        let folder = outputFolder()
        Task { [weak self, read] in
            // Not a task of the cooperative pool, which has few threads: one that
            // hangs on a dead mount would be missing everywhere else.
            let space = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async { continuation.resume(returning: read(disk, folder)) }
            }
            guard let self else { return }
            reading.remove(disk)
            // Asked for an earlier recording: ask again for the one that runs.
            guard recording?.id == id else { return check(disk) }
            judge(space, of: disk)
        }
    }

    private func judge(_ space: VolumeSpace?, of disk: Disk) {
        guard var recording else { return }
        // A recording the user has stopped takes no more minutes.
        guard recording.isCapturing(), let space else {
            if short[disk] != nil { short[disk] = nil }
            return
        }
        let need = RecordingSpaceNeed(channels: recording.channels, recordOnly: recordOnly())
        let elapsed = now().timeIntervalSince(recording.startedAt)
        func secondsLeft(_ free: Int64) -> TimeInterval {
            switch disk {
            case .mac: need.secondsLeft(onMac: free, elapsed: elapsed)
            case .outputFolder: need.secondsLeft(inOutputFolder: free, elapsed: elapsed)
            }
        }
        let estimate = secondsLeft(space.availableBytes)
        let withoutPurging = secondsLeft(space.plainBytes)
        let left = withoutPurging < RecordingSpaceNeed.lastWarningLead ? min(withoutPurging, estimate) : estimate
        let line = left < RecordingSpaceNeed.warningLead ? Self.menuLine(disk, volume: space.volumeName, left: left) : nil
        if short[disk] != line { short[disk] = line }
        guard line != nil, recording.takeNotice(of: disk, left: left) else { return }
        self.recording = recording
        log.notice(
            "recording_space_low disk=\(disk.rawValue) free_mb=\(space.availableBytes / 1_000_000) "
                + "plain_free_mb=\(space.plainBytes / 1_000_000) minutes_left=\(Int(left / 60))",
        )
        // Breaks through Focus: freeing space helps only while the meeting runs.
        notifier.notify(title: Self.title, body: Self.body(disk, volume: space.volumeName, left: left), urgency: .timeSensitive)
    }

    // MARK: - Texts

    /// What to do comes first, since a banner cuts the end off.
    static func body(_ disk: Disk, volume: String?, left: TimeInterval) -> String {
        let room = "It has room for \(time(left)) of this recording"
        return switch disk {
        case .mac:
            "Free up space on \(name(disk, volume)). \(room) and the files made from it. Audio that does not fit is not saved."

        case .outputFolder:
            "Free up space on \(name(disk, volume)). \(room), which is saved there when it ends."
        }
    }

    static func menuLine(_ disk: Disk, volume: String?, left: TimeInterval) -> String {
        "Disk almost full: room for \(time(left)) on \(name(disk, volume))"
    }

    private static func name(_ disk: Disk, _ volume: String?) -> String {
        if let volume { return "\u{201C}\(volume)\u{201D}" }
        return disk == .mac ? "this Mac's disk" : "the disk of your output folder"
    }

    private static func time(_ left: TimeInterval) -> String {
        switch Int(left / 60) {
        case 0: "less than a minute more"
        case 1: "about 1 more minute"
        case let minutes: "about \(minutes) more minutes"
        }
    }

    // MARK: - Reading a disk

    /// The production reading. Nil for an output folder on the Mac's own disk,
    /// where a finished recording is moved and takes no further room. A folder
    /// that is not mounted is not mounted for this: it reads as its stand-in.
    nonisolated static func readDisk(
        _ disk: Disk, outputFolder: OutputFolder, stagingFolder: URL = AppPaths.recordingsDir,
    ) -> VolumeSpace? {
        guard disk == .outputFolder else { return VolumeSpace.read(at: stagingFolder) }
        var isStale = false
        let chosen = outputFolder.bookmark.flatMap { bookmark in
            try? URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &isStale,
            )
        }
        let accessing = chosen?.startAccessingSecurityScopedResource() ?? false
        defer { if accessing { chosen?.stopAccessingSecurityScopedResource() } }
        let folder = chosen ?? outputFolder.standIn
        return VolumeSpace.isSameVolume(folder, stagingFolder) ? nil : VolumeSpace.read(at: folder)
    }
}
