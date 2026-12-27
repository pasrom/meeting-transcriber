import Foundation

/// What earlier runs of the app leave on a Mac, and so whether this is its
/// first one.
///
/// Read it before anything of the launch writes: the liveness marker creates
/// the data folder and `AppSettings` stores keys the first time it is built.
///
/// One trace of any kind makes it an existing install, and that is the side to
/// err on: an existing user taken for a new one loses the defaults they rely on
/// without having stored them, a new user taken for an existing one gets
/// today's defaults.
///
/// - Preferences, under the identifier of today or the one before it. Any key
///   counts, AppKit's own too: a build too old to store something at launch still
///   left the position of its icon. The file in the container of a sandboxed
///   build is not looked for: it belongs to another build, and reading it can
///   make macOS ask about the data of other apps.
/// - The data folder, for someone who deleted the preferences and kept the data.
///   The release and the dev build share it, so the one started second counts as
///   existing.
/// - The folder from before the data folder and the diagnostic logs, which
///   outlive it.
///
/// An app that was launched once and never used is existing: it left the same
/// traces as one that is used with the defaults. An App Store build sees its own
/// container alone, so it is new even where the Homebrew build was in use.
package struct InstallTraces {
    /// Domain names, which for a bundle's own preferences are its identifiers.
    let preferenceDomains: [String]
    let folders: [URL]

    /// Those of the running app; nil outside an app bundle, which has no
    /// preferences of its own to tell by.
    package static func ofThisApp(bundleID: String? = Bundle.main.bundleIdentifier) -> Self? {
        guard let bundleID else { return nil }
        return Self(
            preferenceDomains: [bundleID] + [LegacyDefaultsMigration.legacyDomain(for: bundleID)].compactMap(\.self),
            folders: [AppPaths.dataDir, AppPaths.legacyIpcDir, AppPaths.logsDir],
        )
    }

    package var isNewInstall: Bool {
        !preferenceDomains.contains(where: Self.hasPreferences)
            && !folders.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func hasPreferences(_ domain: String) -> Bool {
        UserDefaults.standard.persistentDomain(forName: domain)?.isEmpty == false
    }
}
