import CoreAudio
import Foundation

/// Finds the processes outside an app that carry its call audio (issue #1148),
/// by the bundle IDs the configuration names, among Core Audio's process
/// objects. Asked again at every tap the capture builds rather than resolved
/// once: a daemon launched on demand may only connect to Core Audio when a
/// call starts, and one that was relaunched has another pid and object.
struct CallAudioProcessLookup: Sendable {
    let bundleIDs: [String]
    /// Core Audio's process list; injected in tests.
    let processList: @Sendable () -> [AudioProcessObject]

    init(
        bundleIDs: [String],
        processList: @escaping @Sendable () -> [AudioProcessObject] = AudioProcessObject.all,
    ) {
        self.bundleIDs = bundleIDs
        self.processList = processList
    }

    /// The live matches, none without a bundle ID to look for, and then
    /// without a HAL call either.
    func live() -> [TappedProcess] {
        guard !bundleIDs.isEmpty else { return [] }
        return processList()
            .filter { $0.bundleID.map(bundleIDs.contains) ?? false }
            .map { TappedProcess(pid: $0.pid, audioObjectID: $0.objectID) }
    }

    /// The app's own processes first, which name the aggregate device, then
    /// the matches that are not among them already.
    func adding(to own: [TappedProcess]) -> [TappedProcess] {
        own + live().filter { match in !own.contains { $0.audioObjectID == match.audioObjectID } }
    }
}
