import Core
import CoreGraphics
import Foundation

/// Polls window list to detect active meeting windows.
///
/// Uses CGWindowListCopyWindowInfo to read on-screen windows, which needs
/// Screen Recording permission.
///
/// Not the production detector: the watch loop auto-detects via
/// `PowerAssertionDetector` (IOKit power assertions), which fires without
/// Screen Recording. The grant only sharpens the meeting title (a real title
/// with it, a placeholder without) and gates the audio-tap TCC fallback
/// (issue #524), so a detection failure is never a Screen Recording problem.
@Observable
class MeetingDetector: MeetingDetecting {
    private let patterns: [AppMeetingPattern]
    private let confirmationCount: Int
    private var consecutiveHits: [String: Int] = [:]
    private var cooldownUntil: [String: Date] = [:]
    private let cooldownDuration: TimeInterval = 5 // brief cooldown to avoid re-detecting the same meeting

    /// Pre-compiled title matcher per app (idle/meeting regexes), so titles are
    /// classified without re-compiling regexes on every poll.
    private let matchers: [String: MeetingTitleMatcher]

    /// Closure that provides the window list. Defaults to CGWindowListCopyWindowInfo.
    /// Override in tests to inject mock window data.
    var windowListProvider: () -> [[String: Any]] = MeetingDetector.systemWindowList

    init(patterns: [AppMeetingPattern], confirmationCount: Int = 2) {
        self.patterns = patterns
        self.confirmationCount = confirmationCount
        // reduce(into:) (last-wins), not Dictionary(uniqueKeysWithValues:),
        // which traps on a duplicate appName. The pre-extraction loop tolerated
        // duplicates silently; keep that (matches PowerAssertionDetector).
        matchers = patterns.reduce(into: [:]) { dict, pattern in
            dict[pattern.appName] = MeetingTitleMatcher(pattern: pattern)
        }
    }

    /// Single poll: check all windows against all patterns.
    ///
    /// Returns a `DetectedMeeting` only after `confirmationCount` consecutive
    /// positive detections for the same app.
    func checkOnce() -> DetectedMeeting? {
        let windows = windowListProvider()
        var hitsThisRound: Set<String> = []
        // Track first matching window per pattern for returning DetectedMeeting
        var firstMatch: [String: [String: Any]] = [:]

        for window in windows {
            for pattern in patterns {
                // Skip apps in cooldown (just handled a meeting)
                if let until = cooldownUntil[pattern.appName], Date() < until {
                    continue
                }
                // Only count each pattern once per poll (prevents over-counting
                // when multiple windows match the same app)
                guard !hitsThisRound.contains(pattern.appName) else { continue }

                if matchWindow(window, pattern: pattern) != nil {
                    hitsThisRound.insert(pattern.appName)
                    firstMatch[pattern.appName] = window
                    consecutiveHits[pattern.appName, default: 0] += 1
                }
            }
        }

        // Check if any pattern reached confirmation threshold
        for (appName, hits) in consecutiveHits {
            if hits >= confirmationCount, let window = firstMatch[appName],
               let pattern = patterns.first(where: { $0.appName == appName }) {
                // Title and origin by the production detectors' rule: one
                // distinct matching title is the meeting's own, more are not.
                // Only windows that pass the size check, like the one that
                // matched: a toast listed first must not name the meeting.
                let sized = windows.filter { Self.isLargeEnough($0, for: pattern) }
                return DetectedMeeting(
                    pattern: pattern,
                    selection: matchers[appName]?.selectWindowTitle(from: sized),
                    placeholderAppName: appName,
                    ownerName: window["kCGWindowOwnerName"] as? String ?? "",
                    windowPID: window["kCGWindowOwnerPID"] as? Int32 ?? 0,
                )
            }
        }

        // Reset counters for apps that had no hit this round
        for appName in consecutiveHits.keys where !hitsThisRound.contains(appName) {
            consecutiveHits[appName] = 0
        }

        return nil
    }

    /// Check if a previously detected meeting is still active.
    func isMeetingActive(_ meeting: DetectedMeeting) -> Bool {
        let windows = windowListProvider()
        for window in windows where matchWindow(window, pattern: meeting.pattern) != nil {
            return true
        }
        return false
    }

    /// Reset confirmation counters and start cooldown for the given app.
    func reset(appName: String? = nil) {
        consecutiveHits.removeAll()
        if let appName {
            cooldownUntil[appName] = Date().addingTimeInterval(cooldownDuration)
        }
    }

    // MARK: - Private

    /// Match a window dict against a meeting pattern. Returns the title if matched.
    private func matchWindow(_ window: [String: Any], pattern: AppMeetingPattern) -> String? {
        guard let owner = window["kCGWindowOwnerName"] as? String,
              pattern.ownerNames.contains(owner) else {
            return nil
        }

        guard let title = window["kCGWindowName"] as? String, !title.isEmpty else {
            return nil
        }

        guard Self.isLargeEnough(window, for: pattern) else { return nil }

        // Skip idle-tab titles before meeting classification (a Calendar-tab
        // title matches both), then require a meeting-pattern match.
        guard let matcher = matchers[pattern.appName] else { return nil }
        if matcher.isIdleTitle(title) { return nil }
        return matcher.isMeetingTitle(title) ? title : nil
    }

    /// The pattern's minimum window size; a window without bounds passes.
    private static func isLargeEnough(_ window: [String: Any], for pattern: AppMeetingPattern) -> Bool {
        guard let bounds = window["kCGWindowBounds"] as? [String: Any] else { return true }
        let width = bounds["Width"] as? CGFloat ?? 0
        let height = bounds["Height"] as? CGFloat ?? 0
        return width >= pattern.minWindowWidth && height >= pattern.minWindowHeight
    }

    /// Default window list provider using CGWindowListCopyWindowInfo.
    static func systemWindowList() -> [[String: Any]] {
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID,
        ) as? [[String: Any]] else {
            return []
        }
        return windowList
    }
}
