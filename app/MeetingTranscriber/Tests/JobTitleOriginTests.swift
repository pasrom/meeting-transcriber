@testable import Audio
@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Whether a job's title is the meeting's own (read from the meeting window or
/// typed by the user) or one the app made up, decided where each kind of job is
/// created. Only the meeting's own title may reach the meeting-notes prompt
/// (`PipelineJob.promptTitle`).
@MainActor
final class JobTitleOriginTests: XCTestCase {
    // MARK: - Detected meetings

    private func enqueueDetected(_ meeting: DetectedMeeting) async throws -> PipelineJob {
        let queue = try makeIsolatedQueue()
        let (loop, _) = makeTestWatchLoop(detector: ImmediatelyInactiveDetector(), pipelineQueue: queue, noMic: true)
        try await loop.handleMeeting(meeting)
        return try XCTUnwrap(queue.jobs.first, "handleMeeting must enqueue a job")
    }

    func testADetectedMeetingWithAWindowTitleGivesTheJobAPromptTitle() async throws {
        let job = try await enqueueDetected(DetectedMeeting(
            pattern: .teams,
            windowTitle: "Sprint Review | Microsoft Teams",
            ownerName: "Microsoft Teams",
            windowPID: 9999,
            titleOrigin: .meeting,
        ))

        XCTAssertEqual(job.promptTitle, "Sprint Review")
    }

    /// A meeting built without saying where its title came from fails closed.
    func testADetectedMeetingWithoutAnOriginGivesNone() async throws {
        let job = try await enqueueDetected(DetectedMeeting(
            pattern: .teams,
            windowTitle: "Sprint Review | Microsoft Teams",
            ownerName: "Microsoft Teams",
            windowPID: 9999,
        ))

        XCTAssertNil(job.promptTitle)
    }

    func testADetectedMeetingWithAPlaceholderTitleGivesNone() async throws {
        let placeholder = PowerAssertionDetector.placeholderTitle(appName: "Zoom")
        let job = try await enqueueDetected(DetectedMeeting(
            pattern: .zoom,
            windowTitle: placeholder,
            ownerName: "zoom.us",
            windowPID: 9999,
            titleOrigin: .placeholder,
        ))

        XCTAssertEqual(job.meetingTitle, placeholder, "the placeholder still names the job")
        XCTAssertNil(job.promptTitle)
    }

    // MARK: - Manual recordings

    private func recordManually(
        _ start: (WatchLoop) async throws -> Void,
    ) async throws -> PipelineJob {
        let queue = try makeIsolatedQueue()
        let (loop, _) = makeTestWatchLoop(detector: ImmediatelyInactiveDetector(), pipelineQueue: queue, noMic: true)
        try await start(loop)
        await loop.stopManualRecording()
        return try XCTUnwrap(queue.jobs.first, "the stop must enqueue a job")
    }

    /// With nothing typed the recording is named after the app, a name the
    /// app chose, so the prompt gets no title. Blank counts as nothing.
    func testAManualRecordingWithoutATitleIsNamedAfterTheAppAndHasNoPromptTitle() async throws {
        for typed in ["", "   "] {
            let job = try await recordManually { try await $0.startManualRecording(pid: 1234, appName: "Chrome", title: typed) }

            XCTAssertEqual(job.meetingTitle, "Chrome", "typed: \"\(typed)\"")
            XCTAssertNil(job.promptTitle, "typed: \"\(typed)\"")
        }
    }

    func testAManualRecordingWithATypedTitleHasIt() async throws {
        let job = try await recordManually { loop in
            try await loop.startManualRecording(pid: 1234, appName: "Chrome", title: "Budget Review")
        }

        XCTAssertEqual(job.meetingTitle, "Budget Review")
        XCTAssertEqual(job.promptTitle, "Budget Review")
    }

    func testAMicrophoneRecordingHasNoPromptTitle() async throws {
        let job = try await recordManually { try await $0.startMicrophoneRecording() }

        XCTAssertEqual(job.meetingTitle, ManualRecordingInfo.microphoneTitle)
        XCTAssertNil(job.promptTitle)
    }

    // MARK: - Jobs whose title is always made up

    func testARecoveredRecordingHasNoPromptTitle() async throws {
        let dir = try makeTempDirectory(prefix: "TitleOriginRecovery")
        let recordings = dir.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        try Data(repeating: 0xFF, count: 100).write(to: recordings.appendingPathComponent("20261114_101500_mix.wav"))
        let queue = PipelineQueue(logDir: dir)

        await queue.recoverOrphanedRecordings(recordingsDir: recordings)

        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.meetingTitle, "Recovered Recording (20261114_101500)")
        XCTAssertNil(job.promptTitle)
    }

    /// Both stamps the app writes, and a name a user gave a file: an import
    /// is named after its file, which says nothing about the meeting.
    func testAnImportedFileHasNoPromptTitle() throws {
        let controller = try makeActivatedPipelineController { MockEngine() }
        let names = ["20261114_1015_weekly_ab12cd34.wav", "20261114_101500_mix.wav", "Aufnahme 3.wav"]

        let ids = controller.enqueueFiles(names.map { URL(fileURLWithPath: "/tmp/\($0)") })

        let jobs = controller.queue.jobs.filter { ids.contains($0.id) }
        XCTAssertEqual(Set(jobs.map(\.meetingTitle)), ["20261114_1015_weekly_ab12cd34", "20261114_101500", "Aufnahme 3"])
        XCTAssertEqual(jobs.map(\.promptTitle), [nil, nil, nil])
    }

    /// A re-imported recording keeps its sidecar's title for its name, but the
    /// sidecar does not say whether that title was the meeting's own.
    func testAReimportWithASidecarTitleHasNoPromptTitle() throws {
        let controller = try makeActivatedPipelineController { MockEngine() }
        let dir = try makeTempDirectory(prefix: "TitleOriginReimport")
        let app = dir.appendingPathComponent("standup_app.wav")
        let mic = dir.appendingPathComponent("standup_mic.wav")
        FileManager.default.createFile(atPath: app.path, contents: Data("RIFF".utf8))
        FileManager.default.createFile(atPath: mic.path, contents: Data("RIFF".utf8))
        try RecordingSidecar(
            title: "Weekly Sync", appName: "Microsoft Teams",
            startedAt: Date(), stoppedAt: Date(), participants: [], micDelaySeconds: 0, trigger: .auto,
            mixFilename: "standup_mix.wav", appFilename: "standup_app.wav", micFilename: "standup_mic.wav",
        ).write(toDirectory: dir, basename: "standup")

        controller.enqueueFiles([app, mic])

        let job = try XCTUnwrap(controller.queue.jobs.first)
        XCTAssertEqual(job.meetingTitle, "Weekly Sync")
        XCTAssertNil(job.promptTitle)
    }

    func testAnUploadHasNoPromptTitle() throws {
        let controller = try makeActivatedPipelineController { MockEngine() }
        let dir = controller.queueEnvironment.uploadsDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let upload = dir.appendingPathComponent(String(repeating: "d", count: 32) + ".wav")
        try Data("RIFF".utf8).write(to: upload)

        let id = try XCTUnwrap(controller.enqueueUpload(
            upload, uploadID: String(repeating: "d", count: 32), title: "Weekly Sync.m4a", autoSkipNaming: true,
        ))

        let job = try XCTUnwrap(controller.queue.jobs.first { $0.id == id })
        XCTAssertNil(job.promptTitle)
    }

    func testANotesJobFromATranscriptHasNoPromptTitle() throws {
        let dir = try makeTempDirectory(prefix: "TitleOriginNotes")
        let transcript = dir.appendingPathComponent("20261114_1015_weekly.txt")
        try "[Me] Hello".write(to: transcript, atomically: true, encoding: .utf8)
        let queue = PipelineQueue(logDir: dir)

        queue.enqueueNotes(fromTranscripts: [transcript])

        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.meetingTitle, "20261114_1015_weekly")
        XCTAssertNil(job.promptTitle)
    }

    // MARK: - What the provider is sent

    /// Runs `job`'s notes through the queue, the path a notes retry takes,
    /// and returns the provider it reached.
    private func notesProvider(forJobTitled title: String, origin: MeetingTitleOrigin) async throws -> MockProtocolGen {
        let dir = try makeTempDirectory(prefix: "TitleOriginPrompt")
        let transcript = dir.appendingPathComponent("20261114_1015_sprint.txt")
        try "[Me] Hello".write(to: transcript, atomically: true, encoding: .utf8)
        let generator = MockProtocolGen()
        let queue = PipelineQueue(
            engine: MockEngine(), diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { generator },
            outputDir: dir, logDir: dir,
        )
        var job = PipelineJob(
            meetingTitle: title, appName: "Zoom",
            mixPath: nil, appPath: nil, micPath: nil, micDelay: 0, titleOrigin: origin,
        )
        job.transcriptPath = transcript
        job.notesBasename = transcript.deletingPathExtension().lastPathComponent
        job.generatesNotesOnly = true

        queue.enqueue(job)
        await queue.awaitProcessing()

        XCTAssertTrue(generator.generateCalled, "test premise: the provider was asked for notes")
        return generator
    }

    func testAPlaceholderTitledJobSendsNoTitleToTheProvider() async throws {
        let generator = try await notesProvider(
            forJobTitled: PowerAssertionDetector.placeholderTitle(appName: "Zoom"), origin: .placeholder,
        )

        XCTAssertNil(generator.capturedTitle)
    }

    func testAMeetingTitledJobSendsItsTitle() async throws {
        let generator = try await notesProvider(forJobTitled: "Sprint Review", origin: .meeting)

        XCTAssertEqual(generator.capturedTitle, "Sprint Review")
    }

    // MARK: - Snapshots

    private func encodedObject(_ job: PipelineJob) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as? [String: Any])
    }

    private func meetingTitledJob() -> PipelineJob {
        PipelineJob(
            meetingTitle: "Sprint Review", appName: "Microsoft Teams",
            mixPath: nil, appPath: nil, micPath: nil, micDelay: 0, titleOrigin: .meeting,
        )
    }

    /// A job saved before the origin existed decodes without one, and without
    /// an origin nothing says its title is the meeting's.
    func testAJobFromAnOlderSnapshotHasNoPromptTitle() throws {
        let job = meetingTitledJob()
        var object = try encodedObject(job)
        XCTAssertNotNil(object.removeValue(forKey: "titleOrigin"), "test premise: the key is encoded")

        let old = try JSONDecoder().decode(PipelineJob.self, from: JSONSerialization.data(withJSONObject: object))
        let roundTripped = try JSONDecoder().decode(PipelineJob.self, from: JSONEncoder().encode(job))

        XCTAssertNil(old.promptTitle)
        XCTAssertEqual(roundTripped.promptTitle, "Sprint Review")
    }

    /// An origin a later build added must not make the snapshot unreadable; it
    /// counts as a title the app made up.
    func testAnUnknownOriginDecodesAsAPlaceholder() throws {
        var object = try encodedObject(meetingTitledJob())
        object["titleOrigin"] = "future"

        let decoded = try JSONDecoder().decode(PipelineJob.self, from: JSONSerialization.data(withJSONObject: object))

        XCTAssertEqual(decoded.meetingTitle, "Sprint Review")
        XCTAssertNil(decoded.promptTitle)
    }
}
