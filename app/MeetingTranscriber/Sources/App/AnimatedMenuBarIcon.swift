import Pipeline
import SwiftUI

/// Renders the menu-bar icon and reads the animation frame in its own
/// view body. Keeping the read scoped here means the
/// surrounding `MeetingTranscriberApp` scene body never re-evaluates on
/// each tick — only this view does. Without this isolation, animating
/// badges (recording, transcribing, …) would cascade re-renders through
/// every open Window.
struct AnimatedMenuBarIcon: View {
    let badge: BadgeKind
    let permissionOverlay: Bool
    let recordOnlyOverlay: Bool
    let micSilentOverlay: Bool
    let appSilentOverlay: Bool
    let micMutedOverlay: Bool
    /// Owned by the app, so a rebuilt label goes on from the same frame.
    let animator: MenuBarIconAnimator

    var body: some View {
        Image(nsImage: MenuBarIcon.image(
            badge: badge,
            animationFrame: animator.frame,
            permissionOverlay: permissionOverlay,
            recordOnlyOverlay: recordOnlyOverlay,
            micSilentOverlay: micSilentOverlay,
            appSilentOverlay: appSilentOverlay,
            micMutedOverlay: micMutedOverlay,
        ))
        .task(id: badge) { await animator.run(badge: badge) }
    }
}
