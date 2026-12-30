@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

final class FluidVADTests: XCTestCase {
    // MARK: - VadSegmentMap Tests

    func testSegmentMapEmpty() {
        let map = VadSegmentMap(segments: [], sampleRate: 16000)
        XCTAssertEqual(map.trimmedDuration, 0)
    }

    func testSegmentMapRemapsTranscriptSegments() {
        // Speech regions: 1.0–2.0 and 4.0–5.0
        let map = VadSegmentMap(
            segments: [
                SpeechRegion(start: 1.0, end: 2.0),
                SpeechRegion(start: 4.0, end: 5.0),
            ],
            sampleRate: 16000,
        )

        let transcript = [
            TimestampedSegment(start: 0.0, end: 0.8, text: "Hello"),
            TimestampedSegment(start: 1.0, end: 1.8, text: "World"),
        ]

        let remapped = map.remapTimestamps(transcript)

        // First segment: 0.0 → 1.0, 0.8 → 1.8
        XCTAssertEqual(remapped[0].start, 1.0, accuracy: 1e-9)
        XCTAssertEqual(remapped[0].end, 1.8, accuracy: 1e-9)
        XCTAssertEqual(remapped[0].text, "Hello")

        // Second segment: 1.0 maps to the start of the second speech region = 4.0;
        // 1.8 maps into second region: 1.8 - 1.0 = 0.8 into second region → 4.0 + 0.8 = 4.8
        XCTAssertEqual(remapped[1].start, 4.0, accuracy: 1e-9)
        XCTAssertEqual(remapped[1].end, 4.8, accuracy: 1e-9)
        XCTAssertEqual(remapped[1].text, "World")
    }

    func testExtractSpeechSamples() {
        // Use 100 Hz sample rate for easy math
        let map = VadSegmentMap(
            segments: [
                SpeechRegion(start: 1.0, end: 2.0), // samples 100–199
                SpeechRegion(start: 3.0, end: 4.0), // samples 300–399
            ],
            sampleRate: 100,
        )

        // Create audio: 500 samples (5 seconds at 100 Hz)
        // Each sample = its index for easy verification
        let audio = (0 ..< 500).map { Float($0) }

        let extracted = map.extractSpeechSamples(from: audio)

        // Should have 200 samples (100 from each region)
        XCTAssertEqual(extracted.count, 200)

        // First 100 samples should be from indices 100–199
        XCTAssertEqual(extracted[0], 100.0)
        XCTAssertEqual(extracted[99], 199.0)

        // Next 100 samples should be from indices 300–399
        XCTAssertEqual(extracted[100], 300.0)
        XCTAssertEqual(extracted[199], 399.0)
    }

    func testSpeechRegionDuration() {
        let region = SpeechRegion(start: 1.5, end: 3.5)
        XCTAssertEqual(region.duration, 2.0, accuracy: 1e-9)
    }

    // MARK: - Boundary Condition Tests

    func testRemapWithoutRegionsChangesNoTime() {
        let map = VadSegmentMap(segments: [], sampleRate: 16000)

        let remapped = map.remapTimestamps([TimestampedSegment(start: 0.5, end: 2.5, text: "Hello")])

        XCTAssertEqual(remapped.map(\.start), [0.5])
        XCTAssertEqual(remapped.map(\.end), [2.5])
    }

    func testExtractSpeechSamplesEmptyAudio() {
        let map = VadSegmentMap(
            segments: [SpeechRegion(start: 0.0, end: 1.0)],
            sampleRate: 100,
        )

        let extracted = map.extractSpeechSamples(from: [])
        XCTAssertTrue(extracted.isEmpty)
    }

    func testExtractSpeechSamplesSegmentBeyondAudio() {
        // Segment 0.0–2.0 at 100 Hz → wants samples 0–199, but audio only has 50 samples
        let map = VadSegmentMap(
            segments: [SpeechRegion(start: 0.0, end: 2.0)],
            sampleRate: 100,
        )

        let audio = (0 ..< 50).map { Float($0) }
        let extracted = map.extractSpeechSamples(from: audio)

        // Should clamp to audio length: 50 samples instead of 200
        XCTAssertEqual(extracted.count, 50)
        XCTAssertEqual(extracted[0], 0.0)
        XCTAssertEqual(extracted[49], 49.0)
    }

    func testRemapTimestampsEmpty() {
        let map = VadSegmentMap(
            segments: [SpeechRegion(start: 1.0, end: 3.0)],
            sampleRate: 16000,
        )

        let remapped = map.remapTimestamps([])
        XCTAssertTrue(remapped.isEmpty)
    }

    func testRemapTimestampsPreservesSpeakerAndText() {
        let map = VadSegmentMap(
            segments: [SpeechRegion(start: 2.0, end: 5.0)],
            sampleRate: 16000,
        )

        let transcript = [
            TimestampedSegment(start: 0.0, end: 1.0, text: "Good morning", speaker: "R_Speaker1"),
            TimestampedSegment(start: 1.0, end: 2.0, text: "How are you?", speaker: "M_Speaker2"),
        ]

        let remapped = map.remapTimestamps(transcript)

        XCTAssertEqual(remapped.count, 2)

        // Speaker and text preserved
        XCTAssertEqual(remapped[0].speaker, "R_Speaker1")
        XCTAssertEqual(remapped[0].text, "Good morning")
        XCTAssertEqual(remapped[1].speaker, "M_Speaker2")
        XCTAssertEqual(remapped[1].text, "How are you?")

        // Timestamps remapped: 0.0 → 2.0, 1.0 → 3.0, 2.0 → 4.0
        XCTAssertEqual(remapped[0].start, 2.0, accuracy: 1e-9)
        XCTAssertEqual(remapped[0].end, 3.0, accuracy: 1e-9)
        XCTAssertEqual(remapped[1].start, 3.0, accuracy: 1e-9)
        XCTAssertEqual(remapped[1].end, 4.0, accuracy: 1e-9)
    }

    // MARK: - speechRegions (segment-map core: hysteresis + merge + filter)

    // These pin the pure math that decides which audio survives VAD trimming.
    // chunkDuration is 1.0s throughout so region times equal chunk indices, and
    // mergeGap/minRegion are set per-test to isolate one rule at a time.

    func testSpeechRegionsOpensAndClosesOnThresholdCrossing() throws {
        // Above threshold for chunks 0–1, drops at chunk 2 → region [0, 2).
        let regions = FluidVAD.speechRegions(
            fromProbabilities: [0.6, 0.6, 0.2],
            threshold: 0.5, chunkDuration: 1.0, mergeGap: 0, minRegion: 0,
        )

        XCTAssertEqual(regions.count, 1)
        let region = try XCTUnwrap(regions.first)
        XCTAssertEqual(region.start, 0.0, accuracy: 1e-9)
        XCTAssertEqual(region.end, 2.0, accuracy: 1e-9)
    }

    func testSpeechRegionsClosesOpenRegionAtStreamEnd() throws {
        // Speech starts at chunk 1 and never drops → region closes at stream end
        // (count * chunkDuration = 3.0), not left dangling.
        let regions = FluidVAD.speechRegions(
            fromProbabilities: [0.2, 0.6, 0.6],
            threshold: 0.5, chunkDuration: 1.0, mergeGap: 0, minRegion: 0,
        )

        XCTAssertEqual(regions.count, 1)
        let region = try XCTUnwrap(regions.first)
        XCTAssertEqual(region.start, 1.0, accuracy: 1e-9)
        XCTAssertEqual(region.end, 3.0, accuracy: 1e-9)
    }

    func testSpeechRegionsTreatsExactThresholdAsSpeech() throws {
        // Probability exactly at the threshold counts as speech (`>=`, not `>`).
        let regions = FluidVAD.speechRegions(
            fromProbabilities: [0.5],
            threshold: 0.5, chunkDuration: 1.0, mergeGap: 0, minRegion: 0,
        )

        XCTAssertEqual(regions.count, 1, "prob == threshold must open a region")
        let region = try XCTUnwrap(regions.first)
        XCTAssertEqual(region.start, 0.0, accuracy: 1e-9)
        XCTAssertEqual(region.end, 1.0, accuracy: 1e-9)
    }

    func testSpeechRegionsMergesRegionsCloserThanMergeGap() throws {
        // Two regions [0,1) and [2,3) with a 1.0s gap; mergeGap 1.5 > gap → merge.
        let regions = FluidVAD.speechRegions(
            fromProbabilities: [0.6, 0.2, 0.6],
            threshold: 0.5, chunkDuration: 1.0, mergeGap: 1.5, minRegion: 0,
        )

        XCTAssertEqual(regions.count, 1, "gap 1.0 < mergeGap 1.5 must merge")
        let region = try XCTUnwrap(regions.first)
        XCTAssertEqual(region.start, 0.0, accuracy: 1e-9)
        XCTAssertEqual(region.end, 3.0, accuracy: 1e-9)
    }

    func testSpeechRegionsKeepsRegionsAtOrBeyondMergeGap() {
        // Same 1.0s gap, but mergeGap == gap. Merge is strict `<`, so a gap equal
        // to mergeGap must NOT merge.
        let regions = FluidVAD.speechRegions(
            fromProbabilities: [0.6, 0.2, 0.6],
            threshold: 0.5, chunkDuration: 1.0, mergeGap: 1.0, minRegion: 0,
        )

        XCTAssertEqual(regions.count, 2, "gap == mergeGap must stay separate")
    }

    func testSpeechRegionsFiltersRegionsShorterThanMinRegion() throws {
        // One 0.1s region (below minRegion) and one 0.3s region (at/above it).
        // chunkDuration 0.1: chunk 0 speech → [0, 0.1); chunks 2–4 speech → [0.2, 0.5).
        let regions = FluidVAD.speechRegions(
            fromProbabilities: [0.6, 0.2, 0.6, 0.6, 0.6],
            threshold: 0.5, chunkDuration: 0.1, mergeGap: 0, minRegion: 0.15,
        )

        XCTAssertEqual(regions.count, 1, "the 0.1s region is dropped, the 0.3s region survives")
        let region = try XCTUnwrap(regions.first)
        XCTAssertEqual(region.start, 0.2, accuracy: 1e-9)
        XCTAssertEqual(region.end, 0.5, accuracy: 1e-9)
    }

    func testSpeechRegionsKeepsRegionExactlyAtMinRegion() {
        // A region whose duration equals minRegion survives (the filter is `>=`,
        // not `>`). chunkDuration 0.15, one speech chunk → region [0, 0.15).
        let regions = FluidVAD.speechRegions(
            fromProbabilities: [0.6],
            threshold: 0.5, chunkDuration: 0.15, mergeGap: 0, minRegion: 0.15,
        )

        XCTAssertEqual(regions.count, 1, "duration == minRegion must be kept")
    }

    func testSpeechRegionsEmptyWhenAllBelowThreshold() {
        let regions = FluidVAD.speechRegions(
            fromProbabilities: [0.1, 0.2, 0.3],
            threshold: 0.5, chunkDuration: 1.0, mergeGap: 0, minRegion: 0,
        )

        XCTAssertTrue(regions.isEmpty)
    }

    // MARK: - Streaming API

    func testStreamStateInitialIsTypealias() {
        // Confirms FluidVAD.StreamState is a typealias to VadStreamState.
        // If someone changes it to a wrapper, this stops compiling — useful
        // because callers reach into FluidAudio types through this alias.
        let state = FluidVAD.StreamState.initial()
        XCTAssertFalse(state.triggered)
        XCTAssertEqual(state.processedSamples, 0)
        XCTAssertNil(state.tempEndSample)
    }
}
