#if !APPSTORE
    import AudioTapLib
    @testable import MeetingTranscriber
    import XCTest

    /// Covers the capture-fault fields of the `/state` `channelHealth` object.
    ///
    /// The notification about a dead capture channel is gone the moment it is
    /// posted, and the menu-bar tint says only "quiet", not "broken". This is
    /// the surface a driver script polls and a field diagnosis reads back, and
    /// it carries the evidence next to the verdict: a channel called dead after
    /// ten seconds of silence and one called dead after ten minutes are
    /// different bugs.
    @MainActor
    final class RPCChannelFaultStateTests: XCTestCase {
        private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        func testAHealthyRecordingReportsNoFault() throws {
            let state = try makeRPCTestState()
            let health = state.rpcStateSnapshot().channelHealth
            XCTAssertNil(health.micFault)
            XCTAssertNil(health.appFault)
        }

        func testTheSnapshotFollowsTheReportedFault() throws {
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.appLevelDBFS = -20
            recorder.micLevelDBFS = -120
            recorder.micSignalAges = ChannelHealthHarness.stoppedDelivering
            state.channelHealth.simulateStartForTests()

            state.channelHealth.applyTick(recorder: recorder, now: t0)
            _ = state.channelHealth.applyTick(recorder: recorder, now: t0.addingTimeInterval(300))

            // A hardcoded nil in the builder would fail this.
            let health = state.rpcStateSnapshot().channelHealth
            XCTAssertEqual(health.micFault, "noBuffers")
            XCTAssertNil(health.appFault)
            XCTAssertEqual(try XCTUnwrap(health.micSecondsSinceLastBuffer), 600, accuracy: 0.001)
        }

        func testTheSnapshotDistinguishesTheTwoFaults() throws {
            // The two call for different fixes, so one bit would not do.
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.appLevelDBFS = -20
            recorder.micLevelDBFS = -120
            recorder.micSignalAges = ChannelHealthHarness.deliveringSilence
            state.channelHealth.simulateStartForTests()

            state.channelHealth.applyTick(recorder: recorder, now: t0)
            _ = state.channelHealth.applyTick(recorder: recorder, now: t0.addingTimeInterval(300))

            XCTAssertEqual(state.rpcStateSnapshot().channelHealth.micFault, "digitalSilence")
        }

        /// A stall is not a latch: every new one is told, so the verdict alone
        /// cannot say whether a revival the user tried stalled again. The
        /// count is what a driver or a field diagnosis reads that from (issues
        /// #724, #706).
        func testTheSnapshotCarriesTheMicrophoneStallAndItsCount() throws {
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.appLevelDBFS = -20
            recorder.micLevelDBFS = -120
            recorder.micCaptureStall = MicCaptureStall(isActive: true, count: 2)
            state.channelHealth.simulateStartForTests()

            state.channelHealth.applyTick(recorder: recorder, now: t0)

            let health = state.rpcStateSnapshot().channelHealth
            XCTAssertEqual(health.micFault, "stalled")
            XCTAssertEqual(health.micStallCount, 2)
        }

        /// Zero once the recording is being watched, absent before: "never
        /// stalled" and "not looked at" are different answers.
        func testTheStallCountIsZeroWhileWatchedAndAbsentBefore() throws {
            let state = try makeRPCTestState()
            XCTAssertNil(state.rpcStateSnapshot().channelHealth.micStallCount)

            state.channelHealth.simulateStartForTests()
            state.channelHealth.applyTick(recorder: MockRecorder(), now: t0)

            XCTAssertEqual(state.rpcStateSnapshot().channelHealth.micStallCount, 0)
        }

        func testTheSnapshotCarriesTheLevelsTheVerdictWasReadFrom() throws {
            // The two thresholds that decide the menu-bar tint are levels, and
            // nothing exposed them. Diagnosing why a channel did or did not
            // latch meant inferring the level from the flag it produced, which
            // is backwards and took three runs to settle on real hardware.
            // Distinct values per channel, so a snapshot wired to the wrong one
            // fails instead of coinciding.
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.micLevelDBFS = -72
            recorder.appLevelDBFS = -18
            state.channelHealth.simulateStartForTests()

            state.channelHealth.applyTick(recorder: recorder, now: t0)

            let health = state.rpcStateSnapshot().channelHealth
            XCTAssertEqual(try XCTUnwrap(health.micLevelDBFS), -72, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(health.appLevelDBFS), -18, accuracy: 0.001)
        }

        func testTheLevelsAreAbsentBeforeAnyTick() throws {
            let state = try makeRPCTestState()
            let health = state.rpcStateSnapshot().channelHealth
            XCTAssertNil(health.micLevelDBFS)
            XCTAssertNil(health.appLevelDBFS)
        }

        /// The sensor's live reading (issue #699), beside the latched fault:
        /// the fault waits for the microphone to corroborate, the reading
        /// does not, so a driver can see the sensor without a live call.
        func testTheSnapshotCarriesTheLiveNoiseFloorReading() throws {
            let state = try makeRPCTestState()
            XCTAssertFalse(state.rpcStateSnapshot().channelHealth.appNoiseFloorOnly)
            let recorder = MockRecorder()
            recorder.appCarriesOnlyNoiseFloor = true
            state.channelHealth.simulateStartForTests()

            state.channelHealth.applyTick(recorder: recorder, now: t0)

            let health = state.rpcStateSnapshot().channelHealth
            XCTAssertTrue(health.appNoiseFloorOnly)
            XCTAssertNil(health.appFault, "uncorroborated, so not reported")
        }

        /// Live, as the capture layer reports the session in use (issue #1090):
        /// true while it is on the raw array, false again after a restart back
        /// to 1ch, even though the recording-long latch behind the notice stays.
        func testTheSnapshotShowsTheRawArrayStateLive() throws {
            let state = try makeRPCTestState()
            XCTAssertFalse(state.rpcStateSnapshot().channelHealth.micRawArray)
            let recorder = MockRecorder()
            recorder.micOnRawArray = true
            recorder.micEnteredRawArrayState = true
            state.channelHealth.simulateStartForTests()

            state.channelHealth.applyTick(recorder: recorder, now: t0)
            XCTAssertTrue(state.rpcStateSnapshot().channelHealth.micRawArray)

            recorder.micOnRawArray = false
            state.channelHealth.applyTick(recorder: recorder, now: t0.addingTimeInterval(1))
            XCTAssertFalse(state.rpcStateSnapshot().channelHealth.micRawArray, "back at 1ch")

            XCTAssertFalse(RPCStateSnapshot.ChannelHealth.inactive.micRawArray)
        }

        /// The reading belongs to one recording and clears with its stop.
        func testTheLiveReadingEndsWithTheRecording() throws {
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.micOnRawArray = true
            state.channelHealth.simulateStartForTests()
            state.channelHealth.applyTick(recorder: recorder, now: t0)

            state.channelHealth.stop()

            XCTAssertFalse(state.rpcStateSnapshot().channelHealth.micRawArray)
        }

        /// How often the microphone gave up in this recording. The poll runs
        /// every 100 ms and loses the recorder before its stop, so a give-up in
        /// that last stretch reaches no tick; the stop reports it instead. Kept
        /// after the stop, which is when a driver reads it; what clears it is
        /// pinned in `ChannelHealthIntegrationTests` and
        /// `WatchingControllerChannelFaultTests`.
        func testAGiveUpAfterTheLastTickIsCountedAfterTheStop() throws {
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            state.channelHealth.simulateStartForTests()
            XCTAssertNil(state.rpcStateSnapshot().channelHealth.micGiveUpCount, "not looked at yet")

            state.channelHealth.applyTick(recorder: recorder, now: t0)
            XCTAssertEqual(state.rpcStateSnapshot().channelHealth.micGiveUpCount, 0)

            recorder.micCaptureGaveUp = true
            state.channelHealth.recorderStopped(recorder)
            state.channelHealth.stop()

            XCTAssertEqual(state.rpcStateSnapshot().channelHealth.micGiveUpCount, 1)
        }

        /// A loop that was let go of can finish its stop while a newer
        /// recording runs; its recorder's give-up is not this recording's.
        func testTheStopOfAnotherRecorderLeavesTheCountAlone() throws {
            let state = try makeRPCTestState()
            let current = MockRecorder()
            let other = MockRecorder()
            other.micCaptureGaveUp = true
            state.channelHealth.simulateStartForTests()
            state.channelHealth.applyTick(recorder: current, now: t0)

            state.channelHealth.recorderStopped(other)

            XCTAssertEqual(state.rpcStateSnapshot().channelHealth.micGiveUpCount, 0)
        }

        func testTheInactiveSnapshotCarriesNoFault() {
            let inactive = RPCStateSnapshot.ChannelHealth.inactive
            XCTAssertNil(inactive.micFault)
            XCTAssertNil(inactive.appFault)
            XCTAssertNil(inactive.micSecondsSinceLastBuffer)
            XCTAssertNil(inactive.micStallCount)
            XCTAssertNil(inactive.micGiveUpCount)
            XCTAssertFalse(inactive.appNoiseFloorOnly)
        }
    }
#endif
