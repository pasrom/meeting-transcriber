@testable import AudioTapLib
import CoreAudio
import os
import XCTest

/// A stop while the app track's file does not take a write, as on a disk that
/// stopped answering. The callbacks, the rings and the files are the real ones,
/// only the devices are scripted.
@available(macOS 14.2, *)
final class StopWithoutWriterTests: XCTestCase {
    private let tap = ScriptedTap()
    private let disk = StuckDisk()
    private let captions = OSAllocatedUnfairLock(initialState: 0)
    private static let cycles = 50
    /// Of the session made last.
    private weak var microphoneHandler: MicCaptureHandler?
    private weak var appCapture: AppAudioCapture?

    /// The stop returns with the write still out. What the ring held is written
    /// when the disk answers, although the session is gone by then, and into no
    /// other file.
    func testAStopDoesNotWaitForAStuckWriteAndNothingIsLost() async throws {
        let folder = try makeFolder()
        let microphone = ScriptedInputHAL()
        var session: AudioCaptureSession? = makeSession(in: folder, microphone: microphone)
        try session?.start()
        deliver(to: microphone)
        XCTAssertTrue(disk.waitForAWrite())

        let begin = Date()
        var result = try XCTUnwrap(session?.stop())
        XCTAssertLessThan(Date().timeIntervalSince(begin), 10, "the disk is still stuck")
        // Nothing holds on to the capture any more, the result neither.
        session = nil
        result.readAgain = nil

        let track = try XCTUnwrap(result.unfinishedTracks.first)
        let file = folder.appendingPathComponent("app.tmp")
        XCTAssertTrue(UnfinishedTrack.includes(file))
        XCTAssertEqual(try seconds(in: file), 0, "precondition: nothing is written yet")
        XCTAssertEqual(tap.tapsDestroyed, 1, "the devices do not wait for the file")
        let microphoneTrack = try readWrittenMono(XCTUnwrap(result.micAudioFileURL))
        XCTAssertEqual(Double(microphoneTrack.count) / speechSampleRate, spoken, accuracy: 0.02)

        // Takes the lowest number that is free, so the track's own if it was closed.
        let next = folder.appendingPathComponent("next.tmp")
        XCTAssertTrue(FileManager.default.createFile(atPath: next.path, contents: nil))
        let nextFile = try FileHandle(forWritingTo: next)
        let shown = captions.withLock { $0 }
        disk.release()
        await track.finished()

        XCTAssertEqual(try seconds(in: file), spoken, accuracy: 0.02)
        XCTAssertEqual(try seconds(in: next), 0)
        XCTAssertFalse(UnfinishedTrack.includes(file))
        // The write that was out hands its own buffer on, and that comes late too.
        XCTAssertEqual(captions.withLock { $0 }, shown, "they can belong to the next recording by now")
        try nextFile.close()
    }

    /// The app's first sound still waited at the stop, behind a question to Core
    /// Audio that does not come back. Where its track begins is known only later.
    func testTheOffsetOfATrackThatBeganAfterTheStopIsKnownInTheEnd() async throws {
        let folder = try makeFolder()
        disk.release()
        let microphone = ScriptedInputHAL()
        let coreAudio = StuckDisk()
        defer { coreAudio.release() }
        tap.whileReadingTheRate { coreAudio.waitForTheRelease() }
        let session = makeSession(in: folder, microphone: microphone)
        try session.start()
        tap.deliver(0, stamped: mach_absolute_time(), frames: 0)
        XCTAssertTrue(coreAudio.waitForAWrite())
        deliver(to: microphone)
        let deadline = Date(timeIntervalSinceNow: 5)
        while session.micLevelDBFS == -120, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        let atTheStop = session.stop()
        XCTAssertEqual(atTheStop.micDelay, 0, "precondition: not known yet")
        coreAudio.release()
        let result = await atTheStop.whenWritten()

        XCTAssertNotEqual(result.micDelay, 0)
        XCTAssertEqual(result.micDelay, 0, accuracy: 1)
        XCTAssertEqual(result.appAudioFileURL, atTheStop.appAudioFileURL)
    }

    /// One disk, so both writes hang. The microphone's ring is not given up either.
    func testWithBothWritesStuckNeitherTrackLosesAnything() async throws {
        let folder = try makeFolder()
        let microphone = ScriptedInputHAL()
        let session = makeSession(in: folder, microphone: microphone)
        try session.start()
        let micURL = folder.appendingPathComponent("mic.wav")
        // Nothing here may hold on to the handler: after the stop it is on its own.
        let micDisk = try { () throws -> StuckDisk in
            let handler = try XCTUnwrap(microphoneHandler)
            let settings = try XCTUnwrap(handler.outputFile).fileFormat.settings
            let file = try StuckAudioFile(forWriting: micURL, settings: settings)
            handler.outputFile = file
            return file.disk
        }()
        defer { micDisk.release() }
        deliver(to: microphone)
        XCTAssertTrue(disk.waitForAWrite())
        XCTAssertTrue(micDisk.waitForAWrite())

        var result = session.stop()
        result.readAgain = nil
        XCTAssertEqual(result.unfinishedTracks.count, 2)
        disk.release()
        micDisk.release()
        for track in result.unfinishedTracks {
            await track.finished()
        }

        XCTAssertEqual(try seconds(in: folder.appendingPathComponent("app.tmp")), spoken, accuracy: 0.02)
        XCTAssertEqual(try Double(readWrittenMono(micURL).count) / speechSampleRate, spoken, accuracy: 0.02)
    }

    /// The tap fails behind a running microphone, so there is no recording. A
    /// quit would wait for its track for as long as the disk is stuck.
    func testADiscardedStartLeavesNothingUnfinished() throws {
        struct NoTap: Error {}
        let folder = try makeFolder()
        let micURL = folder.appendingPathComponent("mic.wav")
        let micDisk = OSAllocatedUnfairLock<StuckDisk?>(initialState: nil)
        defer { micDisk.withLock { $0 }?.release() }
        let microphone = ScriptedInputHAL()
        let session = makeSession(in: folder, microphone: microphone) { [weak self] in
            let handler = try XCTUnwrap(self?.microphoneHandler)
            let file = try StuckAudioFile(forWriting: micURL, settings: XCTUnwrap(handler.outputFile).fileFormat.settings)
            handler.outputFile = file
            let disk = file.disk
            micDisk.withLock { $0 = disk }
            for _ in 0 ..< Self.cycles {
                microphone.callBack(frames: ScriptedTap.framesPerCycle, levels: [0.25], hostTime: mach_absolute_time())
            }
            XCTAssertTrue(disk.waitForAWrite())
            throw NoTap()
        }

        XCTAssertThrowsError(try session.start())

        XCTAssertFalse(UnfinishedTrack.includes(micURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: micURL.path))
    }

    func testAStopTheWriterKeepsUpWithLeavesNothingUnfinished() throws {
        let folder = try makeFolder()
        let microphone = ScriptedInputHAL()
        let session = makeSession(in: folder, microphone: microphone)
        try session.start()
        deliver(to: microphone)
        XCTAssertTrue(disk.waitForAWrite())
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [disk] in disk.release() }

        let result = session.stop()

        XCTAssertTrue(result.unfinishedTracks.isEmpty)
        let file = folder.appendingPathComponent("app.tmp")
        XCTAssertFalse(UnfinishedTrack.includes(file))
        XCTAssertEqual(try seconds(in: file), spoken, accuracy: 0.02)
    }

    /// The ring gets into the file just in time, and then the file's close hangs:
    /// both share one limit.
    func testTheLimitHoldsForAllTheStopWaitsFor() throws {
        let limit = AppAudioCapture.writerStopLimit
        let capture = AppAudioCapture(pids: [1], outputFileDescriptor: nil) {
            AppTapSession(
                tapID: AudioObjectID(kAudioObjectUnknown),
            ) { Thread.sleep(forTimeInterval: limit * 0.8) }
        }
        try capture.start()
        let answer = DispatchSemaphore(value: 0)
        defer { answer.signal() }

        let begin = Date()
        XCTAssertFalse(capture.stop { answer.wait() })

        XCTAssertLessThan(Date().timeIntervalSince(begin), limit + 0.5)
    }

    /// The writer is well, only the devices are slow to go, before the wait for
    /// the ring and after it. That is no reason to say the disk does not answer.
    func testTheTimeCoreAudioTakesIsNotTheWriters() throws {
        let limit = 0.5
        let slow: @Sendable () -> Void = { Thread.sleep(forTimeInterval: limit * 1.5) }
        let hal = AppTapSessionHAL(
            stopDevice: { _, _ in slow() }, destroyIOProc: { _, _ in },
            destroyAggregate: { _ in slow() }, destroyTap: { _ in },
        )
        let ioProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }
        let ringIsEmpty: () -> Void = {}
        let attempt: () -> AppTapSession? = {
            let session = AppTapSession(tapID: 100, hal: hal, drain: ringIsEmpty)
            session.attach(aggregateID: 101, resolvedSampleRate: 48000)
            session.attach(procID: ioProc)
            return session
        }
        let capture = AppAudioCapture(pids: [1], outputFileDescriptor: nil, attemptBody: attempt)
        try capture.start()

        XCTAssertTrue(capture.stop(within: limit) { Thread.sleep(forTimeInterval: 0.05) })
    }

    /// The captions already have a buffer in hand when the stop gives up. Let go
    /// of after the stop, it could end up with the next recording.
    func testTheStopDoesNotReturnInTheMiddleOfACaption() throws {
        let track = ScriptedTrack(for: self)
        let entered = DispatchSemaphore(value: 0)
        let left = TestFlag()
        let capture = tap.makeCapture(writingTo: track.fd) { _ in
            entered.signal()
            Thread.sleep(forTimeInterval: 0.5)
            left.set()
        }
        try capture.start()
        tap.deliver(0.5, stamped: mach_absolute_time())
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        XCTAssertFalse(capture.stop(within: 0.05))

        XCTAssertTrue(left.isSet)
    }

    /// The output changed while the disk was stuck, and the new tap waits for the
    /// old one's audio. A stop then ends the recording as ever: that audio comes
    /// into the file, and the new tap is not built any more. The microphone goes
    /// on until the stop.
    func testAStopWhileADeviceChangeWaitsForTheWriter() throws {
        let folder = try makeFolder()
        let microphone = ScriptedInputHAL()
        let session = makeSession(in: folder, microphone: microphone)
        try session.start()
        let capture = try XCTUnwrap(appCapture)
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01)
        let begin = mach_absolute_time()
        deliver(to: microphone, since: begin)
        XCTAssertTrue(disk.waitForAWrite())

        capture.handleOutputDeviceChanged()
        XCTAssertEqual(tap.tapsDestroyed, 1, "precondition: the change took the tap down")
        for cycle in Self.cycles ..< 2 * Self.cycles {
            let ticks = begin + secondsToMachTicks(Double(cycle) * ScriptedTap.cycleSeconds)
            microphone.callBack(frames: ScriptedTap.framesPerCycle, levels: [0.25], hostTime: ticks)
        }
        let result = session.stop()

        XCTAssertEqual(result.unfinishedTracks.count, 1)
        let file = folder.appendingPathComponent("app.tmp")
        XCTAssertTrue(UnfinishedTrack.includes(file))
        let microphoneTrack = try readWrittenMono(XCTUnwrap(result.micAudioFileURL))
        XCTAssertEqual(Double(microphoneTrack.count) / speechSampleRate, 2 * spoken, accuracy: 0.02)
        disk.release()
        // Long enough for the new tap, were it built.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertFalse(UnfinishedTrack.includes(file))
        XCTAssertEqual(try seconds(in: file), spoken, accuracy: 0.02)
        XCTAssertEqual(tap.tapsBuilt, 1)
    }

    /// The recording stopped while a restart was building its tap, and its file
    /// holds the write queue. The tap that comes back then is given back on the
    /// main thread, and has nothing to write.
    func testATapThatWasNeverAdoptedIsGivenBackWithoutTheWriter() throws {
        let queue = DispatchQueue(label: "stuck")
        let answer = DispatchSemaphore(value: 0)
        defer { answer.signal() }
        queue.async { answer.wait() }
        let intake = AppTapIntake(queue: queue)
        _ = try XCTUnwrap(intake.open(sampleRate: 48000))
        let session = AppTapSession(tapID: AudioObjectID(kAudioObjectUnknown), intake: intake)

        let returned = expectation(description: "returned")
        DispatchQueue.global().async {
            session.destroy()
            returned.fulfill()
        }

        wait(for: [returned], timeout: 5)
    }

    // MARK: - Helpers

    private var spoken: Double {
        Double(Self.cycles) * ScriptedTap.cycleSeconds
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stuck-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The release first: a track a failed test left unfinished stays in the
        // process's list, which other tests wait for.
        addTeardownBlock { [disk] in
            disk.release()
            try? FileManager.default.removeItem(at: folder)
        }
        return folder
    }

    private func makeSession(
        in folder: URL, microphone: ScriptedInputHAL, tapAttempt: (() throws -> AppTapSession?)? = nil,
    ) -> AudioCaptureSession {
        let (tap, disk, captions) = (tap, disk, captions)
        let makeInput: () -> any MicEngineSessionProviding = { microphone.makeSession() }
        let makeApp: (Int32?, CaptureEventLog) -> AppAudioCapture = { [weak self] fd, _ in
            if let tapAttempt { return AppAudioCapture(pids: [1], outputFileDescriptor: fd, attemptBody: tapAttempt) }
            let capture = tap.makeCapture(writingTo: fd) { _ in captions.withLock { $0 += 1 } }
            capture.trackWriter.writeBytes = disk.write
            self?.appCapture = capture
            return capture
        }
        let configuration = AudioCaptureConfiguration(
            pids: [1], appOutputURL: folder.appendingPathComponent("app.tmp"),
            micOutputURL: folder.appendingPathComponent("mic.wav"), sampleRate: 48000, channels: 2,
        )
        let makeMicrophone: (URL?, CaptureEventLog) -> MicCaptureHandler = { [weak self] url, eventLog in
            let handler = AudioCaptureSession.makeMicCapture(
                configuration, outputURL: url, sessionFactory: makeInput, eventLog: eventLog,
            )
            self?.microphoneHandler = handler
            return handler
        }
        return AudioCaptureSession(
            configuration, appAttemptBody: nil, micSessionFactory: nil,
            micHandlerFactory: makeMicrophone, appCaptureFactory: makeApp,
        )
    }

    private func deliver(to microphone: ScriptedInputHAL, since begin: UInt64 = mach_absolute_time()) {
        for cycle in 0 ..< Self.cycles {
            let ticks = begin + secondsToMachTicks(Double(cycle) * ScriptedTap.cycleSeconds)
            tap.deliver(0.25, stamped: ticks)
            microphone.callBack(frames: ScriptedTap.framesPerCycle, levels: [0.25], hostTime: ticks)
        }
    }

    private func seconds(in file: URL) throws -> Double {
        try Double(Data(contentsOf: file).count / MemoryLayout<Float>.size) / speechSampleRate
    }
}
