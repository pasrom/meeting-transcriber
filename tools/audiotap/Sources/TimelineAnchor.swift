import Foundation

/// Tracks an audio track's position on a wall-clock timeline anchored to its
/// first captured buffer, or to the capture's start for a track restarted
/// before it had one, so a device-change restart gap becomes silence and the
/// track stays aligned to real time (issue #379 follow-up).
///
/// The capture handler feeds each buffer's *hardware* host-time (jitter-free
/// presentation time, e.g. `AVAudioTime.hostTime` or `AudioTimeStamp.mHostTime`,
/// converted to seconds) and its frame count; the anchor returns how many silent
/// frames to write before that buffer. Using the hardware timestamp — not the
/// callback wall-clock — means continuous capture inserts nothing (the timestamp
/// advances exactly with the audio), while a restart gap, where the timestamp
/// jumps forward, is filled precisely.
///
/// Survives restarts: it is anchored once and never reset, so
/// the gap between the last pre-restart buffer and the first post-restart buffer
/// is bridged automatically. Not thread-safe: the capture handler calls it
/// under the lock it writes the track under (`TimelineBridgeGate`).
struct TimelineAnchor {
    let rate: Int
    /// Whether a gap over `maxGapSeconds` is filled when the arrival times
    /// confirm it. For a track that skips its silence. One that writes it, as
    /// the microphone's does, would hold up its input for that long.
    private let fillsConfirmedLongGaps: Bool
    /// Where the track's first sample is on the host clock, nil without one.
    private(set) var anchorHostSeconds: Double?
    /// When the buffer that set the anchor arrived: together with a later
    /// buffer's arrival it says how much time passed, whatever the stamps say.
    private var anchorArrivalSeconds = Double.infinity
    private var framesWritten = 0
    private var bridgingNextGap = false
    /// How much of the silence still owed was told of before: frames a failed
    /// write lost, and gaps whose silence it did not take. The rest of what is
    /// owed is a gap of the input that nobody has seen yet.
    private(set) var framesNotWritten = 0

    /// How long a gap a timestamp is believed on its own. A longer one is
    /// filled only with `fillsConfirmedLongGaps`, and when the arrival times
    /// say that the time did pass, as it does in a long pause in which nothing
    /// was delivered. Otherwise the
    /// stamp is corrupt and no silence is inserted. The anchor is absolute, so
    /// a one-off glitched buffer self-heals on the next sane timestamp.
    static let maxGapSeconds: Double = 600

    /// How much further a stamp may have moved than the arrival times did and
    /// still be confirmed by them: how long after its stamp a buffer arrives is
    /// not the same for each. For the app track it arrives when its callback
    /// begins; the wait in the ring after that does not count. Far below
    /// `maxGapSeconds`, so that a jump over that cap never passes unless most of
    /// it is real.
    static let arrivalToleranceSeconds: Double = 10

    /// Let the next gap through uncapped, for a gap the caller knows is real:
    /// a microphone revived after it stalled for lack of audio, which can last
    /// any length of time. The anomaly cap exists to reject a corrupt
    /// timestamp, and applied to a real stall it would leave every later
    /// sample early by the whole stall. Bridged at the next buffer's own
    /// presentation time rather than when the revival was adopted, so the
    /// revived audio is not late by that buffer's capture latency, and never
    /// past the wall-clock time the buffer arrives at, so a corrupt timestamp
    /// on that buffer cannot write more silence than time actually passed.
    mutating func bridgeNextGap() {
        bridgingNextGap = true
    }

    /// Anchor a track that has no buffer yet at `hostSeconds`, the moment its
    /// capture started, and bridge the wait for its first buffer. For a
    /// capture restarted before it ever delivered: anchored at that first
    /// buffer instead, the track would begin however late the buffer came.
    /// Returns whether it anchored, which it does only
    /// before the first buffer.
    mutating func anchorBeforeFirstBuffer(atHostSeconds hostSeconds: Double) -> Bool {
        guard anchorHostSeconds == nil else { return false }
        anchorHostSeconds = hostSeconds
        anchorArrivalSeconds = hostSeconds
        framesWritten = 0
        bridgingNextGap = true
        return true
    }

    /// The silence a pending bridge owes up to `hostSeconds`, so the bulk of
    /// a long stall can be written before the next buffer rather than inside
    /// its callback. Zero with nothing pending. Not counted as written until
    /// `noteBridgeWritten` says how much reached the file: a write can stop
    /// or fail partway, and counting what never landed would put the rest of
    /// the track early by the shortfall.
    func pendingBridge(toHostSeconds hostSeconds: Double) -> Int {
        guard bridgingNextGap, let anchor = anchorHostSeconds else { return 0 }
        return max(0, Int(((hostSeconds - anchor) * Double(rate)).rounded()) - framesWritten)
    }

    /// Count `frames` of a pending bridge as written. The bridge stays
    /// pending for whatever is still owed, up to the next buffer's own time.
    /// Returns how many of them are a gap of the input: what a failed write
    /// left out came first and is made up for first.
    @discardableResult
    mutating func noteBridgeWritten(frames: Int) -> Int {
        framesWritten += frames
        let madeUpFor = min(frames, framesNotWritten)
        framesNotWritten -= madeUpFor
        return frames - madeUpFor
    }

    /// `frames` that `silenceFramesBefore` counted did not reach the file. The
    /// next buffer owes them as silence, however long the outage: the loss is
    /// known, not read off a timestamp that may be corrupt, so no cap applies.
    mutating func noteNotWritten(frames: Int) {
        framesWritten -= frames
        framesNotWritten += frames
        bridgingNextGap = true
    }

    init(rate: Int, fillsConfirmedLongGaps: Bool = false) {
        self.rate = rate
        self.fillsConfirmedLongGaps = fillsConfirmedLongGaps
    }

    /// Silent frames to insert before a buffer that presents at `hostSeconds`
    /// carrying `frameCount` frames, to keep the written stream aligned to
    /// wall-clock. The first call sets the anchor and inserts nothing. Never
    /// negative — an early/jittered timestamp just appends. Includes what
    /// `framesNotWritten` said before the call, and settles it. `nowSeconds`
    /// is when the buffer arrived, on the clock of the stamps; without it a gap
    /// over `maxGapSeconds` cannot be confirmed.
    mutating func silenceFramesBefore(
        hostSeconds: Double,
        frameCount: Int,
        arrivedAt nowSeconds: Double = .infinity,
    ) -> Int {
        framesNotWritten = 0
        guard let anchor = anchorHostSeconds else {
            anchorHostSeconds = hostSeconds
            anchorArrivalSeconds = nowSeconds
            framesWritten = frameCount
            bridgingNextGap = false
            return 0
        }
        if bridgingNextGap {
            bridgingNextGap = false
            let expected = Int(((min(hostSeconds, nowSeconds) - anchor) * Double(rate)).rounded())
            let silence = max(0, expected - framesWritten)
            framesWritten += silence + frameCount
            return silence
        }
        let expected = Int(((hostSeconds - anchor) * Double(rate)).rounded())
        let silence = max(0, expected - framesWritten)
        let passed = nowSeconds.isFinite ? nowSeconds - anchorArrivalSeconds : 0
        guard silence <= Int(Self.maxGapSeconds * Double(rate))
            || fillsConfirmedLongGaps && hostSeconds - anchor <= passed + Self.arrivalToleranceSeconds
        else {
            framesWritten += frameCount
            return 0
        }
        framesWritten += silence + frameCount
        return silence
    }
}
