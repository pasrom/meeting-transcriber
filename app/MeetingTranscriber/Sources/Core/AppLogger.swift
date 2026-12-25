import Foundation
import os.log

/// App logger that writes to the unified log and to `DiagnosticLogStore`.
///
/// Interpolations keep os_log privacy. A value that is not visible under that
/// rule is written as `<private>` both to the unified log and to the store.
/// The unified log receives that already-redacted line, so a value os_log
/// would have hidden is not published in cleartext. Standard users cannot
/// read the unified log back, so the store is the source for Export
/// Diagnostics and `GET /log`.
package struct AppLogger: Sendable {
    private let logger: os.Logger
    package let subsystem: String
    package let category: String
    private let store: DiagnosticLogStore

    package init(
        subsystem: String,
        category: String,
        store: DiagnosticLogStore = .shared,
    ) {
        logger = os.Logger(subsystem: subsystem, category: category)
        self.subsystem = subsystem
        self.category = category
        self.store = store
    }

    package func debug(_ message: DiagnosticLogMessage) {
        emit("debug", message)
        logger.debug("\(message.text, privacy: .public)")
    }

    package func info(_ message: DiagnosticLogMessage) {
        emit("info", message)
        logger.info("\(message.text, privacy: .public)")
    }

    package func notice(_ message: DiagnosticLogMessage) {
        emit("notice", message)
        logger.notice("\(message.text, privacy: .public)")
    }

    package func warning(_ message: DiagnosticLogMessage) {
        emit("warning", message)
        logger.warning("\(message.text, privacy: .public)")
    }

    package func error(_ message: DiagnosticLogMessage) {
        emit("error", message)
        logger.error("\(message.text, privacy: .public)")
    }

    private func emit(_ level: String, _ message: DiagnosticLogMessage) {
        store.record(level: level, subsystem: subsystem, category: category, message: message.text)
    }
}
