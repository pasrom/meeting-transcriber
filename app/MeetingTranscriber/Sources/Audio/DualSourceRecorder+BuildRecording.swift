import AudioTapLib
import AVFoundation
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "DualSourceRecorder")

/// Turning a finished capture session into the files the pipeline consumes.
///
/// Split out of `DualSourceRecorder.swift` to keep that file under the line
/// cap, along a seam the code already had: everything here is pure file
/// processing with no capture session and no `@available` gate, which is what
/// makes it testable against fixture WAVs.
extension DualSourceRecorder {
    /// Report what the tap actually negotiated against what was asked for.
    ///
    /// Called only where a tap was opened. Without one the rate and channel
    /// count fall back to the *configured* values, so these lines would blame a
    /// mono USB device and a renegotiated rate for hardware nothing touched, in
    /// the log a support bundle is read from.
    nonisolated private static func logAppFormat(channels: Int, rate: Int, format: CaptureFormat) {
        logger.info("App audio: \(channels)ch, \(rate) Hz (requested: \(format.requestedChannels)ch, \(format.requestedRate) Hz)")
        if channels != format.requestedChannels {
            logger.warning("App audio channel count differs: actual=\(channels), expected=\(format.requestedChannels) — mono USB device?")
        }
        if rate != format.requestedRate {
            logger.warning("App audio rate differs: actual=\(rate), expected=\(format.requestedRate) — USB device may have negotiated different rate")
        }
    }

    /// Write the mix through `write` into a staging file next to `mixPath`
    /// and rename it into place only once `write` has returned, so `mixPath`
    /// exists only complete (see `RecordingFileSuffix.mixStaging`). A throw
    /// leaves no mix; the staging file it leaves is removed here, or by
    /// `removeStaleMixStaging` if the process ends first. `rename(2)`
    /// replaces an existing mix atomically.
    ///
    /// The staging name is unique per write, not per stem: two re-mixes of
    /// one stem can overlap (every queue rebuild starts a staging recovery),
    /// and with a shared name one write unlinked the other's file and that
    /// one's rename then put a half-written file in place as the mix.
    nonisolated static func writeMixAtomically(to mixPath: URL, _ write: (URL) throws -> Void) throws {
        let name = mixPath.lastPathComponent
        let stem = name.hasSuffix(RecordingFileSuffix.mix) ? String(name.dropLast(RecordingFileSuffix.mix.count)) : name
        let staging = mixPath.deletingLastPathComponent()
            .appendingPathComponent("\(stem).\(UUID().uuidString)\(RecordingFileSuffix.mixStaging)")
        do {
            try write(staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        guard rename(staging.path, mixPath.path) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? FileManager.default.removeItem(at: staging)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(code)])
        }
    }

    /// Cross-check the device-reported sample rate against raw file size and mic duration.
    /// Returns the corrected rate (snapped to standard), or the device rate if cross-check
    /// is unavailable or agrees.
    nonisolated static func crossCheckAppRate(
        deviceRate: Int,
        appRawBytes: Int,
        appChannels: Int,
        micDurationSeconds: Double?,
        micDelay: TimeInterval,
    ) -> Int {
        guard let micDuration = micDurationSeconds, micDuration > 3.0 else {
            return deviceRate
        }
        let appDuration = micDuration + micDelay
        guard appDuration > 3.0 else { return deviceRate }

        guard let inferred = SampleRateQuery.inferRateFromDuration(
            rawBytes: appRawBytes,
            bytesPerSample: MemoryLayout<Float>.size,
            channels: max(appChannels, 1),
            durationSeconds: appDuration,
        ) else { return deviceRate }

        let snapped = SampleRateQuery.snapToStandardRate(inferred)

        // Only override if significantly different (> 5% deviation)
        let deviation = abs(Double(snapped - deviceRate)) / Double(max(deviceRate, 1))
        if deviation > 0.05 {
            logger.warning("Rate cross-check: device=\(deviceRate), inferred=\(inferred), snapped=\(snapped) — overriding")
            return snapped
        }
        return deviceRate
    }

    /// The raw app temp (interleaved Float32) as samples. A function of its
    /// own so the file's bytes are released when it returns rather than
    /// staying alive next to the samples for the rest of `buildRecording`.
    nonisolated private static func readRawFloat32(at url: URL) throws -> [Float] {
        let raw = try Data(contentsOf: url)
        let floatCount = raw.count / MemoryLayout<Float>.size
        var floats = [Float](repeating: 0, count: floatCount)
        raw.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                floats.withUnsafeMutableBufferPointer { dest in
                    dest.baseAddress!.initialize( // swiftlint:disable:this force_unwrapping
                        from: base.assumingMemoryBound(to: Float.self),
                        count: floatCount,
                    )
                }
            }
        }
        return floats
    }

    /// Downmix interleaved multi-channel audio to mono. Passthrough if already
    /// mono. Delegates to the AudioTapLib implementation so the averaging logic
    /// lives once (the capture-time resampler uses the same function).
    nonisolated static func downmixToMono(_ samples: [Float], channels: Int) -> [Float] {
        AudioTapLib.downmixToMono(samples, channels: channels)
    }

    /// Convert a finished `AudioCaptureResult` (raw app `.tmp` + optional mic
    /// WAV) into a mixed 16 kHz `RecordingResult`: cross-check the rate, downmix
    /// + resample the app track, load the mic track, then mix or fall back to a
    /// single track. `beforeMixIsPlaced` gets the result once the mix is written
    /// and before it takes its name: a stem with a mix counts as finished, so
    /// what has to survive with it goes there. Pure file processing, with no capture session and no
    /// `@available` gate, so it is unit-testable with fixture files.
    nonisolated static func buildRecording( // swiftlint:disable:this function_body_length function_parameter_count
        from captureResult: AudioCaptureResult,
        recordingsDir recDir: URL,
        timestamp ts: String,
        recordingStartDate: Date,
        recordingStopDate: Date,
        format: CaptureFormat,
        beforeMixIsPlaced: (RecordingResult) -> Void = { _ in },
    ) throws -> RecordingResult {
        let measuredDelay = captureResult.micDelay
        let actualChannels = captureResult.actualChannels

        // Query raw file size before it gets deleted — needed for rate cross-check.
        // nil means no tap was ever opened (a mic-only recording), which is not
        // the same as a tap that opened and wrote nothing.
        let tempURL = captureResult.appAudioFileURL
        let appRawBytes = tempURL.flatMap { url in
            try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
        } ?? 0

        // Cross-check rate using mic duration. Only the app track has a rate to
        // second-guess, so with no temp this opens (and later re-opens) the mic
        // file for a correction that cannot apply.
        let micDuration = tempURL == nil ? nil : captureResult.micAudioFileURL.flatMap(AudioMixer.duration(of:))

        // A temp already at the target rate (the in-IOProc resampler's output)
        // has no rate left to second-guess — the duration heuristic could only
        // mis-correct it (e.g. a mic that died mid-recording shortens the
        // reference duration and would re-warp a healthy 16 kHz track). The
        // cross-check still guards the fallback/legacy path where the temp is
        // raw device-rate audio.
        let actualRate = captureResult.actualSampleRate == format.targetRate
            ? captureResult.actualSampleRate
            : crossCheckAppRate(
                deviceRate: captureResult.actualSampleRate,
                appRawBytes: appRawBytes,
                appChannels: actualChannels,
                micDurationSeconds: micDuration,
                micDelay: measuredDelay,
            )

        if tempURL != nil {
            logAppFormat(channels: actualChannels, rate: actualRate, format: format)
        }

        // ── Load mic audio ──
        // The app temp when it holds any bytes. The app WAV is then written
        // from it below, or the function throws.
        let appTempURL = appRawBytes > 0 ? tempURL : nil
        var micPath: URL?
        var micSamples: [Float] = []
        let expectedMicPath = captureResult.micAudioFileURL

        if let expectedMicPath,
           FileManager.default.fileExists(atPath: expectedMicPath.path),
           (try? FileManager.default.attributesOfItem(atPath: expectedMicPath.path)[.size] as? Int) ?? 0 > 44 {
            // `try?`, not `try`, and that is load-bearing now that this block
            // runs before the app WAV is written. A throw here would end every
            // recovery of this recording at the same corrupt file, and a
            // microphone whose header cannot be read would keep the app audio
            // from ever being mixed. Falling through to the app-only path is
            // also how this block already treats a missing or too-small file.
            if let micAudioFile = try? AVAudioFile(forReading: expectedMicPath),
               let loaded = try? AudioMixer.loadAudioFileAsFloat32(url: expectedMicPath) {
                // Kept only for a microphone-only mix. With an app track the
                // mixer reads both tracks back from their files (see the mix
                // below), and holding these here as well would keep a full
                // track alive through the app conversion and the mix.
                if appTempURL == nil { micSamples = loaded }
                micPath = expectedMicPath
                let micFileRate = Int(micAudioFile.processingFormat.sampleRate)
                logger.info("Mic audio loaded: \(expectedMicPath.lastPathComponent) (\(micFileRate) Hz)")
            } else {
                logger.warning("Mic audio could not be read — continuing with app audio only")
            }
        }

        let micDelay = MicDelayCheck.accepted(
            measuredDelay,
            appSeconds: Double(appRawBytes) / Double(MemoryLayout<Float>.size * max(actualChannels, 1) * max(actualRate, 1)),
            micSeconds: micDuration,
            recordedSeconds: recordingStopDate.timeIntervalSince(recordingStartDate),
        )

        // A microphone that started before the app tap makes `micDelay`
        // negative, which is what opening the microphone first does on every
        // dual-source recording. Rather than teach a dozen consumers a new sign,
        // the app track is padded here and the reported delay becomes zero, so
        // both files and every timeline derived from them share one origin.
        let normalisation = MicDelayNormalisation.decide(
            rawDelay: micDelay, micLoaded: micPath != nil, sampleRate: format.targetRate,
        )
        if measuredDelay != 0 {
            // Both numbers, because normalisation makes the reported one zero
            // and the measured delta would otherwise survive nowhere: not in the
            // result, the job or the sidecar. It is the size of the tap's
            // lateness, which is the thing issue #693 is about.
            logger.info(
                "Mic delay: measured \(measuredDelay)s, reported \(normalisation.reportedDelay)s, pad \(normalisation.padFrames) frames",
            )
        }

        // Loaded before the app track is written, not after, because whether a
        // microphone track exists decides whether the app track is padded below,
        // and the app WAV is on disk by the end of that block.
        // ── Convert app audio from temp file to Float32 mono ──
        var appPath: URL?
        var appSamples16k: [Float] = []

        if let appTempURL {
            // Downmix and resample to 16 kHz in one expression, so no copy of
            // the track outlives it: on the production path the temp is
            // already 16 kHz mono and all three steps hand on one buffer, and
            // a second name for it would keep a full copy alive through the
            // pad below. About 230 MB per recorded hour at 16 kHz Float32.
            appSamples16k = try AudioMixer.resample(
                downmixToMono(readRawFloat32(at: appTempURL), channels: actualChannels),
                from: actualRate, to: format.targetRate,
            )
            if normalisation.padFrames > 0 {
                appSamples16k = [Float](repeating: 0, count: normalisation.padFrames) + appSamples16k
            }
            let appFile = recDir.appendingPathComponent("\(ts)\(RecordingFileSuffix.app)")
            try AudioMixer.saveWAV(samples: appSamples16k, sampleRate: format.targetRate, url: appFile)
            appPath = appFile
            logger.info("App audio saved: \(appFile.lastPathComponent) (\(actualRate)→\(format.targetRate) Hz)")
        } else if let tempURL, FileManager.default.fileExists(atPath: tempURL.path) {
            // Clean up empty temp file left by failed app audio capture
            try? FileManager.default.removeItem(at: tempURL)
            logger.warning("App audio capture produced 0 bytes — temp file cleaned up")
        }

        // Only a session that asked for an app track can have failed to get
        // one. A mic-only recording has no tap to blame and must not log as if
        // something went wrong.
        if appPath == nil, tempURL != nil {
            logger.warning("No app audio captured — capture may have failed to create the tap")
        }

        // ── Mix via AudioMixer ──
        // Both app and mic are already at 16kHz at this point.
        let mixRate = format.targetRate
        let mixPath = recDir.appendingPathComponent("\(ts)\(RecordingFileSuffix.mix)")

        guard (appPath != nil && micPath != nil) || !appSamples16k.isEmpty || !micSamples.isEmpty else {
            throw RecorderError.noAudioData
        }
        // The mixer reads both tracks back from their files, and has to: the
        // app file holds the 16-bit rounding of `appSamples16k`, and the mix
        // has always been built from what was written, not from the floats.
        // From here on the app track held in this function is dead weight, a
        // full track (about 230 MB per recorded hour) next to the mixer's own.
        if appPath != nil, micPath != nil {
            appSamples16k = []
        }
        let recording = RecordingResult(
            mixPath: mixPath,
            appPath: appPath,
            micPath: micPath,
            micDelay: normalisation.reportedDelay,
            recordingStartDate: recordingStartDate,
            recordingStopDate: recordingStopDate,
            timelineStartDate: TimelineStart.decide(
                app: appPath.map { _ in .init(start: captureResult.appStartDate) },
                mic: micPath.map { _ in .init(start: captureResult.micStartDate) },
                offset: micDelay, appPadded: normalisation.padFrames > 0, offsetRefused: micDelay != measuredDelay,
            ),
        )
        try writeMixAtomically(to: mixPath) { staging in
            if let app = appPath, let mic = micPath {
                // Delegate mute masking, echo suppression, delay alignment, and mixing
                try AudioMixer.mix(
                    appAudioPath: app,
                    micAudioPath: mic,
                    outputPath: staging,
                    micDelay: normalisation.reportedDelay,
                    sampleRate: mixRate,
                )
            } else if !appSamples16k.isEmpty {
                try AudioMixer.saveWAV(samples: appSamples16k, sampleRate: mixRate, url: staging)
            } else {
                try AudioMixer.saveWAV(samples: micSamples, sampleRate: mixRate, url: staging)
            }
            beforeMixIsPlaced(recording)
        }

        logger.info("Mix saved: \(mixPath.lastPathComponent)")

        // The raw app temp is the canonical recovery source on the crash-
        // recovery path. Drop it only now that a durable mix exists, so a
        // failure anywhere above leaves it intact for the next recovery attempt.
        if let tempURL, appRawBytes > 0 {
            try? FileManager.default.removeItem(at: tempURL)
        }

        return recording
    }

    /// When this stem's audio was last written, across whichever tracks exist,
    /// or nil when it has none (nothing to recover, and nothing to wait for).
    nonisolated static func lastTrackWrite(stem: String, in dir: URL) -> Date? {
        let fm = FileManager.default
        return tracks(stem: stem, in: dir)
            .compactMap { (try? fm.attributesOfItem(atPath: $0.path)[.modificationDate]) as? Date }
            .max()
    }

    /// Where a recording's tracks can be while it is captured.
    nonisolated static func tracks(stem: String, in dir: URL) -> [URL] {
        (RecordingFileSuffix.appRawAny + [RecordingFileSuffix.mic]).map { dir.appendingPathComponent(stem + $0) }
    }

    /// Delete mix staging files a write cut off by the process exit left
    /// behind. Runs after crash recovery, which re-mixes a rescuable stem
    /// under a staging name of its own, so what is left is litter whether or
    /// not the stem got a mix. `cutoff` spares a write still in progress.
    nonisolated static func removeStaleMixStaging(in entries: [URL], olderThan cutoff: Date) {
        let fm = FileManager.default
        for file in entries where file.lastPathComponent.hasSuffix(RecordingFileSuffix.mixStaging) {
            if let mtime = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date,
               mtime > cutoff { continue }
            try? fm.removeItem(at: file)
        }
    }

    /// Delete recording sidecars whose recording has no audio left here. One is
    /// written before the mix takes its name, so it can be there without a mix;
    /// the tracks are there then, and the next recovery needs it. Once they are
    /// gone too, a title and a list of participants would stay for good.
    ///
    /// `entries` is the folder as it was before anything else was removed. A
    /// job that moves a recording out moves the sidecar last, so one whose
    /// tracks were still listed keeps it. A listing taken in the moment between
    /// the last track and the sidecar deletes it.
    nonisolated static func removeSidecarsWithoutAudio(in entries: [URL], olderThan cutoff: Date) {
        let fm = FileManager.default
        let withAudio = Set(entries.map(\.lastPathComponent).compactMap { name in
            RecordingFileSuffix.keptTrack(of: name)?.stem ?? RecordingFileSuffix.stripAppRaw(from: name)
        })
        for file in entries where file.lastPathComponent.hasSuffix(RecordingSidecar.recordingFilenameSuffix) {
            let stem = String(file.lastPathComponent.dropLast(RecordingSidecar.recordingFilenameSuffix.count))
            guard !withAudio.contains(stem),
                  let written = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date,
                  written < cutoff else { continue }
            try? fm.removeItem(at: file)
            logger.info("Removed the sidecar of a recording that has no audio left")
        }
    }

    /// What `finish` needs from a recording whose capture has stopped.
    struct StoppedCapture {
        var captureResult: AudioCaptureResult
        let recordingsDir: URL
        let timestamp: String
        let recordingStartDate: Date
        let recordingStopDate: Date
        /// What the recording is about, nil when the recorder was not told.
        let context: RecordingContext?
        let format: CaptureFormat
        let writeMarker: @Sendable (InProgressRecording, URL) -> Void

        /// This once its tracks are complete.
        func whenWritten() async -> Self {
            guard !captureResult.unfinishedTracks.isEmpty else { return self }
            var written = self
            written.captureResult = await captureResult.whenWritten()
            // The offset may be known only now.
            written.saveMarker()
            return written
        }

        /// The last write of the marker, for a quit during the file work: the
        /// offset may be newer than the last time the recorder asked. Zero is
        /// also what a recording with one track reports. `stopOffMain` calls it off
        /// the main thread: it is on the disk the tracks are on, which may not answer.
        func saveMarker() {
            guard captureResult.micDelay != 0 else { return }
            writeMarker(
                InProgressRecording(startedAt: recordingStartDate, context: context, micDelaySeconds: captureResult.micDelay),
                DualSourceRecorder.inProgressMarker(stem: timestamp, in: recordingsDir),
            )
        }
    }

    /// The file half of a stop: build the tracks and the mix, then drop the
    /// in-progress marker. Touches no recorder state, so it runs anywhere.
    /// What the marker says the recording is about goes into a recording
    /// sidecar before the mix takes its name, as in crash recovery: whoever
    /// stopped the recorder names it only after this returns, and a process
    /// that ends before that leaves the mix to the orphan scan.
    nonisolated static func finish(_ stopped: StoppedCapture) throws -> RecordingResult {
        func withMutes(_ built: RecordingResult) -> RecordingResult {
            var recording = built
            recording.micMuteIntervals = built.micPath != nil ? stopped.captureResult.micMuteIntervals : []
            return recording
        }
        let recording = try withMutes(buildRecording(
            from: stopped.captureResult,
            recordingsDir: stopped.recordingsDir,
            timestamp: stopped.timestamp,
            recordingStartDate: stopped.recordingStartDate,
            recordingStopDate: stopped.recordingStopDate,
            format: stopped.format,
        ) { stopped.context?.writeSidecar(for: withMutes($0)) })

        // Dropped only once the mix exists, exactly where `buildRecording`
        // drops the raw app temp. A stop whose mix write fails has not
        // finished anything, and the failure (a full disk, say) usually
        // survives to the next launch: keeping the marker lets that launch
        // re-mix from the surviving tracks, which is what the app-audio path
        // has always got from its temp. The mix itself is what stops a
        // completed recording from being recovered twice.
        try? FileManager.default.removeItem(
            at: inProgressMarker(stem: stopped.timestamp, in: stopped.recordingsDir),
        )
        MicMuteLog.remove(stem: stopped.timestamp, in: stopped.recordingsDir)
        return recording
    }
}
