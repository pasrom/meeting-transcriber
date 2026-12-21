@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import SwiftUI
import XCTest

/// The invariant the preset design exists for: the font and the panel can
/// never be observed at different presets. `resizedFrame` is pure and pinned
/// elsewhere; these pin the other half, that the controller actually pushes
/// the preset into the state the overlay reads its font from. Neither needs
/// a panel: `apply` returns before touching one while none exists.
@MainActor
final class LiveCaptionsWindowControllerSizeTests: XCTestCase {
    /// A throwaway suite per test, so the saved-origin assertions never read
    /// or write the real panel position.
    private func makeDefaults() throws -> UserDefaults {
        let name = "captions-window-\(getpid())-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(DefaultsSuite.open(name))
        addTeardownBlock { DefaultsSuite.remove(name) }
        return defaults
    }

    func testInitPushesSizeIntoState() throws {
        let state = LiveCaptionsState()
        _ = try LiveCaptionsWindowController(state: state, size: .large, defaults: makeDefaults())
        XCTAssertEqual(state.size, .large)
    }

    func testApplyPushesSizeIntoState() throws {
        let state = LiveCaptionsState()
        let controller = try LiveCaptionsWindowController(state: state, size: .large, defaults: makeDefaults())
        controller.apply(size: .small)
        XCTAssertEqual(state.size, .small)
    }

    /// The controller exists from launch while the panel is only made at the
    /// first recording, so a preset change made in Settings beforehand takes
    /// the no-panel path. The saved origin is a bottom-left corner for the
    /// old width; left as it is, the next `show()` would put the bar's centre
    /// half the width delta off. Re-centring the saved origin keeps the bar
    /// where the user parked it.
    func testApplyWithoutAPanelRecentresTheSavedOrigin() throws {
        let defaults = try makeDefaults()
        defaults.set(["x": 396.0, "y": 115.0], forKey: LiveCaptionsWindowController.originDefaultsKey)
        let controller = LiveCaptionsWindowController(state: LiveCaptionsState(), size: .medium, defaults: defaults)

        controller.apply(size: .small)

        let saved = defaults.dictionary(forKey: LiveCaptionsWindowController.originDefaultsKey)
        // medium 720 → small 520: the left edge moves right by 100 to keep the centre at 756.
        XCTAssertEqual(saved?["x"] as? Double, 496)
        XCTAssertEqual(saved?["y"] as? Double, 115)
    }

    func testApplyWithoutAPanelAndNoSavedOriginSavesNothing() throws {
        let defaults = try makeDefaults()
        let controller = LiveCaptionsWindowController(state: LiveCaptionsState(), size: .medium, defaults: defaults)
        controller.apply(size: .large)
        XCTAssertNil(defaults.dictionary(forKey: LiveCaptionsWindowController.originDefaultsKey))
    }

    /// The panel keeps its preset size however much text the overlay holds.
    /// The text rows are `fixedSize` vertically, so with the hosting view's
    /// default sizing options their height became the window's minimum and
    /// the bar grew to thousands of points, off the top of the screen.
    func testCaptionTextDoesNotResizeThePanel() throws {
        guard let screen = (NSScreen.main ?? NSScreen.screens.first).map(CaptionScreen.init) else {
            throw XCTSkip("no screen to show the panel on")
        }
        let state = LiveCaptionsState()
        let controller = try LiveCaptionsWindowController(
            state: state, size: .medium, defaults: makeDefaults(),
            screens: { [screen] }, mainScreen: { screen },
        )
        let before = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        controller.show()
        addTeardownBlock { @MainActor in controller.hide() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { window in
            !before.contains(ObjectIdentifier(window)) && window.identifier == LiveCaptionsWindowController.panelIdentifier
        })

        let long = String(repeating: "a caption line that wraps across the bar several times over ", count: 6)
        for index in 0 ..< LiveCaptionsState.maxFinalsKept {
            state.applyFinalized("final \(index): " + long, channel: .app)
        }
        state.applyPartial(long, channel: .mic)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))

        XCTAssertEqual(panel.frame.size, LiveCaptionsSize.medium.panelSize)
    }

    /// Content taller than the bar clips the oldest lines at the top; the
    /// newest line, the one being read, stays inside. A conversation gets
    /// there: four speaker turns, three of them wrapping onto a second line.
    func testOverflowKeepsTheNewestLineInsideTheBar() throws {
        let state = LiveCaptionsState()
        state.applyFinalized(
            "We moved the release to Thursday because the signing certificate expires on Friday morning.",
            channel: .app, speaker: "Speaker A",
        )
        state.applyFinalized(
            "That leaves Wednesday for the last round of manual checks on the caption bar and the importer.",
            channel: .mic,
        )
        state.applyFinalized("Right.", channel: .app)
        state.applyPartial(
            "Then the beta goes out on Wednesday night and the stable build follows a day later, once the crash reports look quiet",
            channel: .app,
        )
        state.applyPartial("and I will write the notes for it tonight", channel: .mic)

        let reported = ContentFrameBox()
        let size = LiveCaptionsSize.medium.panelSize
        let host = NSHostingView(
            rootView: LiveCaptionsOverlay(state: state)
                .onPreferenceChange(LiveCaptionsContentFrameKey.self) { frame in
                    MainActor.assumeIsolated { reported.frame = frame }
                },
        )
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false,
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))

        let frame = try XCTUnwrap(reported.frame)
        XCTAssertGreaterThan(frame.height, size.height, "the text must overflow the bar for this test to mean anything")
        XCTAssertLessThanOrEqual(frame.maxY, size.height + 0.5, "content \(frame) ends below the \(size.height) pt bar")
    }
}

@MainActor
private final class ContentFrameBox {
    var frame: CGRect?
}
