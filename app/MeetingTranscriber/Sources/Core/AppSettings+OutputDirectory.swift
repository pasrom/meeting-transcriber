import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "AppSettings")

/// Where output goes right now, and why. `effectiveOutputDir` answers only the
/// first question, and the second is what tells a fallback apart from a choice:
/// `.defaultLocation` and `.fallback` point at the same folder, but one is what
/// the user asked for and the other is standing in for a folder that cannot be
/// reached. `OutputDirectoryResolver` reports the latter; nothing reports the
/// former.
package enum OutputDirectoryResolution: Equatable {
    /// No custom folder is configured; the default is the intended destination.
    case defaultLocation(URL)
    /// The chosen folder resolved.
    case custom(URL)
    /// A custom folder is configured but its bookmark does not resolve right
    /// now (an unplugged drive, an unmounted share, a deleted folder), so the
    /// default stands in. `configuredPath` is the path the bookmark was made
    /// for, read from the bookmark bytes, which outlive the folder; nil only
    /// when the bytes themselves are unreadable.
    case fallback(URL, configuredPath: String?)

    /// The directory to use, whichever case applies.
    package var url: URL {
        switch self {
        case let .defaultLocation(url), let .custom(url), let .fallback(url, _):
            url
        }
    }
}

/// Everything derived from `customOutputDirBookmark`. The bookmark itself has to
/// stay a stored property on the class so `@Observable` can track it; the rest
/// lives here to keep `AppSettings.swift` under its `file_length` budget.
package extension AppSettings {
    /// Where output goes and why. A pure read: it never repairs the bookmark
    /// and never notifies. Views and the launch-time repair read this (through
    /// `effectiveOutputDir`); the two seams that decide a recording's
    /// destination go through `OutputDirectoryResolver`, which adds the
    /// reporting on top.
    var outputDirectoryResolution: OutputDirectoryResolution {
        guard let data = customOutputDirBookmark else { return .defaultLocation(defaultOutputDir) }
        var isStale = false
        if let url = resolveCustomOutputDir(isStale: &isStale) { return .custom(url) }
        return .fallback(defaultOutputDir, configuredPath: Self.configuredPath(in: data))
    }

    /// Resolved URL from the security-scoped bookmark, or nil when none is set
    /// or the bookmark no longer resolves. Read-only: security-scoped *access*
    /// is the caller's job, opened on the URL returned here (each read resolves
    /// a new one). The pipeline holds it for a queue's lifetime
    /// (`PipelineQueue`); the record-only write and the "open folder" action
    /// open and close it around their own call. See `SecurityScopeAccess`.
    ///
    /// A stale bookmark still resolves, so this deliberately does not repair it.
    /// `body` reads this through `effectiveOutputDir`, and repairing here would
    /// write to observed state from inside a view update. `repairStaleCustomOutputDirBookmark()`
    /// does that once at launch instead.
    internal var customOutputDir: URL? {
        if case let .custom(url) = outputDirectoryResolution { return url }
        return nil
    }

    /// The effective output directory: the custom choice, or `defaultOutputDir`
    /// when none is chosen or the chosen one cannot be reached. Which of those
    /// two it is: `outputDirectoryResolution`.
    var effectiveOutputDir: URL {
        outputDirectoryResolution.url
    }

    /// Store a user-selected directory as a security-scoped bookmark.
    ///
    /// A failure keeps the previous choice and says so in the log, where it used
    /// to vanish without a trace. The only caller hands over an `NSOpenPanel`
    /// URL, for which `bookmarkData` has not been seen to throw in either build
    /// variant, so this guards against the unexplained rather than a case with
    /// a known cause and a UI of its own.
    func setCustomOutputDir(_ url: URL) {
        do {
            customOutputDirBookmark = try makeBookmark(for: url)
        } catch {
            // No path in the line: os_log output can leave the machine.
            logger.error(
                "Could not bookmark the chosen output folder, keeping the previous choice: \(error.logText, privacy: .public)",
            )
        }
    }

    /// The folder `effectiveOutputDir` would give after `setCustomOutputDir(folder)`,
    /// or after `clearCustomOutputDir()` for nil. Through a bookmark like the
    /// real one, which spells a path behind a link differently and is what
    /// carries the access.
    func outputDirectory(afterChoosing folder: URL?) -> URL {
        guard let folder else { return defaultOutputDir }
        var isStale = false
        return (try? makeBookmark(for: folder)).flatMap { Self.resolve($0, isStale: &isStale) } ?? folder
    }

    /// Clear the custom output directory, reverting to the default.
    func clearCustomOutputDir() {
        customOutputDirBookmark = nil
    }

    /// Re-create the bookmark when macOS reports it stale (the folder moved or
    /// was renamed). Call once at launch, off the view-update path — see the note
    /// on `customOutputDir`. No-op when no bookmark is set or it still resolves.
    internal func repairStaleCustomOutputDirBookmark() {
        var isStale = false
        guard let url = resolveCustomOutputDir(isStale: &isStale), isStale,
              let refreshed = try? makeBookmark(for: url)
        else { return }
        customOutputDirBookmark = refreshed
    }

    // MARK: - Helpers

    private func resolveCustomOutputDir(isStale: inout Bool) -> URL? {
        customOutputDirBookmark.flatMap { Self.resolve($0, isStale: &isStale) }
    }

    private static func resolve(_ bookmark: Data, isStale: inout Bool) -> URL? {
        try? URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale,
        )
    }

    /// The path a bookmark was created for, without resolving it. Bookmark data
    /// carries the path it was made from, so this still answers for a folder
    /// that is gone, which is exactly when the answer is needed.
    private static func configuredPath(in bookmark: Data) -> String? {
        URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path
    }

    private func makeBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil,
        )
    }
}
