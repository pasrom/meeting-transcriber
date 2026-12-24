@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// How `AVAudioFile.writeAll` reads a file that takes less than it is given.
final class WriteAllTests: XCTestCase {
    private var url = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        try super.setUpWithError()
        url = FileManager.default.temporaryDirectory.appendingPathComponent("write_all_\(UUID().uuidString).wav")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    private func makeFile() throws -> AVAudioFile {
        try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: speechSampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ])
    }

    /// Frames that rise, so a repeated or missing one shows.
    private func ramp(in file: AVAudioFile, frames: Int = 1000) throws -> AVAudioPCMBuffer {
        let count = AVAudioFrameCount(frames)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        buffer.frameLength = count
        for frame in 0 ..< frames {
            buffer.floatChannelData?[0][frame] = Float(frame) / Float(frames)
        }
        return buffer
    }

    /// Writes the first `frames` of a buffer and says nothing about the rest,
    /// as `write(from:)` does when only that much fits.
    private func writeShort(_ frames: AVAudioFrameCount, _ buffer: AVAudioPCMBuffer, to file: AVAudioFile) throws {
        guard frames > 0 else { return }
        let whole = buffer.frameLength
        buffer.frameLength = min(frames, whole)
        defer { buffer.frameLength = whole }
        try file.write(from: buffer)
    }

    /// `write(from:)` returned without an error and part of the buffer is gone.
    func testTheRestOfAShortWriteIsWrittenAfterIt() throws {
        do {
            let file = try makeFile()
            let outcome = try file.writeAll(ramp(in: file)) { try self.writeShort(300, $1, to: $0) }
            XCTAssertEqual(outcome, FrameWriteOutcome(written: 1000, failure: nil))
        }
        let written = try readWrittenMono(url)
        XCTAssertEqual(written.count, 1000)
        for (frame, sample) in written.enumerated() {
            XCTAssertEqual(sample, Float(frame) / 1000, accuracy: 0.001)
        }
    }

    /// The sizes at which `write(from:)` alone holds the end of a buffer back,
    /// between two at which it does not.
    func testABufferOfAnySizeIsWrittenOnce() throws {
        for frames in [1600, 4096, 4097, 4800, 8191, 8192, 16000] {
            do {
                let file = try makeFile()
                let buffer = try ramp(in: file, frames: frames)
                XCTAssertEqual(file.writeAll(buffer), FrameWriteOutcome(written: frames, failure: nil))
                XCTAssertEqual(file.length, AVAudioFramePosition(frames))
            }
            let written = try readWrittenMono(url)
            XCTAssertEqual(written.count, frames)
            XCTAssertTrue(written.enumerated().allSatisfy { abs($1 - Float($0) / Float(frames)) < 0.001 }, "\(frames) in order")
        }
    }

    func testTheRestBringsTheErrorOut() throws {
        let file = try makeFile()
        var calls = 0
        let outcome = try file.writeAll(ramp(in: file)) { file, buffer in
            calls += 1
            guard calls == 1 else { throw NSError(domain: "test", code: -40) }
            try self.writeShort(300, buffer, to: file)
        }
        XCTAssertEqual(outcome, FrameWriteOutcome(written: 300, failure: FrameWriteFailure(domain: "test", code: -40)))
    }

    /// One byte of room is not a frame: nothing lands and nothing is thrown.
    func testAWriteThatLandsNothingWithoutAnErrorIsAFailure() throws {
        let file = try makeFile()
        let outcome = try file.writeAll(ramp(in: file)) { _, _ in }
        XCTAssertEqual(outcome, FrameWriteOutcome(written: 0, failure: .unnamed))
    }

    /// What the microphone relies on, asked of the real thing: a write that
    /// fails throws, leaves the length alone, keeps nothing back for later,
    /// and the next one that works continues there.
    func testAFileThatFailedCanBeWrittenAgain() throws {
        do {
            let file = try makeFile()
            let breaker = try FileBreaker(url)
            XCTAssertNil(try file.writeAll(ramp(in: file)).failure)
            breaker.breakIt()
            let outcome = try file.writeAll(ramp(in: file))
            XCTAssertEqual(outcome.written, 0)
            XCTAssertNotNil(outcome.failure)
            XCTAssertNotEqual(outcome.failure, .unnamed, "it throws")
            XCTAssertEqual(file.length, 1000)
            breaker.repair()
            XCTAssertNil(try file.writeAll(ramp(in: file)).failure)
        }
        XCTAssertEqual(try readWrittenMono(url).count, 2000)
    }
}
