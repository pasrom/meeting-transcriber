import Foundation

/// What `BoundedProcess` needs of a subprocess: Foundation's `Process`, or a
/// start of another kind.
package protocol ChildProcess: AnyObject, Sendable {
    /// The leader of a process group of its own. 0 before the start.
    var processIdentifier: Int32 { get }

    /// The exit code, or the number of the signal that ended it. To be read
    /// after the end only.
    var terminationStatus: Int32 { get }

    /// Starts it, once. `whenExited` runs after the process has ended and has
    /// been reaped, and never when this throws.
    func start(whenExited: @escaping @Sendable () -> Void) throws
}

extension Process: ChildProcess {
    /// Takes the termination handler; set nothing else on it afterwards.
    package func start(whenExited: @escaping @Sendable () -> Void) throws {
        terminationHandler = { _ in whenExited() }
        try run()
    }
}
