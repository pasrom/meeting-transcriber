import Core
import Detection
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoopConsent")

/// "Ask before recording" for native apps: the answer is about one call, so the
/// loop follows that call until it ends. Browser meetings keep
/// `BrowserConsentPolicy`'s cooldowns and never appear here.
extension WatchLoop {
    /// A call that was asked about and whose recording has not started.
    struct ConsentCall {
        enum Answer: Equatable {
            /// The question is open.
            case pending
            /// Approved, waiting for the loop: another meeting may be recording.
            case granted
            /// "No": not asked again while this call goes on.
            case refused
            /// Nobody answered: asked again from this instant if the call goes on.
            case unanswered(askAgainAt: Date)
        }

        let meeting: DetectedMeeting
        var callIDsSeen: Set<String>
        var answer = Answer.pending
        var graceStart: Date?

        /// Whether nobody answered and the wait before asking again is over.
        func isDueAgain(at now: Date) -> Bool {
            if case let .unanswered(askAgainAt) = answer { return now >= askAgainAt }
            return false
        }
    }

    /// Start following the call a question is about to be asked about.
    func followCall(of meeting: DetectedMeeting) {
        var ids: Set<String> = []
        if case let .ids(current) = detector.activeCalls(meeting) { ids = current }
        consentCalls[meeting.pattern.appName] = ConsentCall(meeting: meeting, callIDsSeen: ids)
    }

    /// Forget the calls that ended, and take back what was asked or answered
    /// about them. A call has ended when a recording of it would have: inactive
    /// for the grace period, or replaced by a call with another ID. Then tell
    /// the detector which apps to leave out of this poll; a call nobody
    /// answered about comes back once it is due to be asked again. It is never
    /// forgotten while it goes on, so turning the app's switch off cannot turn
    /// silence into a recording.
    func followConsentCalls() {
        for (app, var call) in consentCalls {
            let (active, calls) = presence(of: call.meeting)
            let now = nowProvider()
            let decision = WatchLoopEndPolicy.step(
                config: WatchLoopEndConfig(maxDuration: .infinity, endGracePeriod: endGracePeriod),
                now: now, startTime: now, graceStart: call.graceStart,
                meetingActive: active, callIDsSeen: call.callIDsSeen, currentCalls: calls,
            )
            guard case let .continuePolling(graceStart) = decision else {
                forgetEndedCall(app)
                continue
            }
            call.graceStart = graceStart
            if case let .ids(ids) = calls { call.callIDsSeen.formUnion(ids) }
            consentCalls[app] = call
        }
        holdBackWaitingApps()
    }

    /// A per-call question answered with "no", "never", or not at all.
    func keepUnrecorded(_ app: String, answer: ConsentAnswer) {
        switch answer {
        case .never:
            denyListStore.deny(app)
            consentCalls[app] = nil

        case .expired:
            let askAgainAt = nowProvider().addingTimeInterval(consentPolicy.expiryCooldown)
            consentCalls[app]?.answer = .unanswered(askAgainAt: askAgainAt)

        default:
            consentCalls[app]?.answer = .refused
        }
        logger.info("""
        Consent for \(app, privacy: .public) resolved: \(String(describing: answer), privacy: .public); \
        not recording this call
        """)
    }

    /// Keeps following the asked calls while the loop is busy mixing a
    /// recording and does not poll; nil when there is none. Without it a call
    /// could end and the next one begin unseen, and take over its answer.
    func followConsentCallsWhileBusy() -> Task<Void, Never>? {
        guard !consentCalls.isEmpty else { return nil }
        return Task { [weak self] in
            while !Task.isCancelled, let self {
                followConsentCalls()
                try? await sleepProvider(pollInterval)
            }
        }
    }

    /// A detector returns one meeting per poll, so apps the loop cannot act on
    /// right now are left out of it: those with a call already asked about, and,
    /// while a question is open, every app that asks first. Held back rather
    /// than skipped on return, because a skip resets the detector, which drops
    /// every app's confirmation count.
    private func holdBackWaitingApps() {
        let now = nowProvider()
        let canAsk = pendingConsentApp == nil
        var apps = Set(consentCalls.filter { !(canAsk && $0.value.isDueAgain(at: now)) }.keys)
        if !canAsk { apps.formUnion(denyListStore.appsAskingFirst) }
        detector.holdBack(apps)
    }

    private func forgetEndedCall(_ app: String) {
        let answer = consentCalls.removeValue(forKey: app)?.answer
        if answer == .pending, pendingConsentApp == app {
            logger.info("Call in \(app, privacy: .public) ended, withdrawing the question")
            // Cancelled first, so the task drops the answer the next line gives it.
            consentTask?.cancel()
            _ = notifier.resolveBrowserConsent(granted: false)
            pendingConsentApp = nil
            consentTask = nil
        }
        // A yes is for the call it was asked about, never for the next one.
        if answer == .granted, approvedConsentMeeting?.pattern.appName == app {
            approvedConsentMeeting = nil
        }
    }
}
