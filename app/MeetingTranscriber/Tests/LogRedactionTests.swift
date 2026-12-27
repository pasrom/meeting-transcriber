@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

final class LogRedactionTests: XCTestCase {
    func test_pseudonymized_isStable() {
        XCTAssertEqual("Speaker A".pseudonymized, "Speaker A".pseudonymized)
    }

    func test_pseudonymized_differsAcrossNames() {
        XCTAssertNotEqual("Speaker A".pseudonymized, "Anna".pseudonymized)
    }

    func test_pseudonymized_format() {
        let p = "Speaker A".pseudonymized
        XCTAssertTrue(p.hasPrefix("speaker_"))
        XCTAssertEqual(p.count, "speaker_".count + 4)
        XCTAssertTrue(p.dropFirst("speaker_".count).allSatisfy { "0123456789abcdef".contains($0) })
    }

    func test_pseudonymized_emptyString_returnsAnonymous() {
        XCTAssertEqual("".pseudonymized, "speaker_anon")
    }

    func test_redactedName_long() {
        XCTAssertEqual("Speaker A".redactedName, "S*******A")
    }

    func test_redactedName_short3() {
        XCTAssertEqual("Tom".redactedName, "T**")
    }

    func test_redactedName_two() {
        XCTAssertEqual("Li".redactedName, "L*")
    }

    func test_redactedName_one() {
        XCTAssertEqual("X".redactedName, "*")
    }

    func test_redactedName_empty() {
        XCTAssertEqual("".redactedName, "")
    }

    func test_redactedName_unicode() {
        XCTAssertEqual("Ümlaut".redactedName, "Ü****t")
    }

    // MARK: - Errors

    /// The transcript is named after the meeting, and a failed removal names it.
    func test_logText_ofAFileError_leavesTheFileNameOut() throws {
        let transcript = try makeTempDirectory(prefix: "log_text").appendingPathComponent("Budget talk.txt")
        XCTAssertThrowsError(try FileManager.default.removeItem(at: transcript)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Budget talk"), "the text it must not show")
            XCTAssertEqual(error.logText, "NSCocoaErrorDomain 4 <- NSPOSIXErrorDomain 2")
        }
    }

    /// An enum without a promise shows which case it is, not what the case carries.
    func test_logText_ofAnEnum_namesTheCaseOnly() {
        enum Failure: Error { case plain, carrying(String) }
        XCTAssertTrue(Failure.plain.logText.hasSuffix(" plain"), Failure.plain.logText)
        let carrying = Failure.carrying("Budget talk").logText
        XCTAssertTrue(carrying.hasSuffix(" carrying"), carrying)
    }

    /// A recording that did not start is reported with the audio package's error.
    func test_logText_ofACaptureError_isItsText() {
        XCTAssertEqual(MicCaptureError.noInputDevice.logText, "No microphone hardware available")
        let tap = NSError(domain: "audiotap", code: -50, userInfo: [NSLocalizedDescriptionKey: "Failed to start the device"])
        XCTAssertEqual(tap.logText, "Failed to start the device")
    }

    /// From the audio package too, but one quotes the system and the other has no text of its own.
    func test_logText_ofACaptureErrorWithoutItsOwnText_isDomainAndCode() {
        let raised = NSError(domain: "AudioTapLib.NSException", code: 1, userInfo: [NSLocalizedDescriptionKey: "quoted"])
        XCTAssertEqual(raised.logText, "AudioTapLib.NSException 1")
        let probe = MicInputProbe.Failure.deviceChanging.logText
        XCTAssertTrue(probe.hasSuffix(" deviceChanging"), probe)
    }

    func test_logText_ofAnErrorQuotingAnother_leavesTheQuoteOut() {
        for error in [AudioMixerError.undecodable("Budget talk"), .audioExtractionFailed("Budget talk"), .ffmpegFailed("Budget talk")] {
            XCTAssertFalse(error.logText.contains("Budget talk"), error.logText)
        }
        let mismatch = WhisperKitModelError.variantNameMismatch(requested: "typed", repositoryFolder: "folder")
        XCTAssertEqual(mismatch.logText, "The repository folder is not named like the requested variant.")
    }

    /// The library's own message may hold a path; the text the type promises does not.
    func test_logText_ofAnErrorThatPromisesItsText_isThatText() {
        let error: any Error = EchoCancellationError.modelLoadFailed("/Users/speaker/model.gguf")
        XCTAssertEqual(error.logText, "the echo cancellation model could not be loaded")
    }

    func test_logText_ofANotesFailure_abbreviatesTheHomeFolder() {
        let error: any Error = ProtocolError.connectionFailed("no file at \(NSHomeDirectory())/bin/claude")
        XCTAssertEqual(error.logText, "Connection failed: no file at ~/bin/claude")
    }

    /// A server may echo the request, and with it the transcript.
    func test_logText_ofAnHTTPError_leavesTheResponseBodyOut() {
        XCTAssertEqual(ProtocolError.httpError(400, "echoed request").logText, "HTTP 400")
    }

    /// An engine's error quotes the one it wraps, which names the audio file.
    func test_logText_ofAWrappedFileError_leavesTheFileNameOut() {
        let file = CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/tmp/Budget talk.wav"])
        XCTAssertEqual(
            TranscriptionError.transcriptionFailed(underlying: file).logText,
            "WhisperKit transcription failed: NSCocoaErrorDomain 4",
        )
        XCTAssertEqual(
            CohereEngineError.unreadableAudio(underlying: file).logText,
            "Cohere Transcribe could not read the audio: NSCocoaErrorDomain 4",
        )
    }

    /// The reason can name a model folder the user chose.
    func test_logText_ofAModelThatDidNotLoad_leavesTheReasonOut() {
        XCTAssertEqual(TranscriptionError.modelNotLoaded(reason: "folder x").logText, "WhisperKit model not loaded")
        XCTAssertEqual(ParakeetEngineError.modelNotLoaded(reason: "folder x").logText, "Parakeet model not loaded")
        XCTAssertEqual(CohereEngineError.modelNotLoaded(reason: "folder x").logText, "Cohere Transcribe model not loaded")
    }
}
