#if !APPSTORE
    /// Takes a path apart without a look at the disk, which
    /// `URL(fileURLWithPath:)` takes to see whether it is a folder: on a disk that
    /// does not answer that would hold up the app.
    ///
    /// By bytes. To `Character`, an accent that begins a name belongs to the slash
    /// before it, so the name would come out with the folder it is in.
    package enum HookPath {
        static func parts(of path: String) -> [String] {
            path.utf8.split(separator: UInt8(ascii: "/")).map { String(Substring($0)) }
        }

        /// The name of the file or folder. The path itself for the root.
        package static func name(of path: String) -> String {
            parts(of: path).last ?? path
        }
    }
#endif
