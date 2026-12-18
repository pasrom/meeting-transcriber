import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// The gain a recording's raw-array boost earned on one input device
/// (`MicRawArrayGain.earnedGainDB`), for the app to remember and hand back
/// as `AudioCaptureConfiguration.micRawArrayStartGains` next time.
public struct MicRawArraySettledGain: Sendable, Equatable {
    /// The input device's UID, which is what the gain belongs to: the offset
    /// of the raw array differs by machine.
    public let deviceUID: String
    public let gainDB: Float

    public init(deviceUID: String, gainDB: Float) {
        self.deviceUID = deviceUID
        self.gainDB = gainDB
    }
}

/// Where a raw-array session on a device starts, and what the recording
/// earned (issue #1090). Seeded with the gains the app remembered; an earned
/// gain replaces its device's entry, so a session after a restart in the
/// same recording starts where the one before it got to.
struct MicRawArrayGainMemory: Sendable {
    private var startGains: [String: Float]
    /// The last gain a session of this recording earned, nil if none did.
    private(set) var settled: MicRawArraySettledGain?

    /// Range clamping and non-finite values are the controller's to handle:
    /// it starts inside its range whatever it is given.
    init(startGains: [String: Float]) {
        self.startGains = startGains
    }

    func startGain(deviceUID: String?) -> Float? {
        deviceUID.flatMap { startGains[$0] }
    }

    /// A session ended. Only an earned gain on an identified device is kept;
    /// otherwise the earlier value stays.
    mutating func keep(earned gainDB: Float?, deviceUID: String?) {
        guard let gainDB, let deviceUID else { return }
        startGains[deviceUID] = gainDB
        settled = MicRawArraySettledGain(deviceUID: deviceUID, gainDB: gainDB)
    }
}

/// The handler's side of the memory: builds each raw-array session's gain at
/// its start and collects what it earned when the session ends.
///
/// Thread use: `makeGain` runs on the restart queue (every engine start), the
/// rest on the main queue, so the memory is lock-guarded; `inUse` is
/// main-queue only, like the session it belongs to. Nothing here runs on the
/// tap block; the tap block's only part is `MicRawArrayGain.publishEarned`,
/// a try-lock that never waits.
final class MicRawArrayGainTracker: @unchecked Sendable {
    private let memory: OSAllocatedUnfairLock<MicRawArrayGainMemory>
    /// The adopted session's gain. Main queue only.
    private var inUse: MicRawArrayGain?

    init(startGains: [String: Float]) {
        memory = OSAllocatedUnfairLock(initialState: MicRawArrayGainMemory(startGains: startGains))
    }

    var settled: MicRawArraySettledGain? {
        memory.withLock(\.settled)
    }

    /// A fresh gain for a session on the array of `device`, starting where
    /// the memory says, and the one line that says where that was.
    func makeGain(device: MicInputDevice?, sampleRate: Double) -> MicRawArrayGain {
        let remembered = memory.withLock { $0.startGain(deviceUID: device?.uid) }
        let gain = MicRawArrayGain(
            sampleRate: sampleRate, startGainDB: remembered ?? MicRawArrayGain.initialGainDB, deviceUID: device?.uid,
        )
        let source = remembered != nil ? "remembered for this device" : "default"
        logger.info("Mic raw array gain: starting at +\(gain.gainDB, format: .fixed(precision: 1), privacy: .public) dB (\(source, privacy: .public))")
        return gain
    }

    /// At each adoption. Main queue. The session before it was already
    /// collected where it was torn down, before the new one was built.
    func adopt(_ gain: MicRawArrayGain?) {
        inUse = gain
    }

    /// Once the session in use was torn down or the capture sealed. Main queue.
    ///
    /// Reads only what the tap block published, under its lock, never the
    /// controller's live state: the arbiter stops new buffers from reaching
    /// the gain before this runs, but nothing waits for a buffer already past
    /// that check to finish, so the live state may still be being written.
    /// Such a buffer can at most publish once more, one buffer later.
    func collect() {
        guard let gain = inUse else { return }
        inUse = nil
        let earned = gain.publishedEarnedGainDB
        memory.withLock { $0.keep(earned: earned, deviceUID: gain.deviceUID) }
    }
}
