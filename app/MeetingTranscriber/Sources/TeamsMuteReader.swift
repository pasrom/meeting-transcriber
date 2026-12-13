@preconcurrency import ApplicationServices
import Foundation
import os.log

enum TeamsMuteReader {
    private static let logger = Logger(
        subsystem: "com.meetingtranscriber",
        category: "TeamsMuteReader"
    )

    nonisolated static func read(pid: pid_t) -> Bool? {
        readSnapshot(pid: pid, captureCaptions: false).muted
    }

    nonisolated static func readSnapshot(pid: pid_t, captureCaptions: Bool) -> TeamsAXSnapshot {
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + 0.8

        guard AXIsProcessTrusted() else {
            logger.warning("Teams AX: PERMISSION_DENIED pid=\(pid)")
            return TeamsAXSnapshot(muted: nil, captions: nil, reason: "PERMISSION_DENIED")
        }

        guard pid > 0 else {
            logger.warning("Teams AX: INVALID_PID pid=\(pid)")
            return TeamsAXSnapshot(muted: nil, captions: nil, reason: "INVALID_PID")
        }

        let root = AXUIElementCreateApplication(pid)

        // AUTO_TEAMS_CAPTIONS_V6
        if UserDefaults.standard.bool(
            forKey: "TeamsAutoEnableCaptions"
        ) {
            TeamsAutoCaptions.schedule(pid: pid)
        }


        var states = Set<Bool>()
        var visited = 0
        var matches = 0
        var failure: String?
        var windowCount = 0
        var captionGroups = 0
        var captions: [TeamsCaption] = []
        var windowHasLeave = false
        var windowHasMic = false
        var meetingWindows = 0
        var selectedWindow: AXUIElement?
        var selectedCaptionGroups = 0
        var selectedCaptions: [TeamsCaption] = []

        func attr(
            _ element: AXUIElement,
            _ name: String
        ) -> CFTypeRef? {
            guard failure == nil else { return nil }

            guard ProcessInfo.processInfo.systemUptime < deadline else {
                failure = "TIMEOUT"
                return nil
            }

            var value: CFTypeRef?

            let result = AXUIElementCopyAttributeValue(
                element,
                name as CFString,
                &value
            )

            if result == .cannotComplete ||
                result == .invalidUIElement ||
                result == .apiDisabled {
                failure = "AX_ERROR_\(result.rawValue)"
            }

            return result == .success ? value : nil
        }

        func text(
            _ element: AXUIElement,
            _ name: String
        ) -> String? {
            guard let value = attr(element, name) else {
                return nil
            }

            return String(describing: value)
        }

        func walk(_ element: AXUIElement, depth: Int, insideCaptions: Bool = false) -> String? {
            guard failure == nil else { return nil }

            guard depth <= 50 else {
                failure = "DEPTH_LIMIT"
                return nil
            }

            guard visited < 15000 else {
                failure = "NODE_LIMIT"
                return nil
            }

            visited += 1

            _ = AXUIElementSetMessagingTimeout(element, 0.2)

            let role = text(element, "AXRole")

            if role == "AXButton" {
                let title = text(element, "AXTitle")

                switch title {
                case "Unmute mic":
                    states.insert(true)
                    matches += 1
                    windowHasMic = true

                case "Mute mic":
                    states.insert(false)
                    matches += 1
                    windowHasMic = true

                case "Leave":
                    windowHasLeave = true

                default:
                    break
                }
            }

            let isCaptionRoot = captureCaptions && role == "AXGroup"
                && text(element, "AXTitle")?.lowercased() == "live captions"
            if isCaptionRoot { captionGroups += 1 }
            let inside = insideCaptions || isCaptionRoot
            var directTexts: [String] = []
            if let children = attr(element, "AXChildren") as? [AXUIElement] {
                for child in children {
                    if let value = walk(child, depth: depth + 1, insideCaptions: inside) {
                        if directTexts.count < 3 { directTexts.append(value) }
                    }
                }
            }
            if inside, role == "AXGroup", directTexts.count == 2, captions.count < 128 {
                captions.append(TeamsCaption(speaker: directTexts[0], text: directTexts[1]))
            }
            if inside, role == "AXStaticText", let value = text(element, "AXValue"), !value.isEmpty {
                return String(value.prefix(4096))
            }
            return nil
        }

        _ = AXUIElementSetMessagingTimeout(root, 0.2)

        let windows = attr(
            root,
            "AXWindows"
        ) as? [AXUIElement] ?? []

        windowCount = windows.count

        if windows.isEmpty {
            _ = walk(root, depth: 0)
        } else {
            for window in windows {
                windowHasLeave = false
                windowHasMic = false
                captionGroups = 0
                captions.removeAll(keepingCapacity: true)
                _ = walk(window, depth: 0)
                if windowHasLeave && windowHasMic {
                    meetingWindows += 1
                    selectedWindow = window
                    selectedCaptionGroups = captionGroups
                    selectedCaptions = captions
                }
            }
        }

        // The extra title read is best-effort and must not invalidate mute.
        var meetingTitle: String?
        if failure == nil, meetingWindows == 1, let selectedWindow,
           ProcessInfo.processInfo.systemUptime < deadline {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(selectedWindow, "AXTitle" as CFString, &value) == .success {
                meetingTitle = value as? String
            }
        }
        let elapsed = Int(
            (ProcessInfo.processInfo.systemUptime - start) * 1000
        )

        let result: Bool?
        let reason: String

        if let failure {
            result = nil
            reason = failure
        } else if states.count > 1 {
            result = nil
            reason = "CONFLICT"
        } else if let muted = states.first {
            result = muted
            reason = muted ? "MUTED" : "UNMUTED"
        } else {
            result = nil
            reason = "NO_MIC_BUTTON"
            if visited < 100 {
                TeamsAutoCaptions.recover(pid: pid)
            }
        }

        logger.info("""
        Teams AX: \(reason, privacy: .public) \
        pid=\(pid) \
        windows=\(windowCount) \
        nodes=\(visited) \
        matches=\(matches) \
        elapsed=\(elapsed)ms
        """)

        let unique = failure == nil && meetingWindows == 1
        return TeamsAXSnapshot(
            muted: result,
            captions: unique && selectedCaptionGroups == 1 ? selectedCaptions : nil,
            meetingTitle: unique ? meetingTitle : nil,
            scanComplete: failure == nil,
            meetingWindows: meetingWindows,
            windows: windowCount,
            nodes: visited,
            matches: matches,
            elapsedMilliseconds: elapsed,
            captionGroups: unique ? selectedCaptionGroups : 0,
            reason: reason,
        )
    }
}


// MARK: - Automatic Teams captions (V6)

enum TeamsAutoCaptions {
    private static let queue = DispatchQueue(label: "com.meetingtranscriber.auto-captions")
    private static let logger = Logger(subsystem: "com.meetingtranscriber", category: "TeamsAutoCaptions")

    private final class State: @unchecked Sendable {
        var lastRun = -100.0
        var sessionStarted = -100.0
        var sessionActive = false
        var recoveryAttempted = false
        var recoveryFallbackAttempted = false
        var pid: pid_t = 0
        var moreAttempts = 0
        var submenuAttempts = 0
        var activationAttempts = 0
        var genericAttempted = false
        var confirmedActive = false
        var lastMore = -100.0
        var lastSubmenu = -100.0
        var lastActivation = -100.0
        var lastAction = -100.0
        var lastReport = ""
        var lastReportTime = -100.0
    }

    private static let state = State()

    // State is accessed only on queue. Do not log arbitrary AX strings.
    private static func report(_ message: String, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || state.lastReport != message || now - state.lastReportTime >= 15 else { return }
        state.lastReport = message
        state.lastReportTime = now
        logger.info("Teams captions: \(message, privacy: .public)")
        TeamsReliabilityLog.write("captions \(message)")
    }

    nonisolated static func begin(pid: pid_t) {
        queue.async {
            state.pid = pid
            state.sessionActive = true
            state.sessionStarted = ProcessInfo.processInfo.systemUptime
            state.recoveryAttempted = false
            state.recoveryFallbackAttempted = false
            state.lastRun = -100
            state.moreAttempts = 0
            state.submenuAttempts = 0
            state.activationAttempts = 0
            state.genericAttempted = false
            state.confirmedActive = false
            state.lastMore = -100
            state.lastSubmenu = -100
            state.lastActivation = -100
            state.lastAction = -100
            state.lastReport = ""
            state.lastReportTime = -100
            report("SESSION_START", force: true)
        }
    }

    nonisolated static func end() {
        queue.async {
            guard state.sessionActive else { return }
            state.sessionActive = false
            report("SESSION_END active=\(state.confirmedActive) moreAttempts=\(state.moreAttempts) submenuAttempts=\(state.submenuAttempts) activationAttempts=\(state.activationAttempts)", force: true)
        }
    }

    nonisolated static func recover(pid: pid_t) {
        queue.async {
            guard state.sessionActive, state.pid == pid, AXIsProcessTrusted() else { return }
            let root = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(root, 0.2)
            let attribute: String
            if !state.recoveryAttempted {
                state.recoveryAttempted = true
                attribute = "AXManualAccessibility"
            } else if !state.recoveryFallbackAttempted {
                state.recoveryFallbackAttempted = true
                attribute = "AXEnhancedUserInterface"
            } else { return }
            let result = AXUIElementSetAttributeValue(root, attribute as CFString, kCFBooleanTrue)
            report("AX_RECOVERY attribute=\(attribute) result=\(result.rawValue)", force: true)
        }
    }

    nonisolated static func schedule(pid: pid_t) {
        queue.async {
            let now = ProcessInfo.processInfo.systemUptime
            guard state.sessionActive, state.pid == pid, !state.confirmedActive,
                  UserDefaults.standard.bool(forKey: "TeamsAutoEnableCaptions"),
                  now - state.sessionStarted >= 5, now - state.lastRun >= 1.5 else { return }
            state.lastRun = now
            inspect(pid: pid)
        }
    }

    private struct Targets {
        var leave = false
        var mic = false
        var active = false
        var more: [AXUIElement] = []
        var submenu: [AXUIElement] = []
        var explicitEnable: [AXUIElement] = []
        var generic: [AXUIElement] = []
        var menus = 0
        var menuItems = 0
        var unknownMenuItems = 0
        var known = Set<String>()
        var detached = 0

        var summary: String {
            "more=\(more.count) submenu=\(submenu.count) enable=\(explicitEnable.count) generic=\(generic.count) menus=\(menus) menuItems=\(menuItems) unknownMenuItems=\(unknownMenuItems) detached=\(detached) controls=\(known.sorted().joined(separator: ","))"
        }
    }

    // Bounded, separate controller scan; the mute scan does not depend on it.
    private final class Scan {
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        var failed = false
        var count = 0

        func attr(_ element: AXUIElement, _ key: String, strict: Bool = true) -> CFTypeRef? {
            guard !failed, ProcessInfo.processInfo.systemUptime < deadline else {
                if strict { failed = true }
                return nil
            }
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, key as CFString, &value)
            if strict && (result == .cannotComplete || result == .invalidUIElement || result == .apiDisabled) {
                failed = true
            }
            return result == .success ? value : nil
        }

        func element(_ owner: AXUIElement, _ key: String) -> AXUIElement? {
            guard let value = attr(owner, key, strict: false), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }

        func role(_ element: AXUIElement, strict: Bool = true) -> String {
            attr(element, "AXRole", strict: strict) as? String ?? ""
        }

        func equal(_ a: AXUIElement, _ b: AXUIElement) -> Bool { CFEqual(a, b) }

        func appendUnique(_ element: AXUIElement, to items: inout [AXUIElement]) {
            if !items.contains(where: { equal($0, element) }) { items.append(element) }
        }

        func walk(_ element: AXUIElement, depth: Int, targets: inout Targets, meetingControls: Bool = true) {
            guard !failed else { return }
            guard depth <= 50, count < 15000 else { failed = true; return }
            count += 1
            _ = AXUIElementSetMessagingTimeout(element, 0.2)
            let r = role(element)
            let actionRole = ["AXButton", "AXPopUpButton", "AXMenuItem", "AXMenuButton"].contains(r)
            if r == "AXMenu" { targets.menus += 1 }
            if r == "AXMenuItem" { targets.menuItems += 1 }
            if actionRole || r == "AXGroup" {
                let title = attr(element, "AXTitle") as? String ?? ""
                if meetingControls && r == "AXButton" {
                    if title == "Leave" { targets.leave = true }
                    if title == "Mute mic" || title == "Unmute mic" { targets.mic = true }
                }
                let desc = actionRole && title.isEmpty ? (attr(element, "AXDescription", strict: false) as? String ?? "") : ""
                let label = (title.isEmpty ? desc : title).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if (r == "AXGroup" && label == "live captions") || ["hide live captions", "turn off live captions"].contains(label) {
                    targets.active = true
                    targets.known.insert(r + ":" + label)
                    // There is no reason to inspect the conversation text.
                    if r == "AXGroup" { return }
                } else if actionRole {
                    switch label {
                    case "more", "more actions", "more options":
                        if meetingControls && r != "AXMenuItem" {
                            targets.known.insert(r + ":" + label)
                            if (attr(element, "AXEnabled", strict: false) as? Bool) == true { appendUnique(element, to: &targets.more) }
                        }
                    case "language and speech", "speech and language":
                        targets.known.insert(r + ":" + label)
                        if (attr(element, "AXEnabled", strict: false) as? Bool) == true { appendUnique(element, to: &targets.submenu) }
                    case "show live captions", "turn on live captions", "enable live captions":
                        targets.known.insert(r + ":" + label)
                        if (attr(element, "AXEnabled", strict: false) as? Bool) == true { appendUnique(element, to: &targets.explicitEnable) }
                    case "captions", "live captions":
                        targets.known.insert(r + ":" + label)
                        if (attr(element, "AXEnabled", strict: false) as? Bool) == true { appendUnique(element, to: &targets.generic) }
                    default:
                        if r == "AXMenuItem" { targets.unknownMenuItems += 1 }
                    }
                }
            }
            if let children = attr(element, "AXChildren") as? [AXUIElement] {
                for child in children { walk(child, depth: depth + 1, targets: &targets, meetingControls: meetingControls) }
            }
        }

        /// The popup may be detached from AXChildren. First prefer a direct
        /// shown-menu link from the verified meeting's toolbar/submenu.
        func linkedMenu(_ owner: AXUIElement) -> AXUIElement? {
            guard let menu = element(owner, "AXShownMenuUIElement"), role(menu, strict: false) == "AXMenu" else { return nil }
            return menu
        }

        /// Focus fallback only in the same meeting window, immediately after
        /// our own menu action. Never inspect a native application menu bar.
        func focusedMenu(root: AXUIElement, meeting: AXUIElement) -> AXUIElement? {
            guard let window = element(root, "AXFocusedWindow"), equal(window, meeting),
                  var current = element(root, "AXFocusedUIElement") else { return nil }
            var candidate: AXUIElement?
            for _ in 0..<12 {
                let r = role(current, strict: false)
                if r == "AXMenuBar" || r == "AXMenuBarItem" { return nil }
                if r == "AXMenu" { candidate = current }
                if equal(current, meeting) { return candidate }
                guard let parent = element(current, "AXParent"), !equal(current, parent) else { break }
                current = parent
            }
            // FocusedWindow alone is insufficient for an arbitrary detached
            // menu. A direct toolbar AXShownMenuUIElement link is required
            // if the focused menu's ancestry does not reach the meeting.
            return nil
        }
    }

    private static func press(_ element: AXUIElement, preferMenu: Bool = false) -> (String, AXError) {
        var names: CFArray?
        let result = AXUIElementCopyActionNames(element, &names)
        let available = result == .success ? (names as? [String] ?? []) : []
        let action: String
        if preferMenu && available.contains("AXShowMenu") { action = "AXShowMenu" }
        else if available.contains("AXPress") || available.isEmpty { action = "AXPress" }
        else if available.contains("AXShowMenu") && preferMenu { action = "AXShowMenu" }
        else { return ("UNSUPPORTED", .actionUnsupported) }
        return (action, AXUIElementPerformAction(element, action as CFString))
    }

    private static func inspect(pid: pid_t) {
        guard AXIsProcessTrusted(), pid > 0 else { report("PERMISSION_OR_PID_INVALID"); return }
        let root = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(root, 0.2)
        let scan = Scan()
        guard let windows = scan.attr(root, "AXWindows") as? [AXUIElement] else { report("AX_WINDOWS_UNAVAILABLE"); return }
        var matches: [(AXUIElement, Targets)] = []
        for window in windows {
            var targets = Targets()
            scan.walk(window, depth: 0, targets: &targets)
            if targets.leave && targets.mic { matches.append((window, targets)) }
        }
        guard !scan.failed else { report("AX_SCAN_INCOMPLETE nodes=\(scan.count)"); return }
        guard matches.count == 1, let match = matches.first else { report("AMBIGUOUS_MEETING windows=\(windows.count) candidates=\(matches.count)"); return }
        let meeting = match.0
        var targets = match.1
        let now = ProcessInfo.processInfo.systemUptime
        if targets.active {
            state.confirmedActive = true
            report("ACTIVE \(targets.summary)", force: true)
            return
        }

        // Inspect only popups provably attached to the active call, never the
        // entire application's menu bar or another window.
        if now - state.lastAction <= 15 {
            var menus: [AXUIElement] = []
            for owner in targets.more + targets.submenu + targets.generic {
                if let menu = scan.linkedMenu(owner) { scan.appendUnique(menu, to: &menus) }
            }
            if let menu = scan.focusedMenu(root: root, meeting: meeting) { scan.appendUnique(menu, to: &menus) }
            for menu in menus {
                targets.detached += 1
                scan.walk(menu, depth: 0, targets: &targets, meetingControls: false)
            }
        }
        guard !scan.failed, ProcessInfo.processInfo.systemUptime < scan.deadline else { report("AX_SCAN_INCOMPLETE nodes=\(scan.count)"); return }
        if targets.active {
            state.confirmedActive = true
            report("ACTIVE \(targets.summary)", force: true)
            return
        }
        report("MENU_SCAN \(targets.summary)")
        guard now - state.lastAction >= 1.2 else { return }
        // A successful explicit enable is given time to render. Repeating an
        // ambiguous toggle could turn captions back off, so never do that.
        if state.activationAttempts > 0 && now - state.lastActivation < 8 { return }
        if targets.explicitEnable.count == 1, let element = targets.explicitEnable.first, state.activationAttempts < 2 {
            state.activationAttempts += 1
            state.lastActivation = now; state.lastAction = now
            let (action, result) = press(element)
            report("ENABLE_CAPTIONS action=\(action) result=\(result.rawValue)", force: true)
            return
        }
        if targets.explicitEnable.count > 1 { report("AMBIGUOUS_ENABLE \(targets.summary)"); return }
        if state.activationAttempts >= 2 { report("ENABLE_UNCONFIRMED"); return }
        if targets.submenu.count == 1, let element = targets.submenu.first,
           state.submenuAttempts < 3, now - state.lastSubmenu >= 5 {
            state.submenuAttempts += 1
            state.lastSubmenu = now; state.lastAction = now
            let (action, result) = press(element, preferMenu: true)
            report("OPEN_LANGUAGE_AND_SPEECH action=\(action) result=\(result.rawValue)", force: true)
            return
        }
        if targets.submenu.count > 1 { report("AMBIGUOUS_SUBMENU \(targets.summary)"); return }
        if targets.submenu.count == 1 { return }
        if targets.generic.count == 1, let element = targets.generic.first,
           !state.genericAttempted, state.activationAttempts == 0 {
            state.genericAttempted = true
            state.lastAction = now; state.lastActivation = now
            let (action, result) = press(element)
            report("OPEN_CAPTIONS_CONTROL action=\(action) result=\(result.rawValue)", force: true)
            return
        }
        if targets.generic.count > 0 || state.genericAttempted || state.activationAttempts > 0 { return }
        if targets.more.count == 1, let element = targets.more.first,
           state.moreAttempts < 3, now - state.lastMore >= 12 {
            if (scan.attr(element, "AXExpanded", strict: false) as? Bool) == true {
                report("MORE_EXPANDED_NO_TARGET \(targets.summary)")
                return
            }
            state.moreAttempts += 1
            state.lastMore = now; state.lastAction = now
            // V5's AXPress returned success without yielding a visible menu.
            // Prefer AXShowMenu when the control advertises it on retry.
            let (action, result) = press(element, preferMenu: state.moreAttempts > 1)
            report("OPEN_MORE action=\(action) result=\(result.rawValue) attempt=\(state.moreAttempts)", force: true)
            return
        }
        report("NO_UNIQUE_TARGET \(targets.summary)")
    }
}
