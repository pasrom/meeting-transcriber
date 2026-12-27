import Foundation

/// How much disk space a recording takes per recorded second, up to the end of
/// its processing, and how long it can go on with what is free.
///
/// The rates follow from the file formats, which are fixed: whatever the device
/// delivers, the app track is resampled to 16 kHz mono before it is written.
/// `RecordingSpaceNeedTests` measures them on files the app writes.
package struct RecordingSpaceNeed: Equatable, Sendable {
    /// Under this much recording time left, the user is warned: enough to
    /// notice it in a meeting, find something to delete and empty the Trash.
    package static let warningLead: TimeInterval = 3600
    /// Under this much, the user is warned a last time. Also the point from which
    /// space that macOS would have to purge first no longer counts: how much it
    /// purges, and whether in time for a recording, is not known.
    package static let lastWarningLead: TimeInterval = 600

    /// The raw app track while it is captured, 16 kHz mono Float32.
    static let rawAppTrack: Int64 = 64000
    /// Every other file, 16 kHz mono 16-bit: the microphone track, the finished
    /// app track, the mix, and the working copies the processing makes.
    static let track: Int64 = 32000

    /// What the tracks grow by while they are recorded.
    let capture: Int64
    /// The most that lies in the staging folder and the working folder at one
    /// time, on the Mac's own disk.
    let onMac: Int64
    /// What ends up in an output folder on another volume. On the same volume
    /// the files are moved, which takes nothing more.
    let inOutputFolder: Int64

    package init(channels: CapturedChannels, recordOnly: Bool) {
        let tracks: Int64 = (channels.app ? 1 : 0) + (channels.mic ? 1 : 0)
        capture = (channels.app ? Self.rawAppTrack : 0) + (channels.mic ? Self.track : 0)
        // The tracks and the mix. The raw app track is deleted only once both
        // files made from it exist.
        let kept = (tracks + 1) * Self.track
        let atStop = kept + (channels.app ? Self.rawAppTrack : 0)
        // Two tracks: a copy of each and of the mix. One track: a copy of the
        // mix and one without its silence.
        let workingCopies = (tracks == 2 ? 3 : 2) * Self.track
        onMac = recordOnly ? atStop : max(atStop, kept + workingCopies)
        // The copies without silence are not kept for naming the speakers.
        let copiesForNaming = (tracks == 2 ? 3 : 1) * Self.track
        inOutputFolder = recordOnly ? kept : kept + copiesForNaming
    }

    /// How long a recording that has run for `elapsed` can go on with `free`
    /// bytes on the Mac's own disk. What is recorded already still needs room
    /// for the files made from it. Never negative.
    package func secondsLeft(onMac free: Int64, elapsed: TimeInterval) -> TimeInterval {
        let owed = Double(onMac - capture) * elapsed
        return max(0, (Double(free) - owed) / Double(onMac))
    }

    /// The same for an output folder on another volume, where nothing of the
    /// recording has arrived yet.
    package func secondsLeft(inOutputFolder free: Int64, elapsed: TimeInterval) -> TimeInterval {
        max(0, Double(free) / Double(inOutputFolder) - elapsed)
    }
}
