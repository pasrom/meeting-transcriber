import Foundation
import os

/// Makeup gain for the built-in mic's raw array state (issue #1090), applied
/// to the converted mono Float32 track before it is quantised to 16 bits.
///
/// Why a gain at all: in that state channel 0 arrives 26 to 53 dB below the
/// 1ch signal (the offset differs by machine), at about -72 dBFS for speech,
/// while its SNR in float is about the same as the 1ch track's (measured 18.0
/// against 21.0 dB on synthetic speech and 15.1 against 12.4 dB on a real
/// meeting recording). Written to 16 bits at that level, a real meeting's mic
/// track transcribed to nothing at all; the same audio lifted in float before
/// the write transcribed at the 1ch track's word error rate (57.8 % against
/// 60.8 %), and lifted only after the 16-bit write it was about 8 points worse
/// (66.2 %). Apple's own voice processing receives the array this quiet and
/// amplifies it the same way.
///
/// The policy, every number a named constant below:
/// - Starts at the caller's start gain (a gain an earlier session earned on
///   this device), else at `initialGainDB`, and stays within
///   `minGainDB ... maxGainDB`.
/// - Measures the input in windows of `windowSeconds` and adapts only on
///   speech-like ones: at least `speechAboveNoiseDB` over the noise estimate,
///   the quietest window of the last `noiseHistorySeconds`, for
///   `speechWindowsToAdapt` windows in a row, so a click is not speech.
///   Speech dips between words, so the estimate stays at the room's floor
///   while someone talks; a steady noise that starts in a pause (a fan)
///   becomes the floor once it fills the history, so it can move the gain
///   for that long at most (about 3 dB at the slew limit), not until a
///   slowly rising estimate catches up. A window more than `maxZeroFraction` exact zeros (digital
///   silence, a dropout) is ignored altogether.
/// - Aims the speech level at `targetSpeechDBFS`, moving at most
///   `maxSlewDBPerSecond` and not at all within `deadbandDB` of the target.
/// - Holds in silence and while the caller says so (a muted recording), so
///   pauses never pump the room noise up.
/// - A per-sample peak limiter keeps every output sample at or below
///   `peakCeiling` (-3 dBFS): it reduces the gain at the sample that would
///   exceed it, and recovers at `limiterReleaseDBPerSecond`. No lookahead, so
///   the track keeps its timing and the output does not depend on how the
///   engine splits it into buffers.
/// - A non-finite input sample comes out as 0 and counts as an exact zero
///   in the measurement.
/// - Its gain counts as earned once it has adapted on `earnedSpeechSeconds`
///   of speech; only an earned gain is worth starting a later session at.
///
/// Realtime-safe: one instance per engine session, fed only from that
/// session's tap block, with scalar state and a level history allocated
/// once in `init`; no allocation, lock, log or system call per buffer in
/// `process`, and `publishEarned` only tries a lock, never waits on one. A
/// new session gets a new instance, so a gain never
/// carries into a session that is not on the array; a later array session
/// can only start at a gain this one earned, through `MicRawArrayGainTracker`.
/// `@unchecked Sendable`: built on the restart queue, fed only by its
/// session's tap block, and read elsewhere only through `deviceUID` (a
/// constant) and `publishedEarnedGainDB` (lock-guarded).
final class MicRawArrayGain: @unchecked Sendable {
    static let initialGainDB: Float = 36
    static let minGainDB: Float = 0
    static let maxGainDB: Float = 50
    /// About where the 1ch built-in mic puts speech.
    static let targetSpeechDBFS: Float = -28
    static let deadbandDB: Float = 2
    static let maxSlewDBPerSecond: Float = 2
    static let windowSeconds = 0.02
    static let speechAboveNoiseDB: Float = 8
    /// Three windows, 60 ms: longer than a click, shorter than a syllable.
    static let speechWindowsToAdapt = 3
    /// How far back the noise estimate looks for its quietest window. Long
    /// enough to span a pause between words, short enough that a new steady
    /// noise is taken for the floor within it.
    static let noiseHistorySeconds = 1.5
    /// The most exact zeros a window may hold and still be measured. A live
    /// element's float samples are practically never exactly 0, so zeros mean
    /// a dropout or a filled gap; a window a tenth zeros reads at most 0.5 dB
    /// low, while one mostly zeros would read far below the room's floor and
    /// teach the noise estimate a floor the room does not have.
    static let maxZeroFraction: Float = 0.1
    /// -3 dBFS.
    static let peakCeiling: Float = 0.708
    static let limiterReleaseDBPerSecond: Float = 20
    /// Speech the controller has to adapt on before its gain counts as
    /// earned. At the slew limit 10 s of speech move the gain 20 dB, more
    /// than the 14 dB between the default start and the cap that the measured
    /// machines need. It does not mean the gain settled at the target; see
    /// `recording.md` for the limits. A short recording (a test, a few words,
    /// a cough) never stands for a call.
    static let earnedSpeechSeconds = 10.0

    private let windowLength: Int
    private let slewPerWindowDB: Float
    private let releasePerSample: Float
    private let maxZerosPerWindow: Int
    private let startGainDB: Float
    /// The input device the session is on, which an earned gain belongs to.
    let deviceUID: String?
    private let earnedSpeechWindows: Int

    private(set) var gainDB: Float
    private var gainLinear: Float
    /// Speech windows the controller adapted on since the start or a reset.
    private var speechWindowsAdapted = 0
    /// `earnedGainDB` as the tap block last published it, for the main queue.
    private let publishedEarned = OSAllocatedUnfairLock<Float?>(initialState: nil)
    /// The limiter's share of the gain, 1 when it is not reducing.
    private var limiter: Float = 1
    private var windowSumOfSquares: Float = 0
    private var windowCount = 0
    private var windowHeld = false
    private var windowZeros = 0
    /// The levels of the last `noiseHistorySeconds` of measured windows, in
    /// dB, as a ring; allocated once, so the tap block never allocates.
    private var levelHistory: [Float]
    private var historyIndex = 0
    private var speechRun = 0
    private var wasHolding = false

    /// `startGainDB` is clamped into range; a non-finite one is no value and
    /// leaves `initialGainDB`.
    init(sampleRate: Double, startGainDB: Float = initialGainDB, deviceUID: String? = nil) {
        self.deviceUID = deviceUID
        self.startGainDB = startGainDB.isFinite
            ? min(Self.maxGainDB, max(Self.minGainDB, startGainDB)) : Self.initialGainDB
        gainDB = self.startGainDB
        gainLinear = Self.linear(self.startGainDB)
        windowLength = max(1, Int(sampleRate * Self.windowSeconds))
        let windowsPerSecond = Float(sampleRate) / Float(windowLength)
        slewPerWindowDB = Self.maxSlewDBPerSecond / windowsPerSecond
        let historyLength = max(1, Int((Self.noiseHistorySeconds * Double(windowsPerSecond)).rounded()))
        levelHistory = [Float](repeating: .infinity, count: historyLength)
        releasePerSample = Self.linear(Self.limiterReleaseDBPerSecond / Float(sampleRate))
        maxZerosPerWindow = Int(Float(windowLength) * Self.maxZeroFraction)
        earnedSpeechWindows = Int((Self.earnedSpeechSeconds * Double(windowsPerSecond)).rounded())
    }

    /// The gain once the controller adapted on `earnedSpeechSeconds` of
    /// speech, nil before: what a later session on the same device may start
    /// at. Live state, for the thread that feeds `process` only.
    var earnedGainDB: Float? {
        speechWindowsAdapted >= earnedSpeechWindows ? gainDB : nil
    }

    /// `earnedGainDB` as last published, safe to read from any thread.
    var publishedEarnedGainDB: Float? {
        publishedEarned.withLock { $0 }
    }

    /// From the tap block, after each buffer: hands `earnedGainDB` to the
    /// main queue. A try-lock, so the audio thread never waits; a publish it
    /// skips because the main queue holds the lock leaves the value one
    /// buffer older, which the next buffer corrects.
    func publishEarned() {
        let earned = earnedGainDB
        _ = publishedEarned.withLockIfAvailable { $0 = earned }
    }

    /// Back to this session's start, what it earned included.
    func reset() {
        gainDB = startGainDB
        gainLinear = Self.linear(gainDB)
        speechWindowsAdapted = 0
        limiter = 1
        windowSumOfSquares = 0
        windowCount = 0
        windowHeld = false
        windowZeros = 0
        for index in levelHistory.indices {
            levelHistory[index] = .infinity
        }
        historyIndex = 0
        speechRun = 0
        wasHolding = false
    }

    /// Applies the gain in place. `holding` keeps the gain and the noise
    /// estimate where they are (a muted recording); the gain is still applied.
    /// What the limiter met while holding is forgotten when holding ends, so a
    /// loud sound during a mute does not turn down the speech after it.
    func process(_ samples: UnsafeMutablePointer<Float>, count: Int, holding: Bool) {
        if wasHolding, !holding {
            limiter = 1
            speechRun = 0
        }
        wasHolding = holding
        for index in 0 ..< count {
            let input = samples[index]
            guard input.isFinite else {
                samples[index] = 0
                countSample(squared: 0, holding: holding)
                continue
            }
            limiter = min(1, limiter * releasePerSample)
            let magnitude = abs(input) * gainLinear
            if magnitude * limiter > Self.peakCeiling {
                limiter = Self.peakCeiling / magnitude
            }
            let output = input * gainLinear * limiter
            samples[index] = min(Self.peakCeiling, max(-Self.peakCeiling, output))
            countSample(squared: input * input, holding: holding)
        }
    }

    private func countSample(squared: Float, holding: Bool) {
        windowSumOfSquares += squared
        windowCount += 1
        windowHeld = windowHeld || holding
        if squared == 0 { windowZeros += 1 }
        guard windowCount == windowLength else { return }
        if windowZeros > maxZerosPerWindow {
            // A dropout, not the room: neither its level nor speech.
            speechRun = 0
        } else if !windowHeld {
            adapt(meanSquare: windowSumOfSquares / Float(windowLength))
        }
        windowSumOfSquares = 0
        windowCount = 0
        windowHeld = false
        windowZeros = 0
    }

    private func adapt(meanSquare: Float) {
        let levelDB = 10 * log10f(meanSquare)
        levelHistory[historyIndex] = levelDB
        historyIndex = (historyIndex + 1) % levelHistory.count
        var noise = levelDB
        for level in levelHistory where level < noise {
            noise = level
        }
        guard levelDB >= noise + Self.speechAboveNoiseDB else {
            speechRun = 0
            return
        }
        speechRun += 1
        guard speechRun >= Self.speechWindowsToAdapt else { return }
        // A window inside the deadband counts too: the gain was right for it.
        speechWindowsAdapted += 1
        let error = Self.targetSpeechDBFS - (levelDB + gainDB)
        guard abs(error) > Self.deadbandDB else { return }
        let step = min(slewPerWindowDB, max(-slewPerWindowDB, error))
        gainDB = min(Self.maxGainDB, max(Self.minGainDB, gainDB + step))
        gainLinear = Self.linear(gainDB)
    }

    private static func linear(_ decibels: Float) -> Float {
        powf(10, decibels / 20)
    }
}
