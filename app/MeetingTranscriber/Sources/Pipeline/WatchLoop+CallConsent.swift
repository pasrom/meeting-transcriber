import Core
import Detection
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoopConsent")

/// An answer to "Record this?" is about one call, in a native app that asks
/// first as in a browser, so the loop follows that call until it ends.
extension WatchLoop {
    /// How long after a prompt nobody answered the same call is asked about
    /// again. Short, because silence is not a refusal: the user was away from
    /// the screen (issue #543). Independent of
    /// `NotificationManager.consentPromptTimeout`, which is how long a single
    /// question stays open.
    static let unansweredPause: TimeInterval = 60
    /// How long an answer holds in a browser while the meeting it is about goes
    /// on. A browser holds one assertion or one microphone for all its pages, so
    /// a page left open hides the meeting joined next to it: a "no" without a
    /// limit would lose that meeting without a word, and a yes waiting for
    /// another recording to end would record it unasked. A native app's answer
    /// has no such limit.
    nonisolated static let browserAnswerLasts: TimeInterval = 600
    /// How long a browser has to be inactive before a call in it that nobody
    /// said yes to has ended. Longer than a recording waits, and no setting: a
    /// page that connects again and again would be asked about each time.
    nonisolated static let browserCallGap: TimeInterval = 60
    /// How many starts of an approved browser recording may fail in a row, each
    /// with a notification, before the user is asked again. A page can hold its
    /// connection for hours.
    static let browserStartAttempts = 3

    /// A call that was asked about and whose recording has not started.
    struct ConsentCall {
        enum Answer: Equatable {
            /// The question is open.
            case pending
            /// Approved, waiting for the loop: another meeting may be recording.
            case granted
            case refused
            case unanswered
        }

        private(set) var meeting: DetectedMeeting
        /// The detector that found the call says whether it goes on, also in a
        /// loop that took the call over: a new one judges it by the choice of
        /// now, and to that a call whose app was turned off meanwhile is over.
        private(set) var detector: any MeetingDetecting
        var callIDsSeen: Set<String>
        var answer = Answer.pending
        var graceStart: Date?
        /// From when the call is asked about again if it still goes on; nil for
        /// not at all.
        var askAgainAt: Date?
        /// Whether a pause of a declined call has been logged.
        var hasLoggedPause = false
        /// How many recordings of the approved call failed to start.
        var failedStarts = 0

        /// How long the call has to be inactive to have ended. An approved one
        /// goes by the rule that ends a recording.
        func gap(endingRecording grace: TimeInterval) -> TimeInterval {
            meeting.pattern.requiresRecordingConsent && answer != .granted ? WatchLoop.browserCallGap : grace
        }

        func found(again meeting: DetectedMeeting, by detector: any MeetingDetecting) -> Self {
            var call = self
            call.meeting = meeting
            call.detector = detector
            return call
        }

        func isDueAgain(at now: Date) -> Bool {
            askAgainAt.map { now >= $0 } ?? false
        }

        /// Whether the answer about this call is also the answer about a
        /// meeting of `app`. A browser is found by the name of its process,
        /// which can be the name of a native app: the page settles nothing
        /// about that app's calls, while a "no" to the call also covers the page.
        func covers(_ app: AppMeetingPattern) -> Bool {
            let own = meeting.pattern
            guard own.requiresRecordingConsent else {
                // Nor does the call of a process that only has the app's name.
                return own.isSameApp(as: app)
                    && (own.identity != app.identity || own.isFromUnknownProcess == app.isFromUnknownProcess)
            }
            return app.requiresRecordingConsent && own.identity == app.identity
        }
    }

    /// Where the followed call of this app is filed: under the app's identity,
    /// unless another detection channel found the same app first. A browser's
    /// is kept apart from a native app of the same name.
    func consentKey(of app: AppMeetingPattern) -> String {
        if app.requiresRecordingConsent { return Self.browserKey(of: app) }
        if app.isFromUnknownProcess { return "unknown \(app.identity)" }
        if consentCalls[app.identity] != nil { return app.identity }
        return consentCalls.first { $0.value.covers(app) }?.key ?? app.identity
    }

    nonisolated private static func browserKey(of app: AppMeetingPattern) -> String {
        "browser \(app.identity)"
    }

    func consentCall(in app: AppMeetingPattern) -> ConsentCall? {
        consentCalls[consentKey(of: app)] ?? consentCalls.values.first { $0.covers(app) }
    }

    /// The calls the user said no to, or nothing about, that still go on, for a
    /// loop that takes this one's place. An open question is no answer, and a
    /// yes whose recording never started is not carried over.
    package var answeredCalls: AnsweredCalls {
        AnsweredCalls(calls: consentCalls.filter { [.refused, .unanswered].contains($0.value.answer) })
    }

    /// For a loop stopped in favour of a recording started by hand: keep
    /// following the answered calls until another loop takes them over. The
    /// recording can outlast a call, and the next one must be asked about; after
    /// the fact the two cannot be told apart. Ends with the last of the calls, or
    /// when this loop is released.
    package func followAnsweredCalls() {
        consentCalls = answeredCalls.calls
        _ = followConsentCallsWhileBusy(endsWithLastCall: true)
    }

    package struct AnsweredCalls {
        var calls: [String: ConsentCall] = [:]

        package init() {}

        init(calls: [String: ConsentCall]) {
            self.calls = calls
        }

        /// These answers and `later` ones, which count where both know a call.
        package func updated(with later: Self) -> Self {
            Self(calls: calls.merging(later.calls) { $1 })
        }

        /// Counts a browser call the user stopped recording as declined.
        package mutating func decline(_ call: CallLeftAlone, foundBy detector: any MeetingDetecting, at now: Date) {
            calls[WatchLoop.browserKey(of: call.meeting.pattern)] = ConsentCall(
                meeting: call.meeting, detector: detector, callIDsSeen: call.callIDsSeen, answer: .refused,
                askAgainAt: now.addingTimeInterval(WatchLoop.browserAnswerLasts),
            )
        }
    }

    /// What the detector finds on this poll. The detector of a loop that took
    /// calls over checks who signed a process anew, and can take an app for
    /// unknown that was known, or the other way round. The answer about the
    /// call its process holds stays with it then, or a call just declined would
    /// be recorded, or asked about again, as another one.
    func findMeeting() -> DetectedMeeting? {
        guard let found = detector.checkOnce() else { return nil }
        let asked = consentCalls.first { _, call in
            [.refused, .unanswered].contains(call.answer) && call.meeting.windowPID == found.windowPID
                && call.meeting.pattern.identity == found.pattern.identity && !call.meeting.pattern.requiresRecordingConsent
                && call.meeting.pattern.isFromUnknownProcess != found.pattern.isFromUnknownProcess
        }
        guard let asked, !found.pattern.requiresRecordingConsent, consentCalls[consentKey(of: found.pattern)] == nil else { return found }

        consentCalls[asked.key] = nil
        consentCalls[consentKey(of: found.pattern)] = asked.value.found(again: found, by: detector)
        logger.info("The check of who signed \(found.pattern.appName, privacy: .public) came out differently; the answer about its call stays")
        return found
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
        consentCalls[consentKey(of: meeting.pattern)] = ConsentCall(meeting: meeting, detector: detector, callIDsSeen: ids)
        return true
    }

    /// Forget the calls that ended, and take back what was asked or answered
    /// about them. A call has ended when a recording of it would have: inactive
    /// for the grace period, or replaced by a call with another ID; see
    /// `browserCallGap` for the exception. Then tell
    /// the detector which apps to leave out of this poll; a call nobody
    /// answered about comes back once it is due to be asked again. It is never
    /// forgotten while it goes on, so turning the app's switch off cannot turn
    /// silence into a recording.
    func followConsentCalls() {
        for (app, var call) in consentCalls {
            let (active, calls) = presence(of: call.meeting, judgedBy: call.detector)
            let now = nowProvider()
            let decision = WatchLoopEndPolicy.step(
                config: WatchLoopEndConfig(maxDuration: .infinity, endGracePeriod: call.gap(endingRecording: endGracePeriod)),
                now: now, startTime: now, graceStart: call.graceStart,
                meetingActive: active, callIDsSeen: call.callIDsSeen, currentCalls: calls,
            )
            guard case let .continuePolling(graceStart) = decision else {
                forgetEndedCall(app)
                continue
            }
            if call.answer == .granted, call.isDueAgain(at: now) {
                consentCalls[app] = nil
                logger.info("The yes to \(call.meeting.pattern.appName, privacy: .public) waited too long, asking again")
                continue
            }
            if call.answer == .refused, call.graceStart != nil, graceStart == nil, !call.hasLoggedPause {
                call.hasLoggedPause = true
                logger.info("""
                \(call.meeting.pattern.appName, privacy: .public) is active again after a short gap: \
                taken for the call that was declined, so not asked about
                """)
            }
            call.graceStart = graceStart
            if case let .ids(ids) = calls { call.callIDsSeen.formUnion(ids) }
            consentCalls[app] = call
        }
        holdBackWaitingApps()
    }

    /// A question answered with "no" or not at all. "Never" is not offered for
    /// a native call, so one that arrives anyway is a "no".
    func keepUnrecorded(_ meeting: DetectedMeeting, answer: ConsentAnswer) {
        let app = consentKey(of: meeting.pattern)
        let isUnanswered = answer == .expired
        let pause: TimeInterval? = if isUnanswered {
            Self.unansweredPause
        } else {
            meeting.pattern.requiresRecordingConsent ? Self.browserAnswerLasts : nil
        }
        consentCalls[app]?.answer = isUnanswered ? .unanswered : .refused
        consentCalls[app]?.askAgainAt = pause.map { nowProvider().addingTimeInterval($0) }
        // One line covers the whole quiet spell that follows, so this is where
        // "why is it not asking" gets answered (issue #814).
        logger.info("""
        Consent for \(meeting.pattern.appName, privacy: .public) resolved: \(String(describing: answer), privacy: .public); \
        not recording this call\(pause.map { ", asking again in \(Int($0)) s if it goes on" } ?? "", privacy: .public)
        """)
    }

    /// A yes, which waits for the loop: another meeting may be recording. A call
    /// silent at this moment may only have dropped out, so the yes waits for it
    /// as long as the call is followed.
    func keepApproved(_ meeting: DetectedMeeting) {
        let app = consentKey(of: meeting.pattern)
        consentCalls[app]?.answer = .granted
        consentCalls[app]?.askAgainAt = meeting.pattern.requiresRecordingConsent
            ? nowProvider().addingTimeInterval(Self.browserAnswerLasts) : nil
    }

    /// A recording failed. If it is the start of an approved browser meeting
    /// that failed once too often, treat the question as unanswered.
    func countFailedStart(of meeting: DetectedMeeting) {
        let app = consentKey(of: meeting.pattern)
        guard meeting.pattern.requiresRecordingConsent, consentCalls[app]?.answer == .granted else { return }
        consentCalls[app]?.failedStarts += 1
        guard let failed = consentCalls[app]?.failedStarts, failed >= Self.browserStartAttempts else { return }
        consentCalls[app]?.answer = .unanswered
        consentCalls[app]?.askAgainAt = nowProvider().addingTimeInterval(Self.unansweredPause)
        logger.info("""
        The recording of \(meeting.pattern.appName, privacy: .public) failed to start \(failed) times; \
        not trying again, asking again in \(Int(Self.unansweredPause)) s if the call goes on
        """)
    }

    /// The approved call to record now, if it is live on this poll. Its yes
    /// stays with it until the recorder runs, so a call silent just now is
    /// recorded once it is back, as long as it is not over (see
    /// `followConsentCalls`, which the loop runs first).
    func approvedCall() -> DetectedMeeting? {
        consentCalls.values.first { $0.answer == .granted && presence(of: $0.meeting, judgedBy: $0.detector).active }?.meeting
    }

    /// Asked once the recorder is ready, which can take a while: whether
    /// `meeting` may still be recorded. An approved call has to be the one that
    /// is live now; any other meeting must still need no answer.
    func mayStillRecord(_ meeting: DetectedMeeting) -> Bool {
        followConsentCalls()
        guard let call = consentCalls[consentKey(of: meeting.pattern)] else { return recordsWithoutAsking(meeting) }

        return call.answer == .granted && presence(of: call.meeting, judgedBy: call.detector).active
    }

    /// The recorder runs, so the question about this call is settled. Returns
    /// the call IDs seen since it was asked. A browser meeting settles nothing
    /// about a native call, not even one whose app has the browser's name.
    func takeStartedCall(_ meeting: DetectedMeeting) -> Set<String> {
        consentCalls.removeValue(forKey: consentKey(of: meeting.pattern))?.callIDsSeen ?? []
    }

    /// Keeps following the asked calls while the loop handles a meeting and does
    /// not poll: waiting for the recorder, recording, mixing, pausing after an
    /// error. Nil when there is none. Without it a call could end and the next
    /// one begin unseen, and take over its answer.
    ///
    /// A task beside the watch task, so cancelling that one does not reach it:
    /// the caller cancels it when the meeting is dealt with, and `stopAsking()`
    /// when watching ends before that.
    func followConsentCallsWhileBusy(endsWithLastCall: Bool = false) -> Task<Void, Never>? {
        guard !consentCalls.isEmpty else { return nil }
        let follower = Task { [weak self] in
            while !Task.isCancelled, let interval = self?.pollInterval, let sleep = self?.sleepProvider {
                self?.followConsentCalls()
                if endsWithLastCall, self?.consentCalls.isEmpty != false { return }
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
        withdrawQuestion()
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
        let waiting = consentCalls.values.filter { !(canAsk && $0.isDueAgain(at: now)) }
        detector.holdBack { [denyListStore] app in
            waiting.contains { $0.covers(app) }
                || (!canAskAboutNewCall && !app.requiresRecordingConsent
                    && (app.isFromUnknownProcess || denyListStore.asksFirst(app)))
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

    /// Take the open browser question back: the meeting is asked about again
    /// once the slot is free. False, and nothing changed, when it has just been
    /// answered.
    func withdrawBrowserQuestion() -> Bool {
        guard let app = pendingQuestion?.app, notifier.resolveBrowserConsent(granted: false) else { return false }

        // In the same main-actor stretch, so the task drops that answer.
        consentTask?.cancel()
        clearConsentState()
        for (key, call) in consentCalls where call.answer == .pending && call.meeting.pattern.requiresRecordingConsent {
            consentCalls[key] = nil
        }
        logger.info("Question about the meeting in \(app, privacy: .public) makes way for a call")
        return true
    }

    private func forgetEndedCall(_ app: String) {
        guard let call = consentCalls[app] else { return }
        let name = call.meeting.pattern.appName
        guard call.answer == .pending else {
            consentCalls[app] = nil
            logger.info("Call in \(name, privacy: .public) ended, and the answer about it with it")
            return
        }
        logger.info("Call in \(name, privacy: .public) ended, withdrawing the question")
        withdrawQuestion()
    }

    /// Take the open question back, if there is one: when its call has ended,
    /// and in `stopAsking()`, where it would sit in Notification Center for the rest
    /// of its timeout. That is no answer: it leaves no "no" behind, and the
    /// next watch session asks about the call again.
    func withdrawQuestion() {
        guard let app = consentCalls.first(where: { $0.value.answer == .pending })?.key else { return }

        consentCalls[app] = nil
        // Cancelled first, so the task drops the answer the next line gives it.
        consentTask?.cancel()
        _ = notifier.resolveBrowserConsent(granted: false)
        pendingQuestion = nil
        consentTask = nil
    }
}
