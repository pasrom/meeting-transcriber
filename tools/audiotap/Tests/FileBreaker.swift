import Darwin
import Foundation
import XCTest

/// Makes the writes of a file this process has open fail, and work again: its
/// descriptor is replaced by one that is only open for reading. Only while
/// nobody is writing to it.
final class FileBreaker {
    private let descriptor: Int32
    private var original: Int32?

    init(_ url: URL) throws {
        var wanted = stat()
        guard stat(url.path, &wanted) == 0 else { throw POSIXError(.ENOENT) }
        let match = (0 ..< getdtablesize()).first { candidate in
            var info = stat()
            return fstat(candidate, &info) == 0 && info.st_ino == wanted.st_ino && info.st_dev == wanted.st_dev
        }
        descriptor = try XCTUnwrap(match, "the file is not open")
    }

    deinit {
        repair()
    }

    func breakIt() {
        guard original == nil else { return }
        let readOnly = open("/dev/null", O_RDONLY)
        defer { close(readOnly) }
        original = dup(descriptor)
        XCTAssertEqual(dup2(readOnly, descriptor), descriptor)
    }

    /// The descriptor is the replacement `breakIt` put there.
    private var stillBroken: Bool {
        var current = stat()
        var replacement = stat()
        return fstat(descriptor, &current) == 0 && stat("/dev/null", &replacement) == 0
            && current.st_rdev == replacement.st_rdev && current.st_ino == replacement.st_ino
    }

    func repair() {
        guard let original else { return }
        // Closed while broken, the number may be another file's by now.
        if stillBroken { XCTAssertEqual(dup2(original, descriptor), descriptor) }
        close(original)
        self.original = nil
    }
}
