// swiftlint:disable discouraged_optional_collection
// `centroid: [Float]?` and `lastUsed: Date?` use nil to signal a distinct
// "absent" state (no centroid yet / never confirmed), which an empty
// collection cannot express.
import Foundation

package struct StoredSpeaker: Codable, Identifiable {
    package var id: String {
        name
    }

    package let name: String
    /// Recent quality samples (FIFO, max `SpeakerMatcher.maxRecentSamples`).
    /// Used as a fallback when the centroid match is borderline, and as the
    /// seed for `centroid` on first confirmation after the v3 schema upgrade.
    package let embeddings: [[Float]]
    /// Running mean of all quality-filtered embeddings ever confirmed for this
    /// speaker. The primary match anchor in v3+. nil for legacy entries, which
    /// match on their samples alone until their first confirmation persists
    /// `meanEmbedding(embeddings)` as the seed.
    let centroid: [Float]?
    /// Number of embeddings folded into `centroid` so far. Drives the running-
    /// average update math and tells us whether we trust the centroid.
    let centroidSampleCount: Int
    /// True while a non-legacy entry has only short samples, which unlike a
    /// legacy entry's samples of unknown quality must never seed the centroid.
    /// Persisted only while true; always false once a centroid exists.
    let awaitsQualifyingSample: Bool
    /// Wall-clock time when this speaker was last confirmed by the user via
    /// `updateDB`. Used to rank suggestion chips by recency. nil for entries
    /// migrated from older DB versions that didn't track usage.
    package let lastUsed: Date?
    /// Number of times this speaker has been confirmed by the user across
    /// recordings. Defaults to 0 for entries that pre-date usage tracking.
    package let useCount: Int
    /// True for entries seeded by the debug RPC `seedSpeaker` action, which
    /// writes random embeddings for testing. Synthetic entries are skipped
    /// in `match()`/`matchVerbose()` so a poisoned random vector can never
    /// auto-name a real speaker. Defaults to false for legacy entries and
    /// for every user-confirmed speaker.
    package let isSynthetic: Bool

    /// `centroid` unless it has no direction: merging two centroids with a
    /// count of 0 used to write an all-zero vector, which counts as absent.
    var usableCentroid: [Float]? {
        centroid.flatMap { $0.contains { $0 != 0 } ? $0 : nil }
    }

    /// Weight of `usableCentroid` in a running average. Earlier merges
    /// persisted a centroid with a count of 0, which would make the next fold
    /// replace it outright, so a usable centroid counts as at least one sample.
    var centroidWeight: Int {
        usableCentroid == nil ? 0 : max(centroidSampleCount, 1)
    }

    // Migrate old single-embedding format automatically (legacy `embedding`
    // key); default lastUsed/useCount for entries before recency tracking;
    // default centroid/centroidSampleCount for entries before v3 schema.
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        // The first voice field that decodes wins, as before; a damaged
        // `embeddings` beside a valid legacy `embedding` therefore still loads
        // with the legacy voice, as it always did. Neither present (or both
        // null) means no samples. A field that is present but does not
        // decode, with no usable one beside it, throws: the entry is then
        // dropped and kept in the copied-aside file rather than loaded with
        // its voice silently gone.
        let multi = Result { try container.decodeIfPresent([[Float]].self, forKey: .embeddings) }
        let single = Result { try container.decodeIfPresent([Float].self, forKey: .embedding) }
        switch (multi, single) {
        case let (.success(samples?), _):
            embeddings = samples

        case let (_, .success(sample?)):
            embeddings = [sample]

        case (.success(nil), .success(nil)):
            embeddings = []

        case let (.failure(error), _), let (_, .failure(error)):
            throw error
        }
        centroid = try container.decodeIfPresent([Float].self, forKey: .centroid)
        centroidSampleCount = try container.decodeIfPresent(Int.self, forKey: .centroidSampleCount) ?? 0
        let awaiting = try container.decodeIfPresent(Bool.self, forKey: .awaitsQualifyingSample) ?? false
        awaitsQualifyingSample = centroid == nil && awaiting
        lastUsed = try container.decodeIfPresent(Date.self, forKey: .lastUsed)
        useCount = try container.decodeIfPresent(Int.self, forKey: .useCount) ?? 0
        isSynthetic = try container.decodeIfPresent(Bool.self, forKey: .isSynthetic) ?? false
    }

    package init(
        name: String,
        embeddings: [[Float]],
        centroid: [Float]? = nil,
        centroidSampleCount: Int = 0,
        awaitsQualifyingSample: Bool = false,
        lastUsed: Date? = nil,
        useCount: Int = 0,
        isSynthetic: Bool = false,
    ) {
        self.name = name
        self.embeddings = embeddings
        self.centroid = centroid
        self.centroidSampleCount = centroidSampleCount
        self.awaitsQualifyingSample = centroid == nil && awaitsQualifyingSample
        self.lastUsed = lastUsed
        self.useCount = useCount
        self.isSynthetic = isSynthetic
    }

    private enum CodingKeys: String, CodingKey {
        case name, embeddings, embedding, centroid, centroidSampleCount,
             awaitsQualifyingSample, lastUsed, useCount, isSynthetic
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(embeddings, forKey: .embeddings)
        try container.encodeIfPresent(centroid, forKey: .centroid)
        if centroidSampleCount > 0 {
            try container.encode(centroidSampleCount, forKey: .centroidSampleCount)
        }
        if awaitsQualifyingSample {
            try container.encode(awaitsQualifyingSample, forKey: .awaitsQualifyingSample)
        }
        try container.encodeIfPresent(lastUsed, forKey: .lastUsed)
        // Skip when 0 so entries that pre-date recency tracking round-trip
        // byte-identical (no spurious useCount=0 field added on first save).
        if useCount > 0 {
            try container.encode(useCount, forKey: .useCount)
        }
        // Same byte-identity rule for legacy entries.
        if isSynthetic {
            try container.encode(isSynthetic, forKey: .isSynthetic)
        }
    }

    /// Copy of this speaker with a new `name`, preserving all other fields.
    /// Used by `SpeakerMatcher.renameSpeaker`; centralises the field list so
    /// future additions don't have to be threaded through the rename site.
    func renamed(to newName: String) -> Self {
        Self(
            name: newName,
            embeddings: embeddings,
            centroid: centroid,
            centroidSampleCount: centroidSampleCount,
            awaitsQualifyingSample: awaitsQualifyingSample,
            lastUsed: lastUsed,
            useCount: useCount,
            isSynthetic: isSynthetic,
        )
    }
}

extension SpeakerMatcher {
    /// Synthetic entries (RPC `seedSpeaker`) carry random embeddings — letting
    /// them participate in matching would let any caller with RPC access poison
    /// auto-naming. Drop them before scoring.
    func matchableSpeakers() -> [StoredSpeaker] {
        loadDB().filter { !$0.isSynthetic }
    }
}

// swiftlint:enable discouraged_optional_collection
