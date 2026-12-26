import Core
import Detection
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoopConsent")

/// Recording-consent gate, split out of `WatchLoop` to keep its body under the
/// line-length cap. Two kinds of meeting reach it: a pattern with
/// `requiresRecordingConsent` (browser meetings, issue #503), and a native app
/// the user set to ask first, whose answer is about one call (see
/// `WatchLoop+CallConsent.swift`). Other native meetings auto-start.
///
/// The answer is awaited in its own task rather than inline in the poll loop
/// (issue #543). Inline, `detector.checkOnce()` was not called at all while a
/// prompt was open — up to `NotificationManager.consentPromptTimeout` of not
/// looking, during which a Teams or Zoom call that needs no consent went
/// unnoticed. Google Meet raises the same WebRTC assertion on a page you cannot
/// even join, so a stale link was enough to freeze native detection for a
/// minute.
extension WatchLoop {
    /// The app the open question is about.
    package var pendingConsentApp: String? {
        pendingQuestion?.app
    }

    /// Whether `meeting` may be recorded without the user being asked.
    func recordsWithoutAsking(_ meeting: DetectedMeeting) -> Bool {
        // A call that was asked about keeps to that, even if the app's switch
        // is turned off while it goes on.
        !meeting.pattern.requiresRecordingConsent
            && consentCall(in: meeting.pattern) == nil
            && !denyListStore.asksFirst(meeting.pattern)
    }

    /// Whether this meeting has to wait for the user instead of recording now.
    /// Returns immediately in every case.
    ///
    /// True also covers "we are already asking about this app" and "a recent
    /// decline still suppresses the question" — both reasons to skip the
    /// meeting, neither a reason to ask again.
    func requestConsentIfNeeded(for meeting: DetectedMeeting) -> Bool {
        guard !recordsWithoutAsking(meeting) else { return false }
        // One question at a time. The WebRTC assertion re-detects the same call
        // every poll, so without this the loop would post a fresh prompt every
        // few seconds while the first one is still on screen.
        guard pendingQuestion == nil || takesBrowserQuestionsPlace(meeting) else { return true }

        let app = meeting.pattern.appName
        // An asked call is asked about again only after nobody answered.
        guard consentCall(in: meeting.pattern)?.isDueAgain(at: nowProvider()) ?? true else { return true }
        let isBrowser = meeting.pattern.requiresRecordingConsent
        // The cooldowns are the browser's; a native answer lasts as long as its call.
        let decision = isBrowser
            ? consentPolicy.decision(app: app, now: nowProvider(), isDenied: denyListStore.isDenied(app))
            : denyListStore.isDenied(app) ? .denied : .ask
        guard case .ask = decision else {
            detector.reset(appName: app) // re-detect after the debounce
            return true
        }

        // A call gone since the poll that found it: the next one would be taken for it.
        if !isBrowser, !followCall(of: meeting) { return true }
        if pendingQuestion != nil, !withdrawBrowserQuestion() {
            // Not taken back: its answer is already on the way, and lands first.
            consentCalls[consentKey(of: meeting.pattern)] = nil
            return true
        }
        pendingQuestion = ConsentQuestion(app: app, call: isBrowser ? nil : meeting.pattern)
        logger.info("\(isBrowser ? "Browser meeting" : "Call", privacy: .public) in \(app, privacy: .public) detected, asking for consent")
        // `app` is already the concrete browser: a browser meeting is carried
        // under the process that held the assertion, so the debounce above and
        // the name below refer to the same one browser. `ownerName` is kept as
        // the source with a fallback because it is the value the detector read
        // straight off the assertion, and an empty identity would otherwise
        // produce a prompt naming nothing at all.
        let browserName = meeting.ownerName.isEmpty ? app : meeting.ownerName
        consentTask = Task { [weak self] in
            guard let self else { return }
            let answer = await notifier.askToRecord(
                title: isBrowser ? "Record browser meeting?" : "Record this call?",
                body: isBrowser ? "A meeting is active in \(browserName)." : "A call is active in \(meeting.pattern.nameInSettings).",
                offersNever: isBrowser,
            )
            // Cancelled: the call ended and the question was taken back.
            guard !Task.isCancelled else { return }
            finishConsent(for: meeting, answer: answer)
        }
        return true
    }

    /// Take the approved browser meeting, if any, clearing it. The poll loop is
    /// the only caller: recordings start there and nowhere else, so two of them
    /// cannot overlap.
    func takeApprovedConsentMeeting() -> DetectedMeeting? {
        defer { approvedConsentMeeting = nil }
        return approvedConsentMeeting
    }

    /// Answer the parked prompt from the menu-bar items that mirror it. They
    /// name the question they showed: it can have been answered or replaced
    /// since, and a yes to one question is no answer to the next.
    /// Routed through the notifier like an answer to the notification itself,
    /// so `finishConsent` runs (and logs) the same way either way; a "no" here
    /// is a decline with its full cooldown, not an expiry. Returns whether that
    /// question was still waiting.
    @discardableResult
    package func answerParkedConsent(granted: Bool, to question: ConsentQuestion.ID) -> Bool {
        guard pendingQuestion?.id == question else {
            logger.info("Answer from the menu dropped: its question is no longer open")
            return false
        }
        return notifier.resolveBrowserConsent(granted: granted)
    }

    /// Answer a parked prompt as a decline, for `stop()`. Routed through the
    /// notifier so the real prompt's parked continuation completes; without it
    /// the question would linger for the rest of its timeout. A question about
    /// a native call is only taken back: a decline would start the browser's
    /// quiet period, and the next session has to ask about the call again.
    func declineParkedConsent() {
        guard !withdrawCallQuestion(), pendingQuestion != nil else { return }
        _ = notifier.resolveBrowserConsent(granted: false)
        // Cleared regardless of whether anything was waiting: a notifier with
        // no coordinator behind it never resolves, and a prompt stuck
        // "pending" forever would silence every future question.
        clearConsentState()
    }

    /// Land the user's answer. Main-actor isolated like the rest of
    /// `WatchLoop`, so it cannot race the poll loop's reads.
    private func finishConsent(for meeting: DetectedMeeting, answer: ConsentAnswer) {
        let app = meeting.pattern.appName
        clearConsentState()

        guard answer.isGranted else {
            // The cooldowns below are the browser's. A native call's answer
            // lasts as long as the call.
            if !meeting.pattern.requiresRecordingConsent {
                keepUnrecorded(meeting, answer: answer)
                return
            }
            // A refusal and a prompt nobody saw are different facts, and the
            // cooldown treats them differently: ten minutes of quiet after a
            // no, one minute after silence. Never is a third fact and outlives
            // both, and takes no cooldown of its own.
            switch answer {
            case .expired:
                consentPolicy.recordExpiry(app: app, now: nowProvider())

            case .never:
                // No decline cooldown alongside it. The denial already
                // suppresses, and a cooldown would outlive a Settings "Remove"
                // by up to ten minutes, so undoing a mistaken Never would
                // silently keep doing nothing.
                denyListStore.deny(app)

            default:
                consentPolicy.recordDecline(app: app, now: nowProvider())
            }
            // One line covers the whole quiet spell that follows: the gate
            // skips the call silently until the suppression ends, so this is
            // where "why is it not asking" gets answered (issue #814).
            let now = nowProvider()
            let quiet = Self.quietPeriod(
                consentPolicy.decision(app: app, now: now, isDenied: denyListStore.isDenied(app)), now: now,
            )
            logger.info("""
            Consent for \(app, privacy: .public) resolved: \(String(describing: answer), privacy: .public); \
            not asking again \(quiet, privacy: .public)
            """)
            detector.reset(appName: app)
            return
        }
        logger.info("Consent for \(app, privacy: .public) resolved: granted")
        // Minutes can pass between prompt and click, and watching may have been
        // switched off in between — recording then would be recording without
        // having been asked to watch at all.
        guard isActive else {
            logger.info("Consent granted for \(app, privacy: .public) after watching stopped — ignoring")
            return
        }
        // A native call silent at this moment may only have dropped out: the
        // yes waits for it as long as the call is followed.
        guard meeting.pattern.requiresRecordingConsent else {
            consentCalls[consentKey(of: meeting.pattern)]?.answer = .granted
            return
        }
        // The call itself may also have ended while the question sat there.
        guard detector.isMeetingActive(meeting) else {
            detector.reset(appName: app)
            return
        }
        approvedConsentMeeting = meeting
    }

    /// How long the gate stays quiet after a non-granted answer, for the log.
    /// A duration, not a `Date`: its description is UTC, which next to local
    /// log timestamps reads as already over.
    private static func quietPeriod(_ decision: BrowserConsentPolicy.Decision, now: Date) -> String {
        switch decision {
        case let .suppressed(until): "for \(Int(until.timeIntervalSince(now).rounded())) s"
        case .denied: "for this app (Never for this app)"
        case .ask: "before the next detection"
        }
    }
}
