import Foundation

/// Measures the rate the tap is actually delivering, so a device that
/// renegotiates in place is followed (issue #673).
///
/// The capture rate used to be measured once, on the first IOProc callback, and
/// re-measured only after a restart, which only a default-output device change
/// triggers. A device that changes its nominal rate without the default device
/// changing keeps its UID, so no listener fires. `writeCapturedBuffer` then
/// hands the stale rate to the resampler, and because `TimelineAnchor` pads
/// against the hardware clock the damage takes two shapes: a drop leaves the
/// track its real length but alternating between real audio and exact zeros, a
/// rise leaves it about twice as long and an octave down, with nothing to
/// correct it because the anchor never removes frames.
///
/// This measures rather than asks. Two reasons, and the second decided it. A
/// *periodic* property read would have to go somewhere: on the write queue it is
/// the hazard of issue #588, a HAL call that never returns wedging the queue
/// whose `sync` drain every teardown waits on, and on a listener it needs a
/// lifetime across restart adoption, stale-attempt destroy and the give-up path,
/// where no HAL resource may be touched at all. (The one-shot read on the first
/// callback is a different bargain: it runs once per session, and this corrects
/// it if it was wrong.) More decisive, it is not established that our private
/// aggregate propagates a sub-device's in-place rate change, and a device
/// property can describe a link the buffers do not travel: issue #82 recorded
/// a Bluetooth headset whose output-scope stream format reported the 24 kHz
/// HFP rate against a 48 kHz nominal rate, and the fix commit recorded the
/// IOProc as delivering 48 kHz. That indicts the stream property, not the
/// nominal one (it is why the creation-time ladder prefers nominal on a
/// mismatch), so a nominal-rate listener would have been right on that
/// hardware; what it shows is that a property and the buffers can disagree,
/// and a listener has to commit to one property in advance. Delivered frames
/// per second of the clock the anchor pads against is the quantity the
/// resampler needs, by definition, whichever way the HAL routed the change.
///
/// It is also the only rate source attached to the buffers being converted. The
/// creation-time ladder and the first-callback read both describe a device; an
/// IOProc block can outlive the attempt that resolved them.
///
/// The microphone channel uses it differently: `MicCaptureHandler` rebuilds its
/// converter from a fresh `hardwareFormat` when its input reports a change, but
/// the notification `AVAudioEngine` gave for one did not always come. A pinned Bluetooth headset that
/// was power-cycled left its engine delivering another device's 48 kHz into a
/// converter-less 16 kHz path with no notification at all (issue #1107). So
/// each microphone engine measures its buffers with one of these too
/// (`MicDeliveryTracker`), against the rate it was started for, and a departure
/// rebuilds the engine rather than retuning a converter in place.
///
/// A few small values of state, no allocation, no HAL call. Driven from the write
/// queue, one buffer at a time.
struct DeliveredRateTracker: Equatable {
    /// Non-overlapping measurement windows. 0.5 s is about 47 callbacks at
    /// 48 kHz with the 512-frame buffers every log in the repo shows.
    static let windowSeconds: Double = 0.5
    /// A window spanning longer than this is a restart gap or a corrupt stamp,
    /// not a measurement. Discarded rather than divided.
    static let maxWindowSeconds: Double = 2.0
    /// How far the largest gap between two buffers may exceed the window's
    /// average gap before the window is not a measurement of anything.
    ///
    /// This is what separates a device delivering fewer frames from a device
    /// delivering the same frames with some of them dropped, which the frame
    /// count alone cannot tell apart. A rate change moves every gap together,
    /// so the largest stays close to the average. A dropped callback leaves one
    /// gap at twice the period and the rest untouched. Without this, a stream
    /// losing a steady 8 to 9 % of its callbacks measures within 0.5 % of
    /// 44100 Hz coming from 48000, twice in a row, and gets adopted: the track
    /// then plays 8.8 % slow until two clean windows undo it.
    ///
    /// 1.5 rejects a window containing even one drop, which costs half a second
    /// of latency and buys the guarantee that only a uniform change is adopted.
    static let maxGapRatio: Double = 1.5

    private struct Window: Equatable {
        let start: Double
        /// The published rate this window is being measured against. When the
        /// caller publishes a different one (the restart adoption, the
        /// first-callback correction), the window is measuring against a rate
        /// that no longer applies and is thrown away.
        let publishedRate: Int
        var frames: Int
        /// The most recent buffer's stamp, and the shape of the gaps since the
        /// window opened. See `maxGapRatio` for what they are for.
        var lastStamp: Double
        var maxGap: Double = 0
        var gaps: Int = 0

        /// True when the buffers arrived evenly enough for their total to mean
        /// a rate. A window with no gap at all has nothing to say either way.
        var isRegular: Bool {
            guard gaps > 0 else { return false }
            let averageGap = (lastStamp - start) / Double(gaps)
            return maxGap <= averageGap * maxGapRatio
        }

        mutating func add(frames newFrames: Int, at stamp: Double) {
            maxGap = max(maxGap, stamp - lastStamp)
            gaps += 1
            lastStamp = stamp
            frames += newFrames
        }
    }

    private var window: Window?
    /// A rate that one closed window already proposed, waiting for a second.
    private var pendingCandidate: Int?
    private var ignoredThrough = -Double.infinity

    /// Buffers up to `hostSeconds` are missing some of their neighbours, lost on
    /// our side of the device: nothing up to there is measured. Lost at a steady
    /// pace they leave even gaps, which `maxGapRatio` cannot tell from a lower
    /// rate: a writer half as fast as the audio would look like 24 kHz.
    mutating func ignore(through hostSeconds: Double) {
        window = nil
        pendingCandidate = nil
        ignoredThrough = hostSeconds
    }

    /// What one buffer did to the measurement. The app channel reads only the
    /// confirmed rate (`observe`); the microphone's delivery watch also reads
    /// which windows ended and whether they measured the rate they were
    /// measured against, as evidence that an engine delivers as it should
    /// (issue #1107).
    enum Event: Equatable {
        /// The window is still open.
        case measuring
        /// A window ended without confirming a change: measured, matching
        /// `current` or not, or thrown away.
        case windowClosed(matchedCurrent: Bool)
        /// A window ended and confirmed this rate; see `observe`.
        case confirmed(Int)
    }

    /// Feed one buffer's frame count and presentation time. Returns a rate
    /// exactly once, when it has been confirmed and differs from `current`; the
    /// caller publishes it. Returns nil otherwise, which is almost always.
    mutating func observe(frames: Int, hostSeconds: Double, current: Int) -> Int? {
        guard case let .confirmed(rate) = observeWindow(frames: frames, hostSeconds: hostSeconds, current: current)
        else { return nil }
        return rate
    }

    /// `observe`, saying also what happened to the window.
    ///
    /// `hostSeconds` is the presentation time of the buffer's *first* frame, so
    /// the frames of the buffer being observed lie after its stamp and belong to
    /// the window that stamp opens. That is the opposite convention from the app
    /// module's `SampleRateDriftDetector`, whose stamps are taken after capture
    /// and which therefore drops its first entry instead of its last.
    mutating func observeWindow(frames: Int, hostSeconds: Double, current: Int) -> Event {
        guard frames > 0, hostSeconds.isFinite, hostSeconds > ignoredThrough else { return .measuring }
        guard var open = window, open.publishedRate == current else {
            restart(at: hostSeconds, rate: current, frames: frames)
            return .windowClosed(matchedCurrent: false)
        }
        let span = hostSeconds - open.start
        guard span >= 0, span <= Self.maxWindowSeconds else {
            // The clock went backwards, or a restart left a hole. Either way the
            // frames counted so far say nothing about a rate.
            restart(at: hostSeconds, rate: current, frames: frames)
            return .windowClosed(matchedCurrent: false)
        }
        guard span >= Self.windowSeconds else {
            open.add(frames: frames, at: hostSeconds)
            window = open
            return .measuring
        }
        open.add(frames: frames, at: hostSeconds)

        // The closing buffer's own frames belong to the next window, so the
        // count divided here is everything that arrived before its stamp.
        let measured = Double(open.frames - frames) / span
        let confirmed = confirm(
            open.isRegular
                ? SampleRateQuery.confirmedRateChange(measured: measured, current: current)
                : nil,
        )
        // Opened against what the caller is about to publish, so the next buffer
        // does not throw away a window that is already correct.
        window = Window(
            start: hostSeconds, publishedRate: confirmed ?? current,
            frames: frames, lastStamp: hostSeconds,
        )
        if let confirmed { return .confirmed(confirmed) }
        return .windowClosed(matchedCurrent: open.isRegular && SampleRateQuery.matches(measured: measured, rate: current))
    }

    /// A candidate becomes the answer only on a second consecutive window that
    /// proposes the same one, and any window that proposes nothing clears it.
    ///
    /// One window is not enough because the window that straddles the switch
    /// measures something between the old rate and the new one, and one of those
    /// in-between values can land close enough to an unrelated standard rate to
    /// pass every test in `confirmedRateChange`: 48 to 24 kHz at 84 % of a window
    /// reads as 44160 Hz, which is within 0.14 % of 44100.
    private mutating func confirm(_ candidate: Int?) -> Int? {
        guard let candidate else {
            pendingCandidate = nil
            return nil
        }
        guard candidate == pendingCandidate else {
            pendingCandidate = candidate
            return nil
        }
        pendingCandidate = nil
        return candidate
    }

    private mutating func restart(at seconds: Double, rate: Int, frames: Int) {
        window = Window(start: seconds, publishedRate: rate, frames: frames, lastStamp: seconds)
        pendingCandidate = nil
    }
}
