import AppKit
import Core
import os
import SwiftUI

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "LiveCaptionsWindowController")

/// Borderless, click-through, status-bar-level NSPanel that hosts the live
/// caption-bar overlay. By default sits above regular app windows and
/// ignores mouse events so the user can still click through to whatever is
/// below (Teams / Zoom / browser).
///
/// To reposition: hold ⌥ (Option) and drag — the modifier monitor below
/// flips `ignoresMouseEvents` off, then back when the key is released.
/// The local mouse monitor moves the panel by the screen-coordinate mouse
/// delta with `setFrameOrigin`; AppKit background dragging stays disabled.
/// Only the user's drag is saved
/// (`originDefaultsKey`, see `CaptionDragSession`), and every `show()` puts
/// the bar back there, moving it only when it could not be reached (see
/// `CaptionBarPlacement`).
///
/// Uses a fixed-size panel (no `sizingOptions = .preferredContentSize`)
/// because auto-sizing produced an infinite layout-feedback loop with the
/// caption-bar content — the SwiftUI hierarchy's ideal size republished on
/// every layout pass, the panel's frame was set again, which fired another
/// layout, recursing until the stack overflowed. The hosting view gets no
/// `sizingOptions` either: its default min-size constraint made the
/// `fixedSize` caption text the window's minimum height, so the bar grew to
/// thousands of points, off the top of the screen. The fixed-size
/// trade-off: captions taller than the preset's panel height clip, the
/// oldest lines at the top, while the newest stays visible (the overlay
/// anchors its content to the bottom). The dimensions come from
/// `LiveCaptionsSize` (Settings → Captions → Caption size), which pairs
/// each panel size with the font it was measured for; `apply(size:)` swaps
/// both together.
@MainActor
final class LiveCaptionsWindowController {
    private var panel: NSPanel?
    private let state: LiveCaptionsState
    private var size: LiveCaptionsSize

    private var globalModifierMonitor: Any?
    private var localModifierMonitor: Any?
    private var mouseMonitor: Any?
    private var dragSession = CaptionDragSession()
    private var dragTranslation: CaptionDragTranslation?
    /// Where the last drag left the panel, for `dropRelocationWindow` after
    /// mouse-up; a move by the system in that time is undone.
    private var droppedOrigin: CGPoint?
    private var dropGeneration = 0
    /// Set while the controller restores or resizes the panel, so the move observer
    /// never saves that, whatever AppKit posts for it.
    private var isPlacing = false
    private var moveObserver: (any NSObjectProtocol)?

    /// Where the panel origin is persisted. Production passes nothing and
    /// gets `.standard`; tests inject their own so they never touch the real
    /// saved position.
    private let defaults: UserDefaults

    /// The saved origin, or nil when none was ever saved. Read from `defaults`
    /// once, at init, and owned here from then on: this controller is the only
    /// writer of the key, and a `UserDefaults` read right after a second write
    /// can still return the previous value (seen on a CI machine), which would
    /// open the bar where the system had put it instead of where it was
    /// dropped. No screen check: `apply` re-centres it whether or not that
    /// screen is attached right now.
    private var savedOrigin: CGPoint?

    private static let bottomMargin: CGFloat = 60

    /// macOS relocates a panel dropped with the pointer on a screen edge,
    /// 2 to 190 ms after mouse-up (measured on 27.2; not reproduced on 27.3).
    static let dropRelocationWindow: TimeInterval = 0.5

    /// UserDefaults key for the bottom-left origin of the panel. Stored as
    /// `{"x": Double, "y": Double}`; absence means "first run, use default
    /// bottom-centre of main screen".
    static let originDefaultsKey = "liveCaptionsPanelOrigin"

    /// The caption panel's window identifier.
    static let panelIdentifier = NSUserInterfaceItemIdentifier("live-captions")

    /// Injected events do not change the physical mouse state.
    private let buttonPressed: () -> Bool
    private let mouseLocation: () -> CGPoint

    /// The attached screens and the main one, read on every placement.
    /// Production passes nothing and gets the real displays; tests pin a
    /// geometry so their expected origins do not depend on the host's
    /// display arrangement. Not private, so a test can check the defaults.
    let screens: () -> [CaptionScreen]
    let mainScreen: () -> CaptionScreen?

    init(
        state: LiveCaptionsState,
        size: LiveCaptionsSize = .medium,
        defaults: UserDefaults = .standard,
        buttonPressed: @escaping () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 },
        mouseLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation },
        screens: @escaping () -> [CaptionScreen] = { NSScreen.screens.map(CaptionScreen.init) },
        mainScreen: @escaping () -> CaptionScreen? = { NSScreen.main.map(CaptionScreen.init) },
    ) {
        self.state = state
        self.size = size
        self.defaults = defaults
        savedOrigin = Self.storedOrigin(in: defaults)
        self.buttonPressed = buttonPressed
        self.mouseLocation = mouseLocation
        self.screens = screens
        self.mainScreen = mainScreen
        state.setSize(size)
    }

    /// Removes the key monitors and the move observer, which would otherwise
    /// outlive a released controller (the app keeps one for its whole life,
    /// tests make many).
    isolated deinit {
        for monitor in [globalModifierMonitor, localModifierMonitor, mouseMonitor].compactMap(\.self) {
            NSEvent.removeMonitor(monitor)
        }
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
    }

    /// Show the caption bar (creating the panel lazily on first call).
    func show() {
        let panel = ensurePanel()
        dragSession.reset()
        dragTranslation = nil
        droppedOrigin = nil
        // Hidden while Option was held, it may have missed the release.
        panel.ignoresMouseEvents = true
        positionAtSavedOrDefault(panel)
        panel.orderFrontRegardless()
    }

    /// Switch presets. The overlay's font and the panel's frame change in one
    /// step so neither can be observed at the other's old size, and the bar
    /// keeps its bottom edge and horizontal centre (see `resizedFrame`).
    ///
    /// A saved origin is a bottom-left corner for the old width, so it is
    /// re-centred for the new one, with or without a panel, and saved
    /// unclamped; the next `show()` pulls a bar that grew past an edge back.
    /// It is carried through from the saved origin rather than read from the
    /// panel, which may stand where a restore or the system moved it. With
    /// nothing saved, nothing is saved: the default position follows the
    /// size.
    ///
    /// A live panel grows where it stands, wherever that is, and is then
    /// placed by `CaptionBarPlacement.restoredOrigin` like a `show()`, so a
    /// bar parked over the Dock stays there. AppKit does not constrain a
    /// borderless non-activating panel (measured: `constrainFrameRect`
    /// returns the target unchanged), so without that a bar flush against an
    /// edge would grow past it. A `setFrame` that changes the size posts no
    /// `didMoveNotification` (measured: 0 of 36 runs), so this placement is
    /// never saved. So a bar grown at an edge and shrunk again stands where
    /// the grown one was pulled to (200 pt in for small to large and back)
    /// until the next `show()` puts it back on the saved spot.
    func apply(size: LiveCaptionsSize) {
        guard size != self.size else { return }
        let previous = self.size
        self.size = size
        dragSession.reset()
        dragTranslation = nil
        droppedOrigin = nil
        state.setSize(size)
        if let saved = savedOrigin {
            persistOrigin(Self.resizedFrame(NSRect(origin: saved, size: previous.panelSize), to: size).origin)
        }
        if let panel {
            let resized = Self.resizedFrame(panel.frame, to: size).origin
            let origin = CaptionBarPlacement.restoredOrigin(resized, size: size, screens: screens())
                ?? defaultBottomCentreOrigin()
            place(panel, at: origin)
        }
    }

    /// The frame a panel at `frame` takes when switched to `size`: same
    /// bottom edge, same horizontal centre. Anchoring the bottom-left corner
    /// instead would walk the bar sideways on every preset change, since the
    /// user parks it by eye at the bottom-centre of a call window. Not
    /// clamped to any screen.
    static func resizedFrame(_ frame: NSRect, to size: LiveCaptionsSize) -> NSRect {
        NSRect(
            x: frame.midX - size.panelSize.width / 2,
            y: frame.minY,
            width: size.panelSize.width,
            height: size.panelSize.height,
        )
    }

    /// Hide the caption bar without destroying the panel — re-showing is
    /// cheap and the underlying SwiftUI host stays bound to the same state.
    func hide() {
        dragSession.reset()
        dragTranslation = nil
        droppedOrigin = nil
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let host = NSHostingView(rootView: LiveCaptionsOverlay(state: state))
        host.autoresizingMask = [.width, .height]
        host.sizingOptions = []

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
        )
        panel.contentView = host
        // Stable identifier so the panel is addressable by window-id lookups
        // (mirrors the SwiftUI `Window(id:)` scenes). Not yet exposed to the
        // debug `/ui/tree` allowlist — it can surface meeting content.
        panel.identifier = Self.panelIdentifier
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        self.panel = panel
        installModifierMonitor(for: panel)
        installMouseMonitor(for: panel)
        installMoveObserver(for: panel)
        return panel
    }

    /// Position the panel where it was saved (see
    /// `CaptionBarPlacement.restoredOrigin`), or bottom-centre of the main
    /// screen if nothing was saved or no attached screen overlaps the saved
    /// bar (the monitor it lived on is gone). Runs on every `show()`, since
    /// the panel is reused across recordings. The move this `setFrame` posts
    /// is not saved (see `place`).
    private func positionAtSavedOrDefault(_ panel: NSPanel) {
        let saved = savedOrigin.flatMap { stored in
            CaptionBarPlacement.restoredOrigin(stored, size: size, screens: screens())
        }
        place(panel, at: saved ?? defaultBottomCentreOrigin())
    }

    /// The controller's own `setFrame`, which the move observer never saves.
    private func place(_ panel: NSPanel, at origin: CGPoint) {
        isPlacing = true
        defer { isPlacing = false }
        panel.setFrame(NSRect(origin: origin, size: size.panelSize), display: true)
    }

    private func defaultBottomCentreOrigin() -> CGPoint {
        guard let visible = mainScreen()?.visibleFrame else { return .zero }
        return CGPoint(
            x: visible.midX - size.panelSize.width / 2,
            y: visible.minY + Self.bottomMargin,
        )
    }

    private static func storedOrigin(in defaults: UserDefaults) -> CGPoint? {
        guard let dict = defaults.dictionary(forKey: originDefaultsKey),
              let x = dict["x"] as? Double, let y = dict["y"] as? Double
        else { return nil }
        return CGPoint(x: x, y: y)
    }

    private func persistOrigin(_ origin: CGPoint) {
        savedOrigin = origin
        defaults.set(
            ["x": origin.x, "y": origin.y],
            forKey: Self.originDefaultsKey,
        )
    }

    /// Watch ⌥ (Option). While held, flip the panel into drag-friendly mode;
    /// release returns it to click-through. Option decides only that; which
    /// moves are saved is `CaptionDragSession`'s decision. Uses both local + global
    /// monitors so the key works whether or not our app is frontmost. The
    /// NSEvent callbacks are not @MainActor-isolated, so each hop onto the
    /// main actor before touching the panel.
    private func installModifierMonitor(for panel: NSPanel) {
        guard globalModifierMonitor == nil else { return }
        globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .flagsChanged,
        ) { [weak self, weak panel] event in
            let flags = event.modifierFlags
            Task { @MainActor in
                guard let self, let panel else { return }
                self.applyModifierState(to: panel, flags: flags)
            }
        }
        // Local monitor mirrors the same logic for when our app is frontmost.
        localModifierMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .flagsChanged,
        ) { [weak self, weak panel] event in
            let flags = event.modifierFlags
            Task { @MainActor in
                guard let self, let panel else { return }
                self.applyModifierState(to: panel, flags: flags)
            }
            return event
        }
    }

    private func applyModifierState(to panel: NSPanel, flags: NSEvent.ModifierFlags) {
        let dragMode = flags.contains(.option)
        panel.ignoresMouseEvents = !dragMode
    }

    /// Feeds the left button's down and up to `dragSession`, and moves the
    /// panel explicitly for a drag begun on it in Option mode. Screen-space
    /// deltas keep the grab point fixed as the panel moves beneath the mouse.
    /// An up ends movement even when delivered to another window.
    private func installMouseMonitor(for panel: NSPanel) {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp],
        ) { [weak self, weak panel] event in
            MainActor.assumeIsolated {
                guard let self, let panel else { return }
                if event.type == .leftMouseDown {
                    self.dragTranslation = nil
                    self.droppedOrigin = nil
                    guard event.window === panel else {
                        self.dragSession.reset()
                        return
                    }
                    self.dragSession.mouseDown()
                    if !panel.ignoresMouseEvents {
                        self.dragTranslation = CaptionDragTranslation(
                            startMouseLocation: self.mouseLocation(),
                            startOrigin: panel.frame.origin,
                        )
                        logger.notice("Live caption panel drag started")
                    }
                } else if event.type == .leftMouseDragged {
                    self.followDrag(panel)
                } else {
                    self.endDrag(panel)
                }
            }
            return event
        }
    }

    /// Saves the panel's origin when `dragSession` says the move is the
    /// user's drag; not the `setFrame` of a `show()` or a preset change, and
    /// not the system relocating the panel when a display goes away.
    ///
    /// AppKit posts the notification on the main thread from inside the call
    /// that moved the panel, and a `.main` queue observer runs synchronously
    /// there (measured), so each move is judged at the time it was made.
    private func installMoveObserver(for panel: NSPanel) {
        guard moveObserver == nil else { return }
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main,
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel, !self.isPlacing else { return }
                if self.dragSession.shouldSaveMove(buttonPressed: self.buttonPressed()) {
                    self.persistOrigin(panel.frame.origin)
                } else if let dropped = self.droppedOrigin {
                    self.undoRelocation(of: panel, to: dropped)
                }
            }
        }
    }

    private func followDrag(_ panel: NSPanel) {
        // A dragged event queued behind a main-thread stall arrives after mouse-up.
        guard let drag = dragTranslation, buttonPressed() else { return }
        let origin = drag.origin(at: mouseLocation())
        let screens = screens()
        let proposed = CGRect(origin: origin, size: panel.frame.size)
        guard let screen = CaptionBarPlacement.screenOwning(proposed, among: screens)
            ?? CaptionBarPlacement.screenOwning(panel.frame, among: screens) else { return }
        panel.setFrameOrigin(CaptionBarPlacement.clampedOrigin(origin, size: panel.frame.size, visibleFrame: screen.visibleFrame))
        dragTranslation?.lastOrigin = panel.frame.origin
    }

    /// Saves and holds where the drag left the panel and, when the system
    /// already moved it before this mouse-up was handled, puts it back at once.
    /// Saved wherever the panel stands now: a system move handled while the
    /// button still read down was saved as the drag's, and may be reverted by
    /// now. The drop itself, not the restored origin, so a screen that is
    /// smaller or gone for a moment does not overwrite the user's choice;
    /// until it is back, `show()` clamps the drop or uses the default position.
    private func endDrag(_ panel: NSPanel) {
        dragSession.mouseUp()
        if let dropped = dragTranslation?.lastOrigin {
            persistOrigin(dropped)
            holdDroppedOrigin(dropped)
            if panel.frame.origin != dropped { undoRelocation(of: panel, to: dropped) }
        }
        dragTranslation = nil
    }

    /// Puts a panel the system moved after a drop back where the drag left
    /// it, through `restoredOrigin` so a screen that has gone is not reused.
    /// Saves nothing: `endDrag` saved the drop.
    private func undoRelocation(of panel: NSPanel, to dropped: CGPoint) {
        guard let origin = CaptionBarPlacement.restoredOrigin(dropped, size: size, screens: screens()),
              origin != panel.frame.origin else { return }
        place(panel, at: origin)
    }

    private func holdDroppedOrigin(_ origin: CGPoint) {
        droppedOrigin = origin
        dropGeneration += 1
        let generation = dropGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dropRelocationWindow) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.dropGeneration == generation else { return }
                self.droppedOrigin = nil
            }
        }
    }
}

extension CaptionScreen {
    /// A real display as the caption bar's placement sees it.
    init(_ screen: NSScreen) {
        self.init(frame: screen.frame, visibleFrame: screen.visibleFrame)
    }
}
