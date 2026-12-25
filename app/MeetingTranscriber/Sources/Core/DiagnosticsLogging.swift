import Foundation
import os.log

/// Where a component writes the diagnostics lines a field report is triaged
/// from. A seam rather than a bare `Logger` so a test can assert that a line
/// was written at the point it claims to be, not only what it would say: those
/// lines are the whole point of the code that writes them, and deleting a call
/// would otherwise leave every test green.
///
/// Lines arrive fully built and contain nothing private by construction (the
/// builders only put in channel names, fault kinds, ages, levels, ids and
/// system enum values), so the production sink writes them `.public`.
package protocol DiagnosticsLogging: Sendable {
    func notice(_ line: String)
    func warning(_ line: String)
}

/// The production sink: the unified log and the in-process diagnostic store.
///
/// `.notice` rather than `.info` for the lines this carries: by default the
/// unified log persists `.notice` to disk and keeps `.info` only in memory, so
/// a `.notice` line can still be read with `log show` or a sysdiagnose after
/// the fact, for a user who can open the unified log. The app's own export
/// reads the persistent file `AppLogger` writes, which does not need that
/// access.
package struct OSLogDiagnostics: DiagnosticsLogging {
    private let logger: Logger

    package init(category: String) {
        logger = Logger(subsystem: AppPaths.logSubsystem, category: category)
    }

    package func notice(_ line: String) {
        logger.notice("\(line, privacy: .public)")
    }

    package func warning(_ line: String) {
        logger.warning("\(line, privacy: .public)")
    }
}
