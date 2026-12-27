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

    /// The path of a chosen folder that cannot be reached, when it is known.
    package var chosenPath: String? {
        if case let .fallback(_, path) = self { return path }
        return nil
    }
}

/// Everything derived from `customOutputDirBookmark`. The bookmark itself has to
/// stay a stored property on the class so `@Observable` can track it; the rest
/// lives here to keep `AppSettings.swift` under its `file_length` budget.
package extension AppSettings {
    /// Where output goes and why. A pure read: it never repairs the bookmark,
    /// never notifies, and never mounts a volume, so a share that is not
    /// mounted reads as unreachable. Views, the launch, a queue being built and
    /// the retention passes read this on the main actor (through
    /// `effectiveOutputDir`); it still waits for a mounted share whose server
    /// does not answer. The seams that decide where output goes use
    /// `OutputDirectoryResolver`, which looks off the main actor, has the
    /// volume mounted and adds the reporting.
    var outputDirectoryResolution: OutputDirectoryResolution {
        guard let data = customOutputDirBookmark else { return .defaultLocation(defaultOutputDir) }
        return outputDirectoryResolution(of: data, found: Self.outputFolder(of: data)?.url)
    }

    /// The resolution for a chosen folder that was looked up already.
    func outputDirectoryResolution(of bookmark: Data, found: URL?) -> OutputDirectoryResolution {
        if let found { return .custom(found) }
        return .fallback(defaultOutputDir, configuredPath: Self.configuredPath(in: bookmark))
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
    /// carries the access. `folder` as it was picked, without either, when no
    /// bookmark can be made or its folder is away at once: nothing is mounted
    /// to find it.
    func outputDirectory(afterChoosing folder: URL?) -> URL {
        guard let folder else { return defaultOutputDir }
        return (try? makeBookmark(for: folder)).flatMap { Self.outputFolder(of: $0)?.url } ?? folder
    }

    /// Clear the custom output directory, reverting to the default.
    func clearCustomOutputDir() {
        customOutputDirBookmark = nil
    }

    /// Re-create the bookmark when macOS reports it stale (the folder moved or
    /// was renamed). Call once at launch, off the view-update path — see the note
    /// on `customOutputDir`. No-op when no bookmark is set or it still resolves.
    internal func repairStaleCustomOutputDirBookmark() {
        guard let data = customOutputDirBookmark, let (url, isStale) = Self.outputFolder(of: data), isStale,
              let refreshed = try? makeBookmark(for: url)
        else { return }
        customOutputDirBookmark = refreshed
    }

    // MARK: - Helpers

    /// The folder a bookmark is for, nil while it cannot be reached. Mounts
    /// nothing. Can block on a mounted share whose server does not answer.
    static func outputFolder(of bookmark: Data) -> (url: URL, isStale: Bool)? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: VocabularyFileAccess.failFastScopedResolution,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale,
        ) else { return nil }
        let chosenVolume = URL.resourceValues(forKeys: [.volumeURLKey], fromBookmarkData: bookmark)?.volume
        let volume = try? url.resourceValues(forKeys: [.volumeIsRootFileSystemKey])
        guard !isLeftover(chosenVolume: chosenVolume, isOnStartupVolume: volume?.volumeIsRootFileSystem == true) else { return nil }
        return (url, isStale)
    }

    /// Whether a folder found at the chosen path is only what an unmounted
    /// volume left at its mount point: on the startup volume, where the choice
    /// was on another one. The bookmark resolves to it, as stale, and what is
    /// written there disappears under the volume once that is back.
    internal static func isLeftover(chosenVolume: URL?, isOnStartupVolume: Bool) -> Bool {
        guard let chosenVolume else { return false }
        return isOnStartupVolume && chosenVolume.path != "/"
    }

    /// Resolves the bookmark the way that mounts its volume. Blocks for as long
    /// as the server takes, and macOS may ask for a login, so never on the main
    /// actor; `OutputDirectoryResolver.locate()` is the caller. `.withoutUI` is
    /// no way around the question: with it a disk image was not mounted at all.
    static func mountVolume(ofOutputFolder bookmark: Data) {
        var isStale = false
        _ = try? URL(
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
