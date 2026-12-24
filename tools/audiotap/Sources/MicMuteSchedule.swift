import Foundation

/// When the microphone was muted, on the host's clock, for a track that is
/// written later than it is captured.
///
/// A toggle waits here until the track gets to the moment it was made, so what
/// is zeroed is what was captured while muted, however far behind the writer
/// is. The timeline is moved by the same step, so its stretches are the zeroed
/// ones.
struct MicMuteSchedule {
    /// How much longer a mute lasts than the user held it. A device stamps
    /// audio with the time it got it, and a Bluetooth headset gets it a tenth
    /// of a second or more after it was spoken without saying so: the end of
    /// what was said while muted carries a stamp from after the mute. At the
    /// other end the same delay only silences what came just before. Covers
    /// the resampler's few milliseconds too.
    static let unmuteMargin: TimeInterval = 0.2

    private(set) var timeline = MicMuteTimeline()
    /// Toggles the track has not come to, oldest first.
    private var ahead: [(hostSeconds: Double, muted: Bool)] = []
    /// Host time of the track's end, nil before its first audio.
    private var endHostSeconds: Double?

    /// The user's choice at `hostSeconds`. Whether it is a change of the last.
    mutating func toggle(_ muted: Bool, at hostSeconds: Double) -> Bool {
        guard muted != ahead.last?.muted ?? timeline.isMuted else { return false }
        if let last = ahead.last, muted, last.hostSeconds >= hostSeconds {
            // Muted again within the margin: it was never lifted.
            ahead.removeLast()
        } else {
            ahead.append((muted ? hostSeconds : hostSeconds + Self.unmuteMargin, muted))
        }
        return true
    }

    /// The timeline with the toggles still ahead where they will come.
    var expected: MicMuteTimeline {
        var expected = timeline
        for toggle in ahead {
            let ahead = max(0, toggle.hostSeconds - (endHostSeconds ?? toggle.hostSeconds))
            expected.setMuted(toggle.muted, at: timeline.position + ahead)
        }
        return expected
    }

    /// Whether any of what was captured before `hostSeconds` is to be zeroed.
    func isMuted(before hostSeconds: Double) -> Bool {
        timeline.isMuted || ahead.contains { $0.muted && $0.hostSeconds < hostSeconds }
    }

    /// The next `frames` of the track were captured from `start` on. Returns
    /// which of them were muted: a frame a toggle falls into counts as muted.
    mutating func advance(from start: Double, frames: Int, rate: Double) -> [Range<Int>] {
        guard frames > 0 else { return [] }
        let end = start + Double(frames) / rate
        var muted: [Range<Int>] = []
        var mutedSince = timeline.isMuted ? 0 : nil
        while let toggle = ahead.first, toggle.hostSeconds < end {
            ahead.removeFirst()
            let exact = max(0, toggle.hostSeconds - start) * rate
            let frame = min(Int(exact.rounded(toggle.muted ? .down : .up)), frames)
            timeline.setMuted(toggle.muted, at: timeline.position + Double(frame) / rate)
            if toggle.muted {
                mutedSince = frame
            } else if let since = mutedSince {
                if frame > since { muted.append(since ..< frame) }
                mutedSince = nil
            }
        }
        if let since = mutedSince, since < frames { muted.append(since ..< frames) }
        endHostSeconds = end
        return muted
    }

    /// `advance`, or `advanceMuted` for frames that do not say when they were
    /// captured.
    mutating func advance(from start: Double, frames: Int, rate: Double, mutedThroughout: Bool) -> [Range<Int>] {
        mutedThroughout
            ? advanceMuted(from: start, frames: frames, rate: rate)
            : advance(from: start, frames: frames, rate: rate)
    }

    /// The next `frames` are silenced as a whole: they were captured at some
    /// time before those from `start` on would have been, and there was a mute
    /// in that time. Whether it lasts is up to the toggles, as ever.
    mutating func advanceMuted(from start: Double, frames: Int, rate: Double) -> [Range<Int>] {
        guard frames > 0 else { return [] }
        let end = start + Double(frames) / rate
        var goesOn = timeline.isMuted
        timeline.setMuted(true)
        while let toggle = ahead.first, toggle.hostSeconds < end {
            ahead.removeFirst()
            goesOn = toggle.muted
        }
        timeline.setMuted(goesOn, at: timeline.position + Double(frames) / rate)
        endHostSeconds = end
        return [0 ..< frames]
    }

    mutating func noteTrackLength(_ seconds: Double) {
        timeline.advance(to: seconds)
    }
}
