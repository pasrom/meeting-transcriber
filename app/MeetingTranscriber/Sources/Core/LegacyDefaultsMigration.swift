import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "LegacyDefaultsMigration")

/// One-shot carry-over of the user's settings from the pre-rename bundle
/// identifier. UserDefaults is scoped per identifier, so the move to
/// `app.meetingtranscriber` would otherwise reset every preference on update.
///
/// Copies the legacy domain wholesale rather than an explicit key list:
/// `AppSettings` reads ~50 keys as string literals spread through its
/// initialiser, so a curated list would silently drift out of date and drop
/// exactly the settings nobody remembered to add. The persistent domain is the
/// old app's own plist — global and system-wide domains are not part of it.
///
/// Does nothing in the sandboxed App Store build, which cannot read another
/// identifier's preferences. That variant has no installed base under the old
/// identifier, so there is nothing to carry over.
package enum LegacyDefaultsMigration {
    /// What each current identifier was called before the rename.
    ///
    /// A table rather than one constant, because the release and dev builds
    /// each have their own history: pointing both at the release domain made
    /// the dev build inherit the release user's settings on first launch, which
    /// is exactly the separation the dev identity exists to keep.
    private static let legacyDomains = [
        "app.meetingtranscriber": "com.meetingtranscriber.app",
        "app.meetingtranscriber.dev": "com.meetingtranscriber.dev",
    ]

    /// The pre-rename domain for a current identifier, or nil when there is
    /// none. Unknown identifiers get nothing: guessing a domain for one could
    /// only import settings that were never ours.
    static func legacyDomain(for bundleID: String) -> String? {
        legacyDomains[bundleID]
    }

    /// Set once the copy has run, so a later launch never re-applies it.
    static let markerKey = "migratedFromLegacyBundleIdentifier"

    /// Which key/value pairs to write into the current domain: everything from
    /// the legacy domain except the marker and except keys already set under the
    /// new identifier, which are the user's newer intent.
    ///
    /// Running at most once is `run`'s concern, not this function's.
    static func plan(legacy: [String: Any], existing: Set<String>) -> [String: Any] {
        legacy.filter { key, _ in
            key != markerKey && !existing.contains(key)
        }
    }

    /// The two places a bundle identifier's preferences can physically live,
    /// merged into what the old app actually read.
    ///
    /// If a container exists for an identifier, macOS redirects that app's
    /// UserDefaults access into it — including for a binary that is not
    /// sandboxed, which is why `defaults read` on the standard domain can
    /// disagree with what the app sees. The container therefore wins where both
    /// define a key. Normal installs have no container and only pass `standard`.
    static func mergedLegacy(standard: [String: Any], container: [String: Any]) -> [String: Any] {
        standard.merging(container) { _, fromContainer in fromContainer }
    }

    /// The container preferences for a bundle identifier, empty when it has no
    /// container — the normal case, and indistinguishable here from a container
    /// we cannot read (the sandboxed build): both mean "nothing to merge".
    static func containerDefaults(for bundleID: String) -> [String: Any] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/\(bundleID)")
            .appendingPathComponent("Data/Library/Preferences/\(bundleID).plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any]
        else { return [:] }
        return dict
    }

    /// Set in the old domain once its settings were carried over. The marker above
    /// goes with the current preferences when those are deleted, and without this
    /// one the old settings would come back in their place, with a provider the user
    /// has long replaced.
    static let consumedKey = "carriedOverToCurrentBundleIdentifier"

    /// What is stored under a pre-rename domain and still to be carried over; empty
    /// once it was. `InstallTraces` asks the same question before `run`, so that
    /// settings about to be carried over are never those of a new install.
    ///
    /// The mark is read from the standard domain and stands for the container too,
    /// which belongs to another app and is never written.
    static func legacyPreferences(
        in legacyDomain: String, container: (String) -> [String: Any] = containerDefaults(for:),
    ) -> [String: Any] {
        let standard = standardPreferences(in: legacyDomain)
        guard standard[consumedKey] == nil else { return [:] }
        return mergedLegacy(standard: standard, container: container(legacyDomain))
    }

    private static func standardPreferences(in legacyDomain: String) -> [String: Any] {
        UserDefaults.standard.persistentDomain(forName: legacyDomain) ?? [:]
    }

    /// Only for a domain that holds something: a new user gets no file under a name
    /// their app never had.
    private static func markConsumed(_ legacyDomain: String, holding preferences: [String: Any]) {
        guard !preferences.isEmpty, preferences[consumedKey] == nil else { return }
        UserDefaults(suiteName: legacyDomain)?.set(true, forKey: consumedKey)
    }

    /// Reads the legacy domain belonging to the running identifier, applies
    /// `plan`, and records that it ran. Marks itself done even when there was
    /// nothing to copy, so that a fresh install looks into a container
    /// only once. The old domain is marked as well, also on a later
    /// launch for a user whose settings an earlier build carried over. That later
    /// launch does not look into a container, since macOS can ask the user about it.
    ///
    /// `legacyDomain` is resolved from the running bundle identifier, so the
    /// dev build reads the old dev domain rather than the release user's.
    /// Tests pass it explicitly; outside an app bundle there is no identifier
    /// and nothing to migrate.
    package static func run(into defaults: UserDefaults, legacyDomain: String? = nil) {
        guard let legacyDomain = legacyDomain
            ?? Bundle.main.bundleIdentifier.flatMap(self.legacyDomain(for:))
        else { return }
        guard !defaults.bool(forKey: markerKey) else {
            markConsumed(legacyDomain, holding: standardPreferences(in: legacyDomain))
            return
        }

        let legacy = legacyPreferences(in: legacyDomain)
        let existing = Set(legacy.keys.filter { defaults.object(forKey: $0) != nil })
        let pending = plan(legacy: legacy, existing: existing)

        for (key, value) in pending {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: markerKey)
        // Last, so that a launch cut short before it carries them over again.
        markConsumed(legacyDomain, holding: legacy)
        if !pending.isEmpty {
            logger.info("Carried \(pending.count, privacy: .public) settings over from the previous bundle identifier")
        }
    }
}
