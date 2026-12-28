@testable import AudioTapLib
import CMicInput
import CoreAudio
import XCTest

/// Issue #803: with an output device that also has inputs, the aggregate hands
/// the IOProc the device's input buffer first and the tap's buffer last. Reading
/// the first one recorded the microphone as the app track.
@available(macOS 14.2, *)
final class TapBufferSelectionTests: XCTestCase {
    func testTheTapIsTheLastBuffer() {
        XCTAssertNil(AppAudioCapture.tapBufferIndex(bufferCount: 0))
        // Output-only device: the tap's buffer is the only one.
        XCTAssertEqual(AppAudioCapture.tapBufferIndex(bufferCount: 1), 0)
        // Device with one input stream (MOTU M2), then the tap.
        XCTAssertEqual(AppAudioCapture.tapBufferIndex(bufferCount: 2), 1)
        XCTAssertEqual(AppAudioCapture.tapBufferIndex(bufferCount: 3), 2)
    }

    func testItReadsTheTapBufferNotTheDeviceInput() throws {
        let slices = try slices(from: [
            MicInputStream(channels: 2, samples: [0.1, 0.1, 0.1, 0.1]),
            MicInputStream(channels: 2, samples: [0.5, 0.6, 0.7, 0.8, 0.9, 1]),
        ])
        XCTAssertEqual(slices.map(\.samples), [[0.5, 0.6, 0.7, 0.8, 0.9, 1]])
        XCTAssertEqual(slices.first?.slice.frames, 3)
        XCTAssertEqual(slices.first?.slice.channels, 2)
        XCTAssertEqual(slices.first?.slice.streams, 2)
    }

    /// It says that the device runs, which the microphone's recovery waits for.
    func testATapStreamWithoutDataIsABufferWithoutFrames() throws {
        let slices = try slices(from: [MicInputStream(samples: [1]), MicInputStream(channels: 2, samples: nil)])
        XCTAssertEqual(slices.map(\.samples), [[]])
    }

    /// The tap's channel count is not fixed when the ring is made, and a
    /// buffer may end anywhere in it.
    func testTheRingTakesBuffersOfAnyWidthAndWraps() throws {
        let ring = try XCTUnwrap(MicInputRingCreateForTap(7))
        let gate = try XCTUnwrap(MicInputGateCreate(ring))
        for round in 0 ..< 30 {
            let channels = round % 3 + 1
            let samples = (0 ..< 6).map { Float(round * 10 + $0) }
            callMicIOProc(gate, streams: [MicInputStream(channels: UInt32(channels), samples: samples)])
            let found = drain(ring)
            XCTAssertEqual(found.map(\.samples), [samples], "round \(round)")
            XCTAssertEqual(found.first?.slice.channels, UInt32(channels))
        }
        XCTAssertEqual(MicInputRingDroppedFrames(ring), 0)
    }

    private typealias Found = (slice: MicInputSlice, samples: [Float])

    /// What the production IO proc leaves in the tap's ring for one callback.
    private func slices(from streams: [MicInputStream]) throws -> [Found] {
        let ring = try XCTUnwrap(MicInputRingCreateForTap(64))
        try callMicIOProc(XCTUnwrap(MicInputGateCreate(ring)), streams: streams)
        return drain(ring)
    }

    private func drain(_ ring: OpaquePointer) -> [Found] {
        var found: [Found] = []
        var slice = MicInputSlice()
        while MicInputRingPeek(ring, &slice) {
            let count = Int(slice.frames * slice.channels)
            var samples = [Float](repeating: .nan, count: count)
            if count > 0 { MicInputRingCopyInterleaved(ring, &samples) }
            MicInputRingConsume(ring)
            found.append((slice, samples))
        }
        return found
    }

    /// Issue #712 (the loopback form of #803): the layout verdict is what tells
    /// a field log whether the "tap is last" rule held on that setup.
    func testTheLayoutIsExpectedWhenTheTapFollowsTheAnchorInputs() {
        // Output-only anchor (built-in speakers): the tap is the only stream.
        XCTAssertEqual(layout(anchor: 0, aggregate: 1).verdict, .tapIsLast)
        // Teams loopback driver or a Loopback device: one input stream, then the tap.
        XCTAssertEqual(layout(anchor: 1, aggregate: 2).verdict, .tapIsLast)
    }

    func testTheLayoutIsUnexpectedWhenTheCountsDoNotAddUp() {
        // One stream, the anchor's own: nothing left for the tap.
        XCTAssertEqual(layout(anchor: 1, aggregate: 1).verdict, .unexpected)
        // More than one extra stream: "last" might not be the tap.
        XCTAssertEqual(layout(anchor: 1, aggregate: 3).verdict, .unexpected)
    }

    func testNoInputStreamAtAllIsItsOwnVerdict() {
        // An aggregate with no stream attached has no "last buffer" to mis-pick,
        // so the #712 ordering phrase would send a reader the wrong way.
        XCTAssertEqual(layout(anchor: 0, aggregate: 0).verdict, .noStreams)
        XCTAssertTrue(TapLayout.Verdict.noStreams.isWarning)
        XCTAssertFalse(TapLayout.Verdict.unknown.isWarning)
    }

    func testAFailedReadIsNotZeroInputs() {
        // A vanished anchor reads as a status, not as "no inputs"; folded into
        // 0 it would turn "one input, then the tap" into a warning.
        let anchorGone = TapLayout(anchorInputs: .failed(-4), aggregateInputs: .value(2))
        XCTAssertEqual(anchorGone.verdict, .unknown)
        // The one place the summary's wording is pinned.
        XCTAssertEqual(anchorGone.summary, "anchorInputs=?(-4) inputStreams=2")

        let aggregateGone = TapLayout(anchorInputs: .value(0), aggregateInputs: .failed(-4))
        XCTAssertEqual(aggregateGone.verdict, .unknown)
    }

    func testAMissingDeviceReadsAsFailedNotAsNoInputs() {
        // Through the real HAL against an object that does not exist, which is
        // what the anchor lookup yields once the device is gone.
        guard case .failed = inputStreamCountReading(deviceID: AudioObjectID(kAudioObjectUnknown)) else {
            XCTFail("a missing device must not report an input stream count")
            return
        }
    }

    private func layout(anchor: Int, aggregate: Int) -> TapLayout {
        TapLayout(anchorInputs: .value(anchor), aggregateInputs: .value(aggregate))
    }

    func testAnEmptyListYieldsNoBuffer() throws {
        XCTAssertTrue(try slices(from: []).isEmpty)
    }
}
