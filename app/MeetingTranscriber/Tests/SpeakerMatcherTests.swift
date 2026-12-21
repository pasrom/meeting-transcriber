// swiftlint:disable file_length
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

// swiftlint:disable:next type_body_length balanced_xctest_lifecycle
final class SpeakerMatcherTests: XCTestCase {
    /// Fixed reference timestamp used by recency-tracking tests so assertions
    /// don't depend on wall-clock time.
    private static let testEpoch = Date(timeIntervalSince1970: 1_700_000_000)

    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var dbPath: URL!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUpWithError() throws {
        tmpDir = try makeTempDirectory(prefix: "SpeakerMatcherTests")
        dbPath = tmpDir.appendingPathComponent("speakers.json")
    }

    // MARK: - Cosine distance

    func testCosineDistanceIdentical() {
        let a: [Float] = [1, 0, 0]
        let b: [Float] = [1, 0, 0]
        XCTAssertEqual(SpeakerMatcher.cosineDistance(a, b), 0, accuracy: 0.001)
    }

    func testCosineDistanceOpposite() {
        let a: [Float] = [1, 0, 0]
        let b: [Float] = [-1, 0, 0]
        XCTAssertEqual(SpeakerMatcher.cosineDistance(a, b), 2, accuracy: 0.001)
    }

    func testCosineDistanceOrthogonal() {
        let a: [Float] = [1, 0, 0]
        let b: [Float] = [0, 1, 0]
        XCTAssertEqual(SpeakerMatcher.cosineDistance(a, b), 1, accuracy: 0.001)
    }

    // MARK: - StoredSpeaker model

    /// `StoredSpeaker.id` (its `Identifiable` conformance) is the speaker's
    /// `name`. `KnownVoicesView`'s list diffing and the rename/merge UI key off
    /// this, so a refactor that switched `id` to a synthesized UUID would break
    /// list identity across DB reloads without any other test noticing.
    func testIdentifiableIDIsName() {
        // Two distinct names so the assertions catch a constant-return `id` (e.g.
        // a hardcoded string) as well as a synthesized-UUID `id` — a single
        // fixture name would let a `return name`-vs-`return "Alice"` mutant pass.
        let alice = StoredSpeaker(name: "Alice", embeddings: [[1, 0, 0]])
        let bob = StoredSpeaker(name: "Bob", embeddings: [[0, 1, 0]])
        XCTAssertEqual(alice.id, "Alice")
        XCTAssertEqual(bob.id, "Bob")
    }

    // MARK: - Match

    func testMatchEmptyDB() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let embeddings: [String: [Float]] = ["SPEAKER_0": [1, 0, 0]]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "SPEAKER_0")
    }

    func testMatchKnownSpeaker() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])]
        matcher.saveDB(stored)

        let embeddings: [String: [Float]] = ["SPEAKER_0": [0.99, 0.01, 0]]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "Speaker A")
    }

    func testMatchTwoSpeakersNoConflict() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0, 1, 0]]),
        ]
        matcher.saveDB(stored)

        let embeddings: [String: [Float]] = [
            "SPEAKER_0": [0.99, 0.01, 0],
            "SPEAKER_1": [0.01, 0.99, 0],
        ]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "Speaker A")
        XCTAssertEqual(result["SPEAKER_1"], "Speaker B")
    }

    func testMatchBelowThresholdStaysUnmatched() {
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.3)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])]
        matcher.saveDB(stored)

        let embeddings: [String: [Float]] = ["SPEAKER_0": [0, 1, 0]]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "SPEAKER_0")
    }

    func testMatchRejectsWhenBestDistanceExactlyEqualsThreshold() {
        // `best.hybrid < threshold` is strict: a candidate sitting exactly ON the
        // threshold must be rejected. Orthogonal unit vectors give an exact 1.0
        // cosine distance (norms are exactly 1), so the best candidate lands
        // precisely on the threshold. A `<`→`<=` mutation would accept here; the
        // existing tests all use comfortably-separated distances and can't catch it.
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 1.0)
        matcher.saveDB([StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])])

        let embeddings: [String: [Float]] = ["SPEAKER_0": [0, 1, 0]] // distance exactly 1.0
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "SPEAKER_0")
    }

    func testMatchAcceptsWhenConfidenceMarginExactlyMet() {
        // The confidence-margin check `second - best >= margin` is inclusive: a gap
        // exactly equal to the margin must still accept. Unit basis vectors give
        // exact distances (identical → 0.0, orthogonal → 1.0), so the best-to-second
        // gap is exactly 1.0 here. A `>=`→`>` mutation would reject.
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.5, confidenceMargin: 1.0)
        matcher.saveDB([
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0, 1, 0]]),
        ])

        // Identical to A (distance 0.0), orthogonal to B (distance 1.0) → gap exactly 1.0.
        let embeddings: [String: [Float]] = ["SPEAKER_0": [1, 0, 0]]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "Speaker A")
    }

    // MARK: - Save/Load

    func testSaveAndLoadDB() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let speakers = [
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0, 1, 0]]),
        ]
        matcher.saveDB(speakers)

        let loaded = matcher.loadDB()
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].name, "Speaker A")
        XCTAssertEqual(loaded[1].name, "Speaker B")
    }

    func testLoadDBMissing() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let loaded = matcher.loadDB()
        XCTAssertTrue(loaded.isEmpty)
    }

    // MARK: - allSpeakerNames

    func testAllSpeakerNamesEmptyWhenNoDB() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        XCTAssertTrue(matcher.allSpeakerNames().isEmpty)
    }

    func testAllSpeakerNamesSortsAlphabeticallyCaseInsensitiveWhenUnused() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([
            StoredSpeaker(name: "charlie", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Alice", embeddings: [[0, 1, 0]]),
            StoredSpeaker(name: "bob", embeddings: [[0, 0, 1]]),
        ])
        XCTAssertEqual(matcher.allSpeakerNames(), ["Alice", "bob", "charlie"])
    }

    // MARK: - rankByRecency

    func testRankByRecencyMostRecentFirst() {
        let now = Date()
        let speakers = [
            StoredSpeaker(name: "Old", embeddings: [], lastUsed: now.addingTimeInterval(-3600), useCount: 5),
            StoredSpeaker(name: "Newest", embeddings: [], lastUsed: now, useCount: 1),
            StoredSpeaker(name: "Middle", embeddings: [], lastUsed: now.addingTimeInterval(-60), useCount: 2),
        ]
        let ranked = SpeakerMatcher.rankByRecency(speakers: speakers)
        XCTAssertEqual(ranked.map(\.name), ["Newest", "Middle", "Old"])
    }

    func testRankByRecencyTiesBrokenByUseCount() {
        let t = Date()
        let speakers = [
            StoredSpeaker(name: "Less", embeddings: [], lastUsed: t, useCount: 1),
            StoredSpeaker(name: "More", embeddings: [], lastUsed: t, useCount: 10),
        ]
        let ranked = SpeakerMatcher.rankByRecency(speakers: speakers)
        XCTAssertEqual(ranked.map(\.name), ["More", "Less"])
    }

    func testRankByRecencyLegacyEntriesAlphabeticAtEnd() {
        let now = Date()
        let speakers = [
            StoredSpeaker(name: "zelda", embeddings: []), // legacy: no lastUsed
            StoredSpeaker(name: "Newest", embeddings: [], lastUsed: now, useCount: 1),
            StoredSpeaker(name: "anna", embeddings: []), // legacy
        ]
        let ranked = SpeakerMatcher.rankByRecency(speakers: speakers)
        XCTAssertEqual(ranked.map(\.name), ["Newest", "anna", "zelda"])
    }

    // MARK: - updateDB recency tracking

    func testUpdateDBSetsLastUsedAndIncrementsUseCount() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.updateDB(
            mapping: ["S0": "Speaker B"],
            embeddings: ["S0": [1, 0, 0]],
            now: Self.testEpoch,
        )
        let stored = matcher.loadDB()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0].name, "Speaker B")
        XCTAssertEqual(stored[0].lastUsed, Self.testEpoch)
        XCTAssertEqual(stored[0].useCount, 1)
    }

    func testUpdateDBIncrementsUseCountForExistingSpeaker() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let later = Self.testEpoch.addingTimeInterval(1000)
        matcher.updateDB(mapping: ["S0": "Speaker B"], embeddings: ["S0": [1, 0, 0]], now: Self.testEpoch)
        matcher.updateDB(mapping: ["S1": "Speaker B"], embeddings: ["S1": [0, 1, 0]], now: later)
        let stored = matcher.loadDB()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0].useCount, 2)
        XCTAssertEqual(stored[0].lastUsed, later, "lastUsed should advance to most recent confirmation")
    }

    // MARK: - Backward-compat decode

    // MARK: - meanEmbedding

    func testMeanEmbeddingSimpleAverage() {
        let mean = SpeakerMatcher.meanEmbedding([[0, 0], [2, 4]])
        XCTAssertEqual(mean, [1, 2])
    }

    func testMeanEmbeddingEmptyReturnsNil() {
        XCTAssertNil(SpeakerMatcher.meanEmbedding([]))
        XCTAssertNil(SpeakerMatcher.meanEmbedding([[]]))
    }

    func testMeanEmbeddingMixedDimensionsReturnsNil() {
        XCTAssertNil(SpeakerMatcher.meanEmbedding([[1, 2], [3, 4, 5]]))
    }

    // MARK: - updateCentroid

    func testUpdateCentroidFromNilSeedsWithSample() {
        let result = SpeakerMatcher.updateCentroid(current: nil, count: 0, with: [1, 2, 3])
        XCTAssertEqual(result?.centroid, [1, 2, 3])
        XCTAssertEqual(result?.count, 1)
    }

    func testUpdateCentroidRunningAverage() {
        // current = [2, 4] over 2 samples; new sample [4, 8] → mean = [(2*2+4)/3, (4*2+8)/3] = [8/3, 16/3]
        let result = SpeakerMatcher.updateCentroid(current: [2, 4], count: 2, with: [4, 8])
        XCTAssertEqual(result?.count, 3)
        XCTAssertEqual(result?.centroid[0] ?? 0, 8.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(result?.centroid[1] ?? 0, 16.0 / 3.0, accuracy: 0.001)
    }

    func testUpdateCentroidMixedDimensionsReturnsNil() {
        XCTAssertNil(SpeakerMatcher.updateCentroid(current: [1, 2], count: 1, with: [1, 2, 3]))
    }

    func testUpdateCentroidEmptySampleReturnsNil() {
        // An empty sample must never seed a centroid: without the guard, a nil
        // current + empty sample would seed an empty [] centroid with count 1,
        // permanently corrupting the entry. Only the nil-current path isolates
        // this guard; with a non-nil current an empty sample already returns nil
        // via the dimension-mismatch guard, so that case would not pin it.
        XCTAssertNil(SpeakerMatcher.updateCentroid(current: nil, count: 0, with: []))
    }

    // MARK: - applyConfirmation / newSpeaker

    func testNewSpeakerWithSufficientDurationSeedsCentroid() {
        let speaker = SpeakerMatcher.newSpeaker(
            name: "Speaker B", embedding: [1, 0], duration: 5.0, now: Self.testEpoch,
        )
        XCTAssertEqual(speaker.centroid, [1, 0])
        XCTAssertEqual(speaker.centroidSampleCount, 1)
        XCTAssertEqual(speaker.embeddings, [[1, 0]])
    }

    func testNewSpeakerWithShortDurationSkipsCentroid() {
        // Short snippet still appended to embeddings (fallback) but doesn't pollute centroid.
        let speaker = SpeakerMatcher.newSpeaker(
            name: "Speaker B", embedding: [1, 0], duration: 1.0, now: Self.testEpoch,
        )
        XCTAssertNil(speaker.centroid)
        XCTAssertEqual(speaker.centroidSampleCount, 0)
        XCTAssertEqual(speaker.embeddings, [[1, 0]])
    }

    func testApplyConfirmationFifoCapsRecentSamplesAtThree() {
        var speaker = StoredSpeaker(name: "Speaker B", embeddings: [[1, 0], [0, 1], [1, 1]])
        speaker = SpeakerMatcher.applyConfirmation(
            to: speaker, embedding: [2, 2], duration: 5, now: Self.testEpoch,
        )
        XCTAssertEqual(speaker.embeddings.count, SpeakerMatcher.maxRecentSamples)
        XCTAssertEqual(speaker.embeddings.last, [2, 2])
        XCTAssertEqual(speaker.embeddings.first, [0, 1], "oldest sample dropped")
    }

    func testApplyConfirmationSeedsCentroidFromLegacySamplesOnFirstQualifyingConfirmation() {
        // Legacy entry: pre-v3, no centroid yet, embeddings populated.
        let legacy = StoredSpeaker(name: "Speaker B", embeddings: [[1, 0], [0, 1]])
        let updated = SpeakerMatcher.applyConfirmation(
            to: legacy, embedding: [2, 2], duration: 5, now: Self.testEpoch,
        )
        // Seed: meanEmbedding(legacy.embeddings) = [0.5, 0.5] over 2 samples,
        // then folded with [2, 2] → ((0.5*2+2)/3, (0.5*2+2)/3) = (1.0, 1.0)
        XCTAssertNotNil(updated.centroid)
        XCTAssertEqual(updated.centroid?[0] ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(updated.centroid?[1] ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(updated.centroidSampleCount, 3)
    }

    func testApplyConfirmationShortSnippetDoesNotMoveExistingCentroid() {
        let speaker = StoredSpeaker(
            name: "Speaker B",
            embeddings: [[1, 0]],
            centroid: [1, 0],
            centroidSampleCount: 1,
        )
        let updated = SpeakerMatcher.applyConfirmation(
            to: speaker, embedding: [9, 9], duration: 0.5, now: Self.testEpoch,
        )
        XCTAssertEqual(updated.centroid, [1, 0], "short snippet must not pollute centroid")
        XCTAssertEqual(updated.centroidSampleCount, 1)
        XCTAssertEqual(updated.embeddings.count, 2, "but is still kept as fallback sample")
    }

    func testApplyConfirmationDimMismatchWhileQualifyingKeepsCentroid() {
        // A qualifying (long) confirmation whose embedding dimensionality does
        // not match the stored centroid must not corrupt or crash it:
        // updateCentroid returns nil on the mismatch and applyConfirmation
        // keeps the old centroid + count, while still appending the sample to
        // the FIFO and bumping useCount. Distinct from the short-snippet case,
        // which skips the centroid via the duration gate, not the dim guard.
        let speaker = StoredSpeaker(
            name: "Speaker B",
            embeddings: [[1, 0]],
            centroid: [1, 0],
            centroidSampleCount: 1,
            useCount: 2,
        )
        let updated = SpeakerMatcher.applyConfirmation(
            to: speaker, embedding: [9, 9, 9], duration: 5, now: Self.testEpoch,
        )
        XCTAssertEqual(updated.centroid, [1, 0], "dim-mismatched embedding must not move the centroid")
        XCTAssertEqual(updated.centroidSampleCount, 1, "centroid sample count must not advance on a rejected fold")
        XCTAssertEqual(updated.embeddings, [[1, 0], [9, 9, 9]], "the sample is still kept as a fallback")
        XCTAssertEqual(updated.useCount, 3, "a confirmation still bumps useCount")
    }

    // MARK: - updateDB recency tracking with quality filter

    func testUpdateDBPersistsCentroidWhenSpeakingTimeQualifies() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.updateDB(
            mapping: ["S0": "Speaker B"],
            embeddings: ["S0": [1, 0]],
            speakingTimes: ["S0": 5.0],
            now: Self.testEpoch,
        )
        let stored = matcher.loadDB()
        XCTAssertEqual(stored.first?.centroid, [1, 0])
        XCTAssertEqual(stored.first?.centroidSampleCount, 1)
    }

    func testUpdateDBSkipsCentroidWhenSpeakingTimeShort() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.updateDB(
            mapping: ["S0": "Speaker B"],
            embeddings: ["S0": [1, 0]],
            speakingTimes: ["S0": 1.0],
            now: Self.testEpoch,
        )
        let stored = matcher.loadDB()
        XCTAssertNil(stored.first?.centroid)
        XCTAssertEqual(stored.first?.embeddings, [[1, 0]])
    }

    // MARK: - match with centroid

    func testMatchPrefersCentroidOverNoisySample() {
        // A speaker whose centroid says "[1, 0]" but whose only recent sample
        // is a noisy outlier "[0, 1]". The query "[0.99, 0.01]" is far from the
        // sample, so only the centroid can bring it inside the threshold.
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.5)
        matcher.saveDB([StoredSpeaker(
            name: "Speaker B",
            embeddings: [[0, 1]],
            centroid: [1, 0],
            centroidSampleCount: 5,
        )])
        let result = matcher.match(embeddings: ["S0": [0.99, 0.01]])
        XCTAssertEqual(result["S0"], "Speaker B")
    }

    func testMatchUsesSamplesAsFallbackForLegacyEntries() {
        // Legacy entry: no centroid; the recent samples are the only anchors.
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.5)
        matcher.saveDB([StoredSpeaker(name: "Speaker B", embeddings: [[1, 0]])])
        let result = matcher.match(embeddings: ["S0": [0.99, 0.01]])
        XCTAssertEqual(result["S0"], "Speaker B")
    }

    // MARK: - Backward-compat decode

    func testLoadDBDecodesLegacyEntriesWithoutCentroidFields() throws {
        // Pre-v3 entries decode with centroid=nil, centroidSampleCount=0.
        let legacy = """
        [{"name":"Speaker A","embeddings":[[1,0,0]],"lastUsed":700000000,"useCount":3}]
        """
        try legacy.data(using: .utf8)?.write(to: dbPath)
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = matcher.loadDB()
        XCTAssertNil(stored[0].centroid)
        XCTAssertEqual(stored[0].centroidSampleCount, 0)
        XCTAssertEqual(stored[0].useCount, 3)
    }

    func testLoadDBDecodesLegacyEntriesWithoutRecencyFields() throws {
        // Older speakers.json predates lastUsed/useCount — decode must default them.
        let legacy = """
        [{"name":"Speaker A","embeddings":[[1,0,0]]}]
        """
        try legacy.data(using: .utf8)?.write(to: dbPath)
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = matcher.loadDB()
        XCTAssertEqual(stored.count, 1)
        XCTAssertNil(stored[0].lastUsed)
        XCTAssertEqual(stored[0].useCount, 0)
    }

    // MARK: - Update DB

    func testUpdateDBAddsNewSpeaker() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])]
        matcher.saveDB(stored)

        matcher.updateDB(
            mapping: ["SPEAKER_0": "Speaker A", "SPEAKER_1": "Speaker B"],
            embeddings: ["SPEAKER_0": [1, 0, 0], "SPEAKER_1": [0, 1, 0]],
        )

        let loaded = matcher.loadDB()
        XCTAssertEqual(loaded.count, 2)
        let names = Set(loaded.map(\.name))
        XCTAssertTrue(names.contains("Speaker A"))
        XCTAssertTrue(names.contains("Speaker B"))
    }

    func testUpdateDBSkipsUnnamedSpeakers() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.updateDB(
            mapping: ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1"],
            embeddings: ["SPEAKER_0": [1, 0, 0], "SPEAKER_1": [0, 1, 0]],
        )
        let loaded = matcher.loadDB()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].name, "Speaker A")
    }

    // MARK: - Migration

    func testMigrateOldFormatResetsDB() throws {
        // Write old dict format (pyannote-style)
        let oldData = try JSONSerialization.data(withJSONObject: [
            "Speaker A": [[1.0, 0.0, 0.0]],
        ])
        try oldData.write(to: dbPath)

        SpeakerMatcher.migrateIfNeeded(dbPath: dbPath)

        // Old file should be gone (backed up)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbPath.path))
        let backup = dbPath.deletingLastPathComponent()
            .appendingPathComponent("speakers.json.bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
    }

    func testMigrateNewFormatKeepsDB() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])])

        SpeakerMatcher.migrateIfNeeded(dbPath: dbPath)

        // Should still exist
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbPath.path))
    }

    // MARK: - Pre-match participants

    /// One voice-matched roster name, one unnamed cluster, one name left:
    /// the left-over name goes to the cluster.
    func testPreMatchParticipants_fillsTheOneLeftOverName() {
        let mapping = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 60, "SPEAKER_1": 30],
            participants: ["Speaker A", "Speaker C"],
        )

        XCTAssertEqual(result, ["SPEAKER_0": "Speaker A", "SPEAKER_1": "Speaker C"])
    }

    /// Two unnamed clusters and two names left: which is which is a guess,
    /// so nothing is filled (the old rule paired them by speaking time).
    func testPreMatchParticipants_twoLeftOverNamesForTwoClustersFillNothing() {
        let mapping = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1", "SPEAKER_2": "SPEAKER_2"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 60, "SPEAKER_1": 90, "SPEAKER_2": 30],
            participants: ["Speaker A", "Speaker C", "Speaker D"],
        )

        XCTAssertEqual(result, mapping)
    }

    /// One unnamed cluster but two names left: which one is a guess, so
    /// nothing is filled. The name counts must both be exactly one.
    func testPreMatchParticipants_oneClusterWithTwoLeftOverNamesFillsNothing() {
        let mapping = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 60, "SPEAKER_1": 30],
            participants: ["Speaker A", "Speaker C", "Speaker D"],
        )

        XCTAssertEqual(result, mapping)
    }

    /// The guard counts only names a voice match put on a cluster. An
    /// unnamed cluster maps to its own label, so a roster entry that happens
    /// to read like a label is not a matched name.
    func testPreMatchParticipants_rosterEntryEqualToAnUnnamedLabelIsNotAMatch() {
        let mapping = ["SPEAKER_0": "SPEAKER_0"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 30],
            participants: ["SPEAKER_0", "Speaker C"],
        )

        XCTAssertEqual(result, mapping)
    }

    /// A voice match on a cluster under 3 s is too weak to vouch for the
    /// roster: it does not open the guard, so the clean one-to-one next to
    /// it is not filled.
    func testPreMatchParticipants_shortMatchedClusterDoesNotOpenTheGuard() {
        let mapping = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 1, "SPEAKER_1": 30],
            participants: ["Speaker A", "Speaker C"],
        )

        XCTAssertEqual(result, mapping)
    }

    /// The other side of that boundary: a match on exactly 3 s opens it.
    func testPreMatchParticipants_matchedClusterOfThreeSecondsOpensTheGuard() {
        let mapping = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 3.0, "SPEAKER_1": 30],
            participants: ["Speaker A", "Speaker C"],
        )

        XCTAssertEqual(result, ["SPEAKER_0": "Speaker A", "SPEAKER_1": "Speaker C"])
    }

    /// A roster none of whose names matched a voice may not be the roster at
    /// all (the reader can pick up any list in the meeting window), so even a
    /// clean one-to-one is not filled.
    func testPreMatchParticipants_rosterWithNoMatchedNameFillsNothing() {
        let mapping = ["SPEAKER_0": "Speaker X", "SPEAKER_1": "SPEAKER_1"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 60, "SPEAKER_1": 30],
            participants: ["Product and"],
        )

        XCTAssertEqual(result, mapping)
    }

    /// The case from issue #1063: two real speakers matched by voice to names
    /// that are not on the scraped "roster", an app cluster with 31 s, a mic
    /// cluster with 1 s, and two strings of window text as participants. The
    /// old rule named both clusters after the strings; nothing is filled now.
    func testPreMatchParticipants_issueCaseFillsNothing() {
        let mapping: [String: String] = [
            "R_SPEAKER_1": "Speaker A",
            "M_SPEAKER_1": "Speaker B",
            "R_SPEAKER_2": "R_SPEAKER_2",
            "M_SPEAKER_2": "M_SPEAKER_2",
        ]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["R_SPEAKER_1": 600, "M_SPEAKER_1": 500, "R_SPEAKER_2": 31, "M_SPEAKER_2": 1],
            participants: ["Product and", "Shared notes"],
        )

        XCTAssertEqual(result, mapping)
    }

    /// A cluster with 2.9 s is not counted: the 31 s one is the only
    /// candidate and takes the left-over name.
    func testPreMatchParticipants_clusterUnderThreeSecondsIsNotCounted() {
        let mapping = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1", "SPEAKER_2": "SPEAKER_2"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 60, "SPEAKER_1": 31, "SPEAKER_2": 2.9],
            participants: ["Speaker A", "Speaker C"],
        )

        XCTAssertEqual(result, ["SPEAKER_0": "Speaker A", "SPEAKER_1": "Speaker C", "SPEAKER_2": "SPEAKER_2"])
    }

    /// A cluster with exactly 3 s counts, so two candidates face one name and
    /// nothing is filled.
    func testPreMatchParticipants_clusterOfThreeSecondsIsCounted() {
        let mapping = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1", "SPEAKER_2": "SPEAKER_2"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 60, "SPEAKER_1": 31, "SPEAKER_2": 3.0],
            participants: ["Speaker A", "Speaker C"],
        )

        XCTAssertEqual(result, mapping)
    }

    /// A short cluster is never named, even as the only candidate for the
    /// only name left. A label without a speaking time counts as 0.
    func testPreMatchParticipants_shortClusterIsNeverNamed() {
        for speakingTimes in [["SPEAKER_0": 60.0, "SPEAKER_1": 1.0], ["SPEAKER_0": 60.0]] {
            let mapping = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1"]

            let result = SpeakerMatcher.preMatchParticipants(
                mapping: mapping, speakingTimes: speakingTimes, participants: ["Speaker A", "Speaker C"],
            )

            XCTAssertEqual(result, mapping, "speaking times: \(speakingTimes)")
        }
    }

    /// A named cluster is never renamed, even when it would be the only
    /// candidate for the one name left.
    func testPreMatchParticipants_namedClusterIsNeverRenamed() {
        let mapping = ["SPEAKER_0": "Speaker A"]

        let result = SpeakerMatcher.preMatchParticipants(
            mapping: mapping,
            speakingTimes: ["SPEAKER_0": 50],
            participants: ["Speaker A", "Speaker C"],
        )

        XCTAssertEqual(result, mapping)
    }

    // MARK: - Multi-Embedding

    func testMigrationSingleToArray() throws {
        // Old format: single "embedding" key
        let oldJSON = """
        [{"name":"Speaker A","embedding":[1,0,0]},{"name":"Speaker B","embedding":[0,1,0]}]
        """
        try oldJSON.data(using: .utf8)?.write(to: dbPath)

        let matcher = SpeakerMatcher(dbPath: dbPath)
        let loaded = matcher.loadDB()

        // Should auto-migrate to embeddings array
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].name, "Speaker A")
        XCTAssertEqual(loaded[0].embeddings.count, 1)
        XCTAssertEqual(loaded[0].embeddings[0], [1, 0, 0])
    }

    func testMultiEmbeddingMatchesBest() {
        // Speaker has 3 stored embeddings, match against the closest one.
        // Only meeting 2's sample is within the threshold, so a matcher that
        // read just one of them (the first, or the last) would miss.
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [
            [1, 0, 0], // embedding from meeting 1
            [0, 1, 0], // embedding from meeting 2
            [0, 0, 1], // embedding from meeting 3
        ])]
        matcher.saveDB(stored)

        // New embedding close to meeting 2's embedding
        let embeddings: [String: [Float]] = ["SPEAKER_0": [0.05, 1, 0]]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "Speaker A")
    }

    func testRecentSamplesFifoCappedAtMaxRecentSamples() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [
            [1, 0, 0],
            [0.9, 0.1, 0],
            [0.8, 0.2, 0],
        ])]
        matcher.saveDB(stored)

        // Update with new embedding → should drop oldest (FIFO).
        let newEmb: [Float] = [0.5, 0.5, 0]
        matcher.updateDB(
            mapping: ["SPEAKER_0": "Speaker A"],
            embeddings: ["SPEAKER_0": newEmb],
        )

        let loaded = matcher.loadDB()
        XCTAssertEqual(loaded[0].embeddings.count, SpeakerMatcher.maxRecentSamples)
        XCTAssertFalse(loaded[0].embeddings.contains([1, 0, 0]), "oldest sample dropped")
        XCTAssertTrue(loaded[0].embeddings.contains(newEmb), "newest sample present")
    }

    // MARK: - Confidence Margin

    func testConfidenceMarginRejectsAmbiguous() {
        // Two stored speakers with similar distance → no match
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.40, confidenceMargin: 0.10)
        let stored = [
            StoredSpeaker(name: "Speaker A", embeddings: [[0.9, 0.3, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0.85, 0.35, 0]]),
        ]
        matcher.saveDB(stored)

        // Embedding equidistant to both → ambiguous → no match
        let embeddings: [String: [Float]] = ["SPEAKER_0": [0.87, 0.33, 0]]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "SPEAKER_0")
    }

    func testConfidenceMarginAcceptsClear() {
        // One clearly closer than the other → match
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.40, confidenceMargin: 0.10)
        let stored = [
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0, 1, 0]]),
        ]
        matcher.saveDB(stored)

        let embeddings: [String: [Float]] = ["SPEAKER_0": [0.98, 0.05, 0]]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "Speaker A")
    }

    func testStricterThresholdRejectsLooseMatch() {
        // Distance ~0.50 — would match with old 0.65, rejected with 0.40
        // cos([1,0,0], [0.5,0.866,0]) = 0.5 → distance = 0.50
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.40)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])]
        matcher.saveDB(stored)

        let embeddings: [String: [Float]] = ["SPEAKER_0": [0.5, 0.866, 0]]
        let result = matcher.match(embeddings: embeddings)
        XCTAssertEqual(result["SPEAKER_0"], "SPEAKER_0")
    }

    // MARK: - Cosine Distance Edge Cases

    func testCosineDistanceEmptyVectors() {
        let result = SpeakerMatcher.cosineDistance([], [])
        XCTAssertEqual(result, 2, accuracy: 0.001)
    }

    func testCosineDistanceMismatchedLengths() {
        let result = SpeakerMatcher.cosineDistance([1, 0], [1, 0, 0])
        XCTAssertEqual(result, 2, accuracy: 0.001)
    }

    func testCosineDistanceZeroVector() {
        let result = SpeakerMatcher.cosineDistance([0, 0, 0], [1, 0, 0])
        XCTAssertEqual(result, 2, accuracy: 0.001)
    }

    // MARK: - StoredSpeaker Decoding Edge Cases

    func testDecodeSpeakerWithNoEmbeddings() throws {
        let json = """
        [{"name":"Ghost"}]
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let speakers = try JSONDecoder().decode([StoredSpeaker].self, from: data)
        XCTAssertEqual(speakers[0].name, "Ghost")
        XCTAssertTrue(speakers[0].embeddings.isEmpty)
    }

    // MARK: - Additional Edge Cases

    func testMatchSingleSpeakerOneStored() {
        // Only one speaker to match against one stored → should match
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.40, confidenceMargin: 0.10)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])]
        matcher.saveDB(stored)

        let embeddings: [String: [Float]] = ["SPEAKER_0": [0.95, 0.1, 0]]
        let result = matcher.match(embeddings: embeddings)
        // Single stored speaker → no confidence margin needed
        XCTAssertEqual(result["SPEAKER_0"], "Speaker A")
    }

    func testUpdateDBDoesNotDuplicateExistingSpeaker() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])])

        matcher.updateDB(
            mapping: ["SPEAKER_0": "Speaker A"],
            embeddings: ["SPEAKER_0": [0.95, 0.1, 0]],
        )

        let loaded = matcher.loadDB()
        // Should still be just one speaker, not two
        let romanCount = loaded.count { $0.name == "Speaker A" }
        XCTAssertEqual(romanCount, 1)
        // Should have 2 embeddings now
        XCTAssertEqual(loaded.first { $0.name == "Speaker A" }?.embeddings.count, 2)
    }

    func testMatchWithEmptyEmbeddingsReturnsOriginal() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])]
        matcher.saveDB(stored)

        let result = matcher.match(embeddings: [:])
        XCTAssertTrue(result.isEmpty)
    }

    // MARK: - Corrupt DB & Edge Cases

    func testLoadDBCorruptJSONReadsEmptyAndLeavesFileInPlace() throws {
        // Invalid JSON reads as empty for read-only callers, but the file is
        // kept as-is: only a mutation may move it aside, never a read.
        // Mutation behaviour is pinned in SpeakerMatcherPersistenceTests.
        let garbage = Data("{ not valid json !!!".utf8)
        try garbage.write(to: dbPath)

        let matcher = SpeakerMatcher(dbPath: dbPath)
        let loaded = matcher.loadDB()
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertEqual(try Data(contentsOf: dbPath), garbage)
        if case .undecodable = matcher.readDB() {} else {
            XCTFail("a present but undecodable DB must read as undecodable, not missing")
        }
    }

    func testLoadDBEmptyFileReturnsEmpty() throws {
        // Write zero bytes — loadDB should return empty
        try Data().write(to: dbPath)

        let matcher = SpeakerMatcher(dbPath: dbPath)
        let loaded = matcher.loadDB()
        XCTAssertTrue(loaded.isEmpty)
    }

    func testUpdateDBWithMissingEmbeddingIsNoOp() {
        // Mapping has a named speaker but embeddings dict is empty → no DB entry created
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.updateDB(
            mapping: ["SPEAKER_0": "Speaker A"],
            embeddings: [:],
        )

        let loaded = matcher.loadDB()
        XCTAssertTrue(loaded.isEmpty, "No embedding provided, so nothing should be stored")
    }

    func testMatchThreeSpeakersTwoStored() {
        // 3 input embeddings, 2 stored speakers → third stays unmatched
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.40, confidenceMargin: 0.10)
        let stored = [
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0, 1, 0]]),
        ]
        matcher.saveDB(stored)

        let embeddings: [String: [Float]] = [
            "SPEAKER_0": [0.98, 0.05, 0], // close to Speaker A
            "SPEAKER_1": [0.05, 0.98, 0], // close to Speaker B
            "SPEAKER_2": [0, 0, 1], // no match in DB
        ]
        let result = matcher.match(embeddings: embeddings)

        XCTAssertEqual(result["SPEAKER_0"], "Speaker A")
        XCTAssertEqual(result["SPEAKER_1"], "Speaker B")
        XCTAssertEqual(result["SPEAKER_2"], "SPEAKER_2", "Third speaker should stay unmatched")
    }

    func testMatchIsDeterministicByKey() {
        // Two speakers both close to the same stored speaker.
        // Sorted by key, SPEAKER_0 < SPEAKER_1, so SPEAKER_0 claims the match first.
        let matcher = SpeakerMatcher(dbPath: dbPath, threshold: 0.40, confidenceMargin: 0.0)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])]
        matcher.saveDB(stored)

        let embeddings: [String: [Float]] = [
            "SPEAKER_0": [0.95, 0.1, 0], // close to Speaker A
            "SPEAKER_1": [0.96, 0.08, 0], // also close to Speaker A (even closer)
        ]
        let result = matcher.match(embeddings: embeddings)

        // SPEAKER_0 is processed first (alphabetical) and claims "Speaker A"
        XCTAssertEqual(result["SPEAKER_0"], "Speaker A", "First key alphabetically should win the match")
        XCTAssertEqual(result["SPEAKER_1"], "SPEAKER_1", "Second speaker left unmatched")
    }

    // MARK: - matchVerbose

    func testMatchVerboseReturnsRankedCandidates() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0, 1, 0]]),
            StoredSpeaker(name: "Speaker C", embeddings: [[0, 0, 1]]),
        ]
        matcher.saveDB(stored)

        let result = matcher.matchVerbose(embeddings: ["SPEAKER_0": [0.99, 0.01, 0]])
        let entry = result["SPEAKER_0"]

        XCTAssertEqual(entry?.assignedName, "Speaker A")
        XCTAssertEqual(entry?.topCandidates.count, 3)
        XCTAssertEqual(entry?.topCandidates.first?.name, "Speaker A")
        // Speaker A is closest; the other two are orthogonal at distance 1.
        XCTAssertLessThan(entry?.topCandidates.first?.hybrid ?? 1, 0.1)
    }

    func testMatchVerboseExposesCentroidDistance() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [
            StoredSpeaker(
                name: "Speaker A", embeddings: [[1, 0, 0]],
                centroid: [0.9, 0.1, 0], centroidSampleCount: 5,
            ),
        ]
        matcher.saveDB(stored)

        let result = matcher.matchVerbose(embeddings: ["S0": [1, 0, 0]])
        let cand = result["S0"]?.topCandidates.first
        XCTAssertEqual(cand?.name, "Speaker A")
        XCTAssertNotNil(cand?.centroid, "Centroid distance should be reported when stored")
        XCTAssertEqual(cand?.sample ?? 1, 0, accuracy: 0.001)
    }

    func testMatchVerboseLegacyEntriesHaveNilCentroid() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        // No centroid persisted (legacy entry)
        let stored = [StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])]
        matcher.saveDB(stored)

        let result = matcher.matchVerbose(embeddings: ["S0": [1, 0, 0]])
        XCTAssertNil(result["S0"]?.topCandidates.first?.centroid)
    }

    func testMatchVerboseAssignsLabelWhenBelowConfidenceMargin() {
        let matcher = SpeakerMatcher(dbPath: dbPath, confidenceMargin: 0.5)
        let stored = [
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0.99, 0.01, 0]]),
        ]
        matcher.saveDB(stored)

        let result = matcher.matchVerbose(embeddings: ["S0": [1, 0, 0]])
        XCTAssertEqual(result["S0"]?.assignedName, "S0")
        // Both candidates still surfaced
        XCTAssertEqual(result["S0"]?.topCandidates.count, 2)
    }

    // MARK: - Rename / delete / merge

    func testRenameSpeakerHappyPath() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])])

        XCTAssertEqual(matcher.renameSpeaker(from: "Speaker A", to: "Speaker A1"), .renamed)
        XCTAssertEqual(matcher.allSpeakerNames(), ["Speaker A1"])
    }

    func testRenameSpeakerToExistingNameMerges() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]], useCount: 2),
            StoredSpeaker(name: "Speaker B", embeddings: [[0.9, 0.1, 0]], useCount: 3),
        ])

        XCTAssertEqual(matcher.renameSpeaker(from: "Speaker A", to: "Speaker B"), .merged)
        let stored = matcher.loadDB()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0].name, "Speaker B")
        XCTAssertEqual(stored[0].useCount, 5)
    }

    func testRenameSpeakerNotFound() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        XCTAssertEqual(matcher.renameSpeaker(from: "X", to: "Y"), .notFound)
    }

    func testRenameSpeakerNoop() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        XCTAssertEqual(matcher.renameSpeaker(from: "X", to: "X"), .noop)
    }

    func testDeleteSpeaker() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([
            StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
            StoredSpeaker(name: "Speaker B", embeddings: [[0, 1, 0]]),
        ])
        XCTAssertEqual(matcher.deleteSpeaker(name: "Speaker A"), .applied)
        XCTAssertEqual(matcher.allSpeakerNames(), ["Speaker B"])
        XCTAssertEqual(matcher.deleteSpeaker(name: "Speaker A"), .notFound)
    }

    func testMergeSpeakersCombinesMetrics() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let now = Date()
        matcher.saveDB([
            StoredSpeaker(
                name: "Speaker A", embeddings: [[1, 0, 0]],
                centroid: [1, 0, 0], centroidSampleCount: 4,
                lastUsed: now.addingTimeInterval(-100), useCount: 2,
            ),
            StoredSpeaker(
                name: "Speaker B", embeddings: [[0.9, 0.1, 0]],
                centroid: [0.9, 0.1, 0], centroidSampleCount: 1,
                lastUsed: now, useCount: 3,
            ),
        ])

        XCTAssertEqual(matcher.mergeSpeakers(from: "Speaker A", into: "Speaker B"), .applied)
        let stored = matcher.loadDB()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0].name, "Speaker B")
        XCTAssertEqual(stored[0].useCount, 5)
        XCTAssertEqual(stored[0].centroidSampleCount, 5)
        XCTAssertEqual(stored[0].lastUsed, now)
        // Centroid weighted-average: (dst*1 + src*4) / 5
        // dst.centroid = (0.9, 0.1, 0) count=1; src.centroid = (1, 0, 0) count=4.
        // (0.9*1 + 1*4)/5 = 0.98, (0.1*1)/5 = 0.02
        XCTAssertEqual(stored[0].centroid?[0] ?? 0, 0.98, accuracy: 0.001)
        XCTAssertEqual(stored[0].centroid?[1] ?? 0, 0.02, accuracy: 0.001)
    }

    func testMergeSpeakersMissingSourceReturnsFalse() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])])
        XCTAssertEqual(matcher.mergeSpeakers(from: "missing", into: "Speaker A"), .notFound)
    }

    func testMergeCentroidsBothNilReturnsNil() {
        let result = SpeakerMatcher.mergeCentroids(a: nil, aCount: 0, b: nil, bCount: 0)
        XCTAssertNil(result.centroid)
    }

    func testMergeCentroidsOneNilReturnsOther() {
        let result = SpeakerMatcher.mergeCentroids(
            a: [1, 0, 0], aCount: 5, b: nil, bCount: 0,
        )
        XCTAssertEqual(result.centroid ?? [], [1, 0, 0])
        XCTAssertEqual(result.count, 5)
    }

    func testMergeCentroidsWeightedAverage() {
        // (3 * (1,0,0) + 1 * (0,1,0)) / 4 = (0.75, 0.25, 0)
        let result = SpeakerMatcher.mergeCentroids(
            a: [1, 0, 0], aCount: 3, b: [0, 1, 0], bCount: 1,
        )
        XCTAssertEqual(result.centroid?[0] ?? 0, 0.75, accuracy: 0.001)
        XCTAssertEqual(result.centroid?[1] ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(result.count, 4)
    }

    func testMergeCentroidsDimMismatchKeepsLargerCountSide() {
        // A dimension mismatch must never be averaged element-wise (that would
        // corrupt the centroid). The larger-count side is kept verbatim.
        let aWins = SpeakerMatcher.mergeCentroids(a: [1, 0, 0], aCount: 5, b: [0, 1], bCount: 2)
        XCTAssertEqual(aWins.centroid, [1, 0, 0])
        XCTAssertEqual(aWins.count, 7)

        // When the smaller-dim side carries the larger count, it wins instead.
        let bWins = SpeakerMatcher.mergeCentroids(a: [1, 0, 0], aCount: 1, b: [0, 1], bCount: 9)
        XCTAssertEqual(bWins.centroid, [0, 1])
        XCTAssertEqual(bWins.count, 10)
    }

    func testMergedPromotesSyntheticToRealWhenEitherSideIsReal() {
        // isSynthetic stays true only when BOTH sides are synthetic; merging a real
        // entry in flips the result back to real, keeping RPC-seeded random-vector
        // entries from silently becoming permanent synthetic-only speakers.
        let synthetic = StoredSpeaker(name: "A", embeddings: [[1, 0, 0]], isSynthetic: true)
        let real = StoredSpeaker(name: "B", embeddings: [[0, 1, 0]], isSynthetic: false)

        XCTAssertFalse(SpeakerMatcher.merged(into: synthetic, from: real).isSynthetic)
        XCTAssertFalse(SpeakerMatcher.merged(into: real, from: synthetic).isSynthetic)

        let bothSynthetic = SpeakerMatcher.merged(
            into: synthetic,
            from: StoredSpeaker(name: "C", embeddings: [[0, 0, 1]], isSynthetic: true),
        )
        XCTAssertTrue(bothSynthetic.isSynthetic)
    }

    func testMergedDerivesCentroidFromSamplesWhenNeitherSideHasCentroid() {
        // With no persisted centroid on either side, merged() falls back to the
        // element-wise mean of the combined recent samples.
        let a = StoredSpeaker(name: "A", embeddings: [[1, 0]])
        let b = StoredSpeaker(name: "B", embeddings: [[0, 1]])

        let result = SpeakerMatcher.merged(into: a, from: b)
        // mean of (1,0) and (0,1) = (0.5, 0.5)
        XCTAssertEqual(result.centroid?[0] ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(result.centroid?[1] ?? 0, 0.5, accuracy: 0.001)
    }

    func testMergedTrimsCombinedSamplesToMostRecent() {
        // dst.embeddings + src.embeddings can exceed maxRecentSamples; merged() drops
        // the oldest from the front and keeps the most recent maxRecentSamples.
        let dst = StoredSpeaker(name: "A", embeddings: [[1, 0, 0], [2, 0, 0]])
        let src = StoredSpeaker(name: "B", embeddings: [[3, 0, 0], [4, 0, 0]])

        // The exact 3-element array pins both the count (maxRecentSamples == 3) and
        // that the oldest sample is dropped from the front.
        let result = SpeakerMatcher.merged(into: dst, from: src)
        XCTAssertEqual(result.embeddings, [[2, 0, 0], [3, 0, 0], [4, 0, 0]])
    }

    // MARK: - Synthetic speaker marker

    /// Legacy entries written before the `isSynthetic` field existed must
    /// decode as `false` so a database upgrade doesn't turn real speakers
    /// invisible.
    func testStoredSpeakerDecodesLegacyEntryWithIsSyntheticFalse() throws {
        let json = Data(#"[{"name":"A","embeddings":[[1,0,0]]}]"#.utf8)
        let decoded = try JSONDecoder().decode([StoredSpeaker].self, from: json)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertFalse(decoded[0].isSynthetic)
    }

    func testStoredSpeakerCodableRoundTripPreservesIsSynthetic() throws {
        let original = StoredSpeaker(
            name: "X", embeddings: [[1, 0, 0]], isSynthetic: true,
        )
        let data = try JSONEncoder().encode([original])
        let decoded = try JSONDecoder().decode([StoredSpeaker].self, from: data)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertTrue(decoded[0].isSynthetic)
    }

    /// `seedSpeaker` (RPC) writes random embeddings. Without a synthetic
    /// marker, these poison every future match — even the closest query
    /// would be auto-named after the random vector. The match path must
    /// skip synthetic anchors.
    func testMatchExcludesSyntheticSpeakers() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let stored = [
            StoredSpeaker(name: "Synth", embeddings: [[1, 0, 0]], isSynthetic: true),
        ]
        matcher.saveDB(stored)

        // Query practically identical to "Synth" — without filter, "Synth" wins.
        let result = matcher.match(embeddings: ["SPEAKER_0": [0.99, 0.01, 0]])
        XCTAssertEqual(
            result["SPEAKER_0"], "SPEAKER_0",
            "Synthetic speaker leaked into match() output",
        )
    }

    func testMatchVerboseExcludesSyntheticFromTopCandidates() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([
            StoredSpeaker(name: "Real", embeddings: [[0, 1, 0]]),
            StoredSpeaker(name: "Synth", embeddings: [[1, 0, 0]], isSynthetic: true),
        ])
        let verbose = matcher.matchVerbose(
            embeddings: ["SPEAKER_0": [0.99, 0.01, 0]],
        )
        let names = verbose["SPEAKER_0"]?.topCandidates.map(\.name) ?? []
        XCTAssertFalse(names.contains("Synth"), "Synthetic anchor in topCandidates")
    }

    // MARK: - Concurrent write serialization

    /// Read-modify-write across concurrent callers must not lose updates.
    /// Each task appends a uniquely-named entry; with proper locking the
    /// final count equals the number of mutations. Without locking, two
    /// tasks can read the same snapshot and one save overwrites the other.
    func testMutateDBSerializesConcurrentReadModifyWrites() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([StoredSpeaker(name: "seed", embeddings: [[1]])])

        let iterations = 100
        let group = DispatchGroup()
        for i in 0 ..< iterations {
            group.enter()
            DispatchQueue.global().async { [dbPath] in
                let m = SpeakerMatcher(dbPath: dbPath)
                m.mutateDB { stored in
                    stored.append(StoredSpeaker(name: "x\(i)", embeddings: [[1]]))
                }
                group.leave()
            }
        }
        group.wait()

        let final = matcher.loadDB()
        XCTAssertEqual(
            final.count, iterations + 1,
            "Lost updates from unsynchronized RMW: expected \(iterations + 1), got \(final.count)",
        )
    }

    /// High-level public API must also be race-free — RPC `renameSpeaker`
    /// can fire concurrently with a pipeline-job confirmation, both calling
    /// the same matcher methods. Each thread renames a distinct entry; all
    /// renames must survive.
    func testRenameSpeakerConcurrentDoesNotLoseUpdates() {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        let count = 50
        let initial = (0 ..< count).map { idx in
            StoredSpeaker(name: "S\(idx)", embeddings: [[Float(idx)]])
        }
        matcher.saveDB(initial)

        let group = DispatchGroup()
        for i in 0 ..< count {
            group.enter()
            DispatchQueue.global().async { [dbPath] in
                let m = SpeakerMatcher(dbPath: dbPath)
                m.renameSpeaker(from: "S\(i)", to: "P\(i)")
                group.leave()
            }
        }
        group.wait()

        let names = Set(matcher.loadDB().map(\.name))
        for i in 0 ..< count {
            XCTAssertTrue(names.contains("P\(i)"), "Lost rename for P\(i)")
        }
        XCTAssertEqual(names.count, count, "Final DB has wrong entry count")
    }

    // MARK: - File permissions

    /// `speakers.json` holds biometric-adjacent voice embeddings/centroids;
    /// it must never carry the world/group-readable bits a plain `.write(to:)`
    /// inherits from the umask. Asserts the persisted DB is owner-only (0600).
    func testSaveDBWritesOwnerOnlyPermissions() throws {
        let matcher = SpeakerMatcher(dbPath: dbPath)
        matcher.saveDB([StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])])

        let mode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: dbPath.path)[.posixPermissions] as? Int,
        )
        XCTAssertEqual(mode & 0o777, 0o600)
    }
}
