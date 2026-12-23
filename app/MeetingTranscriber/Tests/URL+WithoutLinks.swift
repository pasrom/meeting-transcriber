import Foundation

extension URL {
    /// `physicalPath` of an existing file, unchanged for one that is not there.
    var withoutLinks: URL {
        physicalPath(path).map { URL(fileURLWithPath: $0) } ?? self
    }
}
