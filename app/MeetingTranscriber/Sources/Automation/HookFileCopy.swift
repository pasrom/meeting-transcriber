#if !APPSTORE
    import Darwin
    import Foundation

    /// A file a hook finds in its working folder. The app copies it there at
    /// every start.
    package struct HookFileCopy: Equatable, Sendable {
        /// Relative to the working folder. Part of the contract.
        package let path: String
        package let source: Source
        /// What it is called when the user is told that it could not be copied.
        let label: String
        /// Whether a file past `HookWorkspace.maxCopyBytes` is cloned: the
        /// recordings, of which a second real copy could fill the disk.
        let mayBeCloned: Bool

        package enum Source: Equatable, Sendable {
            /// Read at every start. Without a link on the way, or the copy fails.
            case file(URL)
            /// Waits in memory with the event, and is what every start gets.
            case text(String)
        }

        init(path: String, source: URL, label: String, mayBeCloned: Bool = false) {
            self.path = path
            self.source = .file(source)
            self.label = label
            self.mayBeCloned = mayBeCloned
        }

        init(path: String, text: String, label: String) {
            self.path = path
            source = .text(text)
            self.label = label
            mayBeCloned = false
        }

        /// Which of the event's files it is: "notes", "transcript" or a track.
        var name: String {
            URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        }

        /// Whether the copy can be made in a folder of `parent`, as far as that
        /// can be told before: small enough to be written, or on the volume of
        /// `parent`, where a clone takes no space.
        func isPossible(in parent: URL) -> Bool {
            guard case let .file(source) = source else { return true }
            var (file, folder) = (stat(), stat())
            guard lstat(source.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { return false }
            if file.st_size <= HookWorkspace.maxCopyBytes { return true }
            guard mayBeCloned, stat(parent.path, &folder) == 0, file.st_dev == folder.st_dev else { return false }
            return (try? parent.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
        }
    }
#endif
