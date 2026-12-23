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
    func writeCaptured(
        _ buffer: AVAudioPCMBuffer, before when: AVAudioTime, capturedAt start: Double, mutedThroughout: Bool,
    ) throws {
        // Right before the write: a stop that gave up waiting has handed the
        // file on.
        guard !bridgeGate.isAbandoned else { return }
        fillTimelineGap(before: when, outputFrames: Int(buffer.frameLength), capturedAt: start)
        let muted = muteSchedule.withLock { mute in
            let (frames, rate) = (Int(buffer.frameLength), buffer.format.sampleRate)
            return mutedThroughout
                ? mute.advanceMuted(from: start, frames: frames, rate: rate)
                : mute.advance(from: start, frames: frames, rate: rate)
        }
        for frames in muted {
            Self.zeroSamples(frames, of: buffer)
        }
        try outputFile?.write(from: buffer)
        noteWrittenTrackLength()
        forwardToLiveSink(buffer: buffer)
    }

    static func zeroSamples(_ frames: Range<Int>, of buffer: AVAudioPCMBuffer) {
        for channel in 0 ..< Int(buffer.format.channelCount) {
            buffer.floatChannelData?[channel].advanced(by: frames.lowerBound).update(repeating: 0, count: frames.count)
            buffer.int16ChannelData?[channel].advanced(by: frames.lowerBound).update(repeating: 0, count: frames.count)
        }
    }

    func noteWrittenTrackLength() {
        guard let length = outputFile?.length else { return }

        let position = Double(length) / speechSampleRate
        muteSchedule.withLock { $0.noteTrackLength(position) }
    }
}
