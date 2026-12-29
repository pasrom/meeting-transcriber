import CMicInput
import CoreAudio
import XCTest

/// The IO proc, the ring behind it and the gate in front: called directly, so
/// no device is involved.
final class MicInputGateTests: XCTestCase {
    private func makeRing(channels: UInt32 = 1, capacity: UInt32 = 1024) throws -> (ring: OpaquePointer, gate: OpaquePointer) {
        let ring = try XCTUnwrap(MicInputRingCreate(channels, capacity))
        return try (ring, XCTUnwrap(MicInputGateCreate(ring)))
    }

    /// Every slice in the ring, one array per channel, consumed.
    private func drain(_ ring: OpaquePointer, channels: Int = 1) -> [(slice: MicInputSlice, channels: [[Float]])] {
        var found: [(slice: MicInputSlice, channels: [[Float]])] = []
        var slice = MicInputSlice()
        while MicInputRingPeek(ring, &slice) {
            let data = (0 ..< channels).map { channel in
                [Float](unsafeUninitializedCapacity: Int(slice.frames)) { buffer, count in
                    if let base = buffer.baseAddress { MicInputRingCopyChannel(ring, UInt32(channel), base) }
                    count = Int(slice.frames)
                }
            }
            found.append((slice, data))
            MicInputRingConsume(ring)
        }
        return found
    }

    // MARK: - What the IO proc hands on

    func testACallbackArrivesWithItsSamplesAndTheDevicesOwnStamp() throws {
        let (ring, gate) = try makeRing()
        callMicIOProc(gate, streams: [MicInputStream(samples: [0.1, 0.2, 0.3])], hostTime: 777, sampleTime: 4096)

        let found = drain(ring)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.channels, [[0.1, 0.2, 0.3]])
        XCTAssertEqual(found.first?.slice.hostTime, 777)
        XCTAssertEqual(found.first?.slice.sampleTime, 4096)
        XCTAssertEqual(found.first?.slice.sampleTimeValid, true)
    }

    /// A device can spread its channels over several streams, each a buffer of
    /// its own; they are the device's channels in order.
    func testChannelsOfSeveralStreamsAreTakenInOrder() throws {
        let (ring, gate) = try makeRing(channels: 3)
        callMicIOProc(gate, streams: [
            MicInputStream(channels: 2, samples: [1, 2, 10, 20]),
            MicInputStream(channels: 1, samples: [3, 30]),
        ])
        XCTAssertEqual(drain(ring, channels: 3).first?.channels, [[1, 10], [2, 20], [3, 30]])
    }

    func testAStreamWithoutDataIsSilentAndTheOthersStillArrive() throws {
        let (ring, gate) = try makeRing(channels: 2)
        callMicIOProc(gate, streams: [MicInputStream(samples: nil), MicInputStream(samples: [5, 6])])
        XCTAssertEqual(drain(ring, channels: 2).first?.channels, [[0, 0], [5, 6]])
    }

    /// The device switched its layout under the running IO proc: writing the
    /// new one through the old channel count would shift samples between
    /// channels, or past the end of the ring.
    func testACallbackInAnotherLayoutIsDroppedAndCounted() throws {
        let (ring, gate) = try makeRing(channels: 1)
        callMicIOProc(gate, streams: [MicInputStream(channels: 3, samples: [1, 2, 3, 4, 5, 6])])
        callMicIOProc(gate, streams: [MicInputStream(samples: [1, 2]), MicInputStream(samples: [1])])
        XCTAssertTrue(drain(ring).isEmpty)
        XCTAssertEqual(MicInputRingRejectedCallbacks(ring), 2)
    }

    func testTheRingWrapsWithoutLosingOrMixingSamples() throws {
        let (ring, gate) = try makeRing(channels: 2, capacity: 5)
        for round in 0 ..< 20 {
            let base = Float(round * 10)
            callMicIOProc(gate, streams: [
                MicInputStream(channels: 2, samples: [base, -base, base + 1, -base - 1, base + 2, -base - 2]),
            ])
            XCTAssertEqual(
                drain(ring, channels: 2).first?.channels,
                [[base, base + 1, base + 2], [-base, -base - 1, -base - 2]], "round \(round)",
            )
        }
    }

    /// A consumer that is too far behind costs the newest audio, whole
    /// callbacks of it, never what is already waiting.
    func testAFullRingDropsTheNewCallbackAndCountsIt() throws {
        let (ring, gate) = try makeRing(capacity: 4)
        callMicIOProc(gate, streams: [MicInputStream(samples: [1, 2, 3])])
        callMicIOProc(gate, streams: [MicInputStream(samples: [4, 5])])
        XCTAssertEqual(drain(ring).map(\.channels), [[[1, 2, 3]]])
        XCTAssertEqual(MicInputRingDroppedFrames(ring), 2)

        callMicIOProc(gate, streams: [MicInputStream(samples: [6, 7])])
        XCTAssertEqual(drain(ring).map(\.channels), [[[6, 7]]], "it takes audio again once there is room")
    }

    /// The HAL's header does not say it cannot happen.
    /// Where in the stream audio is missing: at the slice after it, once.
    func testASliceSaysWhatWasLostRightBeforeIt() throws {
        let ring = try makeRing(capacity: 4)
        func call(_ frames: Int) {
            callMicIOProc(ring.gate, streams: [MicInputStream(samples: [Float](repeating: 1, count: frames))])
        }
        call(4)
        call(2)
        call(3)
        XCTAssertEqual(drain(ring.ring).map(\.slice.lostFrames), [0], "it was whole up to the first")
        call(1)
        call(1)
        XCTAssertEqual(drain(ring.ring).map(\.slice.lostFrames), [5, 0])
    }

    func testACallbackWithoutBuffersOrATimeIsIgnored() throws {
        let (ring, gate) = try makeRing()
        callMicIOProcWithoutInput(gate)
        XCTAssertTrue(drain(ring).isEmpty)
        XCTAssertEqual(MicInputRingRejectedCallbacks(ring), 0)
    }

    func testAWaitingConsumerIsWokenByACallbackAndByAWake() throws {
        let (ring, gate) = try makeRing()
        XCTAssertFalse(MicInputRingWait(ring, 1), "nothing arrived")
        callMicIOProc(gate, streams: [MicInputStream(samples: [1])])
        XCTAssertTrue(MicInputRingWait(ring, 5000), "a callback signals")
        MicInputRingWake(ring)
        XCTAssertTrue(MicInputRingWait(ring, 5000), "a wake signals")
    }

    // MARK: - Teardown

    /// The HAL may call once more after it was told to stop. The ring is
    /// already freed then, so touching it would be a use after free.
    func testACallbackAfterTheCloseTouchesNothing() throws {
        let (ring, gate) = try makeRing()
        XCTAssertTrue(MicInputGateClose(gate, 1_000_000_000))
        XCTAssertNil(MicInputGateEnter(gate), "the gate is shut")

        XCTAssertEqual(callMicIOProc(gate, streams: [MicInputStream(samples: [1, 2])]), noErr)
        XCTAssertTrue(drain(ring).isEmpty, "a late callback writes nothing")

        MicInputRingDestroy(ring)
        callMicIOProc(gate, streams: [MicInputStream(samples: [1, 2])])
    }

    func testTheCloseIsNotCertainWhileACallbackIsInside() throws {
        let (ring, gate) = try makeRing()
        XCTAssertEqual(MicInputGateEnter(gate), ring)

        XCTAssertFalse(MicInputGateClose(gate, 20_000_000), "one is still inside, so the ring may not be freed")

        MicInputGateLeave(gate)
        XCTAssertTrue(MicInputGateClose(gate, 0), "certain once it left")
    }

    func testTheCloseWaitsForTheCallbackInside() throws {
        let gate = try makeRing().gate
        XCTAssertNotNil(MicInputGateEnter(gate))
        let left = TestFlag()
        nonisolated(unsafe) let shared = gate
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            left.set()
            MicInputGateLeave(shared)
        }
        XCTAssertTrue(MicInputGateClose(gate, 10_000_000_000))
        XCTAssertTrue(left.isSet, "the close returned before the callback was out")
    }

    /// Callbacks hammering the gate from another thread while it closes and
    /// the ring is freed at once: the sanitizers see any touch after that.
    func testClosingUnderRunningCallbacksIsSafe() throws {
        for _ in 0 ..< 200 {
            let (ring, gate) = try makeRing(capacity: 64)
            nonisolated(unsafe) let shared = gate
            let stop = TestFlag()
            let done = DispatchGroup()
            let running = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInteractive).async(group: done) {
                callMicIOProc(shared, streams: [MicInputStream(samples: [1, 2, 3])])
                running.signal()
                while !stop.isSet {
                    callMicIOProc(shared, streams: [MicInputStream(samples: [1, 2, 3])])
                }
            }
            running.wait()
            XCTAssertTrue(MicInputGateClose(gate, 5_000_000_000))
            MicInputRingDestroy(ring)
            stop.set()
            done.wait()
        }
    }

    /// As many channels in all as the ring has, but one stream is empty: the
    /// copy goes by one length and would read past the end of the other.
    func testStreamsOfDifferentLengthsAreRejectedInEitherOrder() throws {
        let empty = MicInputStream(samples: [])
        let full = MicInputStream(samples: [1, 2])
        for streams in [[empty, full], [full, empty], [full, MicInputStream(samples: [1])]] {
            let (ring, gate) = try makeRing(channels: 2)
            callMicIOProc(gate, streams: streams)
            XCTAssertTrue(drain(ring, channels: 2).isEmpty)
            XCTAssertEqual(MicInputRingRejectedCallbacks(ring), 1)
        }
    }

    func testFewerChannelsThanTheRingHasAreRejected() throws {
        let (ring, gate) = try makeRing(channels: 2)
        callMicIOProc(gate, streams: [MicInputStream(samples: [1, 2])])
        XCTAssertTrue(drain(ring, channels: 2).isEmpty)
        XCTAssertEqual(MicInputRingRejectedCallbacks(ring), 1)
    }

    /// Nothing can be told from it about a gap.
    func testASampleTimeThatIsNoNumberIsNotValid() throws {
        let (ring, gate) = try makeRing()
        for time in [Double.nan, .infinity] {
            callMicIOProc(gate, streams: [MicInputStream(samples: [1])], sampleTime: time)
        }
        XCTAssertEqual(drain(ring).map(\.slice.sampleTimeValid), [false, false])
    }

    /// What was said while muted is told by when it was captured, so a
    /// callback without a stamp gets the time it arrived at, not the time
    /// somebody reads it.
    func testACallbackWithoutAHostTimeGetsTheTimeOfItsArrival() throws {
        let (ring, gate) = try makeRing()
        let before = mach_absolute_time()
        callMicIOProc(gate, streams: [MicInputStream(samples: [1])], hostTime: 0, flags: .sampleTimeValid)
        let after = mach_absolute_time()
        let slice = try XCTUnwrap(drain(ring).first).slice
        XCTAssertTrue((before ... after).contains(slice.hostTime))
    }
}
