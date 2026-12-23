import Foundation

extension URL {
    /// The path of an existing folder without a link in it, nil when there is
    /// none. `resolvingSymlinksInPath` keeps the link `/var`, for one. Not for
    /// a file somebody may have replaced: that would name what a link in its
    /// place leads to.
    func resolvingEveryLink() -> URL? {
        guard let path = realpath(path, nil) else { return nil }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }
}
