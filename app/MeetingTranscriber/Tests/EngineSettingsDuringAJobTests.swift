@testable import Audio
@testable import Core
import FluidAudio
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// Both tracks of a recording are transcribed with the language and the
/// vocabulary its run started with, also when Settings hands the engine others
/// during the first track. Real engines in a real queue; only the decodes are
/// replaced.
@MainActor
final class EngineSettingsDuringAJobTests: XCTestCase {
    func testWhisperKitKeepsLanguageAndVocabulary() async throws {
        let engine = WhisperKitEngine()
        let client = CapturingWhisperDecodingClient()
        engine.installDecodingClientForTesting(client)
        engine.language = "de"
        engine.customVocabularyPath = try vocabularyFile("Northstar\n")
        engine.vocabularyPromptEnabled = true
        let other = try vocabularyFile("Mikael\n")
        client.onFile = {
            engine.language = "en"
            engine.customVocabularyPath = other
        }

        try await transcribeCall(with: engine)

        XCTAssertEqual(client.fileLanguages, ["de", "de"])
        XCTAssertEqual(client.filePrompts, [.tokens([101, 102]), .tokens([101, 102])])
    }

    func testCaptionsFollowTheChangeWhileAFileKeepsItsChoices() async throws {
        let engine = WhisperKitEngine()
        let client = CapturingWhisperDecodingClient()
        engine.installDecodingClientForTesting(client)
        engine.language = "de"
        engine.customVocabularyPath = try vocabularyFile("Northstar\n")
        engine.vocabularyPromptEnabled = true
        let choices = engine.transcriptionChoices

        engine.language = "en"
        engine.vocabularyPromptEnabled = false
        _ = try await engine.transcribeSamples([Float](repeating: 0, count: 2 * AudioConstants.targetSampleRate))
        let missing = try makeTempDirectory(prefix: "engine_settings").appendingPathComponent("missing.wav")
        _ = try await engine.transcribeSegments(audioPath: missing, choices: choices)

        XCTAssertEqual(client.sampleLanguages, ["en"])
        XCTAssertEqual(client.samplePrompts, [.noPrompt])
        XCTAssertEqual(client.fileLanguages, ["de"])
        XCTAssertEqual(client.filePrompts, [.tokens([101, 102])])
    }

    func testParakeetKeepsLanguageAndVocabulary() async throws {
        let engine = ParakeetEngine()
        engine.language = "de"
        engine.customVocabularyPath = try vocabularyFile("Northstar\n")
        let other = try vocabularyFile("Mikael\n")
        var languages: [Language?] = []
        var prepared: [[String]] = []
        engine.installVocabularyPreparationForTesting { prepared.append($0) }
        engine.installTranscriptionForTesting(
            file: { _, language in
                languages.append(language)
                engine.language = "en"
                engine.customVocabularyPath = other
                return ASRResult(text: "text", confidence: 1, duration: 1, processingTime: 0.01)
            },
            samples: { _ in ASRResult(text: "", confidence: 1, duration: 1, processingTime: 0.01) },
        )

        try await transcribeCall(with: engine)

        XCTAssertEqual(languages, [.german, .german])
        XCTAssertEqual(prepared, [["Northstar"]])
    }

    func testCohereKeepsItsLanguage() async throws {
        let engine = try CohereEngine(modelsRoot: makeTempDirectory(prefix: "cohere_settings"))
        engine.language = "de"
        var languages: [CohereAsrConfig.Language?] = []
        engine.installModelLoadForTesting { _ in }
        engine.installTranscriptionForTesting { _, options in
            languages.append(options.language)
            engine.language = "en"
            return CoherePipeline.TranscriptionResult(
                text: "text", tokenIds: [], encoderSeconds: 0, decoderSeconds: 0, totalSeconds: 0, cappedWindows: 0,
                wordTimings: [], alignmentError: nil,
            )
        }

        try await transcribeCall(with: engine)

        XCTAssertEqual(languages, [.german, .german])
    }

    // MARK: - Helpers

    private func transcribeCall(with engine: any TranscribingEngine) async throws {
        let dir = try makeTempDirectory(prefix: "engine_settings")
        func track(_ name: String) throws -> URL {
            let url = dir.appendingPathComponent("\(name).wav")
            let samples = [Float](repeating: 0.01, count: 2 * AudioConstants.targetSampleRate)
            try AudioMixer.saveWAV(samples: samples, sampleRate: AudioConstants.targetSampleRate, url: url)
            return url
        }
        let queue = PipelineQueue(
            engine: engine, diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { nil },
            outputDir: dir, logDir: dir, stagingDir: dir.appendingPathComponent("staging"),
            diarizeEnabled: false, inFlightRuns: InFlightRunRegistry(),
        )
        try queue.enqueue(PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: track("mix"),
            appPath: track("app"), micPath: track("mic"), micDelay: 0,
        ))
        await queue.awaitProcessing()
    }

    private func vocabularyFile(_ terms: String) throws -> String {
        let url = try makeTempDirectory(prefix: "vocabulary").appendingPathComponent("terms.txt")
        try terms.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }
}
