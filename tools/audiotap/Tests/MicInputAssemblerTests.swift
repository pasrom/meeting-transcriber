@testable import AudioTapLib
@preconcurrency import AVFoundation
import CMicInput
import XCTest

/// Joining the IO proc's callbacks into the blocks the capture works on.
final class MicInputAssemblerTests: XCTestCase {
    private func makeAssembler(rate: Double = 1000) throws -> MicInputAssembler {
        try MicInputAssembler(format: XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)))
    }

    private func slice(
        at sampleTime: Double, frames: UInt32, sampleTimeValid: Bool = true,
    ) -> MicInputSlice {
        var slice = MicInputSlice()
        slice.hostTime = UInt64(sampleTime) + 1
        slice.sampleTime = sampleTime
        slice.frames = frames
        slice.sampleTimeValid = sampleTimeValid
        return slice
    }

    /// Adds a slice whose samples count up from its sample time.
    private func add(_ slice: MicInputSlice, to assembler: inout MicInputAssembler) -> [MicInputAssembler.Block] {
        assembler.add(slice) { _, destination in
            for frame in 0 ..< Int(slice.frames) {
                destination[frame] = Float(slice.sampleTime) + Float(frame)
            }
        }
    }

    private func samples(_ block: MicInputAssembler.Block?) -> [Float] {
        guard let block, let channel = block.buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(block.buffer.frameLength)))
    }

    func testSlicesJoinUntilABlockIsFull() throws {
        var assembler = try makeAssembler()
        XCTAssertTrue(add(slice(at: 0, frames: 60), to: &assembler).isEmpty)
        let done = add(slice(at: 60, frames: 60), to: &assembler)

        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(samples(done.first), (0 ..< 120).map(Float.init))
        XCTAssertEqual(done.first?.time.hostTime, 1, "stamped with its first frame")
    }

    /// Joined across a gap, everything behind it would sit early in the track
    /// by the gap: only a block's first frame is placed by its time.
    func testAGapEndsTheBlockBeforeIt() throws {
        var assembler = try makeAssembler()
        _ = add(slice(at: 0, frames: 40), to: &assembler)
        let broken = add(slice(at: 500, frames: 40), to: &assembler)
        XCTAssertEqual(samples(broken.first), (0 ..< 40).map(Float.init))

        let rest = assembler.flush()
        XCTAssertEqual(rest.first?.time.hostTime, 501)
        XCTAssertEqual(samples(rest.first).first, 500)
    }

    func testASliceLongerThanABlockIsOneBlock() throws {
        var assembler = try makeAssembler()
        XCTAssertEqual(add(slice(at: 0, frames: 500), to: &assembler).map(\.buffer.frameLength), [500])
    }

    /// A long slice does not fit behind a short one already waiting.
    func testASliceThatDoesNotFitStartsItsOwnBlock() throws {
        var assembler = try makeAssembler()
        _ = add(slice(at: 0, frames: 10), to: &assembler)
        XCTAssertEqual(add(slice(at: 10, frames: 500), to: &assembler).map(\.buffer.frameLength), [10, 500])
    }

    func testAFlushHandsOnWhatIsWaitingOnce() throws {
        var assembler = try makeAssembler()
        _ = add(slice(at: 0, frames: 10), to: &assembler)
        XCTAssertEqual(assembler.flush().map(\.buffer.frameLength), [10])
        XCTAssertTrue(assembler.flush().isEmpty)
    }

    func testSlicesWithoutASampleClockStillJoin() throws {
        var assembler = try makeAssembler()
        _ = add(slice(at: 0, frames: 50, sampleTimeValid: false), to: &assembler)
        XCTAssertEqual(add(slice(at: 0, frames: 50, sampleTimeValid: false), to: &assembler).map(\.buffer.frameLength), [100])
    }

    /// Beyond any integer, from a driver gone wrong.
    func testAHugeSampleTimeDoesNotTrap() throws {
        for time in [1e300, -1e300, 9.3e18] {
            var assembler = try makeAssembler()
            var odd = slice(at: 0, frames: 10)
            odd.sampleTime = time
            _ = add(odd, to: &assembler)
            XCTAssertEqual(assembler.flush().first?.buffer.frameLength, 10)
        }
    }
}
