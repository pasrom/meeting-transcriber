import CoreML
@testable import WhisperKit
import XCTest

/// WhisperKit's cuts, with the given times for the words of the window and a
/// text that must not come through.
struct ScriptedAlignment: SegmentSeeking {
    let times: [(Float, Float)]

    func findSeekPointAndSegments( // swiftlint:disable:this function_parameter_count
        decodingResult: DecodingResult, options: DecodingOptions, allSegmentsCount: Int, currentSeek: Int,
        segmentSize: Int, sampleRate: Int, timeToken: Int, specialToken: Int, tokenizer: any WhisperTokenizer,
    ) -> (Int, [TranscriptionSegment]?) { // swiftlint:disable:this discouraged_optional_collection
        SegmentSeeker().findSeekPointAndSegments(
            decodingResult: decodingResult, options: options, allSegmentsCount: allSegmentsCount,
            currentSeek: currentSeek, segmentSize: segmentSize, sampleRate: sampleRate, timeToken: timeToken,
            specialToken: specialToken, tokenizer: tokenizer,
        )
    }

    func addWordTimestamps( // swiftlint:disable:this function_parameter_count
        segments: [TranscriptionSegment], alignmentWeights _: MLMultiArray, tokenizer: any WhisperTokenizer, seek _: Int,
        segmentSize _: Int, prependPunctuations _: String, appendPunctuations _: String, lastSpeechTimestamp _: Float,
        options _: DecodingOptions, timings _: TranscriptionTimings,
    ) -> [TranscriptionSegment]? { // swiftlint:disable:this discouraged_optional_collection
        segments.map { segment in
            var segment = segment
            let text = segment.tokens.filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            segment.words = zip(text, times).map { token, time in
                WordTiming(word: tokenizer.decode(tokens: [token]), tokens: [token], start: time.0, end: time.1, probability: 1)
            }
            segment.text = "changed"
            return segment
        }
    }
}

struct ScriptedToken {
    let id: Int
    /// Where the model listens for it, in seconds: from here on, or until `until`.
    let listensAt: Float
    var until: Float?
}

/// WhisperKit's decoder with the model's answers written down: `script` from the
/// start token on, and where it listened for each.
final class ScriptedDecoder: TextDecoder {
    private let script: [ScriptedToken]
    private let aligned: Bool

    init(_ script: [ScriptedToken], aligned: Bool) {
        self.script = script
        self.aligned = aligned
        super.init()
    }

    override var kvCacheEmbedDim: Int? { 1 }
    override var kvCacheMaxSequenceLength: Int? { 448 }
    override var windowSize: Int? { 1500 }

    private var asked = 0
    private var started = false

    override func predictLogits(_ inputs: any TextDecoderInputType) async throws -> (any TextDecoderOutputType)? {
        let inputs = try XCTUnwrap(inputs as? TextDecoderMLMultiArrayInputType)
        started = started || inputs.inputIds[0].intValue == script[0].id
        asked += started ? 1 : 0
        let answer = min(asked, script.count - 1)

        let logits = try MLMultiArray(shape: [1, 1, 2101], dataType: .float16, initialValue: FloatType(0))
        logits[script[answer].id] = 100
        let row = try MLMultiArray(shape: [1, 1500], dataType: .float16, initialValue: FloatType(0))
        let next = answer + 1 < script.count ? script[answer + 1].listensAt : 30
        let from = Int((script[answer].listensAt / WhisperKit.secondsPerTimeToken).rounded())
        for column in from ..< max(from + 1, Int(((script[answer].until ?? next) / WhisperKit.secondsPerTimeToken).rounded())) {
            row[column] = 1
        }
        let empty = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float16, initialValue: FloatType(0))
        return TextDecoderMLMultiArrayOutputType(
            logits: logits, cache: DecodingCache(keyCache: empty, valueCache: empty, alignmentWeights: aligned ? row : nil),
        )
    }
}

/// One token per word of the list; everything above is special.
final class WordTokenizer: WhisperTokenizer {
    let words: [String]
    let specialTokens = SpecialTokens(
        endToken: 500, englishToken: 501, noSpeechToken: 502, noTimestampsToken: 503, specialTokenBegin: 500,
        startOfPreviousToken: 504, startOfTranscriptToken: 505, timeTokenBegin: 600, transcribeToken: 507,
        translateToken: 508, whitespaceToken: 509,
    )
    let allLanguageTokens: Set<Int> = []

    init(_ words: [String]) {
        self.words = words
    }

    func encode(text _: String) -> [Int] {
        []
    }

    func decode(tokens: [Int]) -> String {
        tokens.map { words.indices.contains($0) ? words[$0] : "<|\($0)|>" }.joined()
    }

    func convertTokenToId(_: String) -> Int? {
        nil
    }

    func convertIdToToken(_: Int) -> String? {
        nil
    }

    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        (tokenIds.map { decode(tokens: [$0]) }, tokenIds.map { [$0] })
    }
}

/// The same numbers in every run.
struct Seeded: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
