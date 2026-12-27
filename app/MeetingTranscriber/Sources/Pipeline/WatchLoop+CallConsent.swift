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

    /// Where the followed call of this app is filed: under the app's identity,
    /// unless another detection channel found the same app first.
    func consentKey(of app: AppMeetingPattern) -> String {
        if consentCalls[app.identity] != nil { return app.identity }
        return consentCalls.first { $0.value.meeting.pattern.isSameApp(as: app) }?.key ?? app.identity
    }

    func consentCall(in app: AppMeetingPattern) -> ConsentCall? {
        consentCalls[consentKey(of: app)]
    }

    /// Start following the call a question is about to be asked about. False,
    /// and nothing followed, when a detector that knows the calls sees none
    /// and nothing else keeps the meeting active.
    @discardableResult
    func followCall(of meeting: DetectedMeeting) -> Bool {
        let (active, calls) = presence(of: meeting)
        var ids: Set<String> = []
        if case let .ids(current) = calls {
            guard active else { return false }
            ids = current
        }
        consentCalls[consentKey(of: meeting.pattern)] = ConsentCall(meeting: meeting, callIDsSeen: ids)
        return true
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

    /// A per-call question answered with "no" or not at all. "Never" is not
    /// offered for a native call, so one that arrives anyway is a "no".
    func keepUnrecorded(_ meeting: DetectedMeeting, answer: ConsentAnswer) {
        let app = consentKey(of: meeting.pattern)
        if case .expired = answer {
            let askAgainAt = nowProvider().addingTimeInterval(consentPolicy.expiryCooldown)
            consentCalls[app]?.answer = .unanswered(askAgainAt: askAgainAt)
        } else {
            consentCalls[app]?.answer = .refused
        }
        logger.info("""
        Consent for \(meeting.pattern.appName, privacy: .public) resolved: \(String(describing: answer), privacy: .public); \
        not recording this call
        """)
    }

    /// The approved call to record now, if it is live on this poll. Its yes
    /// stays with it until the recorder runs, so a call silent just now is
    /// recorded once it is back, as long as it is not over (see
    /// `followConsentCalls`, which the loop runs first).
    func approvedCall() -> DetectedMeeting? {
        consentCalls.values.first { $0.answer == .granted && presence(of: $0.meeting).active }?.meeting
    }

    /// Asked once the recorder is ready, which can take a while: whether
    /// `meeting` may still be recorded. An approved call has to be the one that
    /// is live now; any other meeting must still need no answer.
    func mayStillRecord(_ meeting: DetectedMeeting) -> Bool {
        guard !meeting.pattern.requiresRecordingConsent else { return true }

        followConsentCalls()
        guard let call = consentCall(in: meeting.pattern) else { return recordsWithoutAsking(meeting) }

        return call.answer == .granted && presence(of: call.meeting).active
    }

    /// The recorder runs, so the question about this call is settled. Returns
    /// the call IDs seen since it was asked. A browser meeting settles nothing
    /// about a native call, not even one whose app has the browser's name.
    func takeStartedCall(_ meeting: DetectedMeeting) -> Set<String> {
        guard !meeting.pattern.requiresRecordingConsent else { return [] }

        return consentCalls.removeValue(forKey: consentKey(of: meeting.pattern))?.callIDsSeen ?? []
    }

    /// Keeps following the asked calls while the loop handles a meeting and does
    /// not poll: waiting for the recorder, recording, mixing, pausing after an
    /// error. Nil when there is none. Without it a call could end and the next
    /// one begin unseen, and take over its answer.
    ///
    /// A task beside the watch task, so cancelling that one does not reach it:
    /// the caller cancels it when the meeting is dealt with, and `stopAsking()`
    /// when watching ends before that.
    func followConsentCallsWhileBusy() -> Task<Void, Never>? {
        guard !consentCalls.isEmpty else { return nil }
        let follower = Task { [weak self] in
            while !Task.isCancelled, let interval = self?.pollInterval, let sleep = self?.sleepProvider {
                self?.followConsentCalls()
                do { try await sleep(interval) } catch { return }
                // Whoever cancels this needs the main actor, which a sleep that
                // returns without suspending would never give up.
                await Task.yield()
            }
        }
        consentFollower = follower
        return follower
    }

    /// Watching ends: nothing is left to ask, or to act on an answer.
    func stopAsking() {
        consentFollower?.cancel()
        consentFollower = nil
        declineParkedConsent()
    }

    /// A detector returns one meeting per poll, so apps the loop cannot act on
    /// right now are left out of it: those with a call already asked about, and,
    /// while a question about a native call is open, every app that asks first. Held back rather
    /// than skipped on return, because a skip resets the detector, which drops
    /// every app's confirmation count.
    private func holdBackWaitingApps() {
        let now = nowProvider()
        let canAsk = pendingQuestion == nil
        let canAskAboutNewCall = canAsk || isBrowserQuestionOpen
        let waiting = consentCalls.values.filter { !(canAsk && $0.isDueAgain(at: now)) }.map(\.meeting.pattern)
        detector.holdBack { [denyListStore] app in
            waiting.contains { $0.isSameApp(as: app) }
                || (!canAskAboutNewCall && !app.requiresRecordingConsent && denyListStore.asksFirst(app))
        }
    }

    private var isBrowserQuestionOpen: Bool {
        pendingQuestion.map { $0.call == nil } ?? false
    }

    /// Whether the open question makes way for one about `meeting`. A browser
    /// question stays open for minutes and is asked again and again, on any page
    /// that holds a connection; a call could begin and end behind it unasked.
    /// Only a call not asked about yet: asking again waits its turn, or a call
    /// nobody answers about would keep the browser's question off the screen.
    func takesBrowserQuestionsPlace(_ meeting: DetectedMeeting) -> Bool {
        isBrowserQuestionOpen && !meeting.pattern.requiresRecordingConsent && consentCall(in: meeting.pattern) == nil
    }

    /// Take the open browser question back, with no cooldown: the meeting is
    /// asked about again once the slot is free. False, and nothing changed, when
    /// it has just been answered.
    func withdrawBrowserQuestion() -> Bool {
        guard let app = pendingQuestion?.app, notifier.resolveBrowserConsent(granted: false) else { return false }

        // In the same main-actor stretch, so the task drops that answer.
        consentTask?.cancel()
        clearConsentState()
        logger.info("Question about the meeting in \(app, privacy: .public) makes way for a call")
        return true
    }

    private func forgetEndedCall(_ app: String) {
        guard let call = consentCalls[app], call.answer == .pending else {
            consentCalls[app] = nil
            return
        }
        logger.info("Call in \(call.meeting.pattern.appName, privacy: .public) ended, withdrawing the question")
        withdrawCallQuestion()
    }

    /// Take the open question about a native call back, which is no answer
    /// about the call: it leaves no "no" and no quiet period behind. False when
    /// no such question is open.
    @discardableResult
    func withdrawCallQuestion() -> Bool {
        guard let app = consentCalls.first(where: { $0.value.answer == .pending })?.key else { return false }

        consentCalls[app] = nil
        // Cancelled first, so the task drops the answer the next line gives it.
        consentTask?.cancel()
        _ = notifier.resolveBrowserConsent(granted: false)
        pendingQuestion = nil
        consentTask = nil
        return true
    }
}
