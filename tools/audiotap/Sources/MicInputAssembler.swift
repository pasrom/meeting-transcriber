@preconcurrency import AVFoundation
import CMicInput

/// Joins the IO proc's callbacks, 5 to 20 ms each, into the blocks of about
/// 100 ms the rest of the capture is tuned for: the level, the RMS report, the
/// delivery watch and the resampler all work per block, and the engine's tap
/// used to deliver 100 ms of the built-in microphone at a time.
///
/// A block only ever holds audio without a gap in it, so the stamp of its
/// first frame, which `TimelineAnchor` places it by, is right for all of it.
struct MicInputAssembler {
    static let blockSeconds = 0.1

    struct Block {
        let buffer: AVAudioPCMBuffer
        let time: AVAudioTime
    }

    private let format: AVAudioFormat
    private let targetFrames: AVAudioFrameCount
    private var open: Block?
    /// The device's sample clock right after the last slice taken.
    private var nextSampleTime: Double?

    init(format: AVAudioFormat) {
        self.format = format
        targetFrames = AVAudioFrameCount((format.sampleRate * Self.blockSeconds).rounded(.up))
    }

    /// Take one slice, whose channels `copy` writes out, and return the
    /// blocks it completed: at most the one it could not join and its own.
    mutating func add(
        _ slice: MicInputSlice, copy: (_ channel: UInt32, _ destination: UnsafeMutablePointer<Float>) -> Void,
    ) -> [Block] {
        var done: [Block] = []
        let follows = !slice.sampleTimeValid || nextSampleTime.map { abs($0 - slice.sampleTime) < 1 } ?? true
        if let open, !follows || open.buffer.frameLength + slice.frames > open.buffer.frameCapacity {
            done.append(open)
            self.open = nil
        }
        nextSampleTime = slice.sampleTimeValid ? slice.sampleTime + Double(slice.frames) : nil

        guard let block = open ?? makeBlock(startingWith: slice) else { return done }
        if let channels = block.buffer.floatChannelData {
            for channel in 0 ..< format.channelCount {
                copy(channel, channels[Int(channel)] + Int(block.buffer.frameLength))
            }
        }
        block.buffer.frameLength += slice.frames
        open = block
        if block.buffer.frameLength >= targetFrames { done += flush() }
        return done
    }

    /// What is waiting to become a block, as one.
    mutating func flush() -> [Block] {
        defer { open = nil }
        return open.map { [$0] } ?? []
    }

    /// Room for a full block even when the slices do not add up to it evenly.
    private func makeBlock(startingWith slice: MicInputSlice) -> Block? {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: targetFrames + max(slice.frames, targetFrames),
        ) else { return nil }
        return Block(buffer: buffer, time: AVAudioTime(hostTime: slice.hostTime))
    }
}
