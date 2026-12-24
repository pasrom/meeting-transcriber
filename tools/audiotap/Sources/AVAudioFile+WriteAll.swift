@preconcurrency import AVFoundation

/// The error that ended a write early, by domain and code only: its text can
/// hold the user's path. `AVAudioFile` gives the same code for every cause, a
/// full disk included.
struct FrameWriteFailure: Equatable, CustomStringConvertible {
    let domain: String
    let code: Int

    /// Nothing more was taken, and no error said so.
    static let unnamed = Self(domain: "none", code: 0)

    var description: String {
        "error=\(domain) \(code)"
    }
}

/// What became of a write to the track.
struct FrameWriteOutcome: Equatable {
    /// The frames that reached the file.
    let written: Int
    /// What ended it early, nil when nothing did.
    let failure: FrameWriteFailure?
}

extension AVAudioFile {
    /// The most frames `write(from:)` may be given at once, see `writeAll`.
    static let mostFramesAtOnce = 4096

    /// Write all of `buffer`, or say how much of it reached the file.
    ///
    /// `write(from:)` cannot be taken at its word. Measured on macOS 27.3 with
    /// writes that failed on purpose: when only a part fits it returns without
    /// an error, even when that part is nothing, and only when the file takes
    /// not one byte does it throw. `length` counts what landed in every case,
    /// and the next write continues there once writing works again.
    ///
    /// So the length decides, and the rest of a short write is tried again,
    /// which either lands or brings the error out.
    ///
    /// Given 4097 to 8191 frames it holds the end of them back until the next
    /// write, which looks the same as a short write and would have it written
    /// twice. Up to 4096 frames it keeps nothing, so it gets no more at once.
    ///
    /// `write` is the call itself; a test passes one that falls short.
    func writeAll(
        _ buffer: AVAudioPCMBuffer,
        using write: (AVAudioFile, AVAudioPCMBuffer) throws -> Void = { try $0.write(from: $1) },
    ) -> FrameWriteOutcome {
        let total = Int(buffer.frameLength)
        var written = 0
        while written < total {
            guard let piece = buffer.piece(from: written, atMost: Self.mostFramesAtOnce) else { break }
            let before = length
            do {
                try write(self, piece)
            } catch {
                let error = error as NSError
                written += Int(length - before)
                return FrameWriteOutcome(
                    written: written, failure: FrameWriteFailure(domain: error.domain, code: error.code),
                )
            }
            guard length > before else { break }
            written += Int(length - before)
        }
        return FrameWriteOutcome(written: written, failure: written < total ? .unnamed : nil)
    }
}

private extension AVAudioPCMBuffer {
    /// At most `limit` frames from `start` on: the buffer itself when that is
    /// all of it, else a copy. Nil for a sample format the microphone path does
    /// not use.
    func piece(from start: Int, atMost limit: Int) -> AVAudioPCMBuffer? {
        let count = min(Int(frameLength) - start, limit)
        if start == 0, count == Int(frameLength) { return self }
        guard count > 0, let source = floatChannelData,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let target = copy.floatChannelData else { return nil }
        copy.frameLength = AVAudioFrameCount(count)
        for channel in 0 ..< (format.isInterleaved ? 1 : Int(format.channelCount)) {
            target[channel].update(from: source[channel].advanced(by: start * stride), count: count * stride)
        }
        return copy
    }
}
