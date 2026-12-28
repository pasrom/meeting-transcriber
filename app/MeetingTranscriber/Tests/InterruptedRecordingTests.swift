@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A recording the process died in keeps what it was about: the recorder
/// writes it into the in-progress marker while it runs, and the recovery at
/// the next launch reads it back. Driven through the real recorder, whose
/// session is a double, and the recovery the launch runs.
@MainActor
final class InterruptedRecordingTests: XCTestCase {
    private let context = RecordingContext(
        title: MeetingTitle(text: "Weekly Sync", origin: .meeting), appName: "Microsoft Teams", trigger: .auto,
        participants: ["Speaker A", "Speaker B"],
    )

    private func makeStaging() throws -> URL {
        let dir = try makeTempDirectory(prefix: "InterruptedRecordingTests").appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeRecorder(in dir: URL) -> (DualSourceRecorder, FakeCaptureSession) {
        let session = FakeCaptureSession()
        let recorder = DualSourceRecorder(recordingsDir: dir, makeCaptureSession: { configuration in
            session.lastConfiguration = configuration
            return session
        }, selectTapPIDs: { .init(kept: [$0]) })
        return (recorder, session)
    }

    private func markerNames(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { RecordingFileSuffix.stripInProgress(from: $0) != nil }
    }

    private func marker(in dir: URL) throws -> URL {
        try dir.appendingPathComponent(XCTUnwrap(markerNames(in: dir).first))
    }

    /// Write the tracks a running session would have written so far.
    private func writeTracks(of session: FakeCaptureSession, appSeconds: Double = 2, micSeconds: Double = 2) throws {
        let configuration = try XCTUnwrap(session.lastConfiguration)
        if let app = configuration.appOutputURL {
            try writeRawFloat32([Float](repeating: 0.3, count: Int(appSeconds * 16000)), to: app)
        }
        if let mic = configuration.micOutputURL {
            try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: Int(micSeconds * 16000)), sampleRate: 16000, url: mic)
        }
    }

    /// What the next launch does with a recording that never stopped: the
    /// re-mix, then the orphan scan that queues it.
    private func relaunch(in dir: URL) async throws -> PipelineJob {
        XCTAssertEqual(DualSourceRecorder.recoverCrashedRecordings(in: dir, minAge: -60), 1)
        let queue = PipelineQueue(logDir: dir.deletingLastPathComponent(), stagingDir: dir)
        await queue.recoverOrphanedRecordings(recordingsDir: dir)
        XCTAssertEqual(queue.jobs.count, 1)
        return try XCTUnwrap(queue.jobs.first)
    }

    func testACrashedRecordingKeepsWhatItWasAbout() async throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        recorder.noteContext(context)
        try recorder.start(source: .appAndMic(pid: 42))
        let startedAt = Date()
        recorder.setMicMuted(true)
        try writeTracks(of: session)
        // The last buffer before the crash.
        let diedAt = startedAt.addingTimeInterval(30)
        let configuration = try XCTUnwrap(session.lastConfiguration)
        for track in [configuration.appOutputURL, configuration.micOutputURL].compactMap(\.self) {
            try FileManager.default.setAttributes([.modificationDate: diedAt], ofItemAtPath: track.path)
        }

        let job = try await relaunch(in: dir)

        XCTAssertEqual(job.meetingTitle, "Weekly Sync")
        XCTAssertEqual(job.promptTitle, "Weekly Sync")
        XCTAssertEqual(job.appName, "Microsoft Teams")
        XCTAssertEqual(job.participants, ["Speaker A", "Speaker B"])
        // The sidecar holds whole seconds.
        XCTAssertEqual(try XCTUnwrap(job.meetingStartTime).timeIntervalSince(startedAt), 0, accuracy: 2)
        let sidecar = try XCTUnwrap(RecordingSidecar.recorded(besideMix: XCTUnwrap(job.mixPath)))
        XCTAssertEqual(sidecar.stoppedAt.timeIntervalSince(diedAt), 0, accuracy: 2)
        // For a later import: the job itself takes them from the mute log.
        XCTAssertEqual(sidecar.micMuteIntervals, [MicMuteInterval(start: 0, end: 2)])
        XCTAssertEqual(try markerNames(in: dir), [], "a marker that stays reads as another crash")
    }

    /// A recording with one track keeps its title too, and one the app made
    /// up stays out of the notes.
    func testACrashedMicrophoneRecordingKeepsItsNameOutOfThePrompt() async throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        recorder.noteContext(RecordingContext(
            title: MeetingTitle(text: "Microphone Recording", origin: .placeholder), appName: "Microphone", trigger: .manual,
        ))
        try recorder.start(source: .micOnly)
        try writeTracks(of: session)

        let job = try await relaunch(in: dir)

        XCTAssertEqual(job.meetingTitle, "Microphone Recording")
        XCTAssertNil(job.promptTitle)
        XCTAssertNotNil(job.meetingStartTime)
    }

    /// The roster is read only after the recording runs.
    func testWhatIsLearnedDuringTheRecordingIsKeptToo() async throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        var early = context
        early.participants = []
        recorder.noteContext(early)
        try recorder.start(source: .appAndMic(pid: 42))
        recorder.noteContext(context)
        try writeTracks(of: session)

        let job = try await relaunch(in: dir)

        XCTAssertEqual(job.participants, ["Speaker A", "Speaker B"])
    }

    /// An empty marker is what earlier versions wrote; a damaged one counts
    /// the same. The audio is recovered either way.
    func testAMarkerThatSaysNothingStillRecoversTheAudio() async throws {
        for content in ["", "{\"startedAt\":"] {
            let dir = try makeStaging()
            let (recorder, session) = makeRecorder(in: dir)
            recorder.noteContext(context)
            try recorder.start(source: .appAndMic(pid: 42))
            try writeTracks(of: session)
            let marker = try marker(in: dir)
            let stem = try XCTUnwrap(RecordingFileSuffix.stripInProgress(from: marker.lastPathComponent))
            try Data(content.utf8).write(to: marker)

            let job = try await relaunch(in: dir)

            XCTAssertEqual(job.meetingTitle, "Recovered Recording (\(stem))", content)
            XCTAssertNil(job.promptTitle, content)
            XCTAssertNil(job.meetingStartTime, content)
            XCTAssertEqual(job.micDelay, 0, content)
        }
    }

    /// A microphone-only recording has nothing but the marker to say it was
    /// cut off, so one that cannot be written in full is written empty.
    func testAMarkerThatCannotBeWrittenInFullStillSaysCrash() async throws {
        let dir = try makeStaging()
        let stem = "20260311_100000"
        let marker = DualSourceRecorder.inProgressMarker(stem: stem, in: dir)
        // JSON has no infinity, so the encoder refuses it.
        let unwritable = InProgressRecording(
            startedAt: Date(timeIntervalSinceReferenceDate: .infinity), context: context, micDelaySeconds: nil,
        )
        unwritable.write(to: marker)
        try AudioMixer.saveWAV(
            samples: [Float](repeating: 0.2, count: 16000), sampleRate: 16000,
            url: dir.appendingPathComponent(stem + RecordingFileSuffix.mic),
        )

        let job = try await relaunch(in: dir)

        XCTAssertEqual(job.meetingTitle, "Recovered Recording (\(stem))")
    }

    /// Falling back to an empty marker must not cost what an earlier write saved.
    func testAFailedRewriteKeepsTheMarkerAsItWas() throws {
        let marker = try DualSourceRecorder.inProgressMarker(stem: "20260311_100000", in: makeStaging())
        let saved = InProgressRecording(startedAt: Date(timeIntervalSinceReferenceDate: 0), context: context, micDelaySeconds: nil)
        saved.write(to: marker)

        InProgressRecording(startedAt: Date(timeIntervalSinceReferenceDate: .infinity), context: nil, micDelaySeconds: nil)
            .write(to: marker)

        XCTAssertEqual(InProgressRecording.read(from: marker), saved)
    }

    /// A mix ends the recovery: the next launch takes the recording as it is,
    /// at zero and without a title if there is no sidecar. So the sidecar has
    /// to be there first. Read off the times of the last change to each file,
    /// which for the mix is its move into place.
    func testTheSidecarIsThereBeforeTheMix() throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        recorder.noteContext(context)
        try recorder.start(source: .appAndMic(pid: 42))
        try writeTracks(of: session)
        XCTAssertEqual(DualSourceRecorder.recoverCrashedRecordings(in: dir, minAge: -60), 1)

        try assertTheSidecarCameFirst(in: dir)
    }

    private func assertTheSidecarCameFirst(in dir: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        func changed(_ suffix: String) throws -> Date {
            let file = try XCTUnwrap(files.first { $0.lastPathComponent.hasSuffix(suffix) }, suffix)
            let values = try file.resourceValues(forKeys: [.attributeModificationDateKey])
            return try XCTUnwrap(values.attributeModificationDate)
        }
        XCTAssertLessThan(try changed("_recording.json"), try changed(RecordingFileSuffix.mix))
    }

    /// The same for a stop: the process can end between the mix and the job
    /// that would name it, and the mix says nothing about itself.
    func testAStopThatIsCutOffAfterTheMixKeepsWhatItWasAbout() async throws {
        for source in [RecordingSource.appAndMic(pid: 42), .micOnly] {
            let dir = try makeStaging()
            let (recorder, session) = makeRecorder(in: dir)
            recorder.noteContext(context)
            try recorder.start(source: source)
            try writeTracks(of: session)
            session.appTrack = session.lastConfiguration?.appOutputURL
            session.micTrack = session.lastConfiguration?.micOutputURL
            if source.capturesAppAudio { session.stoppedMicDelay = 0.25 }
            session.micMuteIntervals = [MicMuteInterval(start: 0, end: 1)]
            _ = try recorder.stop()

            try assertTheSidecarCameFirst(in: dir)
            let queue = PipelineQueue(logDir: dir.deletingLastPathComponent(), stagingDir: dir)
            await queue.recoverOrphanedRecordings(recordingsDir: dir)

            let job = try XCTUnwrap(queue.jobs.first)
            XCTAssertEqual(job.promptTitle, "Weekly Sync")
            XCTAssertEqual(job.participants, ["Speaker A", "Speaker B"])
            XCTAssertEqual(job.micDelay, source.capturesAppAudio ? 0.25 : 0)
            XCTAssertEqual(job.micMuteIntervals, [MicMuteInterval(start: 0, end: 1)])
        }
    }

    /// The marker names the meeting and who was in it.
    func testTheMarkerIsOwnerOnly() throws {
        let dir = try makeStaging()
        let (recorder, _) = makeRecorder(in: dir)
        recorder.noteContext(context)
        try recorder.start(source: .micOnly)

        let attributes = try FileManager.default.attributesOfItem(atPath: marker(in: dir).path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    /// The stop drops the marker once the mix exists. Context that arrives
    /// after it must not bring the marker back: it would read as a crash as
    /// soon as the mix has moved to the output folder.
    func testNothingBringsTheMarkerBackAfterTheStop() throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        recorder.noteContext(context)
        try recorder.start(source: .micOnly)
        try writeTracks(of: session)
        session.micTrack = session.lastConfiguration?.micOutputURL
        _ = try recorder.stop()

        recorder.noteContext(context)

        XCTAssertEqual(try markerNames(in: dir), [])
    }

    /// A recorder used again without being told what it records says nothing,
    /// rather than the title of the recording before.
    func testTheNextRecordingInheritsNothing() async throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        recorder.noteContext(context)
        session.measuredMicDelay = -3
        try recorder.start(source: .appAndMic(pid: 42))
        try await waitForMicDelay(in: dir)
        try writeTracks(of: session)
        session.micTrack = session.lastConfiguration?.micOutputURL
        _ = try recorder.stop()

        try recorder.start(source: .micOnly)

        let interrupted = try XCTUnwrap(InProgressRecording.read(from: marker(in: dir)))
        XCTAssertNil(interrupted.context)
        XCTAssertNil(interrupted.micDelaySeconds)
    }

    // MARK: - The offset between the tracks

    /// The app's first sound can come minutes after the start, and the raw app
    /// temp begins there. Without the offset both tracks were laid over each
    /// other from their file starts, the app's side minutes early.
    func testACrashedRecordingKeepsALateAppTrackInPlace() async throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        recorder.noteContext(context)
        try recorder.start(source: .appAndMic(pid: 42))
        // The recorder has asked by now, and has to ask again.
        try await Task.sleep(for: .milliseconds(200))
        session.measuredMicDelay = -120
        try await waitForMicDelay(in: dir)
        try writeTracks(of: session, appSeconds: 2, micSeconds: 122)

        let job = try await relaunch(in: dir)

        XCTAssertEqual(job.micDelay, 0)
        let app = try AudioMixer.loadAudioFileAsFloat32(url: XCTUnwrap(job.appPath))
        XCTAssertEqual(app.count, 122 * 16000, accuracy: 16)
        XCTAssertEqual(app.firstIndex { abs($0) > 0.1 } ?? 0, 120 * 16000, accuracy: 16)
    }

    /// The other sign is not padded away: the job carries it.
    func testACrashedRecordingKeepsALateMicrophone() async throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        recorder.noteContext(context)
        session.measuredMicDelay = 1.5
        try recorder.start(source: .appAndMic(pid: 42))
        try await waitForMicDelay(in: dir)
        try writeTracks(of: session, appSeconds: 4, micSeconds: 2)

        let job = try await relaunch(in: dir)

        XCTAssertEqual(job.micDelay, 1.5)
    }

    /// The app's first sound can come so late that the recorder has not asked
    /// again when the stop comes. The stop knows the offset, and a quit during
    /// the file work after it leaves the recording to the recovery.
    func testAStopCutOffBeforeTheMixKeepsTheOffset() async throws {
        let dir = try makeStaging()
        let (recorder, session) = makeRecorder(in: dir)
        recorder.noteContext(context)
        try recorder.start(source: .appAndMic(pid: 42))
        try writeTracks(of: session, appSeconds: 4, micSeconds: 2)
        session.stoppedMicDelay = 1.5
        // The session hands over no track, so the file work ends before the
        // mix and leaves what a quit there leaves.
        XCTAssertThrowsError(try recorder.stop())

        let job = try await relaunch(in: dir)

        XCTAssertEqual(job.micDelay, 1.5)
        XCTAssertEqual(job.meetingTitle, "Weekly Sync")
    }

    private func waitForMicDelay(in dir: URL) async throws {
        let marker = try marker(in: dir)
        let deadline = Date().addingTimeInterval(20)
        while InProgressRecording.read(from: marker)?.micDelaySeconds == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(InProgressRecording.read(from: marker)?.micDelaySeconds, "the offset was never saved")
    }
}
