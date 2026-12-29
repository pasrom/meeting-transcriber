#if !APPSTORE
    import Core
    import Foundation
    import os.log

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    /// What the scripts of the ready-made hooks remember: a folder for each
    /// instance, with a lock and a file for each event ID, which is empty or holds
    /// a number.
    package enum BuiltInHookState {
        /// Removes the folder of an instance that is no longer used.
        ///
        /// By the name the scripts give it, inside their own folder and nowhere
        /// else. With a link on the way, or in its place, nothing is removed:
        /// it leads to something the scripts may not have made.
        @Sendable
        package static func remove(_ instance: UUID, home: String = NSHomeDirectory()) {
            var folder = URL(fileURLWithPath: home, isDirectory: true)
            for name in [".local", "state", "meeting-transcriber-hooks"] {
                folder.appendPathComponent(name, isDirectory: true)
                guard isFolder(folder) else { return }
            }
            for kind in BuiltInHookKind.allCases {
                let item = folder.appendingPathComponent("\(kind.rawValue)-\(instance.uuidString)", isDirectory: true)
                guard isFolder(item) else { continue }
                do {
                    try FileManager.default.removeItem(at: item)
                } catch {
                    logger.warning("hook_state_not_removed instance=\(instance, privacy: .public)")
                }
            }
        }

        /// False for a link to one.
        private static func isFolder(_ url: URL) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
        }
    }
#endif
