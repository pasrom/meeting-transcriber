import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// A capture's `MissedCallPolicy` behind a lock, and the readings it decides
/// on, injected in tests.
final class MissedCallWatch: Sendable {
    private let probe: CallActivityProbe
    private let policy = OSAllocatedUnfairLock(initialState: MissedCallPolicy())

    init(probe: CallActivityProbe = CallActivityProbe()) {
        self.probe = probe
    }

    var missing: [RunningCall] {
        policy.withLock { $0.missing }
    }

    var isOpen: Bool {
        policy.withLock { $0.isOpen }
    }

    /// Diagnostics queue only. The HAL is read outside the lock, which the
    /// main queue takes: a read that never returns (issue #588) must not take
    /// the app with it. That queue is serial and the only writer, so the copy
    /// written back loses nothing.
    ///
    /// `ownBundleIDs`: the processes that carry the recorded app's own calls.
    /// One that is not in the tap is a refused tap or a late rebuild, and no
    /// other app to record instead.
    func note(tap: AudioObjectID, _ tapped: [ProcessOutputState], ownBundleIDs: [String]) -> MissedCallPolicy.Verdict {
        let processes = tapped.map(\.process)
        var next = policy.withLock { $0 }
        let verdict = next.note(
            tap: tap, tapped: tapped,
            tappedInput: { probe.input(of: processes) },
            untappedCalls: {
                probe.calls(outside: processes).filter { call in
                    !(call.process.bundleID.map(ownBundleIDs.contains) ?? false)
                }
            },
        )
        policy.withLock { [next] in $0 = next }
        return verdict
    }
}

/// The early warning that a recording misses the call (issue #1148): the
/// no-first-buffer probes ask `MissedCallPolicy`, and the fault monitor reads
/// the answer. It only warns. Which app the user meant is theirs to say.
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// How often it is read again while a call is suspected or reported. A call
    /// first seen at 30 seconds would otherwise wait for the probe at 120, past
    /// the "no buffers" report at 90. The probes also end there, and the warning
    /// stands in for that report only as long as it is true. Forty, so that no
    /// reread counted from a probe at 5, 10, 20 or 30 seconds falls on the one
    /// at 120, which would then skip its own reading.
    static let missedCallRereadSeconds: TimeInterval = 40

    private var hasNoBufferYet: Bool {
        liveSignalAges.secondsSinceLastBuffer == nil
    }

    /// The calls of other processes while this recording has nothing at all,
    /// as of the last two readings. Over with the first buffer.
    var untappedCalls: [RunningCall] {
        hasNoBufferYet ? missedCall.missing : []
    }

    /// The readings between and after the scheduled probes, for `armNoBufferProbes`.
    func missedCallRereads(tap: AudioObjectID) -> SilentTrackDiagnostics.NoBufferRereads {
        .init(
            every: Self.missedCallRereadSeconds,
            isWanted: { [weak self] in
                guard let self else { return false }
                return missedCall.isOpen && hasNoBufferYet
            },
            then: { [weak self] snapshot in self?.checkForMissedCall(tap: tap, tapped: snapshot.processes) },
        )
    }

    /// Runs on the diagnostics queue, with a reading taken while the tap has
    /// not delivered. `afterSeconds` is nil for a reread.
    func checkForMissedCall(tap: AudioObjectID, tapped: [ProcessOutputState], afterSeconds: TimeInterval? = nil) {
        // The probes are about one tap, this is about the recording: a tap
        // rebuilt mid-call may be silent while the track is not empty.
        guard hasNoBufferYet else { return }
        let verdict = missedCall.note(tap: tap, tapped, ownBundleIDs: callAudio.lookup.bundleIDs)
        let when = afterSeconds.map { "after \(Self.seconds($0)) s" } ?? "so far"
        switch verdict {
        case .quiet:
            break

        case let .suspected(calls):
            logger.info(
                "App audio: no buffer \(when, privacy: .public), no tapped process runs audio, and [\(pidSummary(calls.map(\.process.pid)), privacy: .public)] runs input and output at once; checking again",
            )

        case let .missed(calls):
            logger.warning(
                "App audio: no buffer \(when, privacy: .public), no tapped process runs audio, and [\(pidSummary(calls.map(\.process.pid)), privacy: .public)] still runs input and output at once, as a call does; if that is the call to record, this recording misses it",
            )
        }
    }
}

/// Another process that runs microphone and playback at once, as a call does,
/// while a recording's app track has delivered nothing.
public struct UntappedCall: Equatable, Sendable {
    /// The name of its app, nil for a system daemon or when it cannot be told.
    public let appName: String?
    public let bundleID: String?

    public init(appName: String?, bundleID: String?) {
        self.appName = appName
        self.bundleID = bundleID
    }
}

@available(macOS 14.2, *)
public extension AudioCaptureSession {
    /// Non-empty while the app track has never delivered a buffer and repeated
    /// readings find another process in what looks like a call (issue #1148).
    /// Read from the same polling path as the give-ups.
    var appUntappedCalls: [UntappedCall] {
        appCapture?.untappedCalls.map { UntappedCall(appName: $0.appName, bundleID: $0.process.bundleID) } ?? []
    }
}
