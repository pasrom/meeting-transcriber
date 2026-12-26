import Audio
import AVFoundation
import Core
import Foundation
import os.log
import SpeechProcessing

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue+EchoBleed")

/// Warns when a dual-source recording carries the same speech on both tracks,
/// which happens when the loudspeaker output is picked up by the microphone.
///
/// Lives in its own file rather than in `PipelineQueue+Stages.swift`, which is
/// already at the length where `file_length` had to be suppressed.
///
/// The warning rides the menu-bar job entry and the automation API, both of
/// which are always reachable. That matters: a notification is not, and this
/// app has already been bitten by making a feature depend on one being seen.
/// What the transcribe stage carries from the detector pass to the segment
/// classification: the verdict everything is gated on, and the per-window
/// scores whose lags say where the two tracks actually match. The scores stay
/// in memory rather than on the job on purpose — they grow with the recording,
/// and the wire shape (`EchoDetectionDTO`) deliberately leaves them behind.
struct EchoBleedAnalysis {
    let verdict: EchoVerdict
    let windowScores: [EchoBleedDetector.WindowScore]
    /// Share of scored windows that carried bleed, and how many were scored.
    /// Only meaningful on an `.affected` analysis, which is the only one the
    /// announcement says anything about. `nil` when the plain share rule did
    /// not fire: the verdict then came from the far-end share or the lag lock,
    /// and the share over every window understates what they found.
    let affectedPercent: Int?
    let windowsScored: Int
    /// The stretch of the two files the scores were taken from; their lags
    /// count from its two starts.
    let span: EchoSpan

    init(
        verdict: EchoVerdict,
        windowScores: [EchoBleedDetector.WindowScore] = [],
        affectedPercent: Int? = nil,
        windowsScored: Int = 0,
        span: EchoSpan = EchoSpan(),
    ) {
        self.verdict = verdict
        self.windowScores = windowScores
        self.affectedPercent = affectedPercent
        self.windowsScored = windowsScored
        self.span = span
    }
}

/// Where in each file the echo analysis starts reading, in seconds: the same
/// moment of the recording in both.
struct EchoSpan {
    var app: TimeInterval = 0
    var mic: TimeInterval = 0

    /// The first moment both tracks cover, or the first sound of the app when
    /// that is later. Before it there is nothing the microphone could have
    /// picked up, and the silence a late app track is padded with would
    /// otherwise use up the bounded stretch that gets analysed.
    /// `micDelay` is microphone minus app, so app second `t` is microphone
    /// second `t - micDelay`.
    init(firstAppSound: TimeInterval, micDelay: TimeInterval) {
        app = max(firstAppSound, micDelay, 0)
        mic = app - micDelay
    }

    init() {}
}

extension PipelineQueue {
    /// Only this much of a recording is analysed. The detector needs enough to
    /// characterise the meeting, not all of it, and reading a two-hour track
    /// whole would add a second large peak next to the one `mix` already makes.
    /// The affected recordings measured so far carry bleed through 34 % to 77 %
    /// of their windows, so the opening minutes show it. The cost is that bleed
    /// starting later goes unseen, which is why the warning names the span it
    /// looked at instead of claiming the whole recording.
    nonisolated static let echoBleedAnalysisSeconds = 600.0

    /// Async, and the work runs off the main actor on purpose. `PipelineQueue`
    /// is `@MainActor`; decoding up to two ten-minute tracks and running the
    /// envelope pass over them synchronously would block the UI for as long as
    /// it takes. Every neighbouring stage awaits for the same reason.
    ///
    /// The verdict is recorded on the job (`recordEchoVerdict`), which is where
    /// every later reader takes it from — the naming stage derives its
    /// `EchoVerdict` from `job.echo`. The return carries the verdict for a
    /// caller that need not re-read the job, plus the per-window scores the
    /// segment classification aligns with; those exist only here, since the
    /// recorded DTO deliberately drops the series.
    func measureEchoBleed(jobID: UUID, appURL: URL, micURL: URL, micDelay: TimeInterval) async -> EchoBleedAnalysis {
        let analysed = await Task.detached(priority: .utility) { () -> (result: EchoBleedDetector.Result, span: EchoSpan)? in
            let span = EchoSpan(firstAppSound: Self.firstSoundWindow(appURL), micDelay: micDelay)
            let seconds = Self.echoBleedAnalysisSeconds
            guard let (app, appRate, _) = Self.loadBounded(appURL, from: span.app, maxSeconds: seconds),
                  let (mic, micRate, _) = Self.loadBounded(micURL, from: span.mic, maxSeconds: seconds)
            else {
                logger.warning("echo_bleed skipped: a track could not be read, or the two do not overlap")
                return nil
            }
            // One rate feeds both envelopes, so mismatched tracks would sit on
            // different time bases and every lag would be meaningless — a
            // confident wrong verdict rather than an absent one.
            guard appRate == micRate else {
                logger.warning("echo_bleed skipped: track sample rates differ (\(appRate, privacy: .public) vs \(micRate, privacy: .public))")
                return nil
            }
            return EchoBleedDetector.analyse(app: app, mic: mic, sampleRate: appRate).map { ($0, span) }
        }.value

        guard let (result, span) = analysed else { return EchoBleedAnalysis(verdict: .notMeasured) }
        let percent = Int((result.affectedWindowShare * 100).rounded())
        let scored = result.windowsScored
        let hits = result.windowsAffected
        // Recorded whether or not it fires. A driver, and a field report, must be
        // able to tell "analysed, nothing found" from "never analysed", and a
        // near-miss share is what makes a false negative diagnosable later.
        recordEchoVerdict(jobID: jobID, EchoDetectionDTO(result, micDelay: micDelay))
        // Which rule fired, since the share alone no longer decides: a
        // recording can be affected at a share under the threshold.
        let routes = result.routes
        let routeNames = routes.isEmpty ? "none" : routes.map(\.rawValue).joined(separator: ",")
        let summary = "share=\(percent)% windows=\(scored) affected=\(hits) route=\(routeNames)"
        logger.info("echo_bleed \(summary, privacy: .public)")
        // The per-window series, so a field report is diagnosable with no audio
        // attached. It answers the two questions the share alone cannot: whether
        // a miss sat just under the threshold or nowhere near it, and whether the
        // windows peaked at one stable lag (bleed travels a fixed path) or
        // scattered across the search range (a coincidence). Numbers only — no
        // audio, no transcript, nothing derived from what was said.
        let detail = Self.windowDetail(result.windows)
        logger.info("echo_bleed windows=\(detail, privacy: .public)")
        guard !routes.isEmpty else { return EchoBleedAnalysis(verdict: .clean, windowScores: result.windowScores, span: span) }
        return EchoBleedAnalysis(
            verdict: .affected, windowScores: result.windowScores,
            // Carried rather than recomputed later: the announcement says what
            // was measured, and the two numbers it says it by have to be the
            // ones the verdict came from.
            affectedPercent: routes.contains(.share) ? percent : nil,
            windowsScored: scored,
            span: span,
        )
    }

    /// Tells the user what the measurement found, once the remedy has had its
    /// turn. Split from the measurement because the sentence in the middle
    /// depends on what actually happened afterwards: promising that the far end
    /// was removed, before the run that removes it, would be a claim the app
    /// cannot keep when the model is missing or the canceller throws.
    func announceEchoBleed(_ analysis: EchoBleedAnalysis, jobID: UUID, echoRemoved: Bool) {
        guard analysis.verdict == .affected else { return }
        // Says what was measured, not more: the share is over the windows that
        // were scored inside the analysed span, which for a long meeting is a
        // fraction of it.
        let analysedSeconds = Double(analysis.windowsScored) * EchoBleedDetector.windowSeconds
        let minutes = Int((analysedSeconds / 60).rounded())
        // "1 minutes" is reachable: the minimum firing configuration is three
        // ten-second windows, and the E2E fixture produces four.
        let span = minutes == 1 ? "minute" : "minutes"
        // Without the share when another rule made the call: a masked or
        // intermittent far end can bleed wherever it talks and still light up
        // only a few windows, and "in 5 %" would tell the user it hardly matters.
        let share = analysis.affectedPercent.map { "\($0)% of " } ?? ""
        let head = "Speaker output was picked up by the microphone in \(share)the \(minutes) \(span) analysed."
        let tail = echoRemoved
            ? "It was removed from the microphone track before transcription. Headphones still give the cleaner recording."
            : "Remote speech may appear twice in the transcript. Using headphones avoids it."
        // Third sentence because the consequence is otherwise invisible: naming
        // speakers on this recording will look like it worked and teach the app
        // nothing. Saying so here is honest — the quarantine follows from this
        // same verdict, so it is a statement of fact rather than a prediction.
        // Unchanged by cancellation on purpose: the quarantine is a safety
        // measure, and lifting it on a repair that has never been watched in
        // the field is exactly the trade this project keeps refusing.
        let db = "Voices from this recording are not added to the speaker database."
        addWarning(id: jobID, "\(head) \(tail) \(db)")
    }

    /// Per microphone segment: is it the loudspeaker coming back?
    ///
    /// Only runs on a recording the detector already called affected. Removing
    /// transcript lines is a visible edit, so it is tied to the verdict the user
    /// was told about rather than applied on any recording that happens to
    /// correlate. The known cost: a recording too short for a verdict keeps its
    /// duplicates, which is the same span where the warning stays silent.
    ///
    /// Loads the two tracks a second time rather than sharing the detector's
    /// copy. The stage it sits in runs two Whisper passes, so a bounded decode
    /// beside them does not register, and threading megabytes of samples from a
    /// detached task through the actor to keep them alive would cost more than
    /// it saves.
    func classifyMicEcho(
        remedy: EchoRemedy,
        analysis: EchoBleedAnalysis,
        // One argument, the way the neighbouring dual-track diarization call
        // already spells the same three: they are never meaningful apart, and
        // apart they were the fifth, sixth and seventh things a reader had to
        // keep in order at the call site.
        tracks: (app: URL, mic: URL, micDelay: TimeInterval),
        micSegments: [TimestampedSegment],
    ) async -> [EchoSegmentVerdict] {
        // The remedy, not the setting: with cancellation on there is nothing
        // here to find, because the far end is already out of the audio these
        // segments were transcribed from, and this measure was calibrated on
        // audio that still had it.
        guard remedy == .transcriptDedup, analysis.verdict == .affected, !micSegments.isEmpty else { return [] }
        let windowScores = analysis.windowScores
        let span = analysis.span
        return await Task.detached(priority: .utility) { () -> [EchoSegmentVerdict] in
            let analysed = Self.echoBleedAnalysisSeconds
            guard let (app, appRate, _) = Self.loadBounded(tracks.app, from: span.app, maxSeconds: analysed),
                  let (mic, micRate, micContinues) = Self.loadBounded(tracks.mic, from: span.mic, maxSeconds: analysed),
                  appRate == micRate
            else {
                logger.warning("echo_dedup skipped: tracks unreadable or at different rates")
                return []
            }
            return EchoSegmentClassifier.classify(
                app: app, mic: mic, sampleRate: appRate, micDelay: tracks.micDelay - (span.app - span.mic),
                micSegments: micSegments, micStart: span.mic, micContinues: micContinues, windowScores: windowScores,
            )
        }.value
    }

    /// Renders the per-window series as `corr@lagms` pairs, e.g.
    /// `0.79@20 - 0.87@10`. Compact on purpose: this goes out on every
    /// dual-source job, and a long recording has dozens of windows. An
    /// unscored window is a `-` at its own index rather than left out, so the
    /// n-th entry stays the n-th ten seconds of what was compared.
    nonisolated static func windowDetail(_ windows: [EchoBleedDetector.WindowScore?]) -> String {
        windows.map { score in
            guard let score else { return "-" }
            let corr = String(format: "%.2f", score.correlation)
            let lagMs = Int((score.lagSeconds * 1000).rounded())
            return "\(corr)@\(lagMs)"
        }.joined(separator: " ")
    }

    /// Start of the first detector window of the file with any sound in it, 0
    /// when it has none. Exact zeros only: that is what padding is, and what
    /// the tap delivers while the app plays nothing. In whole windows, so the
    /// windows with sound stay the ones a reading from the start would have.
    nonisolated private static func firstSoundWindow(_ url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { return 0 }
        let window = Int(EchoBleedDetector.windowSeconds * file.processingFormat.sampleRate)
        var index = 0
        while let samples = try? AudioMixer.readFirstChannel(of: file, count: window), !samples.isEmpty {
            if samples.contains(where: { $0 != 0 }) { return Double(index) * EchoBleedDetector.windowSeconds }
            index += 1
        }
        return 0
    }

    /// Reads at most `maxSeconds` of a mono file as Float32, from `start` on,
    /// and says whether the file goes on after them.
    /// `nonisolated` so it can run off the main actor.
    nonisolated private static func loadBounded(
        _ url: URL, from start: TimeInterval, maxSeconds: Double,
    ) -> (samples: [Float], rate: Int, continues: Bool)? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let rate = Int(file.processingFormat.sampleRate)
        let first = (start * Double(rate)).rounded()
        guard rate > 0, first < Double(file.length) else { return nil }
        file.framePosition = AVAudioFramePosition(first)
        let wanted = min(Double(file.length) - first, maxSeconds * Double(rate))
        let frames = Int(wanted)
        guard frames > 0, let samples = try? AudioMixer.readFirstChannel(of: file, count: frames) else { return nil }
        return (samples, rate, first + Double(samples.count) < Double(file.length))
    }
}
