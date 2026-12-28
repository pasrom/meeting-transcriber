@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// What the user hears of the length limit of a manual recording, driven
/// through `WatchLoop.startMicrophoneRecording` with the production limit and a
/// clock that stops where the test tells it to.
@MainActor
final class ManualRecordingLimitTests: XCTestCase {
    private static let hour: TimeInterval = 3600

    /// Virtual time that runs up to `end` and waits there.
    @MainActor
    private final class Clock {
        static let start = Date(timeIntervalSince1970: 1_000_000)
        private(set) var now = start
        private var end = start
        /// Set while a sleeper waits for more time: the poll at `now` is over.
        private(set) var isAtRest = false

        var elapsed: TimeInterval {
            now.timeIntervalSince(Self.start)
        }

        func run(to elapsed: TimeInterval) {
            end = Self.start.addingTimeInterval(elapsed)
            isAtRest = false
        }

        /// The Mac slept until then: the clock is there, the next poll is not.
        func wake(at elapsed: TimeInterval) {
            now = Self.start.addingTimeInterval(elapsed)
        }

        func sleep(for interval: TimeInterval) async throws {
            while now.addingTimeInterval(interval) > end {
                isAtRest = true
                try await Task.sleep(for: .milliseconds(1))
            }
            now = now.addingTimeInterval(interval)
            await Task.yield()
        }
    }

    /// Records the offers and holds each one open until it is answered or
    /// taken back.
    private final class OfferNotifier: AppNotifying {
        private(set) var notices: [(title: String, body: String, urgency: NotificationUrgency)] = []
        private(set) var offers: [String] = []
        private(set) var takenBack = 0
        var answersYes = false
        /// The yes was given, but is still on its way when the offer ends.
        var answersYesOnceTakenBack = false
        /// Keeps the answer to an offer taken back on its way.
        var holdsTheAnswer = false

        func notify(title: String, body: String, urgency: NotificationUrgency) {
            notices.append((title, body, urgency))
        }

        @MainActor
        func offerToKeepRecording(title _: String, body: String) async -> Bool {
            offers.append(body)
            while !answersYes {
                do {
                    try await Task.sleep(for: .milliseconds(1))
                } catch {
                    takenBack += 1
                    while holdsTheAnswer {
                        await Task.yield()
                    }
                    return answersYesOnceTakenBack
                }
            }
            answersYes = false
            return true
        }
    }

    private let clock = Clock()
    private let notifier = OfferNotifier()
    private let recorder = MockRecorder()

    /// With `isAppAlive` it records an app, otherwise the microphone alone.
    private func startRecording(
        notifier: (any AppNotifying)? = nil, recorder: (any RecordingProvider)? = nil, isAppAlive: (() -> Bool)? = nil,
    ) async throws -> WatchLoop {
        let recorder = recorder ?? self.recorder
        self.recorder.mixPath = URL(fileURLWithPath: "/tmp/test_mix.wav")
        let loop = WatchLoop(
            recorderFactory: { recorder },
            pollInterval: 60,
            notifier: notifier ?? self.notifier,
            nowProvider: { [clock] in clock.now },
            sleepProvider: { [clock] in try await clock.sleep(for: $0) },
            pidAliveCheck: { _ in isAppAlive?() ?? false },
        )
        loop.permissionChecker = { HealthCheckResult(screenRecording: .healthy, microphone: .healthy) }
        if isAppAlive == nil {
            try await loop.startMicrophoneRecording()
        } else {
            try await loop.startManualRecording(pid: 1234, appName: "Chrome", title: "Meeting")
        }
        return loop
    }

    /// Returns once the poll at `elapsed` is over, so what it decided is done.
    /// A question it asks reaches the notifier in a task of its own.
    private func run(to elapsed: TimeInterval) async {
        clock.run(to: elapsed)
        await waitFor { self.clock.isAtRest }
        XCTAssertEqual(clock.elapsed, elapsed)
    }

    private func waitForOffers(_ count: Int) async {
        await waitFor { self.notifier.offers.count >= count }
    }

    // MARK: - The policy

    func testTheLimitIsNearForItsLastQuarterOfAnHour() {
        let limit = 4 * Self.hour
        XCTAssertFalse(ManualRecordingMonitorPolicy.isNearLimit(elapsed: limit - 901, maxDuration: limit))
        XCTAssertTrue(ManualRecordingMonitorPolicy.isNearLimit(elapsed: limit - 900, maxDuration: limit))
        XCTAssertFalse(ManualRecordingMonitorPolicy.isNearLimit(elapsed: 10, maxDuration: 100))
    }

    // MARK: - The recording

    func testAForgottenRecordingStopsAndSaysSo() async throws {
        let loop = try await startRecording()

        await run(to: 3 * Self.hour)
        XCTAssertTrue(notifier.offers.isEmpty)
        XCTAssertNil(loop.manualRecordingLimit?.endsAt)

        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)
        XCTAssertEqual(notifier.offers.count, 1, "asked once, not at every poll")
        XCTAssertEqual(notifier.offers.first?.contains("4 hours"), true, notifier.offers.first ?? "")
        XCTAssertEqual(loop.manualRecordingLimit?.endsAt, Clock.start.addingTimeInterval(4 * Self.hour))
        XCTAssertFalse(recorder.stopCalled)

        clock.run(to: 5 * Self.hour)
        await waitFor { loop.state == .idle }
        XCTAssertTrue(recorder.stopCalled)
        XCTAssertNil(loop.manualRecordingLimit?.endsAt, "the menu offers nothing for a recording that is over")
        XCTAssertEqual(notifier.notices.map(\.title), [ManualRecordingLimit.reachedTitle])
        XCTAssertEqual(notifier.notices.first?.urgency, .timeSensitive)
        XCTAssertEqual(notifier.notices.first?.body.contains("4 hours"), true, notifier.notices.first?.body ?? "")
        await waitFor { self.notifier.takenBack == 1 }
        XCTAssertEqual(notifier.takenBack, 1, "the offer is gone with the recording")
        XCTAssertEqual(notifier.offers.count, 1)
        // The recording is over before its monitor is.
        await waitFor { loop.manualRecordingLimit == nil }
        XCTAssertNil(loop.manualRecordingLimit)
    }

    func testAYesInTheNotificationKeepsTheRecordingForAsLongAgain() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)
        notifier.answersYes = true
        await waitFor { loop.manualRecordingLimit?.endsAt == nil }

        await run(to: 7 * Self.hour)
        XCTAssertFalse(recorder.stopCalled)
        XCTAssertEqual(loop.state, .recording)
        XCTAssertTrue(notifier.notices.isEmpty)
        XCTAssertEqual(notifier.offers.count, 1)

        await run(to: 7.9 * Self.hour)
        await waitForOffers(2)
        XCTAssertEqual(notifier.offers.count, 2, "asked again before the new end")

        clock.run(to: 9 * Self.hour)
        await waitFor { loop.state == .idle }
        XCTAssertEqual(notifier.notices.map(\.title), [ManualRecordingLimit.reachedTitle])
        XCTAssertEqual(notifier.notices.first?.body.contains("8 hours"), true, notifier.notices.first?.body ?? "")
    }

    func testAYesInTheLastMomentCounts() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)
        notifier.answersYesOnceTakenBack = true

        await run(to: 5 * Self.hour)
        XCTAssertEqual(notifier.takenBack, 1)
        XCTAssertEqual(loop.state, .recording)
        XCTAssertFalse(recorder.stopCalled)
        XCTAssertTrue(notifier.notices.isEmpty)
        // The poll that found the limit passed came a minute after it.
        XCTAssertEqual(loop.manualRecordingLimit?.allowed, 8 * Self.hour + 60)
        await loop.stopManualRecording()
    }

    /// The lid was closed over the limit, and the yes comes before the first
    /// poll after it: counted from the limit it would be used up already.
    func testAYesAfterALongSleepCountsFromThen() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)
        clock.wake(at: 8.5 * Self.hour)
        notifier.answersYes = true
        await waitFor { loop.manualRecordingLimit?.endsAt == nil }
        XCTAssertEqual(loop.manualRecordingLimit?.allowed, 12.5 * Self.hour)

        await run(to: 9 * Self.hour)
        XCTAssertEqual(loop.state, .recording)
        XCTAssertFalse(recorder.stopCalled)
        XCTAssertTrue(notifier.notices.isEmpty)
        await loop.stopManualRecording()
    }

    func testAStopWhileTheLastAnswerIsAwaitedIsNotReportedAsTheLimit() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)
        notifier.holdsTheAnswer = true
        clock.run(to: 5 * Self.hour)
        await waitFor { self.notifier.takenBack == 1 }
        XCTAssertEqual(loop.state, .recording)

        await loop.stopManualRecording()
        notifier.holdsTheAnswer = false
        await waitFor { loop.manualRecordingLimit == nil }
        XCTAssertNil(loop.manualRecordingLimit, "the monitor is done")
        XCTAssertTrue(notifier.notices.isEmpty, "the user ended it")
    }

    func testALateYesForTheLastRecordingDoesNotReachTheNextOne() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)
        let last = try XCTUnwrap(loop.manualRecordingLimit)
        notifier.holdsTheAnswer = true
        notifier.answersYesOnceTakenBack = true
        clock.run(to: 5 * Self.hour)
        await waitFor { self.notifier.takenBack == 1 }
        await loop.stopManualRecording()

        try await loop.startMicrophoneRecording()
        await waitFor { loop.manualRecordingLimit !== last }
        let next = try XCTUnwrap(loop.manualRecordingLimit)
        notifier.holdsTheAnswer = false
        await waitFor { last.allowed > 4 * Self.hour }
        XCTAssertGreaterThan(last.allowed, 4 * Self.hour, "the yes has arrived")
        await run(to: 6 * Self.hour)

        XCTAssertIdentical(loop.manualRecordingLimit, next, "its offer must still be reachable")
        XCTAssertEqual(next.allowed, 4 * Self.hour)
        XCTAssertNil(next.endsAt)
        XCTAssertEqual(loop.state, .recording)
        XCTAssertTrue(notifier.notices.isEmpty)
        await loop.stopManualRecording()
    }

    /// The mix of the ended recording can take a minute: no offer to keep it on.
    func testTheOfferIsGoneOnceTheRecordedAppHasQuit() async throws {
        let slow = SlowMixRecorder()
        var isAlive = true
        let loop = try await startRecording(recorder: slow) { isAlive }
        await run(to: 3.8 * Self.hour)
        await waitForOffers(1)
        isAlive = false
        clock.run(to: 3.9 * Self.hour)
        await waitFor { slow.mixesStarted == 1 }

        XCTAssertNotNil(loop.manualRecordingLimit)
        XCTAssertNil(loop.manualRecordingLimit?.endsAt)
        await waitFor { self.notifier.takenBack == 1 }
        XCTAssertEqual(notifier.takenBack, 1)
        XCTAssertEqual(slow.mixesFinished, 0)
        slow.gate.release()
        await waitFor { loop.state == .idle }
        XCTAssertTrue(notifier.notices.isEmpty)
    }

    func testAYesInTheMenuAndInTheNotificationIsOne() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)
        notifier.answersYesOnceTakenBack = true

        loop.manualRecordingLimit?.keepRecording()
        await waitFor { self.notifier.takenBack == 1 }
        // Past the notification's answer: the polls up to here ran after it.
        await run(to: 5 * Self.hour)
        XCTAssertEqual(loop.manualRecordingLimit?.allowed, 8 * Self.hour)
        await loop.stopManualRecording()
    }

    func testAYesInTheMenuTakesTheNotificationBackAndCountsOnce() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)

        loop.manualRecordingLimit?.keepRecording()
        loop.manualRecordingLimit?.keepRecording()
        await waitFor { self.notifier.takenBack == 1 }

        XCTAssertEqual(notifier.takenBack, 1)
        XCTAssertNil(loop.manualRecordingLimit?.endsAt)
        XCTAssertEqual(loop.manualRecordingLimit?.allowed, 8 * Self.hour)
        await loop.stopManualRecording()
    }

    func testStoppingTheRecordingTakesTheOfferBack() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)

        await loop.stopManualRecording()
        await waitFor { self.notifier.takenBack == 1 }

        XCTAssertEqual(notifier.takenBack, 1)
        XCTAssertNil(loop.manualRecordingLimit)
        XCTAssertTrue(notifier.notices.isEmpty, "nothing ended by itself")
    }

    func testANotifierThatCannotAskStillTells() async throws {
        let plain = RecordingNotifier()
        let loop = try await startRecording(notifier: plain)
        await run(to: 3.9 * Self.hour)
        await waitFor { !plain.calls.isEmpty }

        XCTAssertEqual(plain.calls.map(\.title), [ManualRecordingLimit.nearTitle])
        XCTAssertEqual(plain.calls.first?.urgency, .timeSensitive)
        XCTAssertNotNil(loop.manualRecordingLimit?.endsAt, "the menu still offers it")
        await loop.stopManualRecording()
    }

    // MARK: - The menu's way to it

    func testTheMenuReadsAndAnswersTheOfferOfTheRunningLoop() async throws {
        let loop = try await startRecording()
        await run(to: 3.9 * Self.hour)
        await waitForOffers(1)
        let state = try makeIsolatedAppState()
        state.watching.watchLoop = loop

        XCTAssertEqual(state.recordingStopsAt, Clock.start.addingTimeInterval(4 * Self.hour))
        state.keepRecording()
        XCTAssertNil(state.recordingStopsAt)
        XCTAssertEqual(loop.manualRecordingLimit?.allowed, 8 * Self.hour)
        await loop.stopManualRecording()
    }
}
