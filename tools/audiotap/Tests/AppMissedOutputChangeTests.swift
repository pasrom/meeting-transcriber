@testable import AudioTapLib
import CoreAudio
import os
import XCTest

/// A change of the default output between an attempt's reading of it and its
/// adoption. The listener reports it while the restart is under way, where it
/// is ignored, so only a second look finds it. The attempt is a stand-in that
/// builds a session on the output it reads; restart path, coordinator and
/// arbiter are real.
@available(macOS 14.2, *)
final class AppMissedOutputChangeTests: XCTestCase {
    /// The default output, and which one each attempt built its tap on.
    private final class Output: Sendable {
        private struct State {
            var current = "speakers"
            var builtOn: [String] = []
            /// The default after each attempt has read it, by attempt; the last
            /// one goes on for good.
            var movesTo: [String] = []
            var reads = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var builtOn: [String] {
            state.withLock(\.builtOn)
        }

        var reads: Int {
            state.withLock(\.reads)
        }

        /// The default moves on after each of the coming attempts read it.
        func move(during attempts: [String]) {
            state.withLock { $0.movesTo = attempts }
        }

        func read() -> String? {
            state.withLock { state in
                state.reads += 1
                return state.current
            }
        }

        func build() -> AppTapSession {
            let (uid, number) = state.withLock { state in
                let uid = state.current
                state.builtOn.append(uid)
                if !state.movesTo.isEmpty { state.current = state.movesTo.removeFirst() }
                return (uid, state.builtOn.count)
            }
            let session = AppTapSession(tapID: AudioObjectID(number), outputUID: uid, hal: AppTapSessionHAL(
                stopDevice: { _, _ in }, destroyIOProc: { _, _ in }, destroyAggregate: { _ in }, destroyTap: { _ in },
            )) {}
            session.attach(aggregateID: AudioObjectID(100 + number), resolvedSampleRate: 48000)
            return session
        }
    }

    private let output = Output()

    private func makeCapture() -> AppAudioCapture {
        let (attempt, read): (() throws -> AppTapSession?, @Sendable () -> String?) =
            ({ [output] in output.build() }, { [output] in output.read() })
        let capture = AppAudioCapture(
            pids: [1], outputFileDescriptor: nil, attemptBody: attempt, readDefaultOutputUID: read,
        )
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01)
        return capture
    }

    /// Until the look that is under way has been made and judged. The barrier
    /// waits for its read, which has put the judgement on the main queue by then.
    private func finishTheLook() {
        AppAudioCapture.missedOutputQueue.sync(flags: .barrier) {}
        let judged = expectation(description: "the main queue got to it")
        DispatchQueue.main.async { judged.fulfill() }
        wait(for: [judged], timeout: 10)
    }

    /// Until no restart is under way and the look after the last one found
    /// nothing to do. A look starts in the same step in which a restart ends.
    private func settle(_ capture: AppAudioCapture) {
        let deadline = Date().addingTimeInterval(30)
        repeat {
            while capture.deviceChangeCoordinator.state != .idle, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            finishTheLook()
        } while capture.deviceChangeCoordinator.state != .idle && Date() < deadline
        XCTAssertEqual(capture.deviceChangeCoordinator.state, .idle, "the restarts did not end")
    }

    private func restarts(_ capture: AppAudioCapture) -> Int {
        capture.eventLog.snapshot().events.count { $0.detail == .restart(.outputDeviceChange) }
    }

    func testAChangeDuringARestartGetsATapOnTheNewOutput() throws {
        let capture = makeCapture()
        try capture.start()
        defer { capture.stop() }
        output.move(during: ["headset"])

        capture.handleOutputDeviceChanged()
        settle(capture)

        XCTAssertEqual(output.builtOn, ["speakers", "speakers", "headset"])
        XCTAssertEqual(restarts(capture), 2)
    }

    /// The look compares against this, and does nothing without it. The tap is
    /// built the way production builds one.
    func testABuiltTapKnowsTheOutputItWasBuiltOn() throws {
        let capture = ScriptedTap().makeCapture(writingTo: nil)
        try capture.start()
        defer { capture.stop() }

        XCTAssertEqual(capture.tapSession?.outputUID, "scripted")
    }

    /// One look per restart, and nothing more when it finds no change.
    func testARestartWithoutAChangeIsNotFollowedByAnother() throws {
        let capture = makeCapture()
        try capture.start()
        defer { capture.stop() }

        capture.handleOutputDeviceChanged()
        let readsForTheEvent = output.reads
        settle(capture)

        XCTAssertEqual(output.builtOn, ["speakers", "speakers"])
        XCTAssertEqual(output.reads, readsForTheEvent + 1)
    }

    /// An output that moves in every attempt ends the row, and the tap built
    /// last stays in use.
    func testAnOutputThatNeverSettlesDoesNotRestartForGood() throws {
        let capture = makeCapture()
        try capture.start()
        defer { capture.stop() }
        output.move(during: (1 ... 20).map { "output \($0)" })

        capture.handleOutputDeviceChanged()
        settle(capture)

        XCTAssertEqual(output.builtOn.count, 2 + AppAudioCapture.maxMissedOutputRebuilds)
        XCTAssertTrue(capture.isRunning)
    }

    /// The limit is for one row: a check that finds the output unchanged gives
    /// the next change its rebuilds back.
    func testTheLimitStartsAgainOnceTheOutputSettled() throws {
        let capture = makeCapture()
        try capture.start()
        defer { capture.stop() }

        for round in 1 ... AppAudioCapture.maxMissedOutputRebuilds + 1 {
            output.move(during: ["round \(round)"])
            capture.handleOutputDeviceChanged()
            settle(capture)
            XCTAssertEqual(output.builtOn.last, "round \(round)")
        }
    }

    /// At the first start the listener comes after the tap.
    func testAChangeBeforeTheListenerExistsGetsATapOnTheNewOutput() {
        let read: @Sendable () -> String? = { [output] in output.read() }
        // No attempt, as in production: one that stands in turns the listener off.
        let capture = AppAudioCapture(
            pids: [], outputFileDescriptor: nil, attemptBody: nil, readDefaultOutputUID: read,
        )
        // Never due: its attempt would be the real one.
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 3600)
        output.move(during: ["headset"])
        capture.install(output.build())
        capture.isRunning = true
        capture.installOutputDeviceChangeListener { _ in {} }
        finishTheLook()
        capture.stop()

        XCTAssertEqual(
            capture.eventLog.snapshot().events.map(\.detail.kind), ["outputDeviceChange", "restart"],
            "nobody else reported the change",
        )
        XCTAssertEqual(restarts(capture), 1)
    }
}
