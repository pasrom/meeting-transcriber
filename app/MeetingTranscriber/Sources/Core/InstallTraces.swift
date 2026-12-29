import Foundation

/// What earlier runs of the app leave in the preferences, and so whether this is
/// its first one.
///
/// Create it before `AppState`: `AppSettings` stores keys the first time it is
/// built. It looks once, when it is created, so that a later question gets the
/// answer from before.
///
/// Any key of the app's own makes it an existing install, and so do two that AppKit
/// stores for a running app, under the identifier of today or, until its settings
/// were carried over, the one before it (`showsARun`). An existing user who never stored a language or a provider relies on the
/// defaults, so they have to be told from a new one: every launch since 0.6.0
/// stores the marker of `LegacyDefaultsMigration`. A build before that stored a
/// setting only when it was changed. For those users the positions AppKit keeps
/// for the icon and the windows count; whether every one of them has the first has
/// not been measured, and the second needs a window that was once open.
///
/// Without preferences it is new, whatever data there is. Somebody whose
/// preferences were deleted and whose data was kept may have chosen a local
/// provider or none, and nothing knows it any more: today's defaults could send
/// the transcripts still waiting to a service they never picked. A user who has
/// to choose again has lost less.
///
/// An app that was launched once and never used is existing: it left the same
/// traces as one that is used with the defaults. An App Store build sees its own
/// container alone, so it is new even where the Homebrew build was in use, and
/// the dev build is new beside a release build, whose data it shares.
package struct InstallTraces {
    package let isNewInstall: Bool

    /// Those of the running app; nil outside an app bundle, which has no
    /// preferences of its own to tell by. Of the old domain it reads what
    /// `LegacyDefaultsMigration` is about to carry over, and only when today's
    /// preferences show no run: that read includes a container, and macOS can ask the
    /// user about it, which must not happen at every launch. The migration reads the
    /// old domain at every launch too, but its container only until it has run once.
    package static func ofThisApp(
        bundleID: String? = Bundle.main.bundleIdentifier,
        preferences: (String) -> [String: Any] = { UserDefaults.standard.persistentDomain(forName: $0) ?? [:] },
        legacyDomain: (String) -> String? = LegacyDefaultsMigration.legacyDomain(for:),
    ) -> Self? {
        guard let bundleID else { return nil }
        guard !showsARun(preferences(bundleID)) else { return Self(isNewInstall: false) }
        let legacy = legacyDomain(bundleID).map { LegacyDefaultsMigration.legacyPreferences(in: $0) } ?? [:]
        return Self(isNewInstall: !showsARun(legacy))
    }

    /// macOS stores keys for an app that never ran, such as its language or its
    /// keyboard shortcuts from System Settings. They start with one of `system`, as
    /// none of the app's own does. AppKit's keys do too, and most are not counted:
    /// taken for a run by mistake, a key leaves the default provider in place. The
    /// positions of the menu bar icon and of a window need one on the screen.
    private static func showsARun(_ preferences: [String: Any]) -> Bool {
        let system = ["NS", "Apple", "com.apple."]
        let ofARunningApp = ["NSStatusItem", "NSWindow Frame"]
        return preferences.keys.contains { key in
            ofARunningApp.contains(where: key.hasPrefix) || !system.contains(where: key.hasPrefix)
        }
    }
}
