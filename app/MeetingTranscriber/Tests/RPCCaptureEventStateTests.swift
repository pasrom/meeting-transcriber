#if !APPSTORE
    import AudioTapLib
    @testable import MeetingTranscriber
    import XCTest

    /// `/state`'s `channelHealth.events` (issue #1108): the recording's capture
    /// event log, served from the tick, kept past the stop like
    /// `micGiveUpCount`, and encoded as flat JSON objects without device UIDs.
    @MainActor
    final class RPCCaptureEventStateTests: XCTestCase {
        private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        private func snapshot(_ events: [CaptureEvent], dropped: Int = 0) -> CaptureEventLogSnapshot {
            CaptureEventLogSnapshot(events: events, dropped: dropped)
        }

        private let restart = CaptureEvent(
            channel: .mic, detail: .restart(.defaultInputChange), wallSeconds: 12.34567, trackSeconds: 12.1,
        )
        private let giveUp = CaptureEvent(channel: .mic, detail: .giveUp, wallSeconds: 20, trackSeconds: 19)

        func testEventsAreAbsentBeforeTheFirstTickAndServedFromIt() throws {
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.captureEvents = snapshot([restart], dropped: 4)
            state.channelHealth.simulateStartForTests()
            XCTAssertNil(state.rpcStateSnapshot().channelHealth.events, "not looked at yet")

            state.channelHealth.applyTick(recorder: recorder, now: t0)

            let health = state.rpcStateSnapshot().channelHealth
            XCTAssertEqual(health.events, [RPCStateSnapshot.CaptureEventEntry(restart)])
            XCTAssertEqual(health.eventsDropped, 4)
        }

        /// An event after the last tick, a give-up right before the stop say,
        /// reaches `/state` through the stop's report and stays after it.
        func testAnEventAfterTheLastTickIsServedAfterTheStop() throws {
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.captureEvents = snapshot([restart])
            state.channelHealth.simulateStartForTests()
            state.channelHealth.applyTick(recorder: recorder, now: t0)

            recorder.captureEvents = snapshot([restart, giveUp])
            state.channelHealth.recorderStopped(recorder)
            state.channelHealth.stop()

            XCTAssertEqual(
                state.rpcStateSnapshot().channelHealth.events?.map(\.kind), ["restart", "giveUp"],
            )
        }

        func testTheStopOfAnotherRecorderLeavesTheEventsAlone() throws {
            let state = try makeRPCTestState()
            let current = MockRecorder()
            let other = MockRecorder()
            other.captureEvents = snapshot([giveUp])
            state.channelHealth.simulateStartForTests()
            state.channelHealth.applyTick(recorder: current, now: t0)

            state.channelHealth.recorderStopped(other)

            XCTAssertEqual(state.rpcStateSnapshot().channelHealth.events, [])
        }

        func testTheNextRecordingAttemptClearsTheEvents() throws {
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.captureEvents = snapshot([giveUp])
            state.channelHealth.simulateStartForTests()
            state.channelHealth.applyTick(recorder: recorder, now: t0)
            state.channelHealth.stop()

            state.channelHealth.forgetLastRecording()

            XCTAssertNil(state.rpcStateSnapshot().channelHealth.events)
            XCTAssertNil(state.rpcStateSnapshot().channelHealth.eventsDropped)
        }

        /// A tick copies the events only when the recorder's log moved: an
        /// idle recording costs no copy at ten ticks a second.
        func testATickCopiesTheEventsOnlyWhenTheLogMoved() throws {
            let state = try makeRPCTestState()
            let recorder = MockRecorder()
            recorder.captureEvents = snapshot([restart])
            state.channelHealth.simulateStartForTests()

            state.channelHealth.applyTick(recorder: recorder, now: t0)
            state.channelHealth.applyTick(recorder: recorder, now: t0)
            XCTAssertEqual(recorder.captureEventsReads, 1, "the second tick found the same version")

            recorder.captureEvents = snapshot([restart, giveUp])
            state.channelHealth.applyTick(recorder: recorder, now: t0)
            XCTAssertEqual(recorder.captureEventsReads, 2)
            XCTAssertEqual(state.rpcStateSnapshot().channelHealth.events?.map(\.kind), ["restart", "giveUp"])
        }

        func testTheInactiveSnapshotCarriesNoEvents() {
            XCTAssertNil(RPCStateSnapshot.ChannelHealth.inactive.events)
            XCTAssertNil(RPCStateSnapshot.ChannelHealth.inactive.eventsDropped)
        }

        /// The wire shape: one flat object per event with only the keys its
        /// kind has, times rounded to milliseconds, and device fields that are
        /// the log's tokens rather than the UIDs it was handed.
        func testAnEventEncodesAsAFlatObjectWithOnlyItsOwnKeys() throws {
            let log = CaptureEventLog()
            let uid = "AC-3E-B1-55-0F-2A:input"
            let token = try XCTUnwrap(log.deviceToken(forUID: uid))
            let events = [
                restart,
                CaptureEvent(
                    channel: .app, detail: .outputDeviceChange(deviceBefore: nil, deviceAfter: token),
                    wallSeconds: 1, trackSeconds: nil,
                ),
                CaptureEvent(
                    channel: .app, detail: .resamplerRebuilt(rateBefore: 48000, rateAfter: 24000),
                    wallSeconds: 2, trackSeconds: nil,
                ),
                CaptureEvent(channel: .app, detail: .writeFailed(errorCode: ENOSPC), wallSeconds: 3, trackSeconds: nil),
                CaptureEvent(channel: .app, detail: .writeResumed(lostSeconds: 4.56789), wallSeconds: 4, trackSeconds: nil),
            ]

            let data = try JSONEncoder().encode(events.map(RPCStateSnapshot.CaptureEventEntry.init))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])

            XCTAssertEqual(Set(json[0].keys), ["channel", "kind", "wallSeconds", "trackSeconds", "reason"])
            XCTAssertEqual(json[0]["channel"] as? String, "mic")
            XCTAssertEqual(json[0]["reason"] as? String, "defaultInputChange")
            XCTAssertEqual(json[0]["wallSeconds"] as? Double, 12.346)
            XCTAssertEqual(Set(json[1].keys), ["channel", "kind", "wallSeconds", "deviceAfter"])
            XCTAssertEqual(json[1]["deviceAfter"] as? String, token)
            XCTAssertEqual(json[2]["sampleRateBefore"] as? Double, 48000)
            XCTAssertEqual(json[2]["sampleRateAfter"] as? Double, 24000)
            XCTAssertEqual(json[3]["kind"] as? String, "writeFailed")
            XCTAssertEqual(json[3]["errorCode"] as? Int, 28)
            XCTAssertEqual(Set(json[3].keys), ["channel", "kind", "wallSeconds", "errorCode"])
            XCTAssertEqual(json[4]["kind"] as? String, "writeResumed")
            XCTAssertEqual(json[4]["lostSeconds"] as? Double, 4.568)
            XCTAssertEqual(Set(json[4].keys), ["channel", "kind", "wallSeconds", "lostSeconds"])
            XCTAssertFalse(try XCTUnwrap(String(data: data, encoding: .utf8)).contains("3E-B1"))
        }
    }
#endif
