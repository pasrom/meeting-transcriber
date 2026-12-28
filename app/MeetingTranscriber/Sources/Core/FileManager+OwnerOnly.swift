import Foundation

package extension FileManager {
    /// POSIX mode for owner-only read/write (`rw-------`). Single source of
    /// truth for the sensitive-file permission constant so every writer
    /// agrees and the value can't drift between call sites.
    static let ownerOnlyPermissions = 0o600

    /// POSIX mode for an owner-only folder (`rwx------`).
    static let ownerOnlyDirectoryPermissions = 0o700

    /// Writes `text` as UTF-8 to `url`, replacing what is there, so that only
    /// the owner can ever read it. See `replaceForOwnerOnly`.
    func writeForOwnerOnly(_ text: String, to url: URL) throws {
        // String's own write, which marks the file as UTF-8 for Quick Look and
        // TextEdit; a `Data` write would not.
        try replaceForOwnerOnly(url) { try text.write(to: $0, atomically: false, encoding: .utf8) }
    }

    /// Writes `data` to `url`, replacing what is there, so that only the owner
    /// can ever read it. See `replaceForOwnerOnly`.
    func writeForOwnerOnly(_ data: Data, to url: URL) throws {
        try replaceForOwnerOnly(url) { try data.write(to: $0) }
    }

    /// Fills a new file that has mode 0600 from the `open` call that creates it
    /// and renames it to `url`. A reader finds the old file or the whole new
    /// one, and neither name is readable by others at any moment, which writing
    /// first and calling `restrictToOwner` after does not give.
    ///
    /// The mode is only ever asked for, never set on a finished file, so a
    /// volume that keeps no permissions cannot make this fail. Measured on
    /// exFAT, where every file reports 0700.
    ///
    /// Used for what was said and by whom: transcripts, meeting notes, transcript
    /// segments, speaker naming data and recording sidecars. They go to a folder
    /// the user chose, which other users of the Mac may be able to open.
    private func replaceForOwnerOnly(_ url: URL, fill: (URL) throws -> Void) throws {
        // Not named after `url`, whose name can be as long as a name may be.
        // iCloud Drive leaves a file with this extension alone.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(Self.temporaryName(UUID()))
        try createForOwnerOnly(temporary, reportedAs: url)
        do {
            try fill(temporary)
            guard rename(temporary.path, url.path) == 0 else { throw Self.writeError(errno, for: url) }
        } catch {
            try? removeItem(at: temporary)
            throw Self.error(error, naming: url)
        }
    }

    /// Creates an empty file at `url` with mode 0600, for a writer that opens
    /// what is there. `AVAudioFile` does: it keeps the file and its mode, for
    /// names ending in `.wav`, `.flac` and `.partial`, the last of which it
    /// fills with a CAF container (measured on macOS 27.3, on APFS and exFAT).
    /// Fails when something has the name already. An error names `reported` instead of a
    /// `url` the user does not know.
    func createForOwnerOnly(_ url: URL, reportedAs reported: URL? = nil) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(Self.ownerOnlyPermissions))
        guard descriptor >= 0 else { throw Self.writeError(errno, for: reported ?? url) }
        close(descriptor)
    }

    private static func temporaryName(_ id: UUID) -> String {
        ".\(id.uuidString).nosync"
    }

    /// Deletes the temporary files that `replaceForOwnerOnly` left in `folder`
    /// because the process ended before the rename. One can hold what a meeting
    /// was about and who took part, and nothing else knows its name.
    ///
    /// Only for the app's own folders, never one the user chose. `cutoff` has
    /// to lie before any write that may still be going on: another instance of
    /// the app can share the folder.
    func removeUnfinishedOwnerOnlyWrites(in folder: URL, olderThan cutoff: Date) {
        for file in (try? contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            let name = file.lastPathComponent
            guard let id = UUID(uuidString: String(name.dropFirst().prefix(36))), name == Self.temporaryName(id),
                  let attributes = try? attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let written = attributes[.modificationDate] as? Date, written < cutoff else { continue }
            try? removeItem(at: file)
        }
    }

    /// `error` about `url` instead of the temporary file, whose name says
    /// nothing to the user.
    private static func error(_ error: any Error, naming url: URL) -> any Error {
        guard let error = error as? CocoaError else { return error }
        var info = error.userInfo
        info[NSFilePathErrorKey] = url.path
        info[NSURLErrorKey] = nil
        return CocoaError(error.code, userInfo: info)
    }

    /// The error Foundation's own write gives for `code`, since callers show it
    /// to the user.
    private static func writeError(_ code: Int32, for url: URL) -> CocoaError {
        let cocoaCode: CocoaError.Code = switch code {
        case EACCES, EPERM: .fileWriteNoPermission
        case ENOENT: .fileNoSuchFile
        case ENOSPC, EDQUOT: .fileWriteOutOfSpace
        case EROFS: .fileWriteVolumeReadOnly
        default: .fileWriteUnknown
        }
        return CocoaError(cocoaCode, userInfo: [
            NSFilePathErrorKey: url.path,
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
        ])
    }

    /// Restrict an already-written file to owner-only read/write (mode 0600),
    /// clearing the world/group-readable bits that a plain `.write(to:)`
    /// inherits from the process umask (typically 0644).
    ///
    /// Call this *after* the file is written. For atomic writes (temp-file +
    /// rename) the rename does not preserve a chmod applied to the staging
    /// file, so the permissions must be set on the final path once it exists.
    ///
    /// Used for biometric-adjacent voice embeddings (`speakers.json`), audio
    /// and pipeline logs — none of which should be readable by other local
    /// users on a shared Mac. Text about a meeting in the output folder goes
    /// through `writeForOwnerOnly` instead. Mirrors the 0600 treatment already applied to audio
    /// captures and the recognition log.
    func restrictToOwner(_ url: URL) throws {
        try setAttributes(
            [.posixPermissions: Self.ownerOnlyPermissions],
            ofItemAtPath: url.path,
        )
    }
}
