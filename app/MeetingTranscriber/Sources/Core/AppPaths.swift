import Foundation
import os.log

/// Centralized path constants and logger subsystem for the app.
package enum AppPaths {
    /// Logger subsystem for all os.log loggers.
    package static let logSubsystem = "com.meetingtranscriber"

    /// App data directory: `~/Library/Application Support/MeetingTranscriber/`
    /// In sandbox, this automatically resolves to the container path.
    /// Falls back to `~/.MeetingTranscriber/` if Application Support is unavailable.
    package static let dataDir: URL = {
        if let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent("MeetingTranscriber", isDirectory: true)
        }
        Logger(subsystem: logSubsystem, category: "AppPaths")
            .error("Application Support directory unavailable — falling back to home directory")
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".MeetingTranscriber", isDirectory: true)
    }()

    /// Replace a home-directory prefix in displayed text with `~`, so it cannot
    /// leak the account name. Anchored on the path separator (`home + "/"`) so a
    /// longer sibling like `/Users/speakerphone` is never mangled; a bare home
    /// path collapses to `~`.
    package nonisolated static func abbreviatingHome(in value: String, home: String = NSHomeDirectory()) -> String {
        guard !home.isEmpty else { return value }
        let abbreviated = value.replacingOccurrences(of: home + "/", with: "~/")
        return abbreviated == home ? "~" : abbreviated
    }

    /// The home folder of the account, to shorten a path for the user. In the
    /// sandbox `homeDirectoryForCurrentUser` is the app's container instead, and
    /// a `~` standing for that leads nowhere in the Finder.
    package static let accountHome: URL = getpwuid(getuid())?.pointee.pw_dir
        .map { URL(fileURLWithPath: String(cString: $0), isDirectory: true) }
        ?? FileManager.default.homeDirectoryForCurrentUser

    /// IPC directory: under `dataDir` for sandbox compatibility.
    package static let ipcDir = dataDir.appendingPathComponent("ipc", isDirectory: true)

    /// Live transcript files (`LiveTranscriptFile`), one JSON Lines file per recording.
    package static let liveTranscriptsDir = dataDir.appendingPathComponent("live-transcripts", isDirectory: true)

    /// Recordings directory.
    package static let recordingsDir = dataDir.appendingPathComponent("recordings", isDirectory: true)

    /// Files received by the automation API's `POST /v1/upload`, one per
    /// upload, kept until the job made from it no longer reads it. Nothing
    /// writes here in the App Store build, which has no automation API.
    package static let uploadsDir = dataDir.appendingPathComponent("uploads", isDirectory: true)

    /// Protocols output directory (legacy, inside Application Support).
    static let protocolsDir = dataDir.appendingPathComponent("protocols", isDirectory: true)

    /// Default protocols output in Downloads: `~/Downloads/MeetingTranscriber/`
    /// In sandbox, `FileManager.urls(for: .downloadsDirectory)` resolves to the container-granted path.
    package static let downloadsProtocolsDir: URL = {
        guard let downloads = FileManager.default
            .urls(for: .downloadsDirectory, in: .userDomainMask).first
        else {
            return protocolsDir
        }
        return downloads.appendingPathComponent("MeetingTranscriber", isDirectory: true)
    }()

    /// Speaker voice profiles DB.
    package static let speakersDB = dataDir.appendingPathComponent("speakers.json")

    /// The single custom prompt of builds before meeting-notes templates.
    /// Copied into `protocolTemplatesDir` by `ProtocolTemplateMigration` and
    /// never modified, because an older build sharing `dataDir` still reads it.
    package static let customPromptFile = dataDir.appendingPathComponent("protocol_prompt.md")

    /// Meeting-notes templates, one Markdown file per template (`ProtocolTemplateStore`).
    package static let protocolTemplatesDir = dataDir.appendingPathComponent("Protocol Templates", isDirectory: true)

    /// Exists exactly while a run of this bundle is alive; see `LivenessMarker`.
    /// Named per bundle identifier because the dev and release builds share
    /// `dataDir`, and each must judge only its own previous run: one build's
    /// leftover must not read as the other's crash. Kept out of
    /// `recordingsDir`, which is scanned for crash signatures by filename.
    static let livenessMarker = dataDir
        .appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "MeetingTranscriber").running")

    /// The on-disk mirror of the app's log (`PersistentDiagnosticLog`):
    /// `~/Library/Logs/MeetingTranscriber/`. Only named here, not created.
    static let logsDir = FileManager.default
        .urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs", isDirectory: true)
        .appendingPathComponent("MeetingTranscriber", isDirectory: true)

    /// Held by the running copy of this bundle for as long as it lives; see `InstanceLock`.
    package static let instanceLock = dataDir
        .appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "MeetingTranscriber").lock")

    /// Legacy IPC directory (`~/.meeting-transcriber/`) used before sandbox migration.
    static let legacyIpcDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".meeting-transcriber", isDirectory: true)

    private static let logger = Logger(subsystem: logSubsystem, category: "AppPaths")

    /// Migrate IPC files from `~/.meeting-transcriber/` to `dataDir/ipc/`.
    /// Safe to call multiple times — copyItem fails gracefully if destination exists.
    /// The folders are parameters so the migration can be exercised on temp
    /// folders rather than on the user's own.
    package static func migrateIfNeeded(from legacyIpcDir: URL = legacyIpcDir, to ipcDir: URL = ipcDir) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyIpcDir.path) else { return }

        let filesToMigrate = [
            "processed_recordings.json",
            "pipeline_queue.json",
            "pipeline_log.jsonl",
        ]

        try? fm.createDirectory(at: ipcDir, withIntermediateDirectories: true)

        for name in filesToMigrate {
            let src = legacyIpcDir.appendingPathComponent(name)
            let dst = ipcDir.appendingPathComponent(name)
            do {
                try fm.copyItem(at: src, to: dst)
                logger.info("Migrated \(name) from legacy IPC directory")
            } catch CocoaError.fileWriteFileExists {
                // Already migrated — expected on subsequent launches
            } catch CocoaError.fileReadNoSuchFile {
                // Source doesn't exist — skip
            } catch {
                logger.error("Failed to migrate \(name): \(error.logText, privacy: .public)")
            }
        }
    }
}
