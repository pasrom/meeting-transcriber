import CoreML
@testable import SpeechProcessing
@testable import WhisperKit
import XCTest

/// Words, one token each, decoded in one 30 s window, and where the model
/// listened for them. WhisperKit's own decoding loop and alignment run on it;
/// only the model's answers are written down (`ScriptedDecoder`). A WhisperKit
/// that keeps its alignment rows elsewhere turns these red.
@MainActor
protocol ScriptedWindow: XCTestCase {}

extension ScriptedWindow {
    static var sampleRate: Int { 16000 }
    static var window: Int { 30 * sampleRate }

    var tokenizer: WordTokenizer {
        WordTokenizer([" Ja", "?", "!", " Das", " ist", " gut", ".", " Nein", ",", " weiter"])
    }

    func word(_ text: String, at seconds: Float, until end: Float? = nil) -> ScriptedToken {
        ScriptedToken(id: tokenizer.words.firstIndex(of: text) ?? -1, listensAt: seconds, until: end)
    }

    func mark(_ stamp: Float, at seconds: Float) -> ScriptedToken {
        ScriptedToken(
            id: tokenizer.specialTokens.timeTokenBegin + Int((stamp / WhisperKit.secondsPerTimeToken).rounded()), listensAt: seconds,
        )
    }

    /// `earlier` is where an earlier window listened, in all the rows it left behind.
    func decoded(
        _ spoken: [ScriptedToken], aligned: Bool = true, prompt: [Int] = [], earlier: Float? = nil,
    ) async throws -> DecodingResult {
        let special = tokenizer.specialTokens
        let script = [ScriptedToken(id: special.startOfTranscriptToken, listensAt: 0)] + spoken
            + [ScriptedToken(id: special.endToken, listensAt: 29.9)]
        let decoder = ScriptedDecoder(script, aligned: aligned)
        decoder.tokenizer = tokenizer
        let options = DecodingOptions(promptTokens: prompt)
        let empty = try decoder.prepareDecoderInputs(withPrompt: [special.startOfTranscriptToken])
        let filled = try await decoder.prefillDecoderInputs(empty, withOptions: options)
        let inputs = try XCTUnwrap(filled as? DecodingInputs)
        if let earlier {
            let column = Int((earlier / WhisperKit.secondsPerTimeToken).rounded())
            for row in 0 ..< 448 {
                inputs.alignmentWeights[row * 1500 + column] = 1
            }
        }
        let result = try await decoder.decodeText(
            from: MLMultiArray(shape: [1], dataType: .float16), using: inputs,
            sampler: GreedyTokenSampler(temperature: 0, eotToken: special.endToken, decodingOptions: options), options: options,
        )
        XCTAssertEqual(result.tokens, script.map(\.id), "the script was not decoded as written")
        return result
    }

    func seek(
        _ seeker: any SegmentSeeking, _ result: DecodingResult, from start: Int = 0, length: Int = 30 * 16000, tokenizer: WordTokenizer? = nil,
    ) -> (Int, [TranscriptionSegment]) {
        let tokenizer = tokenizer ?? self.tokenizer
        let (next, segments) = seeker.findSeekPointAndSegments(
            decodingResult: result, options: DecodingOptions(), allSegmentsCount: 0, currentSeek: start,
            segmentSize: length, sampleRate: Self.sampleRate,
            timeToken: tokenizer.specialTokens.timeTokenBegin, specialToken: tokenizer.specialTokens.specialTokenBegin,
            tokenizer: tokenizer,
        )
        return (next, segments ?? [])
    }

    /// Whisper stamps the turn from the start of the window, and the words are at 12 s.
    func lateTurn() -> [ScriptedToken] {
        [
            mark(0, at: 0), word(" Das", at: 12), word(" ist", at: 12.4), word(" gut", at: 12.8), word(".", at: 13.2),
            mark(28.8, at: 28.8),
        ]
    }

    func transcript(_ segments: [TranscriptionSegment]) -> [TimestampedSegment] {
        WhisperKitEngine.filteredSegments([
            TranscriptionResult(text: "", segments: segments, language: "de", timings: TranscriptionTimings()),
        ])
    }
}
