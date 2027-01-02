@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A voice left out by the labels the real diarizer gives, on the public
/// three-speaker fixture. The words and their times come from its reference, so
/// that the lines can be compared one by one.
@MainActor
final class LeaveVoiceOutE2ETests: XCTestCase {
    func testOneOfThreeRealVoicesGoesAndTheOthersStayWhole() async throws {
        try skipIfCIWithoutE2EOptIn("requires the diarization models")
        let truth = try GroundTruth.load(named: "three_speakers_de")
        let dir = try makeTempDirectory(prefix: "leave-voice-out-e2e")
        let audio = dir.appendingPathComponent("meeting.wav")
        try FileManager.default.copyItem(at: truth.audioURL, to: audio)
        let engine = MockEngine()
        engine.segmentsToReturn = truth.turns.map { TimestampedSegment(start: $0.start, end: $0.end, text: $0.text) }
        let generator = MockProtocolGen()
        let queue = PipelineQueue(
            engine: engine, diarizationFactory: { FluidDiarizer() }, protocolGeneratorFactory: { generator },
            outputDir: dir.appendingPathComponent("output"), logDir: dir,
            stagingDir: dir.appendingPathComponent("staging"), diarizeEnabled: true,
            speakerRange: .exactly(3),
        )
        queue.enqueue(PipelineJob(
            meetingTitle: "Sync", appName: "Import", mixPath: audio, appPath: nil, micPath: nil, micDelay: 0,
        ))
        await queue.awaitProcessing()
        let job = try XCTUnwrap(queue.jobs.first)
        let data = try XCTUnwrap(queue.naming.speakerNamingDataByJob[job.id], job.error ?? "no naming data")
        XCTAssertEqual(data.mapping.count, 3, "test premise: three voices")
        let voice = try XCTUnwrap(data.transcript?.segments.first { $0.text == truth.turns[1].text }?.voice)

        XCTAssertNil(try queue.completeSpeakerNaming(
            jobID: job.id, result: .leavingOut(XCTUnwrap(LeaveOutAnswer(leavingOut: [voice], names: [:], of: data))),
        ))
        await waitFor(queue.jobs.first?.state == .done)

        let text = try String(contentsOf: XCTUnwrap(job.transcriptPath), encoding: .utf8)
        for turn in truth.turns {
            XCTAssertEqual(text.contains(turn.text), turn.speaker != truth.turns[1].speaker, "\(turn.speaker): \(turn.text)\n\(text)")
        }
        XCTAssertEqual(generator.capturedTranscript, text)
    }
}
