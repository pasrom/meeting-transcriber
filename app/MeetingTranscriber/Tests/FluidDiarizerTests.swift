@testable import Core
import enum FluidAudio.OfflineDiarizationError
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

final class FluidDiarizerTests: XCTestCase {
    // MARK: - normalizeSpeakerId

    func testNormalizeSpeakerIdStandard() {
        XCTAssertEqual(FluidDiarizer.normalizeSpeakerId("Speaker 0"), "SPEAKER_0")
    }

    func testNormalizeSpeakerIdMultipleDigits() {
        XCTAssertEqual(FluidDiarizer.normalizeSpeakerId("Speaker 12"), "SPEAKER_12")
    }

    func testNormalizeSpeakerIdAlreadyNormalized() {
        XCTAssertEqual(FluidDiarizer.normalizeSpeakerId("SPEAKER_0"), "SPEAKER_0")
    }

    func testNormalizeSpeakerIdNoMatch() {
        XCTAssertEqual(FluidDiarizer.normalizeSpeakerId("Custom Name"), "Custom Name")
    }

    // MARK: - buildResult

    func testBuildResultSortsByStartTime() {
        let segments: [DiarizationResult.Segment] = [
            .init(start: 5, end: 10, speaker: "SPEAKER_0"),
            .init(start: 0, end: 5, speaker: "SPEAKER_1"),
        ]
        let result = FluidDiarizer.buildResult(segments: segments, speakerDatabase: nil)
        XCTAssertEqual(result.segments[0].start, 0)
        XCTAssertEqual(result.segments[1].start, 5)
    }

    func testBuildResultComputesSpeakingTimes() {
        let segments: [DiarizationResult.Segment] = [
            .init(start: 0, end: 5, speaker: "SPEAKER_0"),
            .init(start: 5, end: 10, speaker: "SPEAKER_1"),
            .init(start: 10, end: 20, speaker: "SPEAKER_0"),
        ]
        let result = FluidDiarizer.buildResult(segments: segments, speakerDatabase: nil)
        XCTAssertEqual(result.speakingTimes["SPEAKER_0"], 15.0)
        XCTAssertEqual(result.speakingTimes["SPEAKER_1"], 5.0)
    }

    func testBuildResultEmptySegments() {
        let result = FluidDiarizer.buildResult(segments: [], speakerDatabase: nil)
        XCTAssertTrue(result.segments.isEmpty)
        XCTAssertTrue(result.speakingTimes.isEmpty)
    }

    func testBuildResultNilEmbeddings() {
        let result = FluidDiarizer.buildResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0")],
            speakerDatabase: nil,
        )
        XCTAssertNil(result.embeddings)
    }

    // MARK: - Crash Recovery (retry with auto-detect)

    private static let dummyURL = URL(fileURLWithPath: "/tmp/test.wav")

    fileprivate static func makeResult(speaker: String = "SPEAKER_0") -> DiarizationResult {
        DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: speaker)],
            speakingTimes: [speaker: 5],
            autoNames: [:],
            embeddings: nil,
        )
    }

    func testRetryWithAutoDetectOnFailure() async throws {
        var mock = MockOfflineProcessor()
        var callCount = 0
        mock.onProcess = { _ in
            callCount += 1
            if callCount == 1 {
                throw NSError(domain: "FluidAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "KMeans failed"])
            }
            return Self.makeResult()
        }
        let diarizer = FluidDiarizer(mode: .offline, offlineProcessor: mock)

        let result = try await diarizer.run(
            audioPath: Self.dummyURL, speakers: .exactly(5), meetingTitle: "Test",
        )
        XCTAssertEqual(callCount, 2, "Should retry once after failure")
        XCTAssertEqual(result.segments.count, 1)
    }

    /// A range is a bounded request like an exact count, so a failure under
    /// it falls back to auto-detect the same way.
    func testRetryWithAutoDetectWhenARangeFails() async throws {
        var mock = MockOfflineProcessor()
        var callCount = 0
        mock.onProcess = { _ in
            callCount += 1
            if callCount == 1 {
                throw NSError(domain: "FluidAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "KMeans failed"])
            }
            return Self.makeResult()
        }
        let diarizer = FluidDiarizer(mode: .offline, offlineProcessor: mock)

        _ = try await diarizer.run(
            audioPath: Self.dummyURL, speakers: SpeakerCountRange(min: 12, max: nil), meetingTitle: "Test",
        )
        XCTAssertEqual(callCount, 2, "Should retry once after failure")
    }

    func testNoRetryWithoutNumSpeakers() async {
        var mock = MockOfflineProcessor()
        mock.onProcess = { _ in
            throw NSError(domain: "FluidAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "KMeans failed"])
        }
        let diarizer = FluidDiarizer(mode: .offline, offlineProcessor: mock)

        do {
            _ = try await diarizer.run(
                audioPath: Self.dummyURL, speakers: .auto, meetingTitle: "Test",
            )
            XCTFail("Expected error to propagate when the speaker count is automatic")
        } catch {
            // Expected: no retry when the speaker count is automatic
        }
    }

    /// A track without speech is told apart from a failure, and is not tried
    /// again: no speaker count changes it.
    func testATrackWithoutSpeechIsNotAFailure() async {
        var mock = MockOfflineProcessor()
        var callCount = 0
        mock.onProcess = { _ in
            callCount += 1
            throw OfflineDiarizationError.noSpeechDetected
        }
        let diarizer = FluidDiarizer(mode: .offline, offlineProcessor: mock)

        do {
            _ = try await diarizer.run(audioPath: Self.dummyURL, speakers: .exactly(2), meetingTitle: "Test")
            XCTFail("Expected an error for a track without speech")
        } catch {
            XCTAssertTrue(DiarizationError.isNoSpeech(error), "unexpected error: \(error)")
            // The voice enrollment window shows this text as it is.
            XCTAssertEqual(error.localizedDescription, "No speech detected in this recording")
        }
        XCTAssertEqual(callCount, 1)
    }

    /// Every other error of the same type stays the failure it is.
    func testAnotherErrorOfTheOfflineModelIsNotTakenForNoSpeech() async {
        for failure in [OfflineDiarizationError.processingFailed("x"), .modelNotLoaded("x")] {
            var mock = MockOfflineProcessor()
            mock.onProcess = { _ in throw failure }
            let diarizer = FluidDiarizer(mode: .offline, offlineProcessor: mock)

            do {
                _ = try await diarizer.run(audioPath: Self.dummyURL, speakers: .auto, meetingTitle: "Test")
                XCTFail("Expected \(failure)")
            } catch {
                XCTAssertFalse(DiarizationError.isNoSpeech(error), "\(failure)")
                XCTAssertTrue(error is OfflineDiarizationError, "unexpected error: \(error)")
            }
        }
    }

    func testNoRetryOnSuccess() async throws {
        var mock = MockOfflineProcessor()
        var callCount = 0
        mock.onProcess = { _ in
            callCount += 1
            return Self.makeResult()
        }
        let diarizer = FluidDiarizer(mode: .offline, offlineProcessor: mock)

        _ = try await diarizer.run(
            audioPath: Self.dummyURL, speakers: .exactly(3), meetingTitle: "Test",
        )
        XCTAssertEqual(callCount, 1, "Should not retry on success")
    }

    func testErrorPropagatesOnRetryFailure() async {
        var mock = MockOfflineProcessor()
        mock.onProcess = { _ in
            throw NSError(domain: "FluidAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "Always fails"])
        }
        let diarizer = FluidDiarizer(mode: .offline, offlineProcessor: mock)

        do {
            _ = try await diarizer.run(
                audioPath: Self.dummyURL, speakers: .exactly(5), meetingTitle: "Test",
            )
            XCTFail("Expected error when both attempts fail")
        } catch {
            // Expected — retry also failed, error propagates
        }
    }
}

// MARK: - Mock

struct MockOfflineProcessor: OfflineDiarizationProcessing {
    var onProcess: ((URL) async throws -> DiarizationResult)?

    // swiftlint:disable:next async_without_await unneeded_throws_rethrows
    mutating func prepare(speakers _: SpeakerCountRange) async throws {}

    func process(audioPath: URL) async throws -> DiarizationResult {
        guard let onProcess else {
            return FluidDiarizerTests.makeResult()
        }
        return try await onProcess(audioPath)
    }
}
