@preconcurrency import AVFoundation
import Core
import os.log

private let frameReadsLogger = Logger(subsystem: AppPaths.logSubsystem, category: "AudioMixer")

/// Reading a span of an `AVAudioFile` a chunk at a time, split out of
/// `AudioMixer.swift` to keep that file under the `file_length` limit.
package extension AudioMixer {
    /// Frames one read of `readFrames` asks for.
    private static let readChunkFrames = 65536

    /// Reads the next `count` frames of `file` from its current position, a
    /// chunk at a time, handing each chunk's channels and frame count to
    /// `consume`. Returns the frames read: fewer than `count` when the file
    /// ends first or a read returns no frames, so `count` may run past the
    /// end of the file. A call that starts where the decodable audio already
    /// ends throws, with `eofErr` in `NSOSStatusErrorDomain`; one that gets
    /// there after reading frames returns what it read.
    ///
    /// Spans are read through here rather than with one `read(into:)` sized
    /// to the span, because that read can return short without an error: from
    /// the start of a mono float file (see `readSamplesFromAudioFile`), and
    /// after a seek even for a span shorter than one chunk (16,384 frames from
    /// frame 50,000 read as 15,536, measured on macOS 27.2.1).
    static func readFrames(
        from file: AVAudioFile, count: Int,
        consume: (_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, _ frames: Int) throws -> Void,
    ) throws -> Int {
        guard count > 0 else { return 0 }
        guard let chunk = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(min(count, readChunkFrames)),
        ) else {
            throw AudioMixerError.bufferCreationFailed
        }
        return try readAllFrames(total: count) { maxFrames in
            try file.read(into: chunk, frameCount: AVAudioFrameCount(min(maxFrames, Int(chunk.frameCapacity))))
            guard let floatData = chunk.floatChannelData else {
                throw AudioMixerError.noFloatData
            }
            let frames = Int(chunk.frameLength)
            try consume(floatData, frames)
            return frames
        }
    }

    private struct FoundSignal: Error {}

    /// Whether every sample of the file is exactly zero. Reading stops at the
    /// first one that is not, so a recording of anything costs one chunk and
    /// only a track of zeros is read to its end. False for a file that is
    /// empty or cannot be read: neither says anything about its samples.
    static func isDigitalSilence(at url: URL) -> Bool {
        do {
            let file = try AVAudioFile(forReading: url)
            let channelCount = Int(file.processingFormat.channelCount)
            let read = try readFrames(from: file, count: Int(file.length)) { channels, frames in
                for channel in 0 ..< channelCount
                    where UnsafeBufferPointer(start: channels[channel], count: frames).contains(where: { $0 != 0 }) {
                    throw FoundSignal()
                }
            }
            return read > 0
        } catch {
            return false
        }
    }

    /// The first channel of the next `count` frames of `file`, from its
    /// current position (`readFrames`), or of what is left of the file when
    /// that is less. A file that ends before its stated length is still read
    /// short, with the same warning the whole-file loader logs.
    static func readFirstChannel(of file: AVAudioFile, count: Int) throws -> [Float] {
        let wanted = Int(min(Int64(count), file.length - file.framePosition))
        guard wanted > 0 else { return [] }
        var samples: [Float] = []
        samples.reserveCapacity(wanted)
        let read = try readFrames(from: file, count: wanted) { channels, frames in
            samples.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: frames))
        }
        if read < wanted {
            frameReadsLogger.warning(
                "audio_read_short read=\(read, privacy: .public) length=\(wanted, privacy: .public)",
            )
        }
        return samples
    }
}
