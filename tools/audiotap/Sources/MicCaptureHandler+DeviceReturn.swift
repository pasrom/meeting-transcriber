import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// Going back to the configured microphone once it is there again.
///
/// A headset that drops out is usually noticed before it is back, and the
/// recording goes on with the system default. Its return is no change of the
/// device in use, and none of the default either when the user keeps another
/// one there, which is what configuring a microphone is for. Without this the
/// rest of the call was recorded from the other microphone, or, on a Mac whose
/// default is a silent virtual device, not at all.
///
/// The recording leaves a microphone that works for this, so it only does once
/// the configured one could be opened: a headset can be listed before it is
/// alive or has a rate. No notification is certain to say when it is, so it is
/// looked at repeatedly while it is missing, and at once when the list of
/// audio devices changes.
///
/// The look is a few HAL reads, which can block for as long as Core Audio is
/// stuck (issue #588), so it runs on a queue of its own: a stuck one costs that
/// queue, and the next look only starts once it answered.
final class MicDeviceReturn: @unchecked Sendable {
    fileprivate let queue = DispatchQueue(label: "com.meetingtranscriber.audiotap.mic-return", qos: .utility)

    // Set before the capture starts, by a test.

    /// Whether the microphone with a UID could be opened right now. The HAL
    /// reads in production.
    var isReady: @Sendable (String) -> Bool = { MicInputSession.isReady(uid: $0) }
    /// Seconds between two looks at a missing microphone.
    var interval: TimeInterval = 2
    /// Seconds from one return to the next.
    var pause: @Sendable (_ failedReturns: Int) -> TimeInterval = pause(afterFailedReturns:)

    // Main queue only from here on.

    /// Which series of looks is the current one; an adoption or a stall begins
    /// another.
    fileprivate var series = 0
    /// Returns in a row that did not end on the configured microphone.
    fileprivate var failedReturns = 0
    /// On the handler's clock.
    fileprivate var lastReturn: TimeInterval = 0
    fileprivate var isLooking = false
    fileprivate var lookAgain = false

    /// None after a return that held, else doubling up to a minute, so a
    /// headset that comes and goes does not cut the recording each time.
    static func pause(afterFailedReturns count: Int) -> TimeInterval {
        count == 0 ? 0 : min(60, 2 * pow(2, Double(min(count, 10))))
    }
}

extension MicCaptureHandler {
    /// After every adoption, the first one included, and after a stall: look
    /// for the configured microphone if the recording is not on it. Main queue.
    func watchForConfiguredDevice() {
        deviceReturn.series += 1
        guard selectedDeviceUID != nil else { return }
        guard isStalled || events.pinReport.withLock({ $0.isOutage }) else {
            deviceReturn.failedReturns = 0
            return
        }
        look(series: deviceReturn.series)
    }

    private func look(series: Int) {
        guard series == deviceReturn.series, isRecording || isStalled else { return }
        lookForConfiguredDevice()
        scheduleOnMain(deviceReturn.interval) { [weak self] in self?.look(series: series) }
    }

    /// Main queue. Also called when the list of audio devices changed.
    func lookForConfiguredDevice() {
        guard let uid = selectedDeviceUID, isRecording || isStalled else { return }
        guard !deviceReturn.isLooking else {
            deviceReturn.lookAgain = true
            return
        }
        deviceReturn.isLooking = true
        let isReady = deviceReturn.isReady
        deviceReturn.queue.async { [weak self] in
            let ready = isReady(uid)
            DispatchQueue.main.async { [weak self] in self?.noteLook(ready: ready) }
        }
    }

    private func noteLook(ready: Bool) {
        deviceReturn.isLooking = false
        if deviceReturn.lookAgain {
            // Something changed since this look began.
            deviceReturn.lookAgain = false
            lookForConfiguredDevice()
        }
        // What came of an attempt that is out is not known yet; its adoption
        // looks again.
        let stalled = isStalled
        guard isRecording || stalled else { return }
        let isTooSoon = clock() - deviceReturn.lastReturn < deviceReturn.pause(deviceReturn.failedReturns)
        // Not asked then, so the return is still due at a later look.
        if ready, isTooSoon { return }
        guard events.pinReport.withLock({ $0.shouldReturn(ready: ready, stalled: stalled) }) else { return }
        logger.info("Mic: the configured microphone is back")
        deviceReturn.failedReturns += 1
        deviceReturn.lastReturn = clock()
        handleDeviceChange(reason: stalled ? nil : .configuredDeviceReturned)
    }

    private var isStalled: Bool {
        arbiter.withLock { $0.phase == .stalled }
    }
}
