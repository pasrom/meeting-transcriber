import Foundation
import os
@testable import Pipeline

/// Copies everything on disk before and after each write of the job list, and
/// whenever it is asked to, which is what an app that ends there leaves behind.
final class DiskStates: Sendable {
    private let root: URL
    private let copies: URL
    private let taken = OSAllocatedUnfairLock(initialState: [URL]())
    private let failures = OSAllocatedUnfairLock(initialState: [String]())
    private let isOn = Flag()

    init(of root: URL, in copies: URL) {
        self.root = root
        self.copies = copies
    }

    var all: [URL] {
        taken.withLock(\.self)
    }

    func start() {
        isOn.set()
    }

    func write(_ jobs: [PipelineJob], to url: URL) throws {
        copy()
        try PipelineSnapshot.save(jobs, to: url)
        copy()
    }

    func copy() {
        guard isOn.isSet else { return }
        let target = copies.appendingPathComponent(UUID().uuidString)
        // One by one: a file the app replaces meanwhile would end a copy of
        // the whole folder halfway.
        let fm = FileManager.default
        do {
            for path in try fm.subpathsOfDirectory(atPath: root.path) {
                let source = root.appendingPathComponent(path)
                let copy = target.appendingPathComponent(path)
                try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                var isFolder: ObjCBool = false
                guard fm.fileExists(atPath: source.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
                do {
                    try fm.copyItem(at: source, to: copy)
                } catch where !fm.fileExists(atPath: source.path) {
                    // Gone meanwhile, like the temporary file of a write.
                }
            }
        } catch {
            failures.withLock { $0.append("\(error)") }
        }
        taken.withLock { $0.append(target) }
    }

    private struct IncompleteCopies: Error {
        let failures: [String]
    }

    /// Puts the disk back to `state`. Throws when a copy is not complete.
    func restore(_ state: URL) throws {
        let failures = failures.withLock(\.self)
        guard failures.isEmpty else { throw IncompleteCopies(failures: failures) }
        try FileManager.default.removeItem(at: root)
        try FileManager.default.copyItem(at: state, to: root)
    }
}
