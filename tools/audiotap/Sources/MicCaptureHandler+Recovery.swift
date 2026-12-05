@preconcurrency import AVFoundation
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

extension MicCaptureHandler {
    /// Keep the microphone-first ordering for the preferred input. In a dual
    /// track session, let the app tap start once that attempt returns or times
    /// out; the expressly bound fallback does not open a Bluetooth input.
    func recoverFirstStart(after error: any Error, deferRecovery: Bool) throws -> Bool {
        guard let preferred = selectedDeviceUID, let safeInputFactory else { return false }
        let failed = arbiter.withLock { state -> (generation: Int, wedged: Bool)? in
            let wedged = state.phase == .gaveUp
            guard let generation = state.beginSafeInputFallback(firstStart: !deferRecovery) else { return nil }
            return (generation, wedged)
        }
        guard let failed else { return false }
        if !failed.wedged { session.teardown() }
        usesSafeInput = true
        if case MicCaptureError.firstStartTimedOut = error { startupRecoveryFollowedTimeout = true }
        logger.warning("Mic: preferred input did not start, trying explicitly bound non-Bluetooth input")

        if deferRecovery {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.arbiter.withLock({ $0.phase == .attemptInFlight(generation: failed.generation) })
                else { return }
                self.launchRestartAttempt(
                    deviceUID: preferred, generation: failed.generation, outgoingReleased: true, starting: true,
                )
            }
        } else {
            session = safeInputFactory()
            try bringUpFirstEngine(deviceUID: preferred, generation: failed.generation)
            observeSafeInputWrites(generation: failed.generation)
            observeFirstStart()
        }
        return true
    }

    /// Only the primary backend may hand off after a timeout. A hung safe input
    /// is terminal, not an invitation to leak another engine or pick a default.
    func beginRestartRecovery() -> Bool {
        guard let preferred = selectedDeviceUID, !usesSafeInput, safeInputFactory != nil,
              let generation = arbiter.withLock({ $0.beginSafeInputFallback(firstStart: false) })
        else { return false }
        usesSafeInput = true
        logger.warning("Mic: restart timed out; trying explicitly bound non-Bluetooth input")
        launchRestartAttempt(deviceUID: preferred, generation: generation, outgoingReleased: true)
        return true
    }

    /// A successful start is not recovery until a nonempty buffer was written.
    /// Zero-energy frames still count: a quiet room or a muted mic is not a stall.
    func observeSafeInputWrites(generation: Int) {
        scheduleOnMain(MicCaptureProgressPolicy.firstBufferDeadline) { [weak self] in
            guard let self, self.savedFramesGeneration.withLock({ $0 != generation }),
                  self.arbiter.withLock({ $0.abandonSafeInput(generation: generation) })
            else { return }
            logger.error("Mic: explicitly bound input did not write any audio frames before its deadline")
            self.removeConfigChangeObserver()
            self.notifySafeInputFailure()
            self.session.teardown()
        }
    }

    func notifySafeInputFailure() {
        guard arbiter.withLock({ $0.phase == .gaveUp }) else { return }
        outputFile = nil
        onGiveUp?()
    }

    /// Serialize file creation with late first-start cleanup and stop, not with
    /// hardware bring-up. Recheck the generation after the seam and after I/O.
    func openOutputFileIfNeeded(generation: Int, onCreated: () -> Void) throws {
        guard outputFile == nil else { return }
        startSeams.beforeOutputFile()
        try bridgeGate.lock.withLock {
            try ensureAttemptIsCurrent(generation)
            guard outputFile == nil else { return }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: speechSampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let file = try AVAudioFile(forWriting: outputURL, settings: settings)
            onCreated()
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path)
            try ensureAttemptIsCurrent(generation)
            outputFile = file
            timelineAnchor = TimelineAnchor(rate: Int(speechSampleRate))
        }
    }

    func discardStaleFirstStartFile(generation: Int) {
        bridgeGate.lock.withLock {
            // A fallback can reuse the already-open file. If it took over,
            // ownership belongs to that capture, even after it has stopped.
            guard arbiter.withLock({ $0.isLatestAttempt(generation: generation) }) else { return }
            outputFile = nil
            try? FileManager.default.removeItem(at: outputURL)
        }
    }
}
