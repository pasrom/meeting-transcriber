@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// End-to-end coverage for the chain `FluidVAD → engine → VadSegmentMap.remap`.
/// Both halves are unit-tested in isolation (`FluidVADTests`, `VadSegmentMap`
/// remap math), but the integration is the historical hotspot — silent or
/// off-by-one drift in `extractSpeechSamples` or `remapTimestamps` causes the
/// final protocol to attribute speech to the wrong wall-clock minute.
///
/// Strategy: feed a fixture with an engineered 5 s silence in [8s, 13s] of
/// the original timeline. After VAD-trim + transcribe + remap, no segment may
/// start in the part of it that was cut out; one may start in the silence kept
/// on either side. Segments after t=13s must remain after t=13s. Gated like the
/// rest of `*E2ETests`: needs the WhisperKit model.
@MainActor
final class VADEnginePipelineE2ETests: XCTestCase {
    private static let fixtureName = "two_speakers_de_with_silence.wav"
    // Must match `scripts/generate_test_audio_with_silence.sh`: split source at
    // 8 s + insert 5 s silence → silence range [8 s, 13 s] on the original
    // timeline. If the script changes, regenerate the fixture and update both.
    // Speech is silent for longer: by two_speakers_de_truth.json one turn ends at
    // 8.06 s and the next starts at 9.06 s, 5 s later here.
    private static let silenceStart: TimeInterval = 8.0
    private static let silenceEnd: TimeInterval = 13.0

    func test_vadTrimAndRemap_keepsTranscriptOutOfSilence() async throws {
        try skipIfCIWithoutE2EOptIn("requires WhisperKit model download")
        let fixture = try existingFixture()

        let engine = WhisperKitEngine()
        engine.modelVariant = "openai_whisper-small"
        engine.language = "de"
        await engine.loadModel()
        XCTAssertEqual(engine.modelState, .loaded)

        let vad = FluidVAD(threshold: 0.5)
        let (samples, _) = try await AudioMixer.loadAudioAsFloat32(url: fixture)
        let map = try await vad.detectSpeech(samples: samples)
        XCTAssertFalse(map.segments.isEmpty, "VAD should detect speech around the engineered silence")

        // Enough of the pause stays in for the engine to see one there, and most
        // of it is cut out.
        let cut = try XCTUnwrap(
            zip(map.segments, map.segments.dropFirst()).max { $0.1.start - $0.0.end < $1.1.start - $1.0.end },
        )
        let kept = (cut.0.end - 8.06) + (14.06 - cut.1.start)
        XCTAssertGreaterThan(kept, TimestampedSegment.pauseSplitSeconds)
        XCTAssertLessThan(kept, 2.5)

        // Extract speech-only samples and write them to a temp file so the engine
        // sees the same trimmed input that PipelineQueue would feed it.
        let trimmedSamples = map.extractSpeechSamples(from: samples)
        XCTAssertGreaterThan(trimmedSamples.count, 0)
        let tmpDir = try makeTempDirectory(prefix: "vad_pipeline")
        let trimmedPath = tmpDir.appendingPathComponent("vad_trimmed.wav")
        try AudioMixer.saveWAV(
            samples: trimmedSamples,
            sampleRate: AudioConstants.targetSampleRate,
            url: trimmedPath,
        )

        let trimmedSegments = try await engine.transcribeSegments(audioPath: trimmedPath)
        XCTAssertFalse(trimmedSegments.isEmpty, "engine should produce transcript on trimmed audio")
        let remapped = map.remapTimestamps(trimmedSegments)

        // Core invariant: no segment starts in the silence that was cut out. One
        // may start in the silence kept beside the speech.
        let edgeSlop: TimeInterval = 0.3
        let innerStart = cut.0.end
        let innerEnd = cut.1.start
        for seg in remapped {
            XCTAssertFalse(
                seg.start > innerStart && seg.start < innerEnd,
                "segment start \(seg.start) lies inside engineered silence "
                    + "[\(innerStart), \(innerEnd)]: \(seg.text)",
            )
        }
        XCTAssertGreaterThan(innerStart, Self.silenceStart)
        XCTAssertLessThan(innerStart, Self.silenceStart + 1.2, "the silence kept and one chunk of the detector")

        // At least one segment must originate after the silence so we know the
        // post-silence audio survived the trim+remap (catches a regression that
        // accidentally drops the back half).
        XCTAssertTrue(
            remapped.contains { $0.start >= Self.silenceEnd - edgeSlop },
            "no transcript segment landed after silenceEnd — back half was dropped or "
                + "remap collapsed everything: \(remapped.map(\.start))",
        )

        // The remapped timeline must respect the fixture's wall-clock duration:
        // every segment end must be ≤ originalDuration. A drift bug that returned
        // trimmed-relative timestamps would produce ends well past the original.
        let originalDuration = TimeInterval(samples.count) / 16000
        for seg in remapped {
            XCTAssertLessThanOrEqual(
                seg.end,
                originalDuration + edgeSlop,
                "segment end \(seg.end) exceeds original duration \(originalDuration) — "
                    + "remap likely returned trimmed-timeline timestamps",
            )
        }
    }

    private func existingFixture() throws -> URL {
        let fixture = fixtureURL(Self.fixtureName)
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: fixture.path),
            "Fixture missing: \(fixture.path) — run scripts/generate_test_audio_with_silence.sh",
        )
        return fixture
    }

    /// At a threshold of 0 every chunk counts as speech, so nothing is cut.
    func testAFileWithNothingToCutIsReadAsItIs() async throws {
        try skipIfCIWithoutE2EOptIn("requires VAD model download")
        let fixture = try existingFixture()
        for (threshold, text) in [(Float(0), "whole file"), (0.5, "trimmed")] {
            let dir = try makeTempDirectory(prefix: "vad_nothing_cut")
            let engine = MockEngine()
            engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 1, text: "whole file")]
            engine.segmentsByPathSuffix = ["vad_trimmed.wav": [TimestampedSegment(start: 0, end: 1, text: "trimmed")]]
            let queue = PipelineQueue(
                engine: engine, diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { MockProtocolGen() },
                outputDir: dir.appendingPathComponent("out"), logDir: dir, vadConfig: VADConfig(threshold: threshold),
            )
            let audio = dir.appendingPathComponent("import.wav")
            try FileManager.default.copyItem(at: fixture, to: audio)
            queue.enqueue(PipelineJob(
                meetingTitle: "Import", appName: "File", mixPath: audio, appPath: nil, micPath: nil, micDelay: 0,
            ))
            await queue.processNext()

            let transcript = try XCTUnwrap(queue.jobs.first?.transcriptPath)
            XCTAssertTrue(try String(contentsOf: transcript, encoding: .utf8).contains(text), "threshold \(threshold)")
        }
    }
}
