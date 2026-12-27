import Core
import Foundation
import Observation
import ProtocolGen

/// Whether the Claude CLI is there, for the welcome window: a look at the disk,
/// taken again whenever the user comes back to the app.
@Observable
@MainActor
final class NotesProviderCheck {
    private(set) var isClaudeInstalled = false

    @ObservationIgnored private let findClaude: @MainActor () -> Bool

    init(findClaude: @escaping @MainActor () -> Bool) {
        self.findClaude = findClaude
    }

    convenience init(settings: AppSettings) {
        #if APPSTORE
            self.init { false }
        #else
            self.init { ClaudeCLIProtocolGenerator.isInstalled(settings.claudeBin) }
        #endif
    }

    func refresh() {
        isClaudeInstalled = findClaude()
    }
}
