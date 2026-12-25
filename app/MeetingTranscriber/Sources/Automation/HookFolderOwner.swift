#if !APPSTORE
    import Darwin
    import Foundation

    /// The process a hook's working folder is there for, written on the folder
    /// itself, so that a later run of the app can tell an abandoned one from one
    /// in use. The start time is part of it, because process IDs come again.
    struct HookFolderOwner: Equatable {
        private static let attribute = "com.meetingtranscriber.hook-owner"

        let pid: pid_t
        private let started: String

        /// Nil when there is no such process, or only its remains.
        init?(pid: pid_t) {
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0, Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
            let time = info.kp_proc.p_starttime
            self.pid = pid
            started = "\(time.tv_sec).\(time.tv_usec)"
        }

        /// The one written on `folder`, whether it still runs or not.
        init?(of folder: URL) {
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = getxattr(folder.path, Self.attribute, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
            guard count > 0 else { return nil }
            let parts = String(bytes: buffer.prefix(count), encoding: .utf8)?.split(separator: " ") ?? []
            guard parts.count == 2, let pid = pid_t(parts[0]) else { return nil }
            self.pid = pid
            started = String(parts[1])
        }

        var isRunning: Bool {
            Self(pid: pid) == self
        }

        func write(on folder: URL) {
            let text = Array("\(pid) \(started)".utf8)
            setxattr(folder.path, Self.attribute, text, text.count, 0, XATTR_NOFOLLOW)
        }
    }
#endif
