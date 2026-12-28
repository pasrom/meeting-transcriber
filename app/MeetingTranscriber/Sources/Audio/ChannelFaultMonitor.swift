import AudioTapLib
import Foundation

/// What is wrong with one capture channel, as opposed to what it happens to be
/// carrying.
/// The raw values are the `/state` wire names. They are the case names, so a
/// Swift rename would change the automation surface silently; `ChannelFaultMonitorTests`
/// pins them for that reason.
package enum ChannelFault: String, Equatable {
    /// Nothing arrives from this channel any more, or ever did.
    ///
    /// Both halves of that are real and the second is the common one: the
    /// monitor falls back to the elapsed time when no buffer ever arrived, so a
    /// capture whose aggregate was created, started with `noErr` and never ran
    /// its IOProc lands here (issue #693) alongside one that delivered and then
    /// stopped. Causes, none of them established for a given report: the tap
    /// never started, the tap died, the device was unplugged, or the permission
    /// went away mid-recording. Anything copied from here into a user-facing
    /// message has to keep that open, which is what
    /// `ChannelFaultMessageTests` pins.
    case noBuffers

    /// Buffers keep arriving and every sample in them is zero. The transport is
    /// healthy; the device or the system muted the signal in front of it.
    case digitalSilence

    /// The capture was abandoned for good after a device change (issue #588).
    /// Terminal in a way the other two are not: the track is gone for the rest
    /// of the recording and only restarting the app brings it back.
    case gaveUp

    /// The opt-in silent-track watchdog rebuilt the app tap and the rebuilds
    /// did not bring non-zero samples back, so it stopped trying (issue #672).
    /// A silence report with one more fact in it: the automatic remedy has
    /// been tried. The channel is still capturing, which is what keeps this
    /// apart from `gaveUp`.
    case rebuildsExhausted

    /// The microphone went without a buffer for the capture layer's whole
    /// budget, across restarts and rebuilds of its engine, and was released
    /// (issues #724, #706). Unlike `gaveUp` nothing is stuck: a device change
    /// brings it back, which is what the message has to say.
    case stalled

    /// Buffers keep arriving and carry energy, but for the sensor's whole
    /// window nearly all of it sat below one 16-bit step, a floor rather than
    /// the call (issue #699). App channel only, from `AppNoiseFloorSensor`. Reported like
    /// `digitalSilence` and in its place: a tap of a silent meeting app
    /// delivers exact zeros, which are that report's, so a floor that never
    /// rises says the tap is not reading the meeting app at all.
    case noiseFloor

    /// The microphone keeps delivering, but its delivery watch found it
    /// delivering from another device or at a rate its engine was not
    /// started for, rebuilt it to its limit, and it still does (issue
    /// #1107). The channel still records, unlike `gaveUp`; what it records
    /// may play at the wrong speed and run too long.
    case deliveryUnrecovered

    /// The app track has never delivered a buffer while another process runs
    /// microphone and playback at once, as a call does: the recording is most
    /// likely of the wrong app (issue #1148). App channel only, and reported
    /// at once, since the capture layer asked twice before it said so.
    case missesRunningCall

    /// Audio arrives but could not be saved, because the disk is full.
    /// Writing is tried again with every buffer, so it can
    /// go on once there is space; what was lost by then is silence.
    case diskFull

    /// Like `diskFull`, for any other error of the write.
    case writeFailed

    /// The recording's file is the problem, not the channel. A disk usually
    /// fails both tracks at once, and that is one piece of news.
    package var isWriteFailure: Bool {
        self == .diskFull || self == .writeFailed
    }
}

/// Decides whether one capture channel has failed, from what the capture layer
/// reports per buffer rather than from a polled level.
///
/// Kept apart from `ChannelHealthMonitor` on purpose. That one answers "is this
/// channel unusually quiet compared to the other", which is the right question
/// for the menu-bar tint and the wrong one for a notification: a microphone
/// whose owner is listening rather than talking is quiet, and telling them so
/// every ninety seconds is what issue #614 is about. This one answers "is this
/// channel still delivering", which a level cannot express, and which is the
/// same question in a browser meeting as in a native one because it never looks
/// at the meeting app.
///
/// Two properties matter for how it is fed:
///
/// - It reads ages, not tick counts. The published level stays fresh for 500 ms
///   while the controller polls every 100 ms, so a single buffer would be
///   counted about five times; anything counted up there measures the poll
///   cadence, not the channel.
/// - It is evaluated on every tick, not when some other state machine reaches
///   an edge. `ChannelHealthMonitor` latches its episode and only clears it
///   when the silent side climbs back over the speech threshold, which a dead
///   channel never does, so a decision taken at that edge is taken exactly once
///   and can never be revisited.
package struct ChannelFaultMonitor {
    /// How long a channel must be in the failed state before it is reported.
    /// Shares the user-facing "Warn after" setting with the tint, so there is
    /// one number to reason about rather than two.
    let window: TimeInterval

    /// A channel fails once per recording as far as the user is concerned. The
    /// failure modes escalate into each other (a device that stops delivering
    /// was usually delivering zeroes first), and reporting each step is the
    /// repetition this whole change exists to remove.
    private var reportedSilence = false

    /// Tracked apart from the silence report because the two are not the same
    /// news. A give-up says the channel is not coming back without a restart,
    /// which the silence message cannot say, so it is still worth reporting
    /// after one; the reverse is not, so a give-up ends silence reporting for
    /// this channel. Keeping both here is the point: as two latches in two
    /// functions the precedence was written down nowhere, and the order the
    /// two failures happened to arrive in decided whether the user heard about
    /// the channel twice or the state showed no fault at all.
    private var reportedGiveUp = false
    /// The delivery watch's stop was reported; it is never cleared, so once.
    private var reportedDeliveryUnrecovered = false
    /// A failed write was reported; never cleared, so once.
    private var reportedWriteFailure = false
    private var reportedMissedCall = false

    /// Where the watchdog give-up's report stands. Its own state for the same
    /// reason the give-up has a latch: it says something the silence report
    /// cannot, that rebuilding was tried and failed, so it is still worth
    /// reporting after one. Once reported it ends digital-silence reporting
    /// for the channel; buffers stopping later and a later capture give-up
    /// (`gaveUp`) are still news. The watchdog itself never gives up twice in
    /// a recording, so there is no second report to arm for.
    private enum WatchdogReport: Equatable {
        case unseen
        /// Seen but held back for corroboration, since this time into the
        /// recording. The capture layer's flag never clears, so without the
        /// time the report would still fall due after the far end started
        /// talking again. Trails the give-up itself by a queue hop and a
        /// poll, which `update` allows for.
        case pending(since: TimeInterval)
        /// Overtaken by signal before it could be reported. Kept apart from
        /// `reported` because nothing was said: a later run of zeros is still
        /// the plain silence report's.
        case retired
        case reported
    }

    private var watchdogReport = WatchdogReport.unseen

    /// The stall count last reported, rather than a latch like the others:
    /// a stall says something the silence message cannot (restarting did not
    /// help, and what will), and a give-up after a revived capture wedges says
    /// something the stall could not (it is not coming back). Every further
    /// stall is news too, whether the revived microphone delivered in between
    /// or never did: either way the remedy did not hold.
    private var reportedStalls = 0

    /// Whether the last update saw the channel stalled, to find the revival.
    private var wasStalled = false

    /// When the current observation window began: the start of the recording,
    /// or the revival of a stalled channel. The ages the capture layer
    /// reports still span the stall when the flag clears, so a revived
    /// channel is judged only on what it did since, over a full window of its
    /// own, as a fresh recording would be.
    private var windowStart: TimeInterval = 0

    package init(window: TimeInterval) {
        self.window = window
    }

    /// The give-up, the delivery watch's stop, a failed write and the missed
    /// call: each reported at once and once, before any window, and the last
    /// three not after a give-up. A missed call after a silence report would
    /// be late, and after a failed write wrong: there was audio to write. The
    /// other way round the failed write is still news.
    private mutating func immediateReport(
        gaveUp: Bool, deliveryUnrecovered: Bool, writeFailure: TrackWriteFailure?,
        missesRunningCall: Bool,
    ) -> ChannelFault? {
        if gaveUp, !reportedGiveUp {
            reportedGiveUp = true
            return .gaveUp
        }
        if deliveryUnrecovered, !reportedDeliveryUnrecovered, !reportedGiveUp {
            reportedDeliveryUnrecovered = true
            return .deliveryUnrecovered
        }
        if let writeFailure, !reportedWriteFailure, !reportedGiveUp {
            reportedWriteFailure = true
            return writeFailure == .diskFull ? .diskFull : .writeFailed
        }
        if missesRunningCall, !reportedMissedCall, !reportedSilence, !reportedWriteFailure, !reportedGiveUp {
            reportedMissedCall = true
            return .missesRunningCall
        }
        return nil
    }

    /// - Parameters:
    ///   - ages: what the capture layer knows about this channel. `nil` ages
    ///     mean "never", and are measured against the age of the recording.
    ///   - elapsedSinceStart: how long this recording has been running, so a
    ///     channel that never delivered is judged only once the window has had
    ///     a chance to pass.
    ///   - corroborated: whether the recording is known to be capturing
    ///     anything at all right now, i.e. whether the *other* channel carried
    ///     speech inside the window. Gates `digitalSilence` and `noiseFloor`
    ///     only: zeroes are
    ///     also what a healthy channel carries when its source is silent, and
    ///     a recording where nothing at all is happening belongs to
    ///     `SilentRecordingMonitor`.
    ///   - gaveUp: whether this channel's capture was abandoned for good. Not
    ///     derivable from the ages: a channel that gave up may have delivered a
    ///     buffer a moment ago, and no age can say it will never deliver
    ///     another.
    ///   - rebuildsExhausted: whether the silent-track watchdog stopped
    ///     rebuilding this channel's capture. Reported once, corroborated, and
    ///     not at all if the channel carried signal since the give-up.
    ///     Defaulted because only the app channel has a watchdog, so false is
    ///     the true answer everywhere else.
    ///   - stall: whether this channel's capture is released for lack of
    ///     audio, and how often it was. Defaulted because only the microphone
    ///     stalls.
    ///   - deliveryUnrecovered: whether the microphone's delivery watch stopped
    ///     rebuilding an engine that still delivers wrong. Reported once and
    ///     at once, uncorroborated: it is not silence, and the watch already
    ///     waited out its own rebuilds. Defaulted because only the microphone
    ///     has that watch.
    ///   - writeFailure: why audio of this channel did not reach its file.
    ///     Reported once and at once, uncorroborated: audio is being lost
    ///     whatever the other channel does.
    ///   - noiseFloor: whether the capture layer's noise-floor sensor holds
    ///     that this channel carries only a level below one 16-bit step.
    ///     Defaulted because only the app channel has that sensor.
    ///   - missesRunningCall: whether another process carries a call this
    ///     channel has nothing of. Reported once and at once, and stands for
    ///     `noBuffers` for as long as it holds. Defaulted because only the app
    ///     channel can record the wrong app.
    package mutating func update(
        ages: ChannelSignalAges,
        gaveUp: Bool,
        elapsedSinceStart: TimeInterval,
        corroborated: Bool,
        rebuildsExhausted: Bool = false,
        stall: MicCaptureStall = MicCaptureStall(),
        deliveryUnrecovered: Bool = false,
        writeFailure: TrackWriteFailure? = nil,
        noiseFloor: Bool = false,
        missesRunningCall: Bool = false,
    ) -> ChannelFault? {
        // First, and without waiting for the window, which exists to rule out
        // states that recover on their own; see `immediateReport`.
        if let fault = immediateReport(
            gaveUp: gaveUp, deliveryUnrecovered: deliveryUnrecovered, writeFailure: writeFailure,
            missesRunningCall: missesRunningCall,
        ) {
            return fault
        }
        // Without the window, because the watchdog only gives up after
        // minutes of zeros and three rebuilds. With the same corroboration
        // `digitalSilence` needs (issue #614): the watchdog cannot tell a dead
        // tap from a far end that is silent, a muted call or a lobby, and this
        // pierces Focus, so it waits for the other channel to show the call is
        // live. The flag stays set, so a later corroborated tick reports it,
        // unless the channel carried signal since the give-up: then "rebuilding
        // did not bring audio back" is no longer true, and the report retires.
        if rebuildsExhausted, !reportedGiveUp {
            let seenAt: TimeInterval? = switch watchdogReport {
            case .unseen: elapsedSinceStart
            case let .pending(since): since
            case .retired, .reported: nil
            }
            if let seenAt {
                // The flag is first seen a queue hop and a poll after the
                // watchdog decided, and the watchdog decides only on a run
                // of zeros at least its trigger length long. So signal
                // younger than the trigger when the flag was first seen, or
                // any signal after that margin, came after the give-up. A
                // channel that never carried signal keeps its give-up.
                if let energyAge = ages.secondsSinceLastEnergy,
                   energyAge < elapsedSinceStart - seenAt + SilentTrackWatchdogLimits.secondsOfZerosBeforeRebuild {
                    watchdogReport = .retired
                } else if corroborated {
                    watchdogReport = .reported
                    return .rebuildsExhausted
                } else {
                    watchdogReport = .pending(since: seenAt)
                }
            }
        }
        // Also without a window: the capture layer already waited out its own
        // budget before it stalled.
        if stall.isActive {
            wasStalled = true
            if stall.count > reportedStalls {
                reportedStalls = stall.count
                if !reportedGiveUp { return .stalled }
            }
        } else if wasStalled {
            // Revived. Everything reported about the dead channel is re-armed,
            // silence included, so a revived microphone that is dead or
            // delivers only zeroes is reported like any other, once it has
            // had its window.
            wasStalled = false
            reportedSilence = false
            windowStart = elapsedSinceStart
        }
        // While stalled the stall message covers the silence.
        let observed = elapsedSinceStart - windowStart
        // The missed call said already that nothing arrives, and why. Once
        // that no longer holds the track is judged like any other: the call
        // may have been somebody else's, and this tap may be broken too.
        let missedCallCoversIt = reportedMissedCall && missesRunningCall
        guard !reportedSilence, !reportedGiveUp, !missedCallCoversIt, !stall.isActive, observed >= window else { return nil }

        let bufferAge = min(ages.secondsSinceLastBuffer ?? elapsedSinceStart, observed)
        if bufferAge >= window {
            reportedSilence = true
            return .noBuffers
        }

        // The watchdog report already said this channel is silent, with more
        // in it; a plain silence report after it would say less. A channel
        // that then stops delivering altogether is a different failure, which
        // is why only this arm is suppressed. The noise floor is a silence
        // report too, under the same corroboration and the same latch; exact
        // silence keeps its own, more specific message when both hold.
        let energyAge = min(ages.secondsSinceLastEnergy ?? elapsedSinceStart, observed)
        let digitallySilent = energyAge >= window
        // The sensor counts exact zeros too. A channel with no non-zero
        // sample across the sensor's window is exact silence, which waits for
        // its own window even when the sensor tripped first (a Warn-after
        // above that window).
        let floorOnly = noiseFloor
            && (ages.secondsSinceLastEnergy.map { $0 < AppNoiseFloorLimits.windowSeconds } ?? false)
        let fault: ChannelFault? = digitallySilent ? .digitalSilence : (floorOnly ? .noiseFloor : nil)
        guard let fault, corroborated, watchdogReport != .reported else { return nil }
        reportedSilence = true
        return fault
    }

    /// Judges silence from here on only: what was silent before says nothing
    /// about the channel.
    package mutating func disregardSilence(before elapsedSinceStart: TimeInterval) {
        windowStart = elapsedSinceStart
    }

    package mutating func reset() {
        reportedSilence = false
        reportedGiveUp = false
        reportedDeliveryUnrecovered = false
        reportedWriteFailure = false
        reportedMissedCall = false
        watchdogReport = .unseen
        reportedStalls = 0
        wasStalled = false
        windowStart = 0
    }
}
