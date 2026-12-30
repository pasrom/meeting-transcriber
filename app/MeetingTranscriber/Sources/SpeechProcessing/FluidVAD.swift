import Audio
import Core
import FluidAudio
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "FluidVAD")

// MARK: - VADConfig

/// Configuration for Voice Activity Detection.
/// Used by PipelineQueue: `nil` means disabled, non-nil means enabled.
package struct VADConfig {
    package let threshold: Float

    package init(threshold: Float) {
        self.threshold = threshold
    }
}

// MARK: - SpeechRegion

/// A stretch of the recording that is transcribed: detected speech and the
/// silence kept around it.
package struct SpeechRegion {
    let start: TimeInterval
    let end: TimeInterval
    /// How much of the region is silence, before the speech and after it.
    var leadIn: TimeInterval = 0
    var leadOut: TimeInterval = 0

    var duration: TimeInterval {
        end - start
    }
}

// MARK: - VadSegmentMap

/// Maps between the timeline of the trimmed audio, speech and the silence kept
/// around it, and that of the recording.
/// Pure value type — no FluidAudio dependency, fully testable.
package struct VadSegmentMap {
    package let segments: [SpeechRegion]
    let sampleRate: Int

    /// More than a `Float`, as WhisperKit gives its times, is off in a day of
    /// audio (8 ms), and half of the smallest step between two times (20 ms).
    private static let tolerance: TimeInterval = 0.01

    /// Total duration of the trimmed audio.
    package var trimmedDuration: TimeInterval {
        placedRegions.last?.trimmedEnd ?? 0
    }

    /// A region and where it lies in the trimmed audio, in whole samples of
    /// both. The audio is cut by the same ranges, so the two cannot drift apart.
    private struct PlacedRegion {
        let index: Int
        let region: SpeechRegion
        let samples: Range<Int>
        let trimmedStart: TimeInterval
        let trimmedEnd: TimeInterval

        /// Clamped to the region.
        func toOriginal(_ trimmedTime: TimeInterval) -> TimeInterval {
            region.start + min(max(0, trimmedTime - trimmedStart), trimmedEnd - trimmedStart)
        }
    }

    private var placedRegions: [PlacedRegion] {
        func sample(_ time: TimeInterval) -> Int {
            Int((time * Double(sampleRate)).rounded())
        }
        var count = 0
        return segments.enumerated().map { index, region in
            let samples = sample(region.start) ..< sample(region.end)
            defer { count += samples.count }
            return PlacedRegion(
                index: index, region: region, samples: samples,
                trimmedStart: TimeInterval(count) / Double(sampleRate),
                trimmedEnd: TimeInterval(count + samples.count) / Double(sampleRate),
            )
        }
    }

    /// Remap transcript segment timestamps from trimmed back to original timeline.
    /// Copy-and-mutate rather than a memberwise rebuild, so fields the remap
    /// does not touch survive it (the rebuild form is how the dual-source
    /// delay shift once lost `suppressed`).
    package func remapTimestamps(_ transcript: [TimestampedSegment]) -> [TimestampedSegment] {
        let regions = placedRegions
        return transcript.map { seg in
            var out = seg
            (out.start, out.end) = Self.originalSpan(start: seg.start, end: seg.end, in: regions)
            // The other way round at a junction: the words can be on either side.
            if let within = seg.heardWithin,
               let first = regions.first(where: { $0.trimmedEnd >= within.lowerBound - Self.tolerance }) ?? regions.last,
               let last = regions.last(where: { $0.trimmedStart <= within.upperBound + Self.tolerance }) ?? regions.first {
                let start = first.toOriginal(within.lowerBound)
                out.heardWithin = start ... max(start, last.toOriginal(within.upperBound))
            }
            return out
        }
    }

    /// Where a segment of the trimmed audio lies in the recording. Regions meet
    /// there without a gap, so one trimmed time stands for two moments that can
    /// be minutes apart: a start belongs to the region that begins there, an end
    /// to the one that ends there. Engines also put an edge anywhere in the
    /// silence beside the speech. So a segment that crosses a junction and
    /// begins after the speech before it, or ends before the speech after it,
    /// is taken to have no part of that region; if that leaves none, it stays
    /// where the larger part of it lies. Any other segment across a junction holds
    /// words from both sides, and spans the silence between them.
    private static func originalSpan(
        start: TimeInterval, end: TimeInterval, in regions: [PlacedRegion],
    ) -> (start: TimeInterval, end: TimeInterval) {
        guard var first = regions.last(where: { $0.trimmedStart <= start }) ?? regions.first,
              var last = regions.first(where: { $0.trimmedEnd >= end }) ?? regions.last
        else { return (start, end) }

        if first.index < last.index {
            let beginsAfterSpeech = start >= first.trimmedEnd - first.region.leadOut - tolerance
            let endsBeforeSpeech = end <= last.trimmedStart + last.region.leadIn + tolerance
            let onlySilence = beginsAfterSpeech && endsBeforeSpeech && last.index == first.index + 1
            if beginsAfterSpeech, !onlySilence || first.trimmedEnd - start <= end - last.trimmedStart {
                first = regions[first.index + 1]
            }
            if endsBeforeSpeech, first.index < last.index {
                last = regions[last.index - 1]
            }
        }
        let originalStart = first.toOriginal(start)
        return (originalStart, max(originalStart, last.toOriginal(end)))
    }

    /// Extract the samples of the regions from the full audio buffer.
    package func extractSpeechSamples(from audio: [Float]) -> [Float] {
        let ranges = placedRegions.map { $0.samples.clamped(to: audio.indices) }
        var result: [Float] = []
        result.reserveCapacity(ranges.reduce(0) { $0 + $1.count })
        for range in ranges {
            result.append(contentsOf: audio[range])
        }
        return result
    }
}

// MARK: - FluidVAD

/// Voice Activity Detection using FluidAudio's Silero VAD v6.
/// Lazily creates VadManager on first use.
///
/// `@unchecked Sendable` because `PipelineQueue` caches a single instance
/// and reuses it across jobs, and live transcription shares one instance
/// across the mic + app `StreamingTranscriber` actors that call its
/// streaming methods concurrently. The mutable `manager` / `loadingTask`
/// fields are protected by `loadLock`; concurrent first callers all
/// await the same single-flight `Task` instead of racing on lazy init.
package final class FluidVAD: @unchecked Sendable {
    private static let mergeGapSeconds: TimeInterval = 0.3
    private static let minRegionSeconds: TimeInterval = 0.15
    /// Silence left in the audio on each side of detected speech, see
    /// `keepingSilence`.
    static let keptSilenceSeconds: TimeInterval = 0.75

    package let threshold: Float
    private let loadLock = NSLock()
    private var manager: VadManager?
    private var loadingTask: Task<VadManager, any Error>?

    /// Builds the FluidAudio manager, fetching its model on first use.
    typealias ManagerLoad = @Sendable (VadConfig) async throws -> VadManager
    private let loadManager: ManagerLoad

    package convenience init(threshold: Float = 0.5) {
        self.init(threshold: threshold) { try await VadManager(config: $0) }
    }

    init(threshold: Float, loadManager: @escaping ManagerLoad) {
        self.threshold = threshold
        self.loadManager = loadManager
    }

    private enum LoadStep {
        case ready(VadManager)
        case pending(Task<VadManager, any Error>)
    }

    /// Ensure the VadManager is loaded, creating it lazily on first use.
    /// Safe to call concurrently from multiple tasks — the first caller
    /// kicks off the load, the rest await the same `Task`. Without this
    /// dedupe, two parallel first calls race on `manager` (TSan-visible)
    /// and trigger duplicate CoreML compiles of the Silero model.
    ///
    /// On failure the shared `Task` is dropped so the next call retries
    /// from scratch (the same clear-on-failure invariant `SingleFlight`
    /// documents for the engine loaders). An awaiter
    /// being cancelled only cancels its own `await`; the underlying load
    /// continues so other awaiters still receive the manager.
    private func ensureManager() async throws -> VadManager {
        switch nextLoadStep() {
        case let .ready(mgr): mgr
        case let .pending(task): try await task.value
        }
    }

    /// Synchronous helper so `NSLock` never spans an async suspension.
    private func nextLoadStep() -> LoadStep {
        loadLock.lock()
        defer { loadLock.unlock() }
        if let manager { return .ready(manager) }
        if let existing = loadingTask { return .pending(existing) }
        let threshold = self.threshold
        let loadManager = self.loadManager
        let task = Task<VadManager, any Error> { [weak self] in
            let config = VadConfig(defaultThreshold: threshold)
            do {
                let mgr = try await loadManager(config)
                self?.commitLoaded(mgr)
                return mgr
            } catch {
                // Drop the failed Task so the next caller retries; without
                // this, every future caller awaits the same poisoned Task
                // and re-throws the original error for the process lifetime.
                self?.clearLoadingTask()
                throw error
            }
        }
        loadingTask = task
        return .pending(task)
    }

    private func commitLoaded(_ mgr: VadManager) {
        loadLock.lock()
        manager = mgr
        loadingTask = nil
        loadLock.unlock()
        logger.info("VAD model loaded (threshold: \(self.threshold))")
    }

    private func clearLoadingTask() {
        loadLock.lock()
        defer { loadLock.unlock() }
        loadingTask = nil
    }

    /// Detect speech regions from pre-loaded audio samples (16kHz Float32).
    package func detectSpeech(samples: [Float]) async throws -> VadSegmentMap {
        let mgr = try await ensureManager()
        let results = try await mgr.process(samples)
        let audioDuration = Double(samples.count) / Double(VadManager.sampleRate)
        return buildSegmentMap(from: results, audioDuration: audioDuration)
    }

    /// Convert per-chunk VAD results into merged, filtered speech regions.
    private func buildSegmentMap(from results: [VadResult], audioDuration: TimeInterval) -> VadSegmentMap {
        let chunkDuration = Double(VadManager.chunkSize) / Double(VadManager.sampleRate) // ~0.256s
        let speech = Self.speechRegions(
            fromProbabilities: results.map(\.probability),
            threshold: threshold,
            chunkDuration: chunkDuration,
            mergeGap: Self.mergeGapSeconds,
            minRegion: Self.minRegionSeconds,
        )
        let regions = Self.keepingSilence(Self.keptSilenceSeconds, around: speech, audioDuration: audioDuration)

        let map = VadSegmentMap(segments: regions, sampleRate: AudioConstants.targetSampleRate)
        let keptDuration = map.trimmedDuration
        let speechDuration = speech.reduce(0.0) { $0 + $1.duration }
        let speechStr = String(format: "%.1f", speechDuration)
        let totalStr = String(format: "%.1f", audioDuration)
        let keptStr = String(format: "%.1f", keptDuration)
        let trimRatio = audioDuration > 0 ? (1.0 - keptDuration / audioDuration) : 0
        let trimRatioStr = String(format: "%.2f", trimRatio)
        logger.info(
            "vad_extract regions=\(regions.count, privacy: .public) speech=\(speechStr, privacy: .public)s kept=\(keptStr, privacy: .public)s total=\(totalStr, privacy: .public)s trimRatio=\(trimRatioStr, privacy: .public)",
        )

        return map
    }

    // MARK: - Streaming API (live transcription)

    /// Opaque state threaded across consecutive `processStreamingChunk` calls.
    /// Callers must not introspect — pass back unchanged on the next call.
    typealias StreamState = VadStreamState

    /// A speech boundary detected by the streaming hysteresis state machine.
    /// Wraps `FluidAudio.VadStreamEvent` so callers don't have to import
    /// FluidAudio just to switch on the event kind.
    package struct StreamEvent: Equatable {
        package enum Kind: Equatable {
            case speechStart
            case speechEnd
        }

        let kind: Kind
        /// Sample index (16 kHz) at which the boundary occurred, relative to
        /// the cumulative stream start (the same axis as `state.processedSamples`).
        let sampleIndex: Int
        /// Wall-clock time of the boundary when `returnSeconds: true`.
        let time: TimeInterval?
    }

    /// Construct a fresh streaming state mirroring Silero's `reset_states`.
    /// Threaded across `processStreamingChunk` calls — one per channel.
    func makeStreamState() async throws -> StreamState {
        let mgr = try await ensureManager()
        return await mgr.makeStreamState()
    }

    /// Process a single audio chunk (16 kHz mono Float32) and return the
    /// updated state plus an optional speech boundary event. Caller is
    /// responsible for delivering chunks at the model's expected size
    /// (`VadManager.chunkSize`, 4096 samples ≈ 256 ms at 16 kHz).
    func processStreamingChunk(
        _ chunk: [Float],
        state: StreamState,
    ) async throws -> (state: StreamState, event: StreamEvent?) {
        let mgr = try await ensureManager()
        let result = try await mgr.processStreamingChunk(
            chunk,
            state: state,
            returnSeconds: true,
            timeResolution: 2,
        )
        let event = result.event.map { ev in
            StreamEvent(
                kind: ev.kind == .speechStart ? .speechStart : .speechEnd,
                sampleIndex: ev.sampleIndex,
                time: ev.time,
            )
        }
        return (result.state, event)
    }

    /// Pure core of `buildSegmentMap`: turn a stream of per-chunk speech
    /// probabilities into merged, duration-filtered speech regions. Extracted as
    /// a static over `[Float]` so the hysteresis + merge + min-duration math (the
    /// logic that, with `keepingSilence`, decides which audio is transcribed) is
    /// unit-testable without a loaded VAD model. `chunkDuration` is each chunk's
    /// wall-clock length; a chunk counts as speech when its probability is `>=`
    /// `threshold`; an open region is closed at the end of the stream; regions
    /// closer than `mergeGap` are merged, then any shorter than `minRegion` are
    /// dropped.
    static func speechRegions(
        fromProbabilities probabilities: [Float],
        threshold: Float,
        chunkDuration: TimeInterval,
        mergeGap: TimeInterval,
        minRegion: TimeInterval,
    ) -> [SpeechRegion] {
        var regions: [SpeechRegion] = []
        var speechStart: TimeInterval?

        for (index, probability) in probabilities.enumerated() {
            let chunkTime = Double(index) * chunkDuration
            if probability >= threshold {
                if speechStart == nil {
                    speechStart = chunkTime
                }
            } else if let start = speechStart {
                regions.append(SpeechRegion(start: start, end: chunkTime))
                speechStart = nil
            }
        }
        // Close any open region at the end of the stream.
        if let start = speechStart {
            regions.append(SpeechRegion(start: start, end: Double(probabilities.count) * chunkDuration))
        }

        regions = mergeCloseRegions(regions, maxGap: mergeGap)
        return regions.filter { $0.duration >= minRegion }
    }

    /// Widens each region by up to `silence` seconds on both sides, within the
    /// recording. Regions that meet become one, so a gap is only ever shortened
    /// to twice `silence` and never lengthened. Longer than the pause that ends
    /// a segment (`TimestampedSegment.pauseSplitSeconds`), what is left is meant
    /// to let an engine see that there was a pause: speech butted against speech
    /// ran two turns into one sentence. It also keeps the quiet beginning and
    /// end of a word the detector did not count as speech.
    static func keepingSilence(
        _ silence: TimeInterval, around speech: [SpeechRegion], audioDuration: TimeInterval,
    ) -> [SpeechRegion] {
        var kept: [SpeechRegion] = []
        for region in speech where region.start < audioDuration {
            let speechEnd = min(region.end, audioDuration)
            let start = max(0, region.start - silence)
            let end = min(audioDuration, speechEnd + silence)
            if let last = kept.last, start <= last.end {
                kept[kept.count - 1] = SpeechRegion(
                    start: last.start, end: end, leadIn: last.leadIn, leadOut: end - speechEnd,
                )
            } else {
                kept.append(SpeechRegion(
                    start: start, end: end, leadIn: region.start - start, leadOut: end - speechEnd,
                ))
            }
        }
        return kept
    }

    /// Merge regions that are closer together than maxGap seconds.
    private static func mergeCloseRegions(_ regions: [SpeechRegion], maxGap: TimeInterval) -> [SpeechRegion] {
        guard !regions.isEmpty else { return [] }
        var merged: [SpeechRegion] = [regions[0]]
        for region in regions.dropFirst() {
            // swiftlint:disable:next force_unwrapping
            let last = merged.last!
            if region.start - last.end < maxGap {
                merged[merged.count - 1] = SpeechRegion(start: last.start, end: region.end)
            } else {
                merged.append(region)
            }
        }
        return merged
    }
}
