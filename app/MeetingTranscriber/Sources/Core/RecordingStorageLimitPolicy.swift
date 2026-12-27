import Foundation

/// The storage-limit settings, read together on every pass.
package struct RecordingStorageLimitSettings: Equatable {
    package let enabled: Bool
    package let limitBytes: Int64

    package static let off = Self(enabled: false, limitBytes: 0)

    package static func gigabytes(_ gigabytes: Int, enabled: Bool) -> Self {
        Self(enabled: enabled, limitBytes: Int64(gigabytes) * 1_000_000_000)
    }

    package init(enabled: Bool, limitBytes: Int64) {
        self.enabled = enabled
        self.limitBytes = limitBytes
    }
}

/// The warning the user was given when the recordings went over the limit:
/// when, under which limit, and for which output folder. It covers only the
/// recordings already deletable when it was given, under a limit at least as
/// low, in that folder.
package struct RecordingStorageWarning: Codable, Equatable {
    package let since: Date
    let limitBytes: Int64
    /// `RecordingRetentionPolicy.pathKey` of the pass's scope root, nil when
    /// the pass counts every root.
    package let root: String?

    /// The first moment a recording it covers may be deleted. Wall-clock
    /// time: a pass after a long quit deletes at once.
    package var deletesFrom: Date {
        since.addingTimeInterval(RecordingStorageLimitPolicy.gracePeriod)
    }

    func covers(limitBytes: Int64, root: String?) -> Bool {
        limitBytes >= self.limitBytes && root == self.root
    }

    /// By when the recording became deletable, not when it was made: one
    /// whose notes are saved later, after a retry say, gets its own warning.
    package func covers(_ candidate: RecordingStorageLimitPolicy.Candidate) -> Bool {
        candidate.eligibleAt <= since
    }

    package init(since: Date, limitBytes: Int64, root: String?) {
        self.since = since
        self.limitBytes = limitBytes
        self.root = root
    }
}

/// Decides what the storage limit does on one pass. Pure: sizes, dates and the
/// recordings that may be deleted are passed in.
package enum RecordingStorageLimitPolicy {
    /// Time between the "limit reached" notification and the first delete.
    package static let gracePeriod: TimeInterval = 24 * 3600

    /// One recording the age rules would let go of, with what its files weigh.
    package struct Candidate: Equatable {
        package let jobID: UUID
        /// With `jobID`, which entry it is: one job can have one per root.
        package let root: URL
        let recordedAt: Date
        /// When its outputs were saved, so it became deletable.
        let eligibleAt: Date
        package let urls: [URL]
        package let bytes: Int64

        package init(jobID: UUID, root: URL, recordedAt: Date, eligibleAt: Date, urls: [URL], bytes: Int64) {
            self.jobID = jobID
            self.root = root
            self.recordedAt = recordedAt
            self.eligibleAt = eligibleAt
            self.urls = urls
            self.bytes = bytes
        }
    }

    package enum Step: Equatable {
        /// Under the limit or switched off: forget any earlier warning.
        case clear
        /// Over the limit with no warning that covers it: tell the user and
        /// start the grace period.
        case warn
        /// Over the limit, still within the grace period.
        case wait
        /// Over the limit and the grace period is over.
        case delete
    }

    /// A stored warning counts only for a limit at least as low as the one it
    /// named and for the same folder; a lower limit or another folder warns again.
    package static func step(
        totalBytes: Int64, settings: RecordingStorageLimitSettings, warning: RecordingStorageWarning?,
        root: String?, now: Date,
    ) -> Step {
        guard settings.enabled, totalBytes > settings.limitBytes else { return .clear }
        guard let warning, warning.covers(limitBytes: settings.limitBytes, root: root) else { return .warn }
        return now >= warning.deletesFrom ? .delete : .wait
    }

    /// The oldest candidates whose removal brings `totalBytes` to the limit or
    /// below, or every candidate when even that is not enough.
    package static func selectForDeletion(
        _ candidates: [Candidate], totalBytes: Int64, limitBytes: Int64,
    ) -> [Candidate] {
        var remaining = totalBytes
        var picked: [Candidate] = []
        for candidate in candidates.sorted(by: { $0.recordedAt < $1.recordedAt }) {
            guard remaining > limitBytes else { break }
            picked.append(candidate)
            remaining -= candidate.bytes
        }
        return picked
    }

    /// After a delete that still leaves the total over the limit: warn again
    /// when a recording the warning does not cover could go, so it is never
    /// deleted without a warning given after it became deletable.
    package static func needsNewWarning(
        remainingBytes: Int64, limitBytes: Int64, uncovered: [Candidate],
    ) -> Bool {
        remainingBytes > limitBytes && !uncovered.isEmpty
    }
}

/// The stored warning, kept across launches so a restart neither repeats the
/// notification nor restarts the grace period.
package struct RecordingStorageAlarm {
    package let load: () -> RecordingStorageWarning?
    package let save: (RecordingStorageWarning?) -> Void

    static let key = "recordingStorageLimitWarning"

    static func defaults(_ defaults: UserDefaults) -> Self {
        Self(
            load: {
                (defaults.data(forKey: key)).flatMap { try? JSONDecoder().decode(RecordingStorageWarning.self, from: $0) }
            },
            save: { warning in
                defaults.set(warning.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
            },
        )
    }

    /// Held in memory only, for tests.
    package static func inMemory() -> Self {
        final class Box { var warning: RecordingStorageWarning? }
        let box = Box()
        return Self(load: { box.warning }, save: { box.warning = $0 })
    }
}

/// What Settings shows about the storage limit, from the last pass.
package struct RecordingStorageStatus: Equatable {
    package let totalBytes: Int64
    /// Counted in the total but not deletable now: outputs not written or
    /// missing, in use, or outside the recordings folder.
    package let keptBytes: Int64
    package let warning: RecordingStorageWarning?

    package init(totalBytes: Int64, keptBytes: Int64, warning: RecordingStorageWarning?) {
        self.totalBytes = totalBytes
        self.keptBytes = keptBytes
        self.warning = warning
    }
}
