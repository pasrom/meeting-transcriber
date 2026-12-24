@preconcurrency import AVFoundation
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCaptureTimeline")

/// Wall-clock gap-filling for `MicCaptureHandler`. A device-change restart drops
/// mic audio for the teardown→rebuild gap; without compensation the WAV
/// under-runs and drifts out of sync with the app track (issue #379 follow-up).
/// Extracted to a sibling file so `MicCaptureHandler.swift` stays under the
/// 600-line lint cap — same pattern as `AppAudioCapture+Resampling.swift`.
extension MicCaptureHandler {
    /// Write silence for the gap before `outputFrames` of real audio, so the
    /// output file stays aligned to wall-clock. `when` is the buffer's hardware
    /// presentation time (jitter-free); falls back to the callback clock if the
    /// host time is invalid. The `TimelineAnchor` self-anchors on the first
    /// buffer and bridges restart gaps (it is never reset), so steady-state
    /// capture inserts nothing and only a real gap produces silence.
    ///
    /// Returns what kept it from closing the gap, nil when it is closed. What
    /// did not reach the file stays owed. A gap of the input gets its line and
    /// event when it is seen, during an outage of the file too, and only then:
    /// the part of the silence that makes up for failed writes gets neither,
    /// or a disk that hovers around full would add one with every recovery.
    ///
    /// All of it in one go, on the thread that writes the track, while the
    /// input's ring holds 2 s: an hour takes 0.14 to 0.23 s (release build,
    /// M3 Max, internal disk, busy machine; a slower volume is not measured).
    func fillTimelineGap(before when: AVAudioTime, outputFrames: Int, capturedAt start: Double) -> FrameWriteFailure? {
        let hostTicks = when.isHostTimeValid ? when.hostTime : startSeams.hostTicks()
        let hostSeconds = machTicksToSeconds(hostTicks)
        let known = timelineAnchor.framesNotWritten
        let silence = timelineAnchor.silenceFramesBefore(
            hostSeconds: hostSeconds, frameCount: outputFrames,
            arrivedAt: machTicksToSeconds(startSeams.hostTicks()),
        )
        guard silence > 0, let outputFile else { return nil }
        let gap = silence - known
        recordPadding(frames: gap, atTrackSeconds: Double(Int(outputFile.length) + known) / speechSampleRate)
        if Self.shouldLogGapFill(frames: gap, sampleRate: speechSampleRate) {
            logger.info("Mic: inserting \(gap) silent frames to keep the track aligned to wall-clock")
        }
        let outcome = Self.writeSilence(frames: silence, to: outputFile)
        muteSchedule.withLock { mute in
            _ = mute.advance(
                from: start - Double(silence) / speechSampleRate, frames: outcome.written, rate: speechSampleRate,
            )
        }
        noteWrittenTrackLength()
        guard outcome.written < silence else { return nil }
        timelineAnchor.noteNotWritten(frames: silence - outcome.written)
        return outcome.failure ?? .unnamed
    }

    /// Set the anchor up for a restart: `reviving`, the first buffer bridges
    /// the whole stall with silence (`TimelineAnchor.bridgeNextGap`). Restart
    /// queue, under the write lock: the outgoing input's last block can still
    /// be in its write, and is then waited for here rather than on main. No
    /// longer than `bridgeGate.restartWait`: false when the write did not end.
    func prepareTimelineForRestart(reviving: Bool) -> Bool {
        guard bridgeGate.lock.lock(before: Date().addingTimeInterval(bridgeGate.restartWait)) else { return false }
        defer { bridgeGate.lock.unlock() }
        anchorTimelineIfNothingDelivered()
        if reviving { timelineAnchor.bridgeNextGap() }
        return true
    }

    /// Anchor the track at the capture's start when it is restarted before it
    /// ever delivered, so it begins where the recording did and the wait is
    /// bridged as silence; see `TimelineAnchor.anchorBeforeFirstBuffer`.
    private func anchorTimelineIfNothingDelivered() {
        guard firstFrameTime == 0, captureStartTicks != 0,
              timelineAnchor.anchorBeforeFirstBuffer(atHostSeconds: machTicksToSeconds(captureStartTicks))
        else { return }
        timelineOriginTicks = captureStartTicks
    }

    /// A fresh anchor for a newly created file. A track restarted before it
    /// ever delivered keeps its anchor at the capture's start: the recovery
    /// of an overdue first start (issue #1092) creates its file only then,
    /// and anchored at its first buffer instead the track would sit early by
    /// the whole wait while `firstFrameTime` says the capture's start.
    func resetTimelineAnchorForNewFile(rate: Int) {
        timelineAnchor = TimelineAnchor(rate: rate)
        guard timelineOriginTicks != 0 else { return }
        _ = timelineAnchor.anchorBeforeFirstBuffer(atHostSeconds: machTicksToSeconds(timelineOriginTicks))
    }

    /// Write the silence a pending bridge owes up to now, on the restart
    /// queue before the attempt brings its engine up: a stall bridged on
    /// revival can be an hour, and written by the first revived buffer's
    /// callback it would hold up the capture and live captions for as long
    /// as the write takes.
    ///
    /// One chunk of at most a second at a time, each under `bridgeGate`: the
    /// check that this attempt is still current, the write and the count of
    /// what landed. A stop takes the same lock to close the file, so it waits
    /// for at most the chunk in flight and the next chunk sees the stop; it
    /// used to return while that chunk was still being written, and the
    /// recorder read the track short, or empty with its header not yet
    /// written. A tap block takes the lock too, so one of the outgoing input
    /// that is still in its write is waited for.
    func writePendingTimelineBridge(generation: Int) {
        let target = machTicksToSeconds(startSeams.hostTicks())
        // Behind what failed writes left out, which is no gap of the input.
        let startsAt = muteSchedule.withLock { $0.timeline.position }
            + Double(bridgeGate.lock.withLock { timelineAnchor.framesNotWritten }) / speechSampleRate
        var total = 0
        while true {
            let chunk: (owed: Int, written: Int)? = bridgeGate.lock.withLock {
                guard arbiter.withLock({ $0.phase == .attemptInFlight(generation: generation) }),
                      let outputFile else { return nil }
                let pending = timelineAnchor.pendingBridge(toHostSeconds: target)
                let owed = min(
                    pending,
                    max(Int(outputFile.processingFormat.sampleRate), 1),
                )
                guard owed > 0 else { return nil }
                bridgeGate.beforeChunk()
                // Right before the write: a stop that gave up waiting has
                // handed the file on, and nothing may land in it after that.
                guard !bridgeGate.isAbandoned else { return nil }
                let outcome = Self.writeSilence(frames: owed, to: outputFile)
                let written = outcome.written
                if let failure = outcome.failure { noteWriteFailure(failure, lostFrames: 0) }
                let gap = timelineAnchor.noteBridgeWritten(frames: written)
                muteSchedule.withLock { mute in
                    _ = mute.advance(
                        from: target - Double(pending) / speechSampleRate, frames: written, rate: speechSampleRate,
                    )
                }
                bridgeGate.noteBridged(frames: gap, startingAt: startsAt)
                noteWrittenTrackLength()
                return (owed, written)
            }
            guard let chunk else { break }
            total += chunk.written
            if chunk.written < chunk.owed { break }
        }
        bridgeGate.lock.withLock { recordBridgedPadding(closing: false) }
        if Self.shouldLogGapFill(frames: total, sampleRate: Double(timelineAnchor.rate)) {
            logger.info("Mic: bridged \(total) silent frames of missed time to keep the track aligned to wall-clock")
        }
    }

    /// Close the file for `stop()`, once the block or bridge chunk being
    /// written, if any, is in it: the recorder opens the microphone track as
    /// soon as the stop returns. Waited for no longer than `bridgeGate.stopWait`, because the
    /// stop runs on the main thread and a write to a stuck volume does not
    /// return: past the bound the stop goes on without the chunk and says so,
    /// and marks the bridge abandoned, so a chunk that has not reached its
    /// write yet never writes. The bridge still holds its own handle until its
    /// chunk is done, so two things can reach the file after the stop, even
    /// once the recorder has moved it: a write already under way cannot be
    /// recalled and lands when the volume answers, at most one chunk of
    /// silence; and releasing the handle rewrites the WAV header's sizes to the
    /// frames written, which happens whether that write ran or not. The track
    /// the recorder reads at the stop can be short, or carry a header that does
    /// not count all of it yet; it mixes a short track as it is and skips one
    /// it cannot read, continuing with the app track. A stuck volume also holds
    /// up the recorder's own writes of the mix to the same folder, so the bound
    /// keeps this wait from adding a freeze of its own, not the app from a
    /// stuck volume.
    func closeFileAfterBridgeChunk() {
        let gate = bridgeGate
        guard gate.lock.lock(before: Date().addingTimeInterval(gate.stopWait)) else {
            logger.error(
                "Mic: the last write did not finish within \(gate.stopWait, privacy: .public)s; stopping without it, the microphone track may be short or unreadable",
            )
            // What the bridge wrote before the chunk in flight, closed before
            // the abandonment: a chunk not yet at its write then sees the
            // abandonment and writes nothing, and one already writing adds
            // to a closed count, so it is recorded neither here nor later.
            recordBridgedPadding(closing: true)
            gate.abandon()
            outputFile = nil
            return
        }
        noteWrittenTrackLength()
        events.outages.logSummary()
        outputFile = nil
        // The bridge's own record comes after its next chunk, which may be
        // after the session sealed the log; what it wrote is recorded here.
        recordBridgedPadding(closing: true)
        // Also here: a session that did not finish in time may have blocks left,
        // and the live captions would still get them.
        gate.abandon()
        gate.lock.unlock()
    }

    /// Record the silence the bridge wrote so far, once: called by the bridge
    /// when it ends and by `stop()` when it closes the file, whichever comes
    /// first, so the padding lands before the session seals the log at its
    /// stop, which also closes it: exactly one event per bridge. A stop that
    /// gave up waiting for the chunk in flight records what the chunks before
    /// it wrote; a write already under way at that moment may still land in
    /// the file, and its frames then miss the event.
    func recordBridgedPadding(closing: Bool) {
        guard let bridged = bridgeGate.takeBridged(closing: closing) else { return }
        recordPadding(frames: bridged.frames, atTrackSeconds: bridged.startsAt)
    }

    /// A steady clock skew (mic crystal a little slower than the mach clock)
    /// back-fills a handful of frames every few seconds. Logging each one buries
    /// the export in noise, so only fills at or above this duration get a line.
    static let gapFillLogMinSeconds = 0.05

    /// Whether a gap fill of `frames` at `sampleRate` is large enough to log.
    /// Sub-threshold fills are the harmless clock-skew slivers; at or above it
    /// the gap is long enough to be a genuine restart worth one line. Pure so it
    /// can be unit-tested without touching a file or an engine.
    static func shouldLogGapFill(frames: Int, sampleRate: Double) -> Bool {
        Double(frames) >= sampleRate * gapFillLogMinSeconds
    }

    /// Write `frames` zeroed frames to `file` in its processing format, and
    /// return how many it wrote: fewer once `shouldContinue` says stop or a
    /// write fails. Static
    /// (engine-free) so it can be unit-tested directly against an `AVAudioFile`
    /// without any engine setup.
    @discardableResult
    static func writeSilence(
        frames: Int,
        to file: AVAudioFile,
        while shouldContinue: () -> Bool = { true },
    ) -> FrameWriteOutcome {
        // One small buffer over and over, however long the gap is, and of a
        // size `writeAll` passes on without copying it.
        let chunk = min(frames, AVAudioFile.mostFramesAtOnce)
        guard frames > 0, let silentBuffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(chunk),
        ) else { return FrameWriteOutcome(written: 0, failure: nil) }
        // AVAudioPCMBuffer storage isn't guaranteed zeroed — clear it.
        if let channel = silentBuffer.floatChannelData?[0] {
            channel.update(repeating: 0, count: chunk)
        }
        var written = 0
        var failure: FrameWriteFailure?
        while failure == nil, written < frames, shouldContinue() {
            silentBuffer.frameLength = AVAudioFrameCount(min(frames - written, chunk))
            let outcome = file.writeAll(silentBuffer)
            written += outcome.written
            failure = outcome.failure
        }
        return FrameWriteOutcome(written: written, failure: failure)
    }
}

/// The lock everything in the track is written under: a tap block, from the
/// check that its engine is still the one in use, and one chunk of a stall's
/// silence bridge, from the check that the attempt is still current to the
/// count of what landed. So two inputs never write at once, however long one
/// hangs in a write, and `TimelineAnchor` needs no lock of its own. A restart
/// takes it first and fails its attempt when it does not get it. `stop()`
/// takes it to close the file. So a stop returns only once the
/// chunk in flight is in the file and the file is closed: the recorder opens
/// the microphone track the moment the stop returns. A lock rather than a
/// `sync` on the restart queue, because that queue can be stuck for good
/// inside a wedged engine start (issue #588), and a stop must never wait on
/// that; the lock is never held across an engine call, only across one
/// chunk's write.
final class TimelineBridgeGate: @unchecked Sendable {
    let lock = NSLock()
    /// Called on the restart queue right before each chunk is written, under
    /// the lock. A no-op in production; a test parks a chunk here to stop the
    /// capture while it is in flight, and sets it before the capture starts.
    var beforeChunk: @Sendable () -> Void = {}
    /// How long `stop()` waits for the chunk in flight; set before the
    /// capture starts. See `closeFileAfterBridgeChunk`.
    var stopWait: TimeInterval = 2
    /// How long a restart waits for the outgoing input's last write before it
    /// counts as failed; set before the capture starts.
    var restartWait: TimeInterval = 2
    /// Set by a stop that gave up waiting, and read right before each write,
    /// so no chunk lands in a file the recorder already has. Its own lock,
    /// because the stop sets it without holding `lock`.
    private let abandoned = OSAllocatedUnfairLock(initialState: false)
    /// The silence the bridge in progress wrote and where it starts, not
    /// yet recorded, and whether a stop closed it. Its own lock rather than
    /// `lock`, so a stop that gave up waiting for `lock` can still take it.
    private let bridged = OSAllocatedUnfairLock<(pending: (frames: Int, startsAt: Double)?, closed: Bool)>(
        initialState: (nil, false),
    )

    /// Nothing once a stop closed the gate: a chunk that was already writing
    /// then would otherwise be recorded a second time.
    func noteBridged(frames: Int, startingAt startsAt: Double) {
        bridged.withLock { state in
            guard !state.closed else { return }
            state.pending = (frames + (state.pending?.frames ?? 0), state.pending?.startsAt ?? startsAt)
        }
    }

    /// What `noteBridged` gathered, then nothing until the next; with
    /// `closing`, for good.
    func takeBridged(closing: Bool) -> (frames: Int, startsAt: Double)? {
        bridged.withLock { state in
            defer {
                state.pending = nil
                state.closed = state.closed || closing
            }
            return state.pending
        }
    }

    var isAbandoned: Bool {
        abandoned.withLock { $0 }
    }

    func abandon() {
        abandoned.withLock { $0 = true }
    }
}
