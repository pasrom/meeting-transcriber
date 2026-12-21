import AppKit
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

@MainActor
final class MenuBarIconAppearanceTests: XCTestCase {
    /// A non-template image is not tinted by AppKit, so its bars have to follow
    /// the appearance they are drawn in. One image object is drawn in all of
    /// them: the menu bar keeps it across a light/dark switch and only redraws it.
    func testColoredIconBarsFollowTheAppearanceTheyAreDrawnIn() throws {
        for icon in Self.coloredIcons {
            // `.vibrantDark` is what a status item on a dark menu bar draws in.
            for appearance in [NSAppearance.Name.aqua, .darkAqua, .vibrantDark, .aqua] {
                try assertBar(of: icon, matches: appearance)
            }
        }
    }

    /// `NSImage` may keep the pixels of one draw, `tiffRepresentation` makes it
    /// do so, and they must not come back in the other appearance.
    func testColoredIconBarsDoNotReusePixelsOfAnotherAppearance() throws {
        for (other, appearance) in [(NSAppearance.Name.darkAqua, NSAppearance.Name.aqua), (.aqua, .darkAqua)] {
            for icon in Self.coloredIcons {
                try XCTUnwrap(NSAppearance(named: other)).performAsCurrentDrawingAppearance {
                    XCTAssertNotNil(icon.image.tiffRepresentation)
                }
                try assertBar(of: icon, matches: appearance)
            }
        }
    }

    private struct Icon {
        let name: String
        let image: NSImage
        /// Bitmap row to look at in the middle bar, clear of the red marks.
        var row = 25
    }

    /// Every icon the app colours itself, made anew per access except for the
    /// error badge, which `MenuBarIcon` caches.
    private static var coloredIcons: [Icon] {
        [
            Icon(name: "error badge", image: MenuBarIcon.image(badge: .error)),
            Icon(name: "permission overlay", image: MenuBarIcon.image(badge: .inactive, permissionOverlay: true)),
            Icon(name: "record-only overlay", image: MenuBarIcon.image(badge: .inactive, recordOnlyOverlay: true)),
            Icon(name: "mic-silent overlay", image: MenuBarIcon.image(badge: .inactive, micSilentOverlay: true)),
            // Tints the lower half of the bars, so look in the upper one.
            Icon(name: "app-silent overlay", image: MenuBarIcon.image(badge: .inactive, appSilentOverlay: true), row: 10),
            // The strike crosses the middle bar in the centre of the icon.
            Icon(
                name: "mic-muted strike",
                image: MenuBarIcon.image(badge: .inactive, permissionOverlay: true, micMutedOverlay: true), row: 17,
            ),
        ]
    }

    private func assertBar(of icon: Icon, matches appearance: NSAppearance.Name, line: UInt = #line) throws {
        let expected = appearance == .aqua ? 0.0 : 1
        let pixel = try XCTUnwrap(icon.image.rendered(in: appearance).colorAt(x: 17, y: icon.row))
        let label = "\(icon.name) in \(appearance.rawValue)"
        XCTAssertEqual(pixel.alphaComponent, 1, accuracy: 0.01, label, line: line)
        XCTAssertEqual(pixel.redComponent, expected, accuracy: 0.01, label, line: line)
        XCTAssertEqual(pixel.greenComponent, expected, accuracy: 0.01, label, line: line)
    }
}
