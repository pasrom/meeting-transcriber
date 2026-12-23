// `@preconcurrency`: AVFoundation isn't Sendable-annotated yet; the
// AVAudioConverter input block runs synchronously, so the captured
// AVAudioPCMBuffer is safe in practice.
@preconcurrency import AVFoundation
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "AudioMixer")

/// Audio mixing, echo suppression, mute masking, and resampling utilities.
package enum AudioMixer {
    // MARK: - Mix

    /// Maximum plausible mic-to-app delay (seconds). Values beyond this indicate
    /// a corrupted timestamp (e.g. device restart mid-recording, see #99).
    static let maxMicDelay: TimeInterval = 30

    /// Clamps `delay` to ±`maxMicDelay`. Logs a warning if clamping occurred —
    /// excessive deltas usually mean the output device was switched mid-recording,
    /// resetting the first-frame timestamp on one but not the other source.
    package static func clampMicDelay(_ delay: TimeInterval) -> TimeInterval {
        let clamped = min(max(delay, -maxMicDelay), maxMicDelay)
        if clamped != delay {
            let delayStr = String(format: "%.2f", delay)
            let clampedStr = String(format: "%.2f", clamped)
            logger.warning(
                "mic_delay_clamped original=\(delayStr, privacy: .public)s clamped=\(clampedStr, privacy: .public)s — possible output-device switch during recording",
            )
        }
        return clamped
    }

    /// Mix app and mic audio tracks into a single mono WAV.
    ///
    /// Applies echo suppression, delay alignment, then averages the two tracks.
    package static func mix(
        appAudioPath: URL,
        micAudioPath: URL,
        outputPath: URL,
        micDelay: TimeInterval = 0,
        sampleRate: Int = AudioConstants.targetSampleRate,
    ) throws {
        var appSamples = try loadAudioFileAsFloat32(url: appAudioPath)
        var micSamples = try loadAudioFileAsFloat32(url: micAudioPath)

        let clampedDelay = clampMicDelay(micDelay)

        // Apply echo suppression
        if !appSamples.isEmpty && !micSamples.isEmpty {
            suppressEcho(
                appSamples: appSamples,
                micSamples: &micSamples,
                sampleRate: sampleRate,
                micDelay: clampedDelay,
            )
        }

        // Align by mic delay (shift mic samples)
        if clampedDelay > 0 {
            let delaySamples = Int(clampedDelay * Double(sampleRate))
            if delaySamples > 0 && delaySamples < micSamples.count {
                // Mic started later: prepend zeros
                micSamples = [Float](repeating: 0, count: delaySamples) + micSamples
            }
        } else if clampedDelay < 0 {
            let delaySamples = Int(-clampedDelay * Double(sampleRate))
            if delaySamples > 0 && delaySamples < appSamples.count {
                // App started later: prepend zeros to app
                appSamples = [Float](repeating: 0, count: delaySamples) + appSamples
            }
        }

        // Average the two tracks, then let go of both before the write, which
        // copies the mix into a buffer of its own: kept, they would be alive
        // next to both copies of the mix.
        let mixed = mixTracks(appSamples, micSamples)
        appSamples = []
        micSamples = []

        try saveWAV(samples: mixed, sampleRate: sampleRate, url: outputPath)
        logger.info("Mixed audio saved: \(outputPath.lastPathComponent)")
    }

    /// Average two audio tracks. If lengths differ, extend with the longer track's tail.
    static func mixTracks(_ a: [Float], _ b: [Float]) -> [Float] {
        if a.isEmpty { return b }
        if b.isEmpty { return a }

        let minLen = min(a.count, b.count)
        var result = [Float](repeating: 0, count: max(a.count, b.count))

        // Average overlapping region
        for i in 0 ..< minLen {
            result[i] = (a[i] + b[i]) / 2
        }

        // Append tail of longer track
        if a.count > minLen {
            for i in minLen ..< a.count {
                result[i] = a[i]
            }
        } else if b.count > minLen {
            for i in minLen ..< b.count {
                result[i] = b[i]
            }
        }

        return result
    }

    // MARK: - Echo Suppression

    /// RMS-based echo suppression: gate mic where app has energy.
    ///
    /// Uses 20ms analysis windows with asymmetric margins:
    /// - 2 windows before (40ms lookahead)
    /// - 10 windows after (200ms decay)
    static func suppressEcho(
        appSamples: [Float],
        micSamples: inout [Float],
        sampleRate: Int,
        micDelay: TimeInterval = 0,
        threshold: Float = 0.01,
    ) {
        let windowSize = sampleRate / 50 // 20ms windows
        guard windowSize > 0 else { return }

        let marginBefore = 2 // 40ms
        let marginAfter = 10 // 200ms

        // Compute RMS energy per window for app audio
        let appWindowCount = appSamples.count / windowSize
        guard appWindowCount > 0 else { return }

        var appRMS = [Float](repeating: 0, count: appWindowCount)
        for i in 0 ..< appWindowCount {
            let start = i * windowSize
            let end = min(start + windowSize, appSamples.count)
            var sumSq: Float = 0
            for j in start ..< end {
                sumSq += appSamples[j] * appSamples[j]
            }
            appRMS[i] = sqrt(sumSq / Float(end - start))
        }

        // Build gate mask: true = suppress
        var gateMask = [Bool](repeating: false, count: appWindowCount)
        for i in 0 ..< appWindowCount where appRMS[i] > threshold {
            let lo = max(0, i - marginBefore)
            let hi = min(appWindowCount - 1, i + marginAfter)
            for j in lo ... hi {
                gateMask[j] = true
            }
        }

        // Apply delay offset
        let delaySamples = Int(micDelay * Double(sampleRate))
        let delayWindows = delaySamples / windowSize

        // Apply gate mask to mic samples
        let micWindowCount = micSamples.count / windowSize
        for i in 0 ..< micWindowCount {
            let appIdx = i + delayWindows
            if appIdx >= 0 && appIdx < appWindowCount && gateMask[appIdx] {
                let start = i * windowSize
                let end = min(start + windowSize, micSamples.count)
                for j in start ..< end {
                    micSamples[j] = 0 // full suppression
                }
            }
        }
    }

    // MARK: - Resampling

    /// Resample audio using AVAudioConverter (proper anti-aliasing filter).
    package static func resample(_ samples: [Float], from sourceRate: Int, to targetRate: Int) -> [Float] {
        guard sourceRate != targetRate, !samples.isEmpty else { return samples }

        guard let srcFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(sourceRate), channels: 1, interleaved: false,
        ), let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(targetRate), channels: 1, interleaved: false,
        ), let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            logger.warning("AVAudioConverter init failed, falling back to linear interpolation")
            return resampleLinear(samples, from: sourceRate, to: targetRate)
        }

        let frameCount = AVAudioFrameCount(samples.count)
        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else {
            return resampleLinear(samples, from: sourceRate, to: targetRate)
        }
        srcBuffer.frameLength = frameCount
        samples.withUnsafeBufferPointer { ptr in
            // swiftlint:disable:next force_unwrapping
            srcBuffer.floatChannelData![0].initialize(from: ptr.baseAddress!, count: samples.count)
        }

        let outputCount = AVAudioFrameCount(Double(samples.count) * Double(targetRate) / Double(sourceRate))
        guard let dstBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outputCount) else {
            return resampleLinear(samples, from: sourceRate, to: targetRate)
        }

        var error: NSError?
        // The converter input block is typed `@Sendable`, so a captured
        // `var Bool` flag would trip Swift 6's concurrent-capture check —
        // even though the block actually runs synchronously while
        // `convert(to:error:withInputFrom:)` is on the stack. Box the flag
        // in a reference type so the closure captures it by-reference.
        final class InputState: @unchecked Sendable { var consumed = false }
        let inputState = InputState()
        converter.convert(to: dstBuffer, error: &error) { _, outStatus in
            if inputState.consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            inputState.consumed = true
            outStatus.pointee = .haveData
            return srcBuffer
        }

        if let error {
            logger.warning("AVAudioConverter failed: \(error.localizedDescription, privacy: .public), falling back")
            return resampleLinear(samples, from: sourceRate, to: targetRate)
        }

        // swiftlint:disable:next force_unwrapping
        return Array(UnsafeBufferPointer(start: dstBuffer.floatChannelData![0], count: Int(dstBuffer.frameLength)))
    }

    /// Linear interpolation fallback (no anti-aliasing).
    private static func resampleLinear(_ samples: [Float], from sourceRate: Int, to targetRate: Int) -> [Float] {
        let ratio = Double(targetRate) / Double(sourceRate)
        let outputCount = Int(Double(samples.count) * ratio)
        var output = [Float](repeating: 0, count: outputCount)
        for i in 0 ..< outputCount {
            let srcIdx = Double(i) / ratio
            let lo = Int(srcIdx)
            let hi = min(lo + 1, samples.count - 1)
            let frac = Float(srcIdx - Double(lo))
            output[i] = samples[lo] * (1 - frac) + samples[hi] * frac
        }
        return output
    }

    // MARK: - Convenience

    /// Length of the audio file in seconds, nil when it cannot be opened.
    package static func duration(of url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// Load any audio or video file as mono Float32 samples.
    ///
    /// Uses a 3-tier fallback: AVAudioFile → AVAsset → ffmpeg CLI.
    /// Known ffmpeg-only formats (MKV, WebM) skip Apple frameworks entirely.
    /// `ffmpegBinary` is the detected ffmpeg in production.
    package static func loadAudioAsFloat32(
        url: URL, ffmpegBinary: String? = FFmpegHelper.ffmpegPath,
    ) async throws -> (samples: [Float], sampleRate: Int) {
        // Short-circuit: known ffmpeg-only formats skip AVAudioFile + AVAsset
        if FFmpegHelper.ffmpegOnlyExtensions.contains(url.pathExtension.lowercased()) {
            return try await FFmpegHelper.loadAudioWithFFmpeg(url: url, binary: ffmpegBinary)
        }

        // Fast path: AVAudioFile opens every type the import picker offers on
        // current macOS, MP4/MOV video containers included
        do {
            let file = try AVAudioFile(forReading: url)
            let sampleRate = Int(file.processingFormat.sampleRate)
            let samples = try readSamplesFromAudioFile(file)
            return (samples, sampleRate)
        } catch let audioFileError {
            // Fallback 1: AVAssetReader. On current macOS AVAudioFile also
            // opens the MP4/MOV containers this tier was written for, so it
            // runs only when tier 1 throws on a file that is not MKV/WebM. It
            // stays because it needs no ffmpeg install and decodes through a
            // different stack (AVFoundation's asset reader rather than
            // AudioToolbox's ExtAudioFile). See `loadAudioFromAVAsset` for why
            // its reader options are what they are.
            logger.info("AVAudioFile failed for \(url.lastPathComponent, privacy: .private): \(audioFileError.localizedDescription), trying AVAsset fallback")
            do {
                return try await loadAudioFromAVAsset(url: url)
            } catch let assetError {
                // Fallback 2: ffmpeg, for files neither native tier could
                // read: a format only ffmpeg reads that the MKV/WebM
                // short-circuit above did not catch by extension (a misnamed
                // MKV, a path given over the API), or a broken file.
                logger
                    .info(
                        "AVAsset failed for \(url.lastPathComponent, privacy: .private): \(assetError.localizedDescription, privacy: .public), trying ffmpeg fallback",
                    )
                do {
                    return try await FFmpegHelper.loadAudioWithFFmpeg(url: url, binary: ffmpegBinary)
                } catch AudioMixerError.ffmpegNotAvailable {
                    // Which of the two it is cannot be told here, so the
                    // native reason leads and ffmpeg follows as a hint rather
                    // than as the cause. Only a missing ffmpeg is caught: its
                    // own failure (`ffmpegFailed`) passes through unchanged.
                    throw AudioMixerError.undecodable(assetError.localizedDescription)
                }
            }
        }
    }

    /// Load an audio or video file, resample to a target rate, and save to a new WAV file.
    ///
    /// Fast path: if the source already is a mono linear PCM WAV at `targetRate`, copies
    /// the file directly instead of decoding and re-encoding. Sources too large for one
    /// `AVAudioPCMBuffer` are streamed; ordinary sources keep the established buffered path.
    package static func resampleFile(from source: URL, to destination: URL, targetRate: Int = AudioConstants.targetSampleRate) async throws {
        // Probe the format without loading all samples — O(1) for WAV/MP3/M4A
        if let audioFile = try? AVAudioFile(forReading: source) {
            if isMonoPCMWAV(audioFile, at: source, sampleRate: targetRate) {
                try FileManager.default.copyItem(at: source, to: destination)
                // The copy carries the source's mode; the converted file is
                // written private, and this one holds the same audio.
                try FileManager.default.restrictToOwner(destination)
                return
            }
            if !canAllocateSinglePCMBuffer(frameCount: audioFile.length, format: audioFile.processingFormat) {
                do {
                    try await streamResampleFile(
                        from: source,
                        to: destination,
                        targetRate: targetRate,
                        sourceChannelCount: audioFile.processingFormat.channelCount,
                    )
                    return
                } catch {
                    logger.info(
                        "Streaming resample failed for \(source.lastPathComponent, privacy: .private): \(error.localizedDescription, privacy: .public), trying buffered fallbacks",
                    )
                }
            }
        }

        let (samples, sourceRate) = try await loadAudioAsFloat32(url: source)
        let resampled = resample(samples, from: sourceRate, to: targetRate)
        try saveWAV(samples: resampled, sampleRate: targetRate, url: destination)
    }

    /// Whether `file` is already a mono linear PCM WAV at `sampleRate`, which is
    /// what the readers of `resampleFile`'s output rely on, so it can be copied
    /// instead of converted. Bit depth is left open: a copy keeps the source's,
    /// and every reader decodes through `AVAudioFile`.
    ///
    /// The container comes from the file's header: `AVAudioFile` opens by
    /// content, so the name proves nothing.
    private static func isMonoPCMWAV(_ file: AVAudioFile, at url: URL, sampleRate: Int) -> Bool {
        let format = file.fileFormat
        return Int(format.sampleRate) == sampleRate
            && format.channelCount == 1
            && format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM
            && hasRIFFWaveHeader(url)
    }

    /// `RIFF` at offset 0 and `WAVE` at offset 8.
    private static func hasRIFFWaveHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12), header.count == 12 else { return false }
        return header.prefix(4) == Data("RIFF".utf8) && header.suffix(4) == Data("WAVE".utf8)
    }

    // MARK: - Audio I/O

    /// Frames an audio file holds, without decoding it.
    ///
    /// Constant-time on the uncompressed tracks this is called with: measured at
    /// 21-25 us for a WAV, the same for a header-only file as for nineteen
    /// megabytes. Not a general promise. The same ten minutes as `.m4a` took
    /// 979 us, because the length comes out of the sample table, so a future
    /// caller handing this a compressed file should not expect a free read.
    ///
    /// Zero for a file that cannot be opened at all, which puts an unreadable
    /// track in the same place as an empty one. That is the intended reading
    /// for the only caller: neither has anything to transcribe, and the job
    /// keeping its other track is a better outcome than failing over a file
    /// nothing downstream could have used either.
    package static func frameCount(of url: URL) -> Int {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        return Int(file.length)
    }

    /// Load an audio file as mono Float32 samples.
    /// Supports all formats readable by AVAudioFile: WAV, MP3, M4A, AIFF, FLAC,
    /// CAF, AMR (`.amr`/`.awb`), 3GPP (`.3gp`/`.3g2`) and Ogg (`.opus`/`.ogg`).
    static func loadAudioFileAsFloat32(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        return try readSamplesFromAudioFile(file)
    }

    /// RMS in dBFS for a Float32 PCM sample buffer.
    /// Returns `-Float.infinity` for an empty buffer (true silence).
    ///
    /// Takes any `Collection` rather than `[Float]` so a caller measuring part
    /// of a track can pass the slice directly. The `[Float]` form only accepted
    /// whole arrays, which forced every windowed measurement to copy its slice
    /// first, on buffers that reach hundreds of megabytes for a long meeting.
    static func rmsDecibels(samples: some Collection<Float>) -> Float {
        guard !samples.isEmpty else { return -.infinity }
        let sumSq = samples.reduce(Float(0)) { $0 + $1 * $1 }
        let rms = (sumSq / Float(samples.count)).squareRoot()
        return 20 * log10(max(rms, 1e-10))
    }

    /// Convenience: RMS in dBFS for a WAV / AVAudioFile-readable file.
    /// Returns `nil` if the file cannot be read.
    package static func rmsDecibels(forFileAt url: URL) -> Float? {
        guard let samples = try? loadAudioFileAsFloat32(url: url) else { return nil }
        return rmsDecibels(samples: samples)
    }

    /// Read mono Float32 samples from an already-opened AVAudioFile.
    ///
    /// Reads in chunks until the file's last frame (`readFrames`), because
    /// one `AVAudioFile.read(into:)` sized to the whole file can return short
    /// without an error. Measured on macOS 27.2.1 for a mono 32-bit float WAV
    /// or CAF longer than 65,536 frames: it stops at a multiple of 1,024 and
    /// drops up to 1,023 frames of the end (100,000 frames read as 99,328).
    /// Stereo float, 16-bit and shorter files read whole there. The app's own
    /// recordings and intermediates are 16-bit; an imported mono float file
    /// is what was cut short. A file that ends before its stated length is
    /// still loaded short, with a warning.
    private static func readSamplesFromAudioFile(_ file: AVAudioFile) throws -> [Float] {
        let format = file.processingFormat
        guard file.length > 0 else { return [] }
        // Still the bound on what is loaded whole, as when this was one read.
        guard canAllocateSinglePCMBuffer(frameCount: file.length, format: format) else {
            throw AudioMixerError.bufferCreationFailed
        }
        let total = Int(file.length)

        let channelCount = Int(format.channelCount)
        let scale = 1.0 / Float(channelCount)
        var mono: [Float] = []
        mono.reserveCapacity(total)
        let read = try readFrames(from: file, count: total) { floatData, count in
            if channelCount == 1 {
                mono.append(contentsOf: UnsafeBufferPointer(start: floatData[0], count: count))
                return
            }
            // Stereo → mono (average channels): one channel at a time, then
            // scaled, as before the reads were chunked.
            let start = mono.count
            mono.append(contentsOf: repeatElement(0, count: count))
            mono.withUnsafeMutableBufferPointer { out in
                for ch in 0 ..< channelCount {
                    let channelPtr = floatData[ch]
                    for i in 0 ..< count {
                        out[start + i] += channelPtr[i]
                    }
                }
                for i in start ..< start + count {
                    out[i] *= scale
                }
            }
        }
        if read < total {
            logger.warning("audio_read_short read=\(read, privacy: .public) length=\(total, privacy: .public)")
        }
        return mono
    }

    /// Call `readChunk` until `total` frames are read or it returns zero.
    /// `readChunk` is handed the number of frames still missing, may read
    /// fewer, and returns how many it read. Returns the frames read.
    ///
    /// A read at the end of the file throws `eofErr` rather than returning
    /// zero frames (seen for WAV, FLAC and AAC). The loop only gets there when
    /// a file decodes to fewer frames than its `length` says, which a single
    /// read used to answer with a short buffer, so once frames were read that
    /// error ends the loop instead of failing the whole load.
    static func readAllFrames(total: Int, readChunk: (_ maxFrames: Int) throws -> Int) throws -> Int {
        var position = 0
        while position < total {
            let read: Int
            do {
                read = try readChunk(total - position)
            } catch let error as NSError where position > 0
                && error.domain == NSOSStatusErrorDomain && error.code == Int(eofErr) {
                break
            }
            guard read > 0 else { break }
            position += min(read, total - position)
        }
        return position
    }

    /// `AVAudioPCMBuffer` ultimately multiplies these values as unsigned 32 bit
    /// integers. Check the decoded size first because the Objective-C exception
    /// raised by an overflow cannot be caught by Swift's `do` / `catch`.
    static func canAllocateSinglePCMBuffer(frameCount: AVAudioFramePosition, format: AVAudioFormat) -> Bool {
        guard frameCount > 0, frameCount <= AVAudioFramePosition(UInt32.max) else { return false }

        let bytesPerFrame = UInt64(format.streamDescription.pointee.mBytesPerFrame)
        let bufferCount = format.isInterleaved ? UInt64(1) : UInt64(format.channelCount)
        guard bytesPerFrame > 0, bufferCount > 0 else { return false }

        let (bytesPerBuffer, frameOverflow) = UInt64(frameCount).multipliedReportingOverflow(by: bytesPerFrame)
        guard !frameOverflow else { return false }

        let alignment = UInt64(16)
        let remainder = bytesPerBuffer % alignment
        let padding = remainder == 0 ? 0 : alignment - remainder
        let (alignedBytesPerBuffer, alignmentOverflow) = bytesPerBuffer.addingReportingOverflow(padding)
        guard !alignmentOverflow else { return false }

        let (decodedByteCount, channelOverflow) = alignedBytesPerBuffer.multipliedReportingOverflow(by: bufferCount)
        return !channelOverflow && decodedByteCount <= UInt64(UInt32.max)
    }

    /// Save Float32 mono samples to a 16-bit PCM WAV file.
    package static func saveWAV(samples: [Float], sampleRate: Int, url: URL) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false,
        ) else {
            throw AudioMixerError.formatCreationFailed
        }

        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
            ],
        )

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw AudioMixerError.bufferCreationFailed
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)

        // swiftlint:disable:next force_unwrapping
        let dst = buffer.floatChannelData![0]
        samples.withUnsafeBufferPointer { src in
            dst.initialize(from: src.baseAddress!, count: samples.count) // swiftlint:disable:this force_unwrapping
        }

        try file.write(from: buffer)

        // Restrict permissions to owner-only (0600) — audio may contain sensitive meeting content
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path,
        )
    }
}

package enum AudioMixerError: LocalizedError {
    case bufferCreationFailed
    case noFloatData
    case formatCreationFailed
    case noAudioTrack
    case audioExtractionFailed(String)
    /// No decoder could read the file: both native tiers failed and ffmpeg is
    /// not installed or could not be started. Carries the last native tier's
    /// reason.
    case undecodable(String)
    case ffmpegNotAvailable
    case ffmpegFailed(String)

    /// Appended to `undecodable`: the chain cannot tell a broken file from a
    /// format only ffmpeg reads.
    private static let ffmpegHint = "If the file is intact, its format may need ffmpeg (brew install ffmpeg)."

    /// `reason` trimmed and ended with a period, unless it already ends a
    /// sentence, so the hint after it does not run on or double the stop. The
    /// stock NSError text ends in ".)" ("... (OSStatus error -12848.)").
    private static func sentence(_ reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let stops = [".", "!", "?", ".)", "!)", "?)"]
        return stops.contains { trimmed.hasSuffix($0) } ? trimmed : trimmed + "."
    }

    package var errorDescription: String? {
        switch self {
        case .bufferCreationFailed: "Failed to create audio buffer"
        case .noFloatData: "Audio buffer has no float data"
        case .formatCreationFailed: "Failed to create audio format"
        case .noAudioTrack: "File contains no audio track"
        case let .audioExtractionFailed(detail): "Audio extraction failed: \(detail)"
        case let .undecodable(reason): "Could not decode the audio file: \(Self.sentence(reason)) \(Self.ffmpegHint)"
        case .ffmpegNotAvailable: "ffmpeg not found. Install: brew install ffmpeg"
        case let .ffmpegFailed(detail): "ffmpeg failed: \(detail)"
        }
    }
}
