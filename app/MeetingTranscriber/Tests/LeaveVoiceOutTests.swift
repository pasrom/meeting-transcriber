import AudioTapLib
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// A confirm that leaves voices out of the transcript and the notes, from the
/// answer to the files. What a restart makes of it is `LeaveVoiceOutRestartTests`.
@MainActor
final class LeaveVoiceOutTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var meeting: LeaveVoiceOutFixture!

    private let radio = LeaveVoiceOutFixture.radio

    override func setUp() async throws {
        try await super.setUp()
        meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out"))
    }

    private func finished(_ queue: PipelineQueue) async throws -> PipelineJob {
        await waitFor(queue.jobs.first?.state == .done)
        await queue.awaitSnapshotFlush()
        return try XCTUnwrap(queue.jobs.first)
    }

    // MARK: - What goes and what stays

    func testTheVoiceIsInNeitherTheTranscriptNorTheNotes() async throws {
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        XCTAssertFalse(meeting.filesWithRadio().isEmpty, "test premise")

        XCTAssertNil(try queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: [radio], of: job, in: queue, names: ["SPEAKER_0": "Dana"]),
        ))
        let done = try await finished(queue)

        let expected = "[00:00] Dana: Hello all\n[00:10] Dana: Let us start\n[00:15] SPEAKER_1: Fine with me"
        XCTAssertEqual(try meeting.transcript(of: done), expected)
        XCTAssertEqual(meeting.generator.capturedTranscript, expected)
        XCTAssertEqual(meeting.filesWithRadio(), [], "nor in the notes, nor in a file kept for the naming")
        XCTAssertNil(done.leaveOutAnswer)
    }

    /// The draft puts lines under one name into one block, also when two voices
    /// carry it, and the block has no label. The voice goes all the same, and
    /// what it stood between grows together.
    func testAVoiceIsTakenOutOfABlockItWasMergedInto() {
        var segments = [
            TimestampedSegment(start: 0, end: 2, text: "one", speaker: "Dana"),
            TimestampedSegment(start: 2, end: 3, text: "jam", speaker: "Dana"),
            TimestampedSegment(start: 3, end: 5, text: "two", speaker: "Dana"),
        ]
        for (index, voice) in ["SPEAKER_0", radio, "SPEAKER_0"].enumerated() { segments[index].voice = voice }
        func text(_ segments: [TimestampedSegment]) -> String {
            LabeledTranscript(segments: segments, note: nil, micMuted: []).text
        }

        XCTAssertEqual(text(segments), "[00:00] Dana: one jam two", "test premise")
        XCTAssertEqual(text(segments.leavingOut([radio], naming: [:])), "[00:00] Dana: one two")
    }

    /// Unmarked, a confirm is the one from before, whatever was stored for it.
    func testWithoutAMarkTheConfirmedTranscriptIsTheRenamedDraft() async throws {
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        let draft = try meeting.transcript(of: job)

        queue.completeSpeakerNaming(jobID: job.id, result: .confirmed(["SPEAKER_0": "Dana"]))
        let done = try await finished(queue)

        XCTAssertEqual(try meeting.transcript(of: done), draft.replacingOccurrences(of: "SPEAKER_0:", with: "Dana:"))
        XCTAssertNil(done.voicesLeftOut)
    }

    /// Two voices under one name: only the marked one goes.
    func testAVoiceThatSharesItsNameWithAParticipantGoesAlone() async throws {
        meeting.speakers.updateDB(
            mapping: ["a": "Dana"], embeddings: ["a": [1, 0, 0]], speakingTimes: ["a": 60],
        )
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)

        try queue.completeSpeakerNaming(jobID: job.id, result: meeting.answer(
            leavingOut: [radio], of: job, in: queue, names: ["SPEAKER_1": "Dana", radio: "Dana"],
        ))
        let done = try await finished(queue)

        let text = try meeting.transcript(of: done)
        XCTAssertFalse(text.contains(LeaveVoiceOutFixture.radioWords), text)
        for words in ["Hello all", "Let us start", "Fine with me"] { XCTAssertTrue(text.contains(words), text) }
        XCTAssertFalse(text.contains("SPEAKER_"), text)
    }

    /// Both tracks were diarized and use the same raw labels.
    func testOnTwoTracksOnlyTheMarkedTracksVoiceGoes() async throws {
        meeting.engine.segmentsByPathSuffix = [
            "app_16k.wav": [TimestampedSegment(start: 0, end: 4, text: "remote words")],
            "mic_16k.wav": [TimestampedSegment(start: 5, end: 9, text: "local words")],
        ]
        meeting.diarization.resultToReturn = Self.oneVoice
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(
            in: queue, dualSource: true, micMuted: [MicMuteInterval(start: 20, end: 30)],
        )

        try queue.completeSpeakerNaming(jobID: job.id, result: meeting.answer(
            leavingOut: ["M_SPEAKER_0"], of: job, in: queue, names: ["R_SPEAKER_0": "Dana"],
        ))
        let done = try await finished(queue)

        XCTAssertEqual(
            try meeting.transcript(of: done), "[00:00] Dana: remote words\n[Mic muted 00:20–00:30]", "the mute marker stays",
        )
    }

    /// The track that was not diarized has one speaker for all its lines, no
    /// label, and no row in the window: nothing of it can be taken.
    func testTheLinesOfATrackWithoutDiarizationStay() async throws {
        for (failing, kept) in [("mic_16k.wav", "local words"), ("app_16k.wav", "remote words")] {
            meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out-fallback"))
            meeting.engine.segmentsByPathSuffix = [
                "app_16k.wav": [
                    TimestampedSegment(start: 0, end: 4, text: "remote words"),
                    TimestampedSegment(start: 10, end: 14, text: "second voice"),
                ],
                "mic_16k.wav": [
                    TimestampedSegment(start: 0.5, end: 4, text: "local words"),
                    TimestampedSegment(start: 10.5, end: 14, text: "second voice"),
                ],
            ]
            meeting.diarization.resultToReturn = Self.twoVoices
            meeting.diarization.throwOnPathSuffix = failing
            let queue = meeting.makeQueue()
            let job = try await meeting.waitingJob(in: queue, dualSource: true)
            let data = try XCTUnwrap(queue.naming.speakerNamingDataByJob[job.id])
            let first = try XCTUnwrap(data.mapping.keys.first { $0.hasSuffix("SPEAKER_0") }, "\(data.mapping)")

            try queue.completeSpeakerNaming(
                jobID: job.id, result: meeting.answer(leavingOut: [first], of: job, in: queue),
            )
            let text = try await meeting.transcript(of: finished(queue))

            XCTAssertTrue(text.contains(kept), "\(failing): \(text)")
            XCTAssertFalse(text.contains(kept == "local words" ? "remote words" : "local words"), "\(failing): \(text)")
        }
    }

    func testTheRecordingNoteStays() async throws {
        meeting.engine.throwingPathSuffixes = ["mic_16k.wav"]
        meeting.diarization.resultToReturn = Self.twoVoices
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue, dualSource: true)
        let draft = try meeting.transcript(of: job)
        let note = try XCTUnwrap(draft.components(separatedBy: "\n\n").first { $0.hasPrefix("[Recording note:") }, draft)
        let data = try XCTUnwrap(queue.naming.speakerNamingDataByJob[job.id])
        let second = try XCTUnwrap(data.mapping.keys.first { $0.hasSuffix("SPEAKER_1") })

        try queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: [second], of: job, in: queue),
        )
        let text = try await meeting.transcript(of: finished(queue))

        XCTAssertTrue(text.hasPrefix(note + "\n\n"), text)
        XCTAssertNotEqual(text, draft)
    }

    /// The names a re-run found are on a transcript of its own segments.
    func testAfterARerunTheVoiceIsTakenByTheLabelsOfTheRerun() async throws {
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        // The radio is somebody else's label now.
        meeting.diarization.resultToReturn = DiarizationResult(
            segments: [
                .init(start: 0, end: 4, speaker: radio), .init(start: 5, end: 9, speaker: "SPEAKER_0"),
                .init(start: 10, end: 14, speaker: radio), .init(start: 15, end: 19, speaker: "SPEAKER_1"),
            ],
            speakingTimes: ["SPEAKER_0": 4, "SPEAKER_1": 4, radio: 8], autoNames: [:],
            embeddings: ["SPEAKER_0": [0, 0, 1], "SPEAKER_1": [0, 1, 0], radio: [1, 0, 0]],
        )
        let before = try meeting.answer(leavingOut: [radio], of: job, in: queue)
        queue.completeSpeakerNaming(jobID: job.id, result: .rerun(.auto))
        await waitFor(queue.naming.lateWork[job.id] == nil)
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")

        XCTAssertNotNil(
            queue.completeSpeakerNaming(jobID: job.id, result: before),
            "an answer to the labels from before would take a participant's lines",
        )
        try queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: ["SPEAKER_0"], of: job, in: queue),
        )
        let text = try await meeting.transcript(of: finished(queue))

        XCTAssertFalse(text.contains(LeaveVoiceOutFixture.radioWords), text)
        XCTAssertTrue(text.contains("Hello all"), text)
    }

    // MARK: - What is learned from it

    /// The radio had been recognised as somebody: its automatic name must not
    /// teach that person the radio's voice.
    func testNothingIsLearnedFromTheVoice() async throws {
        meeting.speakers.updateDB(mapping: ["a": "Kim"], embeddings: ["a": [0, 0, 1]], speakingTimes: ["a": 60])
        let kim = try JSONEncoder().encode(XCTUnwrap(meeting.speakers.loadDB().first))
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        XCTAssertEqual(queue.naming.speakerNamingDataByJob[job.id]?.mapping[radio], "Kim", "test premise: recognised")

        try queue.completeSpeakerNaming(jobID: job.id, result: meeting.answer(
            leavingOut: [radio], of: job, in: queue, names: ["SPEAKER_0": "Dana", radio: "Kim"],
        ))
        let done = try await finished(queue)

        XCTAssertEqual(meeting.speakers.loadDB().map(\.name).sorted(), ["Dana", "Kim"])
        let after = try XCTUnwrap(meeting.speakers.loadDB().first { $0.name == "Kim" })
        XCTAssertEqual(after.embeddings, try JSONDecoder().decode(StoredSpeaker.self, from: kim).embeddings)
        let notes = try String(contentsOf: XCTUnwrap(done.protocolPath), encoding: .utf8)
        XCTAssertFalse(notes.contains("Kim"), notes)

        await waitFor { await !self.meeting.recognitionLog.loadRecent(within: 3600).isEmpty }
        let labels = await meeting.recognitionLog.loadRecent(within: 3600).map(\.label)
        XCTAssertEqual(labels.sorted(), ["SPEAKER_0", "SPEAKER_1"])
    }

    // MARK: - Refusals

    /// Refused in the session: the Return key does not go through the window's
    /// buttons.
    func testLeavingEverybodyOutIsRefused() async throws {
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        let draft = try meeting.transcript(of: job)

        let refusal = try queue.completeSpeakerNaming(jobID: job.id, result: meeting.answer(
            leavingOut: ["SPEAKER_0", "SPEAKER_1", radio], of: job, in: queue,
        ))

        XCTAssertEqual(refusal, .leaveOutNothingLeft)
        try assertUntouched(job, in: queue, draft: draft)
    }

    func testAChangedTranscriptIsRefusedAndKeepsTheChange() async throws {
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        let edited = try meeting.transcript(of: job) + "\nadded by hand"
        try edited.write(to: XCTUnwrap(job.transcriptPath), atomically: true, encoding: .utf8)

        let refusal = try queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: [radio], of: job, in: queue),
        )

        XCTAssertEqual(refusal, .leaveOutTranscriptChanged)
        try assertUntouched(job, in: queue, draft: edited)
    }

    func testAMissingTranscriptIsRefused() async throws {
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        try FileManager.default.removeItem(at: XCTUnwrap(job.transcriptPath))

        XCTAssertEqual(
            try queue.completeSpeakerNaming(jobID: job.id, result: meeting.answer(leavingOut: [radio], of: job, in: queue)),
            .leaveOutTranscriptMissing,
        )
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending)
    }

    /// Naming data from before the segments were kept with it.
    func testOldNamingDataDecodesAndOffersNoVoiceToLeaveOut() async throws {
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        let answer = try meeting.answer(leavingOut: [radio], of: job, in: queue)
        let encoded = try JSONEncoder().encode(queue.naming.speakerNamingDataByJob[job.id])
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(fields.removeValue(forKey: "transcript"), "test premise")

        let old = try JSONDecoder().decode(
            PipelineQueue.SpeakerNamingData.self, from: JSONSerialization.data(withJSONObject: fields),
        )
        queue.naming.speakerNamingDataByJob[job.id] = old

        XCTAssertNil(LeaveOutAnswer(leavingOut: [radio], names: [:], of: old))
        XCTAssertEqual(queue.completeSpeakerNaming(jobID: job.id, result: answer), .leaveOutOtherTranscript)
    }

    private func assertUntouched(_ job: PipelineJob, in queue: PipelineQueue, draft: String) throws {
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending)
        XCTAssertNil(queue.jobs.first?.leaveOutAnswer)
        XCTAssertEqual(try meeting.transcript(of: job), draft)
        XCTAssertEqual(meeting.speakers.loadDB().map(\.name), [])
        XCTAssertFalse(meeting.generator.generateCalled)
    }

    private static let oneVoice = DiarizationResult(
        segments: [.init(start: 0, end: 9, speaker: "SPEAKER_0")],
        speakingTimes: ["SPEAKER_0": 9], autoNames: [:], embeddings: ["SPEAKER_0": [1, 0, 0]],
    )

    private static let twoVoices = DiarizationResult(
        segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0"), .init(start: 10, end: 14, speaker: "SPEAKER_1")],
        speakingTimes: ["SPEAKER_0": 5, "SPEAKER_1": 4], autoNames: [:],
        embeddings: ["SPEAKER_0": [1, 0, 0], "SPEAKER_1": [0, 1, 0]],
    )
}
