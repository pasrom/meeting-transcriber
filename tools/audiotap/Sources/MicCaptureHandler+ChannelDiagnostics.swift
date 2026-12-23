@preconcurrency import AVFoundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// What one engine start came up with, for whoever adopts the session.
struct MicEngineStart {
    let sampleRate: Double
    /// `MicRawArrayDetector.matches` for this session's format and device.
    let onRawArray: Bool
    /// What the session's tap block reports its buffers to (issue #1107).
    let deliveryMonitor: MicDeliveryMonitor
    /// The session's makeup gain, nil off the array or with the boost off.
    let rawArrayGain: MicRawArrayGain?
}

/// The raw-array state and the unconditional diagnostics of a session that
/// takes the explicit channel-0 path (issue #1090), split out of
/// `MicCaptureHandler.swift` to keep it under the 600-line lint cap.
extension MicCaptureHandler {
    /// Whether this recording captured audio from the built-in mic's raw array.
    /// Latched for the recording; drives the notice.
    var enteredRawArrayState: Bool {
        rawArrayLatch.withLock { $0 }
    }

    /// Whether the adopted engine session is on the raw array right now. Live:
    /// false again after a restart back to 1ch.
    var isOnRawArray: Bool {
        rawArrayCurrent.withLock { $0 }
    }

    /// The gain the recording's raw-array boost last earned, and on which
    /// device; nil if no session earned one. Complete once `stop()` returned.
    var rawArraySettledGain: MicRawArraySettledGain? {
        rawArrayGains.settled
    }

    /// At each adoption, first start or restart, and only there: an attempt
    /// that is discarded never becomes the session in use, so it never sets
    /// the live reading.
    func noteAdopted(_ started: MicEngineStart) {
        rawArrayCurrent.withLock { $0 = started.onRawArray }
        rawArrayGains.adopt(started.rawArrayGain)
        progress.delivery.monitor = started.deliveryMonitor
        recordEvent(.engineStart(sampleRate: started.sampleRate))
    }

    /// Wherever the session in use is torn down while the recording goes on:
    /// when a restart launches its attempt, which every give-up and revival
    /// path goes through, and when a stall releases it. Until a session is
    /// adopted, none is in use, so none is on the raw array. `stop()` leaves it:
    /// the recording is over and its session object is dropped with it.
    func noteSessionReleased() {
        rawArrayCurrent.withLock { $0 = false }
        progress.delivery.monitor = nil
        rawArrayGains.collect()
    }

    /// From a raw-array session's tap block, once its first
    /// `MicChannelLevelProbe.window` of audio arrived. Buffers reach the tap
    /// block's body only while the capture runs, so an engine that came up in
    /// the state and delivered less, or delivered outside the capturing phase
    /// (a restart attempt before its adoption, one discarded after a stop),
    /// latches nothing.
    func latchRawArrayState() {
        rawArrayLatch.withLock { $0 = true }
    }

    /// Logs the channel-0 line and returns the probe for the session's tap
    /// block. Only for a session that takes the channel-0 selection.
    func channelZeroDiagnostics(
        tapFormat: AVAudioFormat, device: MicInputDevice?, rawArray: Bool, boost: Bool,
    ) -> MicChannelLevelProbe {
        let line = micChannelZeroLogLine(format: tapFormat, device: device, rawArray: rawArray, boost: boost)
        if rawArray {
            logger.warning("\(line, privacy: .public)")
        } else {
            logger.info("\(line, privacy: .public)")
        }
        return MicChannelLevelProbe(channelCount: Int(tapFormat.channelCount), sampleRate: tapFormat.sampleRate)
    }

    /// From the tap block, once per channel-0 session, after its first
    /// `MicChannelLevelProbe.window` of audio.
    func noteRawChannelLevels(_ levels: [Double], inputVolume: Float?, onRawArray: Bool) {
        let line = micChannelLevelsLogLine(levels: levels, inputVolume: inputVolume)
        logger.info("\(line, privacy: .public)")
        if onRawArray { latchRawArrayState() }
    }

    /// Applies the session's makeup gain to the converted track and publishes
    /// the boosted level and the gain earned so far; says whether it did. Only for a buffer with the
    /// array's 3 channels: anything else resets the gain and passes through,
    /// though a session's buffers keep its tap format, and the caller then
    /// publishes the raw level.
    func boostRawArray(
        _ track: AVAudioPCMBuffer, from tapBuffer: AVAudioPCMBuffer, with gain: MicRawArrayGain, isMuted: Bool,
    ) -> Bool {
        guard tapBuffer.format.channelCount == 3, let channels = track.floatChannelData else {
            gain.reset()
            gain.publishEarned()
            return false
        }
        let frames = Int(track.frameLength)
        gain.process(channels[0], count: frames, holding: isMuted)
        gain.publishEarned()
        guard frames > 0 else { return false }
        let rms = (sumOfSquaresFloat(channels, frames: frames, channels: 1) / Double(frames)).squareRoot()
        publishLevel(rms > 0 ? 20 * log10(rms) : MicChannelLevelProbe.floorDBFS, hasEnergy: rms > 0)
        return true
    }
}
