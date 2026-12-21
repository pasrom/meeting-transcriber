@testable import Audio
import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// The sentence a failed Cohere load or download is reported with, and the
/// job error text it ends up in. FluidAudio's and Cocoa's own descriptions can
/// carry the model folder, so these pin which errors are shown as they are and
/// which collapse to a fixed, path-free sentence. Nothing here touches the
/// network or CoreML.
@MainActor
final class CohereLoadFailureReasonTests: XCTestCase {
    private let path = "/Users/alice/Library/Application Support/FluidAudio/Models/cohere-transcribe-2.0-nano/q8"

    // MARK: - Network

    func testANetworkErrorKeepsItsOwnDescription() {
        let error = URLError(.notConnectedToInternet)

        XCTAssertEqual(
            CohereLoadFailureReason.describe(error),
            "The download from Hugging Face failed: \(error.localizedDescription)",
        )
    }

    /// These carry at most a status, the server's message or an operation tag.
    func testDownloadErrorsWithoutAPathKeepTheirDescription() {
        let errors: [DownloadError] = [
            .invalidResponse,
            .rateLimited(statusCode: 429, message: "slow down"),
            .networkDisabled(operation: "download(cohere-transcribe-2.0-nano)"),
        ]
        for error in errors {
            XCTAssertEqual(
                CohereLoadFailureReason.describe(error),
                "The download from Hugging Face failed: \(error.localizedDescription)",
                "\(error)",
            )
        }
    }

    func testDownloadErrorsThatNameAPathCollapseToAFixedSentence() {
        let errors: [DownloadError] = [
            .downloadFailed(path: path, underlying: URLError(.timedOut)),
            .modelNotFound(path: path),
            .stalled(path: path, window: 30),
        ]
        for error in errors {
            XCTAssertEqual(CohereLoadFailureReason.describe(error), "The download from Hugging Face failed.", "\(error)")
        }
    }

    // MARK: - Model files

    /// Only a missing model has a sentence of its own; every other Cohere
    /// load error says the files could not be loaded, without their folder.
    func testOtherCohereErrorsCollapseToAFixedSentence() {
        let errors: [CohereAsrError] = [
            .encodingFailed("Encoder at \(path)/cohere_encoder.mlmodelc failed"),
            .decodingFailed("Decoder at \(path)/cohere_decoder.mlmodelc failed"),
        ]
        for error in errors {
            XCTAssertEqual(
                CohereLoadFailureReason.describe(error), "Cohere Transcribe could not load the model files.", "\(error)",
            )
        }
    }

    // MARK: - Job error text

    /// A failed job shows the error's `localizedDescription`: it names the
    /// engine and carries the load's reason, so the user sees why.
    func testTheJobErrorTextCarriesTheLoadFailureReason() async throws {
        let engine = CohereEngine(
            modelsRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("cohere-reason-tests-\(UUID().uuidString)", isDirectory: true),
        )
        engine.installModelLoadForTesting { _ in throw CohereAsrError.modelNotFound("decoder missing") }
        let dir = try makeTempDirectory(prefix: "cohere_reason")
        let audio = dir.appendingPathComponent("audio.wav")
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.01, count: 16000), sampleRate: 16000, url: audio)

        do {
            _ = try await engine.transcribeSegments(audioPath: audio)
            XCTFail("expected a throw")
        } catch {
            let reason = try XCTUnwrap(engine.loadFailureReason)
            XCTAssertEqual(error.localizedDescription, "Cohere Transcribe model not loaded: \(reason)")
        }
        XCTAssertEqual(CohereEngineError.modelNotLoaded(reason: nil).localizedDescription, "Cohere Transcribe model not loaded")
    }
}
