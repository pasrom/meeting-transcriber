@testable import MeetingTranscriber
@testable import Pipeline
import SnapshotTesting
import XCTest

@MainActor
final class MenuBarIconSnapshotTests: XCTestCase {
    private var isCI: Bool {
        ProcessInfo.processInfo.environment["CI"] != nil
    }

    /// Byte-exact image comparison tests the rasteriser as much as the icon. An
    /// Xcode update re-renders every badge identically to the eye and fails all
    /// 29 references at once, which is exactly what happened between May and
    /// August and cost half an hour to prove harmless. A perceptual tolerance
    /// absorbs that.
    ///
    /// It is not blind: the smallest genuine difference in this suite is one
    /// animation frame against its neighbour, and those still fail against each
    /// other at these values. Anything a person would call a changed badge fails
    /// by a wide margin.
    private static let icon = Snapshotting<NSImage, NSImage>.image(
        precision: 0.99, perceptualPrecision: 0.98,
    )

    override func invokeTest() {
        withSnapshotTesting(record: .missing) {
            super.invokeTest()
        }
    }

    /// The icon as a menu bar of the given appearance draws it, at 2x. Handing
    /// the icon itself to the comparison would render it in the appearance and
    /// scale this process happens to have, and an earlier test that creates
    /// `NSApp` or a different display would change the result.
    private func drawn(
        _ badge: BadgeKind, frame: Int = 0, in appearance: NSAppearance.Name = .aqua,
    ) throws -> NSImage {
        let bitmap = try MenuBarIcon.image(badge: badge, animationFrame: frame).rendered(in: appearance)
        let image = NSImage(size: bitmap.size)
        image.addRepresentation(bitmap)
        return image
    }

    func testStaticBadgeSnapshots() throws {
        try XCTSkipIf(isCI, "Snapshot tests are machine-dependent")
        let staticBadges: [BadgeKind] = [.inactive, .userAction, .done, .error, .updateAvailable, .captioning]
        for badge in staticBadges {
            let image = try drawn(badge)
            assertSnapshot(of: image, as: Self.icon, named: "\(badge)")
        }
    }

    /// The only badge that is not a template image, so the only one whose bars
    /// the app has to colour itself.
    func testErrorBadgeOnADarkMenuBarSnapshot() throws {
        try XCTSkipIf(isCI, "Snapshot tests are machine-dependent")
        let image = try drawn(.error, in: .darkAqua)
        assertSnapshot(of: image, as: Self.icon, named: "error")
    }

    func testRecordingAnimationFrames() throws {
        try XCTSkipIf(isCI, "Snapshot tests are machine-dependent")
        for frame in 0 ..< MenuBarIcon.frameCount {
            let image = try drawn(.recording, frame: frame)
            assertSnapshot(of: image, as: Self.icon, named: "frame\(frame)")
        }
    }

    func testTranscribingAnimationFrames() throws {
        try XCTSkipIf(isCI, "Snapshot tests are machine-dependent")
        for frame in 0 ..< MenuBarIcon.frameCount {
            let image = try drawn(.transcribing, frame: frame)
            assertSnapshot(of: image, as: Self.icon, named: "frame\(frame)")
        }
    }

    func testDiarizingAnimationFrames() throws {
        try XCTSkipIf(isCI, "Snapshot tests are machine-dependent")
        for frame in 0 ..< MenuBarIcon.frameCount {
            let image = try drawn(.diarizing, frame: frame)
            assertSnapshot(of: image, as: Self.icon, named: "frame\(frame)")
        }
    }

    func testProcessingAnimationFrames() throws {
        try XCTSkipIf(isCI, "Snapshot tests are machine-dependent")
        for frame in 0 ..< MenuBarIcon.frameCount {
            let image = try drawn(.processing, frame: frame)
            assertSnapshot(of: image, as: Self.icon, named: "frame\(frame)")
        }
    }

    func testAllBadgesProduceNonEmptyImages() {
        for badge in BadgeKind.allCases {
            let frameCount = badge.isAnimated ? MenuBarIcon.frameCount : 1
            for frame in 0 ..< frameCount {
                let image = MenuBarIcon.image(badge: badge, animationFrame: frame)
                // Verify the image has actual pixel data (not a blank image)
                guard let tiff = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: tiff)
                else {
                    XCTFail("Could not get bitmap for \(badge) frame \(frame)")
                    continue
                }
                // At least some pixels should be non-transparent
                var hasContent = false
                for y in 0 ..< bitmap.pixelsHigh {
                    for x in 0 ..< bitmap.pixelsWide {
                        if let color = bitmap.colorAt(x: x, y: y),
                           color.alphaComponent > 0 {
                            hasContent = true
                            break
                        }
                    }
                    if hasContent { break }
                }
                XCTAssertTrue(hasContent, "\(badge) frame \(frame) should have visible content")
            }
        }
    }
}
