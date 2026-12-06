#if !APPSTORE
    import AppKit
    import Foundation

    /// The Settings window actions of `POST /action/openSettings` and
    /// `/action/closeSettings`, split from `DebugRPCServer.swift` to keep it
    /// under the `file_length` limit. Pure move.
    @MainActor
    extension DebugRPCServer {
        /// Open the Settings window. Mirrors the menu-bar path:
        /// the @main scene listens for `.showSettings` and calls `bringWindowToFront`.
        static func openSettings() {
            NSApplication.shared.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .showSettings, object: nil)
        }

        /// Fire-and-forget close. SwiftUI no-ops when the window isn't open.
        static func closeSettings() {
            NotificationCenter.default.post(name: .closeSettings, object: nil)
        }
    }
#endif
