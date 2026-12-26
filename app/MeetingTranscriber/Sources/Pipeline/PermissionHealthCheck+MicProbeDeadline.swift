// The microphone permission probe under a deadline (issue #778).
//
// `probeMicrophone` opens the default input through `MicInputProbe`, the way a
// recording opens its microphone, and any CoreAudio call in there can wait for
// good on a stuck audio server. It runs at launch, on app activation unless the
// last answered probe said `.healthy` and an input device exists, on the first
// `/v1/record` and before a manual recording if the startup check has neither
// reported nor is still out. A device that is present but delivers nothing is therefore only
// noticed at the next launch or recording. Unbounded, a wedge in the probe
// parked the awaiting check for good. The recording's own first start is
// bounded for the same wedge (`MicCaptureHandler+FirstStart`); this bounds the
// probe on the same number, in the async shape the probe needs.
import AudioTapLib
@preconcurrency import AVFoundation
import Core
import Foundation
import os

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PermissionHealthCheck")

/// An opened default input, as far as the probe needs it.
struct ProbedInput: Sendable {
    /// Whether the device is not what it was opened as at the moment. Its audio
    /// is held back meanwhile, so none arriving says nothing about the grant.
    let isHoldingAudioBack: @Sendable () -> Bool
    /// Gives the input back; can take about two seconds.
    let close: @Sendable () -> Void

    typealias Open = @Sendable (_ onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Self

    /// The system default input. Throws a `MicInputProbe.Failure`.
    static let openDefault: Open = { onAudio in
        let input = try MicInputProbe.open(onAudio: onAudio)
        return Self(isHoldingAudioBack: { input.isHoldingAudioBack }, close: { input.close() })
    }
}

/// How long one microphone check may take, in seconds.
struct MicProbeLimits {
    /// For opening the input once.
    var start = PermissionHealthCheck.probeStartDeadline
    /// For the first audio of an opened input.
    var audio = PermissionHealthCheck.probeTimeout
    /// For everything together, however often the input is opened.
    var total = PermissionHealthCheck.probeTotalDeadline
    /// How often a device that keeps changing is opened, as long as `total`
    /// leaves time for a whole `start`.
    var openings = 3
    /// How long a changed device may take to go back before it is reopened.
    var settle: TimeInterval = 0.25
}

/// What the live microphone probe learned, as far as it got.
enum MicProbeOutcome: Equatable, Sendable {
    /// The input refused to open, or was watched until audio came or
    /// `PermissionHealthCheck.probeTimeout` was over: this many buffers arrived.
    /// Zero means the microphone delivered nothing, the evidence `.broken`
    /// rests on.
    case answered(bufferCount: Int)
    /// The probe learned nothing about the grant: opening the input did not
    /// return in time (a stuck audio server), the device kept changing, it
    /// delivers samples the app does not read, or the probe was cancelled.
    case didNotAnswer
}

extension PermissionHealthCheck {
    /// How long the probe waits for its input to open. The recording's first
    /// microphone start waits this long on the same calls; a probe that
    /// waited longer than the start it is meant to clear would only delay the
    /// same answer.
    static let probeStartDeadline = TimeInterval(MicStartLimits.firstStartDeadlineSeconds)

    /// How long the whole probe may take, however often it opens the input: one
    /// slow opening and a full wait for audio. Closing an input is not in it,
    /// since nobody waits for that. `POST /v1/record` waits for a check that has
    /// not run yet and then up to 20 s for the start
    /// (`WatchingController.defaultStartJoinTimeout`), 28 s together. `mt-cli`
    /// gives up after 30 s, and a test on each side holds its part to the 28.
    static let probeTotalDeadline = probeStartDeadline + probeTimeout

    /// The lane every probe opens its input on. Its queue is serial on
    /// purpose: a bring-up that wedges keeps the queue, so the probes after it
    /// report at their deadline without entering the same call, and the process
    /// loses one thread to the wedge instead of one per app activation. On the
    /// cooperative pool, where the probe used to run, each wedge took a pool
    /// thread for good.
    static let probeLane = BringUpLane(label: "com.meetingtranscriber.mic-probe")

    /// The verdict for an authorized microphone once the probe has spoken.
    ///
    /// A probe that did not answer learned nothing, so it changes nothing: the
    /// verdict stays what the last answered probe said, `lastAnswered`. Were it
    /// to report `.healthy` over a known `.broken`, the badge would clear and
    /// the next answer would notify the same problem again. With nothing
    /// answered yet it reports `.healthy`, not `.broken`: `.broken` exists for
    /// one situation, TCC saying yes while the microphone delivers nothing, and
    /// a call that has not returned has said neither. Broken would tell the
    /// user to toggle a grant that is fine, and would refuse a manual recording
    /// (`blocksRecording`) that the recording path can still start under its
    /// own deadline, with a notice that names what it saw.
    static func microphoneVerdict(
        afterAuthorizedProbe outcome: MicProbeOutcome,
        lastAnswered: PermissionStatus?,
    ) -> PermissionStatus {
        switch outcome {
        case let .answered(bufferCount):
            checkMicrophone(authStatus: .authorized, probeSucceeds: micProbeSucceeds(bufferCount: bufferCount))

        case .didNotAnswer:
            lastAnswered ?? .healthy
        }
    }

    /// What the last probe that answered said about an authorized microphone,
    /// for the probes after it that do not, and whether an activation check
    /// probes at all (`.healthy` skips it while an input device exists).
    /// Cleared when a check sees TCC not saying yes, so a grant toggled off and
    /// on starts from no evidence again only if a check ran in between.
    static let lastAnsweredMicrophoneVerdict = OSAllocatedUnfairLock<PermissionStatus?>(initialState: nil)

    /// Runs `bringUp` on `lane` and hands back what it built, or nil when it
    /// did not return within `deadline`. A return after the deadline goes to
    /// `discardLate` instead, so a late bring-up releases what it built. One
    /// that never returns is never discarded: its thread stays in the call,
    /// as the microphone's restart path accepts.
    ///
    /// While a bring-up that overran its deadline has still not returned, the
    /// lane is wedged and this returns nil at once without enqueuing: queued
    /// behind the wedge, the bring-up could only make its caller wait the full
    /// deadline for an answer already known, and every such block would open
    /// and close the input when the wedged call finally returned.
    static func awaitBringUp<Built: Sendable>(
        deadline: TimeInterval,
        on lane: BringUpLane = probeLane,
        bringUp: @escaping @Sendable () -> Built,
        discardLate: @escaping @Sendable (Built) -> Void,
    ) async -> Built? {
        guard !lane.isWedged else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Built?, Never>) in
            let slot = BringUpSlot(continuation, on: lane)
            lane.queue.async {
                let built = bringUp()
                if !slot.resume(with: built) {
                    // The discard closes an input on this queue, on the
                    // device that just wedged; the lane stays wedged until
                    // that is over, so no probe is let onto the queue behind it.
                    discardLate(built)
                    lane.lateReturnDiscarded()
                }
            }
            // The deadline fires from neither the lane's queue, which the
            // bring-up may be holding, nor a task on the cooperative pool, which
            // earlier wedges may have drained.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + deadline) {
                slot.resumeAtDeadline()
            }
        }
    }

    /// What a bring-up hands back across the deadline.
    private enum ProbeBringUp: Sendable {
        /// The input is open and its audio is being counted.
        case running(ProbedInput)
        case failed(MicInputProbe.Failure)
    }

    /// Thread-safe mic probe stats (audio arrives on a thread of the input's).
    private final class BufferCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var maxPeak: Float = 0
        private var format = "none"

        func record(buffer: AVAudioPCMBuffer) {
            let peak = PermissionHealthCheck.peakAmplitude(of: buffer)
            lock.lock()
            count += 1
            if peak > maxPeak { maxPeak = peak }
            format = "\(buffer.format.sampleRate) Hz, \(buffer.format.channelCount) ch"
            lock.unlock()
        }

        func snapshot() -> (count: Int, maxPeak: Float) {
            lock.lock(); defer { lock.unlock() }
            return (count, maxPeak)
        }

        var formatDescription: String {
            lock.lock(); defer { lock.unlock() }
            return format
        }
    }

    /// Whether audio arrives from the default input. Only for an authorized
    /// microphone (`checkMicrophoneLive` sees to it): opening one nobody was
    /// asked about raises the permission prompt, and one that was refused
    /// delivers silence, which counts as audio here.
    ///
    /// A device that changes is opened again, a few times: its audio is thrown
    /// away until then, and without an answer every activation would probe
    /// again and interrupt a headset's playback each time. The changed input is
    /// closed only once the next one is open, or has failed to: with none open
    /// in between, a headset could leave its call profile and change once more.
    ///
    /// `open` is the seam for tests that have no device.
    static func probeMicrophone(
        on lane: BringUpLane = probeLane,
        limits: MicProbeLimits = MicProbeLimits(),
        open: @escaping ProbedInput.Open = ProbedInput.openDefault,
    ) async -> MicProbeOutcome {
        if lane.isWedged {
            // One line at info, not the error below: this is the wedge already
            // reported, seen again on the next activation.
            logger.info("Microphone probe: refused, an earlier bring-up still has not returned")
            debugLog("probeMicrophone: refused, lane wedged by an earlier bring-up")
            return .didNotAnswer
        }
        let end = ContinuousClock.now + .seconds(limits.total)
        var current: ProbedInput?
        defer { closeInBackground(current) }
        for opening in 0 ..< limits.openings {
            // Reopened only with time for a full opening. One cut short would
            // look like a stuck audio server when it is merely slow, and the
            // lane would refuse the next probe because of it.
            if opening > 0, secondsLeft(until: end) < limits.start {
                logger.info("Microphone probe: the input device changed and no time was left to open it again; the probe says nothing about the grant")
                debugLog("probeMicrophone: the device changed, no time left for opening \(opening + 1)")
                return .didNotAnswer
            }
            let counter = BufferCounter()
            let opened = await openInput(on: lane, deadline: limits.start, counter: counter, open: open)
            closeInBackground(current)
            current = nil
            switch opened {
            case let .running(input):
                current = input
                if let outcome = await listen(to: input, counter: counter, limits: limits, end: end) { return outcome }

            case .failed(.deviceChanging): continue

            case .failed(.unsupportedSampleFormat), nil: return .didNotAnswer

            case .failed(.notOpened): return .answered(bufferCount: 0)
            }
        }
        // Ordinary with a headset that is connecting, so no error.
        logger.info("Microphone probe: the input device kept changing; the probe says nothing about the grant")
        debugLog("probeMicrophone: the device kept changing")
        return .didNotAnswer
    }

    /// Up to two seconds, for a thread of the input's to end: not on the
    /// cooperative pool, and nobody's answer waits for it.
    private static func closeInBackground(_ input: ProbedInput?) {
        guard let input else { return }
        DispatchQueue.global(qos: .userInitiated).async { input.close() }
    }

    /// Waits for the audio of an opened input. Nil when the device is not what
    /// it was opened as; opened again it may answer.
    private static func listen(
        to input: ProbedInput, counter: BufferCounter, limits: MicProbeLimits, end: ContinuousClock.Instant,
    ) async -> MicProbeOutcome? {
        let audio = min(limits.audio, secondsLeft(until: end))
        // Remembered, because the device can go back between two looks at it.
        let seenChanged = OSAllocatedUnfairLock(initialState: false)
        let isChanged: @Sendable () -> Bool = {
            let isHoldingBack = input.isHoldingAudioBack()
            return seenChanged.withLock { seen in
                seen = seen || isHoldingBack
                return seen
            }
        }
        let (_, elapsedMs) = await waitForProbeSignal(
            deadline: Date().addingTimeInterval(audio),
            pollInterval: probePollInterval,
            snapshot: counter.snapshot,
            isOver: isChanged,
        )
        let deviceChanged = isChanged()
        if deviceChanged {
            // Left open a moment longer: a device that goes back to what it was
            // delivers at once, and closed right away, a headset on its way into
            // the call profile could turn around and change once more.
            _ = await waitForProbeSignal(
                deadline: Date().addingTimeInterval(min(limits.settle, secondsLeft(until: end))),
                pollInterval: probePollInterval,
                snapshot: counter.snapshot,
            )
        }
        let stats = counter.snapshot()

        // Diagnostic-only (issue #446): buffers flowing but below the noise floor means a
        // likely muted/virtual input — healthy, not broken, but a useful breadcrumb.
        let silentDespiteBuffers = micProbeSucceeds(bufferCount: stats.count)
            && stats.maxPeak <= Self.silentMicPeakThreshold
        debugLog(
            "probeMicrophone: buffers=\(stats.count) peak=\(stats.maxPeak) " +
                "silentDespiteBuffers=\(silentDespiteBuffers) elapsed=\(elapsedMs)ms " +
                "deviceChanged=\(deviceChanged) format=\(counter.formatDescription)",
        )
        if micProbeSucceeds(bufferCount: stats.count) { return .answered(bufferCount: stats.count) }
        if Task.isCancelled { return .didNotAnswer }
        if deviceChanged { return nil }
        // Broken takes a full wait, not what an earlier opening left of it.
        return audio < limits.audio ? .didNotAnswer : .answered(bufferCount: 0)
    }

    /// Nil when the input did not open within `deadline`.
    private static func openInput(
        on lane: BringUpLane, deadline: TimeInterval, counter: BufferCounter, open: @escaping ProbedInput.Open,
    ) async -> ProbeBringUp? {
        let bringUp = await awaitBringUp(
            deadline: deadline,
            on: lane,
            bringUp: { () -> ProbeBringUp in
                do {
                    return try .running(open { counter.record(buffer: $0) })
                } catch {
                    debugLog("probeMicrophone: the input did not open: \(error)")
                    return .failed(error as? MicInputProbe.Failure ?? .notOpened(error))
                }
            },
            discardLate: { late in
                guard case let .running(input) = late else { return }
                logger.info("Microphone probe: discarding an input that opened after the deadline")
                input.close()
            },
        )
        if bringUp == nil {
            logger.error(
                "Microphone probe: the input did not open within \(deadline, privacy: .public)s; the probe says nothing about the grant",
            )
            debugLog("probeMicrophone: opening the input did not return within \(deadline)s")
        }
        return bringUp
    }

    private static func secondsLeft(until end: ContinuousClock.Instant) -> TimeInterval {
        max(0, (end - .now) / .seconds(1))
    }
}

/// Where probes open their inputs: one serial queue, and the count of
/// bring-ups on it that overran their deadline and whose late return has not
/// been discarded yet.
final class BringUpLane: Sendable {
    let queue: DispatchQueue
    fileprivate let overrun = OSAllocatedUnfairLock(initialState: 0)

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    /// True while a bring-up that outlived its deadline still holds the queue,
    /// in the call or in the discard of what it built.
    var isWedged: Bool {
        overrun.withLock { $0 > 0 }
    }

    fileprivate func lateReturnDiscarded() {
        overrun.withLock { $0 -= 1 }
    }
}

/// Resumes a continuation exactly once, for whichever side gets there first.
/// When the deadline wins it counts the overrun on the lane under its own
/// lock, so the bring-up, which can only see that it lost after that, undoes
/// the count strictly later, once its late return is discarded.
private final class BringUpSlot<Built: Sendable>: Sendable {
    private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Built?, Never>?>
    private let lane: BringUpLane

    init(_ continuation: CheckedContinuation<Built?, Never>, on lane: BringUpLane) {
        self.continuation = OSAllocatedUnfairLock(initialState: continuation)
        self.lane = lane
    }

    /// True when this call resumed the continuation with what the bring-up
    /// built, false when the deadline had already resumed it.
    func resume(with built: Built) -> Bool {
        let taken = continuation.withLock { slot -> CheckedContinuation<Built?, Never>? in
            defer { slot = nil }
            return slot
        }
        guard let taken else { return false }
        taken.resume(returning: built)
        return true
    }

    /// Resumes with nil unless the bring-up already returned.
    func resumeAtDeadline() {
        let taken = continuation.withLock { slot -> CheckedContinuation<Built?, Never>? in
            defer { slot = nil }
            if slot != nil { lane.overrun.withLock { $0 += 1 } }
            return slot
        }
        taken?.resume(returning: nil)
    }
}
