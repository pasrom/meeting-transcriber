@preconcurrency import AVFoundation
import Foundation

extension MicCaptureHandler {
    /// Silence or restore what is captured from now on. The input keeps
    /// running: reopening it is what can flip a Bluetooth headset's profile
    /// and wedge (issues #693, #588), which is not a risk a mute button should take.
    @discardableResult
    public func setMuted(_ muted: Bool) -> MicMuteTimeline {
        let now = machTicksToSeconds(startSeams.hostTicks())
        let (changed, timeline) = muteSchedule.withLock { ($0.toggle(muted, at: now), $0.expected) }
        if changed {
            let since = muted ? timeline.openSince : timeline.closed.last?.end
            recordEvent(.muteToggled(muted: muted), atTrackSeconds: since ?? timeline.position)
        }
        return timeline
    }

    /// The muted stretches of the track, with one still open closed where the
    /// track currently ends.
    public var muteIntervals: [MicMuteInterval] {
        muteSchedule.withLock { $0.timeline.intervals(endingAt: $0.timeline.position) }
    }

    /// Host time of a buffer's first frame, which decides whether it was said
    /// while muted. Never later than the audio can be from. Nil for a stamp
    /// from before the capture started, or for none: when that was said is not
    /// known, only that it was before `latest`.
    func captureSeconds(of buffer: AVAudioPCMBuffer, at when: AVAudioTime) -> (stamp: Double?, latest: Double) {
        let latest = machTicksToSeconds(startSeams.hostTicks()) - Self.seconds(of: buffer)
        guard when.isHostTimeValid else { return (nil, latest) }
        let stamp = machTicksToSeconds(when.hostTime)
        return (stamp < machTicksToSeconds(captureStartTicks) - 1 ? nil : min(stamp, latest), latest)
    }

    static func seconds(of buffer: AVAudioPCMBuffer) -> Double {
        Double(buffer.frameLength) / buffer.format.sampleRate
    }

    /// Zeroes what was captured while muted, after any conversion, so the
    /// resampler state stays continuous across a mute. Under the write lock.
    ///
    /// `mutedThroughout` for a buffer that may have been said during a mute
    /// and does not say when.
    ///
    /// Only what reached the file moves the track: a write that fails leaves
    /// the anchor owing the rest, which the next buffer that can be written
    /// puts in front of itself as silence, and the mute schedule where it was,
    /// so a toggle in the lost stretch is placed when its silence is written.
    /// After a gap that could not be closed the buffer is not tried, for it
    /// would land early. The live captions need no file and get it either way.
    func writeCaptured(
        _ buffer: AVAudioPCMBuffer, before when: AVAudioTime, capturedAt start: Double, mutedThroughout: Bool,
    ) {
        // Right before the write: a stop that gave up waiting has handed the
        // file on.
        guard !bridgeGate.isAbandoned else { return }
        let gapFailure = fillTimelineGap(before: when, outputFrames: Int(buffer.frameLength), capturedAt: start)
        let (frames, rate) = (Int(buffer.frameLength), buffer.format.sampleRate)
        // On a copy: how far the track gets is known only after the write,
        // which can fail without an outage being open yet. A toggle made in
        // between is later than this buffer.
        var expected = muteSchedule.withLock { $0 }
        for muted in expected.advance(from: start, frames: frames, rate: rate, mutedThroughout: mutedThroughout) {
            Self.zeroSamples(muted, of: buffer)
        }
        // Without a file the frames count as written: nothing can hold them up.
        let outcome = gapFailure.map { FrameWriteOutcome(written: 0, failure: $0) }
            ?? outputFile?.writeAll(buffer) ?? FrameWriteOutcome(written: frames, failure: nil)
        let trackSeconds = writtenTrackSeconds
        muteSchedule.withLock { mute in
            _ = mute.advance(from: start, frames: outcome.written, rate: rate, mutedThroughout: mutedThroughout)
            if let trackSeconds { mute.noteTrackLength(trackSeconds) }
        }
        if let failure = outcome.failure {
            timelineAnchor.noteNotWritten(frames: frames - outcome.written)
            noteWriteFailure(failure, lostFrames: frames - outcome.written)
        } else {
            noteWritten(frames: frames)
        }
        // The stop can have given up during the write: the live captions may
        // belong to the next recording by now. What is noted above stays in
        // this one.
        guard !bridgeGate.isAbandoned else { return }
        forwardToLiveSink(buffer: buffer, capturedSince: start)
    }

    static func zeroSamples(_ frames: Range<Int>, of buffer: AVAudioPCMBuffer) {
        for channel in 0 ..< Int(buffer.format.channelCount) {
            buffer.floatChannelData?[channel].advanced(by: frames.lowerBound).update(repeating: 0, count: frames.count)
            buffer.int16ChannelData?[channel].advanced(by: frames.lowerBound).update(repeating: 0, count: frames.count)
        }
    }

    func noteWrittenTrackLength() {
        guard let trackSeconds = writtenTrackSeconds else { return }
        muteSchedule.withLock { $0.noteTrackLength(trackSeconds) }
    }

    private var writtenTrackSeconds: Double? {
        outputFile.map { Double($0.length) / speechSampleRate }
    }
}
