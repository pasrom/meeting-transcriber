import Foundation

/// Requests to open or close an app window. The pipeline and the debug RPC
/// server post them; the @main scene listens and opens or closes the window.
package extension Notification.Name {
    static let showSpeakerNaming = Notification.Name("showSpeakerNaming")
    static let showSettings = Notification.Name("showSettings")
    static let closeSettings = Notification.Name("closeSettings")
}
