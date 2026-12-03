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
//   press  (--id X | --title T [--role R]) [--window W]
//                                   AXPress the first match
//   select-row --title T [--window W]
//                                   select an outline/list row whose text is T
//                                   (Settings sidebar tabs; no mouse, no focus)
//   value  (--id X | --title T [--role R]) [--window W]
//                                   print the element's AXValue and enabled state
//   set-value (--id X | ...) --value V
//                                   write AXValue
//   menubar                         open the menu bar extra's menu
//   menu                            list the items of the open menu bar extra menu
//   pick   --title T                press an item of the open menu bar extra menu
//                                   (title or identifier; "Parent>Child" for submenus)
//   cancel-menu                     close the open menu bar extra menu
//   key    --key K [--mods cmd,shift,option,ctrl] [--front]
//                                   post a real key event to the app's pid
//   wait   (--id X | --title T [--role R] | --window-title T) [--gone] [--timeout S]
//   dialogs                         list open sheets/dialogs with their texts and buttons
//   answer --button T [--window W]  press button T in an open sheet or dialog
//   type   (--id X | ...) --text T  focus the field, post one key event per character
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

/// First element under `roots` matching --id, or --title (and --role).
func findTarget(in roots: [AXUIElement]) -> AXUIElement? {
    let id = argument("--id")
    let title = argument("--title")
    let wantedRole = argument("--role")
    guard id != nil || title != nil else { usage() }
    for root in roots {
        var found: AXUIElement?
        bfs(root) { e, _ in
            if let id, string(e, kAXIdentifierAttribute) == id {
                found = e
                return false
            }
            if let title, label(e) == title, wantedRole == nil || role(e) == wantedRole {
                found = e
                return false
            }
            return true
        }
        if let found { return found }
    }
    return nil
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

/// Items of the menu open under `parent` (empty while it is closed).
func openMenuItems(under parent: AXUIElement) -> [AXUIElement] {
    children(parent)
        .filter { role($0) == kAXMenuRole as String }
        .flatMap { children($0) }
        .filter { role($0) == kAXMenuItemRole as String }
}

func awaitCondition(timeout: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.1)
    } while Date() < deadline
    return false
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

func buttons(in root: AXUIElement) -> [AXUIElement] {
    var found: [AXUIElement] = []
    bfs(root, maxDepth: 14) { e, _ in
        if role(e) == kAXButtonRole as String { found.append(e) }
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
    usleep(20000)
    deliver(up)
}

func isFrontmost() -> Bool {
    (attribute(app, kAXFrontmostAttribute) as? Bool) ?? false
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
    guard let target = findTarget(in: selectedWindows()) else { fail(5, "no matching element") }
    press(target, what: argument("--id") ?? argument("--title") ?? "?")

case "value":
    guard let target = findTarget(in: selectedWindows()) else { fail(5, "no matching element") }
    print("value=\(valueText(target) ?? "")")
    print("enabled=\((attribute(target, kAXEnabledAttribute) as? Bool) ?? false)")

case "set-value":
    guard let v = argument("--value") else { usage() }
    guard let target = findTarget(in: selectedWindows()) else { fail(5, "no matching element") }
    let r = AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, v as CFString)
    guard r == .success else { fail(8, "set AXValue failed: \(r.rawValue)") }
    print("value=\(valueText(target) ?? "")")

case "select-row":
    // A SwiftUI List(selection:) sidebar ignores AXPress on its rows, and a
    // mouse click needs the window frontmost and unoccluded. Setting the row's
    // AXSelected attribute goes through the table's own selection path.
    guard let title = argument("--title") else { usage() }
    var row: AXUIElement?
    for window in selectedWindows() where row == nil {
        walk(window) { e, _ in
            guard role(e) == kAXRowRole as String else { return true }
            var text = ""
            walk(e, maxDepth: 4) { c, _ in
                if role(c) == kAXStaticTextRole as String, let v = valueText(c) {
                    text = v
                    return false
                }
                return true
            }
            if text == title {
                row = e
                return false
            }
            return true
        }
    }
    guard let row else { fail(5, "no row titled \(title)") }
    let r = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    guard r == .success else { fail(8, "set AXSelected failed: \(r.rawValue)") }
    print("selected=\(awaitCondition(timeout: 2) { (attribute(row, kAXSelectedAttribute) as? Bool) == true })")

case "menubar":
    // A MenuBarExtra's NSMenu stays in the AX tree while closed, so its items
    // can be pressed without opening it (see `pick`). This command opens it
    // on screen, for a human watching or a screenshot.
    guard let item = statusItem() else { fail(5, "the app exposes no menu bar extra") }
    let started = Date()
    press(item, what: "menubar")
    print("pressSeconds=\(String(format: "%.2f", Date().timeIntervalSince(started)))")
    print("menuItems=\(openMenuItems(under: item).count)")

case "menu":
    guard let item = statusItem() else { fail(5, "the app exposes no menu bar extra") }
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
    guard let item = statusItem() else { fail(5, "the app exposes no menu bar extra") }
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
    guard let item = statusItem() else { fail(5, "the app exposes no menu bar extra") }
    if let first = openMenuItems(under: item).first {
        _ = AXUIElementPerformAction(first, kAXCancelAction as CFString)
    }
    print("closed=\(awaitCondition(timeout: 2) { openMenuItems(under: item).isEmpty })")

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
    if flag("--front") {
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = awaitCondition(timeout: 2) { isFrontmost() }
    }
    postKey(code, flags: flags)
    print("key=\(name) frontmost=\(isFrontmost())")

case "wait":
    let timeout = argument("--timeout").flatMap(Double.init) ?? 10
    let gone = flag("--gone")
    let ok: Bool = if let wt = argument("--window-title") {
        awaitCondition(timeout: timeout) {
            appWindows().contains { string($0, kAXTitleAttribute) == wt || string($0, kAXIdentifierAttribute) == wt } != gone
        }
    } else {
        awaitCondition(timeout: timeout) { (findTarget(in: selectedWindows()) != nil) != gone }
    }
    guard ok else { fail(6, "timed out after \(timeout)s") }
    print("waited=ok")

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
    guard let button = candidates.lazy.flatMap(buttons(in:)).first(where: { label($0) == title })
    else { fail(5, "no button \(title) in any open dialog") }
    press(button, what: title)

case "text":
    // Characters to whatever the app has focused (a panel's Go to Folder
    // field has no identifier, but holds focus once it opens).
    guard let text = argument("--text") else { usage() }
    let source = CGEventSource(stateID: .combinedSessionState)
    for character in text {
        var units = Array(String(character).utf16)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { fail(8, "could not create key events") }
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        deliver(down)
        usleep(15000)
        deliver(up)
        usleep(30000)
    }
    print("typed=\(text.count) chars")

case "type":
    guard let text = argument("--text") else { usage() }
    guard let target = findTarget(in: selectedWindows()) else { fail(5, "no matching element") }
    // --front raises the app first. Without it the key events still go to the
    // app's pid; measured on macOS 27.2 with Finder frontmost, a focused field
    // in a sheet of the background Settings window took them and read back the
    // typed text, so fronting is optional.
    if flag("--front") {
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
    let r = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    guard r == .success else { fail(8, "could not focus: \(r.rawValue)") }
    usleep(200_000)
    let source = CGEventSource(stateID: .combinedSessionState)
    for character in text {
        var units = Array(String(character).utf16)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { fail(8, "could not create key events") }
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        deliver(down)
        usleep(15000)
        deliver(up)
        usleep(40000)
    }
    usleep(300_000)
    print("value=\(valueText(target) ?? "")")

default:
    usage()
}
