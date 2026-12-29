#if !APPSTORE
    import Foundation

    /// Why a file is not started as a hook. Checked when it is added and right
    /// before every start, on the file a symbolic link leads to, so a package
    /// manager can point its link at a new version.
    ///
    /// It finds a careless file mode, as sshd does for its own files. It is no
    /// defence against software of the same user, which can replace the file
    /// itself, or against somebody who may write to the folder around it, and
    /// it does not look at access control lists.
    package enum HookFileProblem: String, CaseIterable, Sendable {
        case missing
        /// A script of the app's own that is a link, or in a folder that is one.
        case link
        /// The system does not let the app look, so it says nothing about
        /// whether the file is there.
        case unreadable
        case notAFile
        case notExecutable
        case foreignOwner
        case writableByOthers

        /// The first problem of the file at `path`, nil when it may run.
        /// `userID` is the account that has to own it, if root does not.
        package static func check(_ path: String, userID: uid_t = getuid()) -> Self? {
            var file = stat()
            // An absolute path only: a relative one would name another file
            // for the program than for this check.
            guard path.hasPrefix("/") else { return .missing }
            guard stat(path, &file) == 0 else { return lookFailed }
            guard file.st_uid == userID || file.st_uid == 0 || file.st_mode & S_IFMT != S_IFREG else { return .foreignOwner }
            return check(file, at: path)
        }

        /// The same for a script inside the app. Its owner does not count: that
        /// is whoever installed the app, often another account of the Mac, who
        /// could change the app as well. The app is built without links, so one
        /// in the place of the script or of the two folders it is in was put
        /// there since.
        static func checkBuiltIn(_ path: String) -> Self? {
            var file = stat()
            let script = URL(fileURLWithPath: path)
            let folder = script.deletingLastPathComponent()
            for part in [folder.deletingLastPathComponent(), folder, script] {
                guard lstat(part.path, &file) == 0 else { return lookFailed }
                guard file.st_mode & S_IFMT != S_IFLNK else { return .link }
            }
            return check(file, at: path)
        }

        /// After a failed look, from `errno`.
        private static var lookFailed: Self {
            [ENOENT, ENOTDIR].contains(errno) ? .missing : .unreadable
        }

        private static func check(_ file: stat, at path: String) -> Self? {
            guard file.st_mode & S_IFMT == S_IFREG else { return .notAFile }
            guard file.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return .writableByOthers }
            guard access(path, X_OK) == 0 else { return .notExecutable }
            return nil
        }

        package var summary: String {
            switch self {
            case .missing: "the file is gone"
            case .link: "the file, or its folder, was replaced by a link"
            case .unreadable: "the app cannot look at the file"
            case .notAFile: "it is not a file"
            case .notExecutable: "the file is not executable"
            case .foreignOwner: "the file belongs to another user"
            case .writableByOthers: "other users can change the file"
            }
        }
    }
#endif
