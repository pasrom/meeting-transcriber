import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "MicDelay")

/// Tells an offset between the two tracks that can be real from one that
/// cannot. There is no largest real offset: the app tap delivers its first
/// buffer only once the app plays something, which can be any time after the
/// recording started. What a real offset cannot do is put a track past the end
/// of the recording it belongs to. One that does comes from a first-frame time
/// that was overwritten in mid-recording (issue #99), or from a damaged sidecar.
///
/// An impossible offset is refused, never shortened: a shortened one is a wrong
/// offset too, and whatever it moves is then wrong by an amount nobody can see.
enum MicDelayCheck {
    /// Room for what is not measured together: the start date is taken once
    /// the devices are open, and a sidecar keeps whole seconds.
    static let slackSeconds: TimeInterval = 5

    /// `delay` (microphone minus app) when tracks of these lengths can have
    /// started that far apart in one recording of `recordedSeconds`, else 0.
    /// Without two tracks (`micSeconds` nil) there is nothing to align and
    /// nothing to check against.
    static func accepted(
        _ delay: TimeInterval, appSeconds: Double, micSeconds: Double?, recordedSeconds: Double,
    ) -> TimeInterval {
        guard let micSeconds else { return delay }
        let room = room(for: delay, appSeconds: appSeconds, micSeconds: micSeconds, recordedSeconds: recordedSeconds)
        guard isPossible(delay, in: room) else {
            logger.warning(
                "mic_delay_refused delay=\(delay, privacy: .public)s app=\(appSeconds, privacy: .public)s mic=\(micSeconds, privacy: .public)s recorded=\(recordedSeconds, privacy: .public)s",
            )
            return 0
        }
        return delay
    }

    /// How long the recording ran beyond the track that `delay` makes the late
    /// one. The longer track counts as evidence of the recording's length too:
    /// the two dates move with the wall clock and are equal after a crash
    /// recovery.
    static func room(
        for delay: TimeInterval, appSeconds: Double, micSeconds: Double, recordedSeconds: Double,
    ) -> TimeInterval {
        max(recordedSeconds, appSeconds, micSeconds) - (delay > 0 ? micSeconds : appSeconds)
    }

    /// Whether a track can have started `delay` after the other when the later
    /// one had `room` seconds to start in. False for a value that is not finite.
    static func isPossible(_ delay: TimeInterval, in room: TimeInterval) -> Bool {
        abs(delay) <= room + slackSeconds
    }
}
