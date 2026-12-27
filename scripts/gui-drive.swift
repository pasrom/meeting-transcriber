#!/usr/bin/env swift
// Drives the running dev app's whole UI from OUTSIDE the process through the
// Accessibility API: any window (Settings, naming, Record App), the menu bar
// extra's menu, SwiftUI alerts, confirmation dialogs and sheets, and the
// NSOpenPanel the app runs. It generalises scripts/drive-naming-field.swift,
// which drives only the naming dialog.
//
// Why out of process. The in-process /ui/* RPC drivers are deliberately
// limited to the Settings window and a reviewed per-control allowlist, and
// they must never press anything that opens a menu, sheet, alert or panel: the
// press runs synchronously on the app's main actor, so a nested modal run loop
// would never return and would wedge the server. A separate process has no such
// problem: when an AXPress here starts a modal session in the app, only this
// process's AX call waits (bounded by the messaging timeout below), and the
// next call reaches the modal's own controls.
//
// Grant. Needs only Accessibility ("Device Control and Data Access" on macOS
// 27) for the responsible process, the same single grant the --naming-switch
// lane already relies on. No Automation (System Events) grant, no Screen
// Recording. Exit code 3 says the grant is missing.
//
// Usage: gui-drive.swift <command> [options]
//   trusted                         exit 0 if Accessibility is usable, 3 if not
//   windows                         list the app's windows and sheets
//   tree   [--window W] [--depth N] role/subrole/id/label/value per element
//                                   (--window menubar: the open menu bar extra menu)
//   press  (--id X [--role R] | --title T [--role R] | --after L --role R) [--window W]
//                                   AXPress the first match
//   close  --window W               press the red close button of window W, which has
//                                   no identifier or title of its own
//   select-row (--id X | --title T) [--window W]
//                                   select the outline/list row that holds an element
//                                   with identifier X, or whose text is T
//                                   (Settings sidebar tabs: settings-tab-general, ...;
//                                   no mouse, no focus)
//   value  (--id X [--role R] | --title T [--role R]) [--window W]
//                                   print the element's AXValue and enabled state
//   set-value (--id X | ...) --value V
//                                   write AXValue
//   menubar                         open the menu bar extra's menu
//   menu                            list the items of the open menu bar extra menu
//   pick   --title T                press an item of the open menu bar extra menu
//                                   (title or identifier; "Parent>Child" for submenus)
//   cancel-menu                     close the open menu bar extra menu
//   wait-menu [--gone]              until a menu of the app is on screen, or none is
//   status-frame                    print frame=x,y,width,height of the status item,
//                                   as `screencapture -R` takes it
//   key    --key K [--mods cmd,shift,option,ctrl] [--front] [--global]
//                                   post a real key event to the app's pid
//                                   (--global: through the HID tap, see deliver)
//   front                           bring the app to the front, without a key or a click
//   click  (--id X [--role R] | --title T [--role R]) [--window W] [--front]
//                                   one real left click at the middle of the element,
//                                   through the HID tap. It moves the pointer and hits
//                                   whatever is there, so it is refused when another
//                                   app covers the point. `press` is the choice for
//                                   anything that only has to happen; this is for what
//                                   the app does on a mouse event
//   wait-window W [--gone]          until a window matching W (as for --window
//                                   below) exists, or until none does
//   wait-element (--id X [--role R] | --title T [--role R]) [--window W] [--gone]
//                                   until the element exists, or is gone
//   wait-visible (--id X [--role R] | --title T [--role R]) [--window W]
//                                   until the whole element is in sight: inside its
//                                   window and not scrolled out of it. A cover by
//                                   another window is not noticed
//   window-room --window W          print height= of the window and room=, the height
//                                   its screen has between the menu bar and the Dock
//   wait-value (--id X [--role R] | --title T [--role R]) [--window W]
//              (--value V | --enabled true|false) [--not]
//                                   until the element's AXValue (or its enabled
//                                   state) equals V, or with --not differs from V
//     Every wait takes --timeout S (default 10), polls every 0.1 s, exits 6 on
//     timeout and names what it waited for and what it saw last. Waits poll rather than use an AXObserver: an observer needs a
//     run loop and an element that already exists, and most waits are for an
//     element that does not exist yet.
//   dialogs                         list open sheets/dialogs with their texts and buttons
//   answer --button T [--window W]  press button T in an open sheet or dialog
//   type   (--id X | ...) --text T [--clear]
//                                   focus the field, post one key event per character,
//                                   each once the field shows the one before;
//                                   --clear selects the field's text first, so the
//                                   typing replaces it
//
// Locator --after L --role R: the first element of role R that follows, in
// document order, a static text reading L. For a control SwiftUI exposes
// without a title or identifier of its own: a Form row's Toggle or Picker is
// an unlabelled AXCheckBox or AXPopUpButton right after its label's static
// text. The controls of every setting have an identifier (A11yID.swift), so
// there use --id, with --role where a label may report the same one.
//
// --role R alone: the first element of that role, for another app's window whose
// one element of it has no identifier we can rely on (TextEdit's text area).
//
// Window selector W: AXIdentifier (`settings`, `speaker-naming`, `record-app`)
// or window title; omitted means every window. Sheets are searched as part of
// their parent window.
//
// Common options: --bundle-id ID (default app.meetingtranscriber.dev),
// --pid PID (wins over the bundle id).
//
// Output is key=value lines. Exit codes: 0 ok, 2 usage, 3 not trusted, 4 app
// not running, 5 element not found, 6 timeout waiting, 8 an AX call failed.

import AppKit
import ApplicationServices
import Foundation

// MARK: - Arguments

func argument(_ name: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: name),
          index + 1 < CommandLine.arguments.count
    else { return nil }
    return CommandLine.arguments[index + 1]
}

func flag(_ name: String) -> Bool {
    CommandLine.arguments.contains(name)
}

func usage() -> Never {
    FileHandle.standardError.write(Data("usage: gui-drive.swift <command> [options]; see the header\n".utf8))
    exit(2)
}

func fail(_ code: Int32, _ message: String) -> Never {
    FileHandle.standardError.write(Data("ERROR: \(message)\n".utf8))
    print("error=\(message)")
    exit(code)
}

guard CommandLine.arguments.count >= 2 else { usage() }
let command = CommandLine.arguments[1]

// MARK: - AX helpers

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String? {
    attribute(element, name) as? String
}

/// AXValue as text: strings as they are, numbers (checkbox 0/1, steppers)
/// by their description.
func valueText(_ element: AXUIElement) -> String? {
    guard let raw = attribute(element, kAXValueAttribute) else { return nil }
    if let text = raw as? String { return text }
    if let number = raw as? Int { return String(number) }
    if let number = raw as? Double { return String(number) }
    return nil
}

func asElement(_ ref: CFTypeRef) -> AXUIElement? {
    guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    // swiftlint:disable:next force_cast
    return (ref as! AXUIElement)
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func role(_ e: AXUIElement) -> String {
    string(e, kAXRoleAttribute) ?? ""
}

/// The visible text of an element: its title, else its description, else its
/// value for static text.
func label(_ e: AXUIElement) -> String {
    if let t = string(e, kAXTitleAttribute), !t.isEmpty { return t }
    if let d = string(e, kAXDescriptionAttribute), !d.isEmpty { return d }
    if role(e) == kAXStaticTextRole as String, let v = valueText(e) { return v }
    return ""
}

func walk(_ root: AXUIElement, maxDepth: Int = 40, _ visit: (AXUIElement, Int) -> Bool) {
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let (e, depth) = stack.popLast(), visited < 20000 {
        visited += 1
        guard visit(e, depth) else { return }
        if depth < maxDepth {
            for child in children(e).reversed() {
                stack.append((child, depth + 1))
            }
        }
    }
}

/// Breadth-first: a dialog's own buttons sit a few levels down, while a file
/// panel's browser lists thousands of rows deeper; depth-first would spend the
/// visit budget on the rows and never reach Cancel.
func bfs(_ root: AXUIElement, maxDepth: Int = 40, _ visit: (AXUIElement, Int) -> Bool) {
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var head = 0
    while head < queue.count, head < 20000 {
        let (e, depth) = queue[head]
        head += 1
        guard visit(e, depth) else { return }
        if depth < maxDepth {
            queue.append(contentsOf: children(e).map { ($0, depth + 1) })
        }
    }
}

func frame(_ e: AXUIElement) -> CGRect {
    var origin = CGPoint.zero
    var size = CGSize.zero
    if let p = attribute(e, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID() {
        // swiftlint:disable:next force_cast
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
    }
    if let s = attribute(e, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() {
        // swiftlint:disable:next force_cast
        AXValueGetValue(s as! AXValue, .cgSize, &size)
    }
    return CGRect(origin: origin, size: size)
}

// MARK: - Commands that need no app

if command == "trusted" {
    let trusted = AXIsProcessTrusted()
    print("trusted=\(trusted)")
    exit(trusted ? 0 : 3)
}

guard AXIsProcessTrusted() else {
    fail(3, "this process is not trusted for Accessibility (grant the responsible app under Privacy & Security)")
}

let bundleID = argument("--bundle-id") ?? "app.meetingtranscriber.dev"
let pid: pid_t
if let p = argument("--pid"), let n = Int32(p) {
    pid = n
} else if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
    pid = running.processIdentifier
} else {
    fail(4, "no running application with bundle id \(bundleID)")
}

let app = AXUIElementCreateApplication(pid)
// Bound every AX round trip, so a wedged app cannot hang this process for the
// system default per call.
AXUIElementSetMessagingTimeout(app, 3.0)
print("pid=\(pid)")

func appWindows() -> [AXUIElement] {
    (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
}

func windowMatches(_ window: AXUIElement, _ selector: String?) -> Bool {
    guard let selector else { return true }
    return string(window, kAXIdentifierAttribute) == selector || string(window, kAXTitleAttribute) == selector
}

func selectedWindows() -> [AXUIElement] {
    appWindows().filter { windowMatches($0, argument("--window")) }
}

/// First element of role `wantedRole` after the static text `text`, in
/// document order (depth first, children in order), under `root`.
func elementAfter(text: String, role wantedRole: String, in root: AXUIElement) -> AXUIElement? {
    var seen = false
    var found: AXUIElement?
    walk(root) { e, _ in
        let r = role(e)
        if !seen {
            if r == kAXStaticTextRole as String, label(e) == text { seen = true }
            return true
        }
        if r == wantedRole {
            found = e
            return false
        }
        return true
    }
    return found
}

/// First element under `roots` matching --id or --title, or following --after,
/// and of role --role when that is given; --role alone takes the first of
/// that role.
func findTarget(in roots: [AXUIElement]) -> AXUIElement? {
    let id = argument("--id")
    let title = argument("--title")
    let wantedRole = argument("--role")
    if let after = argument("--after") {
        guard let wantedRole else { usage() }
        return roots.lazy.compactMap { elementAfter(text: after, role: wantedRole, in: $0) }.first
    }
    guard id != nil || title != nil || wantedRole != nil else { usage() }
    for root in roots {
        var found: AXUIElement?
        bfs(root) { e, _ in
            let named = (id == nil && title == nil)
                || id.map { string(e, kAXIdentifierAttribute) == $0 } ?? false
                || title.map { label(e) == $0 } ?? false
            guard named, wantedRole == nil || role(e) == wantedRole else { return true }
            found = e
            return false
        }
        if let found { return found }
    }
    return nil
}

func requireTarget() -> AXUIElement {
    guard let target = findTarget(in: selectedWindows()) else { fail(5, "no matching element") }
    return target
}

func describe(_ e: AXUIElement) -> String {
    let id = string(e, kAXIdentifierAttribute) ?? ""
    let sub = string(e, kAXSubroleAttribute) ?? ""
    let enabled = (attribute(e, kAXEnabledAttribute) as? Bool).map { $0 ? "" : " disabled" } ?? ""
    let value = valueText(e).map { " value=\($0.prefix(40))" } ?? ""
    return "role=\(role(e))\(sub.isEmpty ? "" : " subrole=\(sub)")\(id.isEmpty ? "" : " id=\(id)")"
        + " label=\(label(e).prefix(60))\(value)\(enabled)"
}

/// The menu bar extra as AX exposes it: the application element's
/// AXExtrasMenuBar holds one AXMenuBarItem per status item.
func statusItem() -> AXUIElement? {
    guard let bar = attribute(app, "AXExtrasMenuBar").flatMap(asElement) else { return nil }
    return children(bar).first
}

func requireStatusItem() -> AXUIElement {
    guard let item = statusItem() else { fail(5, "the app exposes no menu bar extra") }
    return item
}

/// Whether a menu of the app is on screen, from the window list: the menu's
/// items are in the AX tree while it is closed too. Owner and layer are
/// readable without the Screen Recording grant.
func menuIsOnScreen() -> Bool {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.contains {
        ($0[kCGWindowOwnerPID as String] as? pid_t) == pid
            && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.popUpMenuWindow))
    }
}

/// Items of the menu open under `parent` (empty while it is closed).
func openMenuItems(under parent: AXUIElement) -> [AXUIElement] {
    children(parent)
        .filter { role($0) == kAXMenuRole as String }
        .flatMap { children($0) }
        .filter { role($0) == kAXMenuItemRole as String }
}

// MARK: - Waits

/// The poll period of every wait.
let pollInterval = 0.1

/// Polls `condition` until it holds or `timeout` seconds pass. It checks once
/// more at the deadline, so a zero timeout is a single check.
func awaitCondition(timeout: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: pollInterval)
    }
    return condition()
}

func waitTimeout() -> Double {
    guard let raw = argument("--timeout") else { return 10 }
    guard let seconds = Double(raw), seconds >= 0 else { usage() }
    return seconds
}

/// The element locator, for messages: `id=X` or `title=T role=R`, plus the
/// window searched.
func locatorText() -> String {
    var parts: [String] = []
    if let id = argument("--id") { parts.append("id=\(id)") }
    if let title = argument("--title") { parts.append("title=\(title)") }
    if let after = argument("--after") { parts.append("after=\(after)") }
    if let wantedRole = argument("--role") { parts.append("role=\(wantedRole)") }
    if let window = argument("--window") { parts.append("in window \(window)") }
    return parts.joined(separator: " ")
}

/// The first argument after the command, unless it is an option.
func positional() -> String? {
    let args = CommandLine.arguments
    guard args.count > 2, !args[2].hasPrefix("--") else { return nil }
    return args[2]
}

/// Ends a wait: prints waited=..., or exits 6 naming what was awaited and
/// what was seen last.
func finishWait(_ ok: Bool, _ what: String, timeout: Double, lastSeen: () -> String) -> Never {
    guard ok else { fail(6, "timed out after \(timeout)s waiting for \(what); last seen: \(lastSeen())") }
    print("waited=\(what)")
    exit(0)
}

func waitWindow(_ selector: String, gone: Bool) -> Never {
    let timeout = waitTimeout()
    let ok = awaitCondition(timeout: timeout) {
        appWindows().contains { windowMatches($0, selector) } != gone
    }
    finishWait(ok, "window \(selector) to \(gone ? "close" : "appear")", timeout: timeout) {
        let names = appWindows().map { string($0, kAXIdentifierAttribute) ?? string($0, kAXTitleAttribute) ?? "?" }
        return "windows [\(names.joined(separator: ", "))]"
    }
}

func waitElement(gone: Bool) -> Never {
    let timeout = waitTimeout()
    let ok = awaitCondition(timeout: timeout) { (findTarget(in: selectedWindows()) != nil) != gone }
    finishWait(ok, "element \(locatorText()) to \(gone ? "disappear" : "appear")", timeout: timeout) {
        findTarget(in: selectedWindows()).map(describe) ?? "no such element"
    }
}

/// The whole element lies in its window and in every scroll area around it. One
/// point of slack, since AX rounds.
func isInSight(_ e: AXUIElement) -> Bool {
    let f = frame(e)
    guard f.width > 0, f.height > 0 else { return false }
    var next = attribute(e, kAXParentAttribute).flatMap(asElement)
    while let parent = next, role(parent) != kAXApplicationRole as String {
        let clips = role(parent) == kAXWindowRole as String || role(parent) == kAXScrollAreaRole as String
        if clips, !frame(parent).insetBy(dx: -1, dy: -1).contains(f) { return false }
        next = attribute(parent, kAXParentAttribute).flatMap(asElement)
    }
    return true
}

func waitVisible() -> Never {
    let timeout = waitTimeout()
    let ok = awaitCondition(timeout: timeout) { findTarget(in: selectedWindows()).map(isInSight) ?? false }
    finishWait(ok, "element \(locatorText()) to be in sight", timeout: timeout) {
        findTarget(in: selectedWindows()).map { "\(describe($0)) at \(frame($0))" } ?? "no such element"
    }
}

/// The height of the visible frame of the screen that holds most of `window`.
func screenRoom(of window: CGRect) -> CGFloat? {
    // AX counts from the top of the first screen, AppKit from its bottom.
    guard let top = NSScreen.screens.first?.frame.maxY else { return nil }
    let flipped = CGRect(x: window.minX, y: top - window.maxY, width: window.width, height: window.height)
    func shared(_ screen: NSScreen) -> CGFloat {
        let part = screen.frame.intersection(flipped)
        return part.isNull ? 0 : part.width * part.height
    }
    return NSScreen.screens.max { shared($0) < shared($1) }?.visibleFrame.height
}

/// The element's enabled state as "true"/"false", or its AXValue as text.
func observed(_ e: AXUIElement, enabled: Bool) -> String {
    enabled ? String((attribute(e, kAXEnabledAttribute) as? Bool) ?? false) : (valueText(e) ?? "")
}

func waitValue() -> Never {
    let enabledWanted = argument("--enabled")
    guard let want = enabledWanted ?? argument("--value") else { usage() }
    if let enabledWanted, enabledWanted != "true", enabledWanted != "false" { usage() }
    let isEnabled = enabledWanted != nil
    let negate = flag("--not")
    let timeout = waitTimeout()
    var last = "no such element"
    let ok = awaitCondition(timeout: timeout) {
        guard let target = findTarget(in: selectedWindows()) else { return false }
        last = observed(target, enabled: isEnabled)
        return (last == want) != negate
    }
    let what = "\(isEnabled ? "enabled state" : "value") of \(locatorText()) to \(negate ? "differ from" : "be") '\(want)'"
    finishWait(ok, what, timeout: timeout) { "'\(last)'" }
}

/// Sheets and dialogs: an AXSheet under a window, or a window whose subrole is
/// AXDialog / AXSystemDialog or that reports AXModal.
func dialogs() -> [AXUIElement] {
    var result: [AXUIElement] = []
    for window in appWindows() {
        let sub = string(window, kAXSubroleAttribute) ?? ""
        if sub == kAXDialogSubrole as String || sub == kAXSystemDialogSubrole as String
            || (attribute(window, kAXModalAttribute) as? Bool) == true {
            result.append(window)
        }
        result.append(contentsOf: children(window).filter { role($0) == "AXSheet" })
    }
    return result
}

/// First button labelled `title` under `root`; stops at the match, since an
/// open panel's file browser alone holds thousands of elements.
func button(_ title: String, in root: AXUIElement) -> AXUIElement? {
    var found: AXUIElement?
    bfs(root, maxDepth: 14) { e, _ in
        if role(e) == kAXButtonRole as String, label(e) == title {
            found = e
            return false
        }
        return true
    }
    return found
}

func press(_ e: AXUIElement, what: String) {
    let result = AXUIElementPerformAction(e, kAXPressAction as CFString)
    // A press that starts a modal session in the app (alert, sheet, panel,
    // menu) may come back as cannotComplete while the action ran; the caller's
    // next wait is the check, never this return value.
    guard result == .success || result == .cannotComplete else {
        fail(8, "AXPress on \(what) failed: \(result.rawValue)")
    }
    print("pressed=\(what) ax=\(result.rawValue)")
}

// MARK: - Input events

let keyCodes: [String: CGKeyCode] = [
    "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
    "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, ",": 43, ".": 47,
    "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25, "0": 29,
]

/// To the app's pid by default, which needs no focus. With --global through
/// the HID tap instead, to whatever window is key: the open and save panels
/// are drawn by a separate view-service process, so a key event posted to the
/// app's pid never reaches them (measured: Cmd-Shift-G posted to the pid did
/// not open Go to Folder, even with the app frontmost).
func deliver(_ event: CGEvent) {
    if flag("--global") {
        event.post(tap: .cghidEventTap)
    } else {
        event.postToPid(pid)
    }
}

func postKey(_ code: CGKeyCode, flags: CGEventFlags) {
    let source = CGEventSource(stateID: .combinedSessionState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
    else { fail(8, "could not create key events") }
    down.flags = flags
    up.flags = flags
    deliver(down)
    // A press is two events; nothing observable happens between them, so a
    // short fixed gap keeps them from arriving as one coalesced event.
    usleep(20000)
    deliver(up)
}

/// The process whose element is on top at `point` (global, top-left origin).
func owner(at point: CGPoint) -> pid_t? {
    var hit: AXUIElement?
    let system = AXUIElementCreateSystemWide()
    guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, let hit
    else { return nil }
    var owner: pid_t = 0
    return AXUIElementGetPid(hit, &owner) == .success ? owner : nil
}

func postClick(at point: CGPoint) {
    let source = CGEventSource(stateID: .combinedSessionState)
    let events = [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp].compactMap {
        CGEvent(mouseEventSource: source, mouseType: $0, mouseCursorPosition: point, mouseButton: .left)
    }
    guard events.count == 3 else { fail(8, "could not create mouse events") }
    for event in events {
        event.setIntegerValueField(.mouseEventClickState, value: event.type == .mouseMoved ? 0 : 1)
        event.post(tap: .cghidEventTap)
        // As in postKey: no observable state between the parts of a click.
        usleep(20000)
    }
}

func isFrontmost() -> Bool {
    (attribute(app, kAXFrontmostAttribute) as? Bool) ?? false
}

func bringToFront() {
    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    _ = awaitCondition(timeout: 2) { isFrontmost() }
}

/// Each character as a unicode key event, so no keyboard layout is involved.
/// The next character goes out once the field's value ends with everything
/// typed so far (a focused field may have selected its old text, so the value
/// is checked for its end, not compared whole).
func postText(_ text: String, into field: AXUIElement) {
    let source = CGEventSource(stateID: .combinedSessionState)
    var typed = ""
    for character in text {
        var units = Array(String(character).utf16)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { fail(8, "could not create key events") }
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        deliver(down)
        // As in postKey: no observable state between the two halves of a press.
        usleep(15000)
        deliver(up)
        typed.append(character)
        guard awaitCondition(timeout: 2, { (valueText(field) ?? "").hasSuffix(typed) }) else {
            fail(6, "timed out after 2.0s waiting for the field to show '\(typed)'; last seen: '\(valueText(field) ?? "")'")
        }
    }
}

// MARK: - Commands

switch command {
case "windows":
    for window in appWindows() {
        let f = frame(window)
        print("window id=\(string(window, kAXIdentifierAttribute) ?? "") title=\(string(window, kAXTitleAttribute) ?? "")"
            + " subrole=\(string(window, kAXSubroleAttribute) ?? "")"
            + " modal=\((attribute(window, kAXModalAttribute) as? Bool) ?? false)"
            + " frame=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))")
        for sheet in children(window) where role(sheet) == "AXSheet" {
            print("  sheet \(describe(sheet))")
        }
    }
    print("statusItem=\(statusItem() != nil)")
    print("frontmost=\(isFrontmost())")

case "tree":
    let depth = argument("--depth").flatMap(Int.init) ?? 40
    let roots: [AXUIElement] = argument("--window") == "menubar"
        ? [statusItem()].compactMap(\.self)
        : selectedWindows()
    for root in roots {
        walk(root, maxDepth: depth) { e, d in
            print(String(repeating: "  ", count: d) + describe(e))
            return true
        }
    }

case "press":
    let target = requireTarget()
    press(target, what: argument("--id") ?? argument("--title") ?? argument("--after").map { "after \($0)" } ?? "?")

case "close":
    guard argument("--window") != nil else { usage() }
    guard let button = selectedWindows().first.flatMap({ attribute($0, kAXCloseButtonAttribute) }).flatMap(asElement)
    else { fail(5, "no such window, or it has no close button") }
    press(button, what: "close button")

case "value":
    let target = requireTarget()
    print("value=\(valueText(target) ?? "")")
    print("enabled=\((attribute(target, kAXEnabledAttribute) as? Bool) ?? false)")

case "set-value":
    guard let v = argument("--value") else { usage() }
    let target = requireTarget()
    let r = AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, v as CFString)
    guard r == .success else { fail(8, "set AXValue failed: \(r.rawValue)") }
    print("value=\(valueText(target) ?? "")")

case "select-row":
    // A SwiftUI List(selection:) sidebar ignores AXPress on its rows, and a
    // mouse click needs the window frontmost and unoccluded. Setting the row's
    // AXSelected attribute goes through the table's own selection path.
    let id = argument("--id")
    let title = argument("--title")
    guard id != nil || title != nil else { usage() }
    var row: AXUIElement?
    for window in selectedWindows() where row == nil {
        walk(window) { e, _ in
            guard role(e) == kAXRowRole as String else { return true }
            var text: String?
            var holdsID = false
            walk(e, maxDepth: 4) { c, _ in
                if let id { holdsID = string(c, kAXIdentifierAttribute) == id }
                if text == nil, role(c) == kAXStaticTextRole as String { text = valueText(c) }
                return id == nil ? text == nil : !holdsID
            }
            if id == nil ? text == title : holdsID {
                row = e
                return false
            }
            return true
        }
    }
    guard let row else { fail(5, "no row with \(locatorText())") }
    let r = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    guard r == .success else { fail(8, "set AXSelected failed: \(r.rawValue)") }
    print("selected=\(awaitCondition(timeout: 2) { (attribute(row, kAXSelectedAttribute) as? Bool) == true })")

case "menubar":
    // A MenuBarExtra's NSMenu stays in the AX tree while closed, so its items
    // can be pressed without opening it (see `pick`). This command opens it
    // on screen, for a human watching or a screenshot.
    let item = requireStatusItem()
    press(item, what: "menubar")

case "menu":
    let item = requireStatusItem()
    func list(_ parent: AXUIElement, _ indent: String) {
        for mi in openMenuItems(under: parent) {
            let enabled = (attribute(mi, kAXEnabledAttribute) as? Bool) ?? false
            let id = string(mi, kAXIdentifierAttribute) ?? ""
            let t = label(mi)
            if t.isEmpty, id.isEmpty { continue } // separators
            print("\(indent)item=\(t)\(id.isEmpty ? "" : " id=\(id)")\(enabled ? "" : " disabled")")
            list(mi, indent + "  ")
        }
    }
    list(item, "")

case "pick":
    guard let path = argument("--title") else { usage() }
    let item = requireStatusItem()
    var parent = item
    let parts = path.components(separatedBy: ">")
    for (i, part) in parts.enumerated() {
        guard let mi = openMenuItems(under: parent)
            .first(where: { label($0) == part || string($0, kAXIdentifierAttribute) == part })
        else { fail(5, "no menu item \(part)") }
        if i == parts.count - 1 {
            press(mi, what: path)
        } else {
            parent = mi
            if openMenuItems(under: mi).isEmpty { press(mi, what: part) }
            _ = awaitCondition(timeout: 2) { !openMenuItems(under: mi).isEmpty }
        }
    }

case "cancel-menu":
    let item = requireStatusItem()
    if let first = openMenuItems(under: item).first {
        _ = AXUIElementPerformAction(first, kAXCancelAction as CFString)
    }
    print("closed=\(awaitCondition(timeout: 2) { openMenuItems(under: item).isEmpty })")

case "wait-menu":
    let gone = flag("--gone")
    let timeout = waitTimeout()
    let ok = awaitCondition(timeout: timeout) { menuIsOnScreen() != gone }
    finishWait(ok, "a menu to \(gone ? "close" : "open")", timeout: timeout) { "on screen: \(menuIsOnScreen())" }

case "status-frame":
    let f = frame(requireStatusItem())
    guard f.width > 0, f.height > 0 else { fail(8, "the menu bar extra has no frame") }
    print("frame=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))")

case "key":
    guard let name = argument("--key"), let code = keyCodes[name.lowercased()] else { usage() }
    var flags: CGEventFlags = []
    for m in (argument("--mods") ?? "").split(separator: ",") {
        switch m {
        case "cmd": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "option", "alt": flags.insert(.maskAlternate)
        case "ctrl": flags.insert(.maskControl)
        default: usage()
        }
    }
    if flag("--front") { bringToFront() }
    postKey(code, flags: flags)
    print("key=\(name) frontmost=\(isFrontmost())")

case "front":
    bringToFront()
    print("frontmost=\(isFrontmost())")

case "click":
    if flag("--front") { bringToFront() }
    let f = frame(requireTarget())
    guard f.width > 0, f.height > 0 else { fail(8, "\(locatorText()) has no frame") }
    let middle = CGPoint(x: f.midX, y: f.midY)
    let hit = owner(at: middle)
    guard hit == pid else {
        fail(8, "\(locatorText()) is covered at \(Int(middle.x)),\(Int(middle.y)) by pid \(hit.map { String($0) } ?? "none")")
    }
    postClick(at: middle)
    print("clicked=\(Int(middle.x)),\(Int(middle.y))")

case "wait-window":
    guard let selector = positional() else { usage() }
    waitWindow(selector, gone: flag("--gone"))

case "wait-element":
    waitElement(gone: flag("--gone"))

case "wait-visible":
    waitVisible()

case "window-room":
    guard argument("--window") != nil else { usage() }
    guard let window = selectedWindows().first else { fail(5, "no such window") }
    guard let room = screenRoom(of: frame(window)) else { fail(8, "no screen") }
    print("height=\(Int(frame(window).height)) room=\(Int(room))")

case "wait-value":
    waitValue()

case "dialogs":
    for d in dialogs() {
        print("dialog \(describe(d))")
        bfs(d, maxDepth: 6) { e, _ in
            let r = role(e)
            if r == kAXStaticTextRole as String, let v = valueText(e), !v.isEmpty { print("  text=\(v.prefix(120))") }
            if r == kAXButtonRole as String, !label(e).isEmpty { print("  button=\(label(e))") }
            return true
        }
    }

case "answer":
    guard let title = argument("--button") else { usage() }
    let candidates = argument("--window") == nil ? dialogs() : selectedWindows()
    guard let button = candidates.lazy.compactMap({ button(title, in: $0) }).first
    else { fail(5, "no button \(title) in any open dialog") }
    press(button, what: title)

case "type":
    guard let text = argument("--text") else { usage() }
    let target = requireTarget()
    // --front raises the app first. Without it the key events still go to the
    // app's pid; measured on macOS 27.2 with Finder frontmost, a focused field
    // in a sheet of the background Settings window took them and read back the
    // typed text, so fronting is optional.
    if flag("--front") { bringToFront() }
    let r = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    guard r == .success else { fail(8, "could not focus: \(r.rawValue)") }
    guard awaitCondition(timeout: 2, { (attribute(target, kAXFocusedAttribute) as? Bool) == true }) else {
        fail(6, "timed out after 2.0s waiting for \(locatorText()) to take focus")
    }
    if flag("--clear") {
        // Selecting the whole text through AX, so the first typed character
        // replaces it; no Cmd-A, which a field may route to its window.
        var all = CFRange(location: 0, length: (valueText(target) ?? "").utf16.count)
        guard let range = AXValueCreate(.cfRange, &all),
              AXUIElementSetAttributeValue(target, kAXSelectedTextRangeAttribute as CFString, range) == .success
        else { fail(8, "could not select the text of \(locatorText())") }
    }
    postText(text, into: target)
    print("value=\(valueText(target) ?? "")")

default:
    usage()
}
