@testable import Audio
@testable import AudioTapLib
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// A stopped recording whose app track the disk has not taken yet. The audio
/// that is missing exists only in the process, so whoever reads or deletes the
/// file, and a quit, waits for it.
@MainActor
final class UnfinishedTrackTests: XCTestCase {
    private static let second = [Float](repeating: 0.2, count: 16000)

    /// Finished at the end at the latest: the list is the process's, and a quit
    /// in another test would wait for it.
    private func makeTrack(_ file: URL) -> UnfinishedTrack {
        let track = UnfinishedTrack(file: file)
        addTeardownBlock { if UnfinishedTrack.includes(file) { track.finish() } }
        return track
    }

    // MARK: - The mix

    /// Made too early, the mix would lack the rest, and the raw temp is deleted with it.
    func testTheMixWaitsForTheRestOfTheAppTrack() async throws {
        let dir = try makeTempDirectory(prefix: "unfinished_mix")
        let session = FakeCaptureSession()
        let recorder = DualSourceRecorder(recordingsDir: dir) { configuration in
            session.lastConfiguration = configuration
            return session
        }
        try recorder.start(source: .appOnly(pid: 999_999))
        let temp = try XCTUnwrap(session.lastConfiguration?.appOutputURL)
        try writeRawFloat32(Self.second, to: temp)
        let track = makeTrack(temp)
        session.appTrack = temp
        session.unfinishedTracks = [track]

        let stop = Task { try await recorder.stopOffMain() }
        // Runs only because the main thread is free while the stop waits.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(recorder.isRecording, "precondition: the stop has begun")
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path))
        try writeRawFloat32(Self.second + Self.second, to: temp)
        track.finish()

        let recording = try await stop.value
        XCTAssertEqual(try XCTUnwrap(AudioMixer.duration(of: recording.mixPath)), 2, accuracy: 0.01)
    }

    /// The stop that cannot wait makes no mix, and leaves the track for the recovery.
    func testTheStopThatDoesNotWaitMakesNoMix() throws {
        let dir = try makeTempDirectory(prefix: "unfinished_sync")
        let session = FakeCaptureSession()
        let recorder = DualSourceRecorder(recordingsDir: dir) { _ in session }
        try recorder.start(source: .appOnly(pid: 999_999))
        let temp = dir.appendingPathComponent("app.tmp")
        try writeRawFloat32(Self.second, to: temp)
        session.appTrack = temp
        session.unfinishedTracks = [makeTrack(temp)]

        XCTAssertThrowsError(try recorder.stop())

        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasSuffix(RecordingFileSuffix.mix) }, "\(names)")
    }

    /// The last offset between the tracks goes to the disk that hangs, so not
    /// on the main thread, and not only after the wait: a forced quit ends that.
    func testTheMarkerIsWrittenOffTheMainThreadAndBeforeTheWait() async throws {
        let dir = try makeTempDirectory(prefix: "unfinished_marker")
        let session = FakeCaptureSession()
        let recorder = DualSourceRecorder(recordingsDir: dir) { configuration in
            session.lastConfiguration = configuration
            return session
        }
        try recorder.start(source: .appOnly(pid: 999_999))
        let temp = try XCTUnwrap(session.lastConfiguration?.appOutputURL)
        try writeRawFloat32(Self.second, to: temp)
        session.appTrack = temp
        session.stoppedMicDelay = 0.25
        let track = makeTrack(temp)
        session.unfinishedTracks = [track]
        let writes = OSAllocatedUnfairLock<[(offset: TimeInterval?, onMain: Bool)]>(initialState: [])
        recorder.writeMarker = { marker, _ in
            let write = (offset: marker.micDelaySeconds, onMain: Thread.isMainThread)
            writes.withLock { $0.append(write) }
        }

        let stop = Task { try await recorder.stopOffMain() }
        await waitUntil(!writes.withLock(\.isEmpty))

        XCTAssertFalse(track.isFinished)
        XCTAssertEqual(writes.withLock { $0.map(\.offset) }, [0.25])
        track.finish()
        _ = try await stop.value
        XCTAssertFalse(writes.withLock { $0.contains(where: \.onMain) })
    }

    /// The app's first sound was among what still waited at the stop. Without the
    /// offset the mix would put both tracks at one moment, and so would the
    /// recovery of a mix that is cut off.
    func testTheOffsetThatIsKnownOnlyInTheEndIsTheOneThatCounts() async throws {
        let dir = try makeTempDirectory(prefix: "unfinished_offset")
        let session = FakeCaptureSession()
        let recorder = DualSourceRecorder(recordingsDir: dir) { _ in session }
        try recorder.start(source: .appOnly(pid: 999_999))
        let temp = dir.appendingPathComponent("app.tmp")
        let mic = dir.appendingPathComponent("mic.wav")
        try writeRawFloat32(Self.second, to: temp)
        try AudioMixer.saveWAV(samples: Self.second, sampleRate: 16000, url: mic)
        (session.appTrack, session.micTrack, session.writtenMicDelay) = (temp, mic, 0.5)
        let appStart = Date()
        session.writtenStartDates = (appStart, appStart.addingTimeInterval(0.5))
        let track = makeTrack(temp)
        session.unfinishedTracks = [track]
        let offsets = OSAllocatedUnfairLock<[TimeInterval?]>(initialState: [])
        recorder.writeMarker = { marker, _ in offsets.withLock { $0.append(marker.micDelaySeconds) } }

        let stop = Task { try await recorder.stopOffMain() }
        track.finish()
        let recording = try await stop.value

        XCTAssertEqual(recording.micDelay, 0.5)
        XCTAssertEqual(recording.timelineStartDate, appStart)
        XCTAssertEqual(offsets.withLock { $0 }, [0.5])
    }

    /// The tracks are complete and the offset is not on the disk yet. An exit now
    /// would leave the recovery without it.
    func testAQuitWaitsForTheMarkerThatIsWrittenAfterTheTracks() async throws {
        let dir = try makeTempDirectory(prefix: "unfinished_last_marker")
        let session = FakeCaptureSession()
        let recorder = DualSourceRecorder(recordingsDir: dir) { _ in session }
        try recorder.start(source: .appOnly(pid: 999_999))
        let temp = dir.appendingPathComponent("app.tmp")
        try writeRawFloat32(Self.second, to: temp)
        (session.appTrack, session.writtenMicDelay) = (temp, 0.5)
        let track = makeTrack(temp)
        session.unfinishedTracks = [track]
        let isWriting = expectation(description: "the offset is being written")
        let goOn = DispatchSemaphore(value: 0)
        let stem = OSAllocatedUnfairLock(initialState: "")
        recorder.writeMarker = { _, marker in
            stem.withLock { $0 = String(marker.lastPathComponent.dropLast(RecordingFileSuffix.inProgress.count)) }
            isWriting.fulfill()
            _ = goOn.wait(timeout: .now() + 10)
        }

        let stop = Task { try await recorder.stopOffMain() }
        await Task.yield()
        track.finish()
        await fulfillment(of: [isWriting], timeout: 5)
        XCTAssertTrue(track.isFinished)
        let tracks = DualSourceRecorder.tracks(stem: stem.withLock { $0 }, in: dir)
        XCTAssertTrue(tracks.allSatisfy(UnfinishedTrack.includes), "a recovery would mix without the offset")
        let mayExit = expectation(description: "nothing is unfinished")
        let isEarly = OSAllocatedUnfairLock(initialState: true)
        let quit = Task {
            await UnfinishedTrack.waitForAll()
            XCTAssertFalse(isEarly.withLock { $0 })
            mayExit.fulfill()
        }
        try await Task.sleep(for: .milliseconds(200))
        isEarly.withLock { $0 = false }
        goOn.signal()

        await fulfillment(of: [mayExit], timeout: 5)
        await quit.value
        _ = try await stop.value
        XCTAssertFalse(tracks.contains(where: UnfinishedTrack.includes))
    }

    // MARK: - The notice

    /// Once, while the end is still being written, and not for a stop that was in
    /// time, nor for a track that got there before the stop returned.
    func testTheUserIsToldThatTheEndIsStillBeingWritten() async throws {
        for (isUnfinished, isLate) in [(true, true), (false, true), (false, false)] {
            let dir = try makeTempDirectory(prefix: "unfinished_notice")
            let session = FakeCaptureSession()
            let notifier = RecordingNotifier()
            let recorder = DualSourceRecorder(recordingsDir: dir) { _ in session }
            let makeRecorder: @MainActor () -> any RecordingProvider = { recorder }
            let controller = makeWatchingController(logDir: dir, notifier: notifier, makeRecorder: makeRecorder)
            let built = await controller.makeRecorderFactory()()
            try built.start(source: .appOnly(pid: 999_999), micDeviceUID: nil, debugLogging: false)
            let temp = dir.appendingPathComponent("app.tmp")
            try writeRawFloat32(Self.second, to: temp)
            session.appTrack = temp
            let track = isLate ? makeTrack(temp) : nil
            if !isUnfinished { track?.finish() }
            session.unfinishedTracks = [track].compactMap(\.self)

            let stop = Task { try await built.stopOffMain() }
            if isUnfinished {
                await waitUntil(!notifier.calls.isEmpty)
                track?.finish()
            }
            _ = try await stop.value

            XCTAssertEqual(notifier.calls.map(\.title), isUnfinished ? ["Recording Still Being Saved"] : [])
        }
    }

    // MARK: - The staging recovery

    /// A queue build meanwhile finds a file nobody has written to for long.
    func testTheRecoveryLeavesAnUnfinishedTrackAlone() throws {
        let dir = try makeTempDirectory(prefix: "unfinished_recovery")
        let temp = dir.appendingPathComponent("20260101_120000" + RecordingFileSuffix.appRaw)
        try writeRawFloat32(Self.second, to: temp)
        let later = Date(timeIntervalSinceNow: 3600)
        let track = makeTrack(temp)

        XCTAssertEqual(DualSourceRecorder.recoverCrashedRecordings(in: dir, now: later), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path))

        track.finish()
        XCTAssertEqual(DualSourceRecorder.recoverCrashedRecordings(in: dir, now: later), 1)
    }

    /// The app's track is complete, the microphone's not.
    func testTheRecoveryLeavesAnUnfinishedMicrophoneAlone() throws {
        let dir = try makeTempDirectory(prefix: "unfinished_mic_recovery")
        let stem = "20260101_120000"
        try writeRawFloat32(Self.second, to: dir.appendingPathComponent(stem + RecordingFileSuffix.appRaw))
        let mic = dir.appendingPathComponent(stem + RecordingFileSuffix.mic)
        try AudioMixer.saveWAV(samples: Self.second, sampleRate: 16000, url: mic)
        let track = makeTrack(mic)

        XCTAssertEqual(DualSourceRecorder.recoverCrashedRecordings(in: dir, now: Date(timeIntervalSinceNow: 3600)), 0)
        track.finish()
    }

    /// The recovery brings the headers of crashed tracks up to date first. In one
    /// that is still being written that would count only what is there by now, and
    /// if the app then ends, nothing would tell any more that there is more.
    func testTheRecoveryLeavesTheHeaderOfAnUnfinishedMicrophoneAlone() async throws {
        let dir = try makeTempDirectory(prefix: "unfinished_header")
        let mic = dir.appendingPathComponent("20260101_120000" + RecordingFileSuffix.mic)
        try AudioMixer.saveWAV(samples: Self.second, sampleRate: 16000, url: mic)
        var bytes = try Data(contentsOf: mic)
        let size = try XCTUnwrap(bytes.range(of: Data("data".utf8))).upperBound
        bytes.replaceSubrange(size ..< size + 4, with: Data(count: 4))
        try bytes.write(to: mic)
        let ledger = try ProcessedRecordingsLedger(logDir: makeTempDirectory(prefix: "unfinished_header_log"))
        let later = Date(timeIntervalSinceNow: 3600)
        let track = makeTrack(mic)

        await StagingRecoveryGate.recover(in: dir, seeding: ledger, requestedAt: later)
        XCTAssertEqual(try Data(contentsOf: mic), bytes)

        track.finish()
        await StagingRecoveryGate.recover(in: dir, seeding: ledger, requestedAt: later)
        XCTAssertNotEqual(try Data(contentsOf: mic), bytes)
    }

    /// Its very first write is the one that hangs.
    func testTheCleanupLeavesAnEmptyUnfinishedTrackAlone() throws {
        let dir = try makeTempDirectory(prefix: "unfinished_cleanup")
        let temp = dir.appendingPathComponent("20260101_120000" + RecordingFileSuffix.appRaw)
        try Data().write(to: temp)
        let later = Date(timeIntervalSinceNow: 3600)
        let track = makeTrack(temp)

        DualSourceRecorder.cleanupTempFiles(recordingsDir: dir, now: later)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path))

        track.finish()
        DualSourceRecorder.cleanupTempFiles(recordingsDir: dir, now: later)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
    }

    // MARK: - The quit

    private final class StuckRecording: AppTerminating {
        let hasWorkBeforeQuit = true
        let track: UnfinishedTrack

        init(track: UnfinishedTrack) {
            self.track = track
        }

        func finishRecordingBeforeQuit() async {
            await track.finished()
        }

        func flushSnapshotsBeforeQuit() {}
        func stopHooksBeforeQuit() {}
        func tearDownBeforeExit() {}
    }

    /// The process is the only place that audio is in, so the budget of the
    /// recording, which is for the mix, does not end the wait.
    func testAQuitWaitsForTheTrackBeyondItsBudget() async throws {
        let dir = try makeTempDirectory(prefix: "unfinished_quit")
        let track = makeTrack(dir.appendingPathComponent("app.tmp"))
        let delegate = AppDelegate()
        delegate.recordingBudget = .milliseconds(50)
        delegate.termination = StuckRecording(track: track)
        let sender = QuitTestSender()
        let replied = expectation(description: "reply")
        sender.onReply = { replied.fulfill() }

        XCTAssertEqual(delegate.shouldTerminate(replyingTo: sender), .terminateLater)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(sender.replies, [], "the audio would end with the process")

        track.finish()
        await fulfillment(of: [replied], timeout: 5)
        XCTAssertEqual(sender.replies, [true])
    }
}
