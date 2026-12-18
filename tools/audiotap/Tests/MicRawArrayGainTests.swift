@testable import AudioTapLib
import XCTest

/// A deterministic stand-in for the raw array element: bursts of a tone at a
/// speech level over a noise floor, so a test can say where speech is and
/// what level the output reaches there.
struct RawArraySignal {
    static let rate = 16000.0
    /// 1ch speech level the tests assume, in dBFS RMS.
    static let monoSpeechDBFS: Float = -26
    /// The noise floor sits this far below speech, about what the measured
    /// recordings showed in the raw array state.
    static let speechAboveFloorDB: Float = 18

    private var seed: UInt32 = 0x1234_5678

    /// One pseudo-random sample in [-1, 1).
    mutating func noise() -> Float {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Float(Int32(bitPattern: seed)) / Float(Int32.max)
    }

    static func amplitude(dBFS: Float) -> Float {
        powf(10, dBFS / 20)
    }

    /// `seconds` of 300 ms tone bursts (RMS `speechDBFS`) separated by 200 ms
    /// of floor only, the floor `speechAboveFloorDB` below. `isSpeech` marks
    /// the samples inside a burst.
    mutating func speech(
        seconds: Double, speechDBFS: Float, aboveFloorDB: Float = speechAboveFloorDB,
    ) -> (samples: [Float], isSpeech: [Bool]) {
        let count = Int(seconds * Self.rate)
        // A sine's RMS is its peak over sqrt(2); uniform noise's is its span over sqrt(3).
        let tonePeak = Self.amplitude(dBFS: speechDBFS) * 2.0.squareRoot().floatValue
        let floor = Self.amplitude(dBFS: speechDBFS - aboveFloorDB) * 3.0.squareRoot().floatValue
        var samples = [Float](repeating: 0, count: count)
        var isSpeech = [Bool](repeating: false, count: count)
        for index in 0 ..< count {
            let inBurst = index % 8000 < 4800
            let tone = inBurst ? tonePeak * sinf(2 * .pi * 220 * Float(index) / Float(Self.rate)) : 0
            samples[index] = tone + floor * noise()
            isSpeech[index] = inBurst
        }
        return (samples, isSpeech)
    }

    /// `seconds` of the floor alone, at the level `speech` puts it for `speechDBFS`.
    mutating func floorOnly(seconds: Double, speechDBFS: Float) -> [Float] {
        let floor = Self.amplitude(dBFS: speechDBFS - Self.speechAboveFloorDB) * 3.0.squareRoot().floatValue
        return (0 ..< Int(seconds * Self.rate)).map { _ in floor * noise() }
    }
}

private extension Double {
    var floatValue: Float {
        Float(self)
    }
}

/// The makeup gain for the built-in mic's raw array state (issue #1090), on
/// its own: where it settles, what it refuses to adapt to, and the ceiling.
final class MicRawArrayGainTests: XCTestCase {
    private func run(
        _ gain: MicRawArrayGain, _ input: [Float], blockSize: Int = 1600, holding: Bool = false,
    ) -> [Float] {
        var output = input
        var start = 0
        output.withUnsafeMutableBufferPointer { buffer in
            while start < buffer.count {
                let count = min(blockSize, buffer.count - start)
                // swiftlint:disable:next force_unwrapping
                gain.process(buffer.baseAddress! + start, count: count, holding: holding)
                start += count
            }
        }
        return output
    }

    private func rmsDBFS(_ samples: some Collection<Float>) -> Float {
        let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return 10 * log10f(sum / Float(max(samples.count, 1)))
    }

    /// The output's RMS over the burst samples of the last `seconds`.
    private func speechLevel(_ output: [Float], _ isSpeech: [Bool], lastSeconds seconds: Double) -> Float {
        let from = output.count - Int(seconds * RawArraySignal.rate)
        let burst = (from ..< output.count).filter { isSpeech[$0] }.map { output[$0] }
        return rmsDBFS(burst)
    }

    func testAFreshControllerStartsAtTheInitialGain() {
        XCTAssertEqual(MicRawArrayGain(sampleRate: RawArraySignal.rate).gainDB, MicRawArrayGain.initialGainDB)
    }

    /// The offset between the 1ch signal and the raw element was 26 to 53 dB
    /// across machines. Wherever it falls, speech ends up near the target, or
    /// at the most gain allows when the target is out of reach.
    func testSpeechSettlesNearTheTargetForEveryMeasuredOffset() {
        for offset: Float in [26, 31, 40, 47, 53] {
            var signal = RawArraySignal()
            let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
            // The largest correction, 14 dB at 2 dB/s during speech, settles within about 13 s.
            let input = signal.speech(seconds: 30, speechDBFS: RawArraySignal.monoSpeechDBFS - offset)
            let output = run(gain, input.samples)
            let level = speechLevel(output, input.isSpeech, lastSeconds: 5)
            let reachable = RawArraySignal.monoSpeechDBFS - offset + MicRawArrayGain.maxGainDB
            let expected = min(MicRawArrayGain.targetSpeechDBFS, reachable)
            XCTAssertEqual(level, expected, accuracy: MicRawArrayGain.deadbandDB + 1, "offset \(offset) dB")
        }
    }

    /// Adapts at most `maxSlewDBPerSecond`: no audible pumping from one loud word.
    func testTheGainMovesNoFasterThanTheSlewLimit() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        // Needs far more than the initial gain.
        _ = run(gain, signal.speech(seconds: 2, speechDBFS: -80).samples)
        XCTAssertLessThanOrEqual(gain.gainDB - MicRawArrayGain.initialGainDB, 2 * MicRawArrayGain.maxSlewDBPerSecond + 0.01)
        XCTAssertGreaterThan(gain.gainDB, MicRawArrayGain.initialGainDB, "speech did move it")
    }

    /// Lifting the gain in a pause would only lift the room noise.
    func testTheGainHoldsInSilence() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(gain, signal.speech(seconds: 20, speechDBFS: -70).samples)
        let settled = gain.gainDB
        _ = run(gain, signal.floorOnly(seconds: 30, speechDBFS: -70))
        XCTAssertEqual(gain.gainDB, settled, accuracy: 0.01)
    }

    /// A steady noise that starts in a pause (a fan, an air conditioner)
    /// sits well above the floor learnt before it, but it is not speech: the
    /// gain may move only until the noise estimate has caught up, and then
    /// holds. Before the estimate followed the minimum of the recent
    /// windows, a 12 dB step lifted the gain about 8 dB.
    func testANoiseThatStartsInAPauseBarelyMovesTheGain() {
        for stepDB: Float in [12, 18] {
            var signal = RawArraySignal()
            let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
            _ = run(gain, signal.floorOnly(seconds: 10, speechDBFS: -72))
            _ = run(gain, signal.floorOnly(seconds: 20, speechDBFS: -72 + stepDB))
            XCTAssertLessThan(abs(gain.gainDB - MicRawArrayGain.initialGainDB), 3.5, "\(stepDB) dB step")
        }
    }

    /// Exact zeros (a hardware mute, a gap) say nothing about the level.
    func testDigitalSilenceNeitherMovesTheGainNorHidesLaterSpeech() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        let zeros = run(gain, [Float](repeating: 0, count: Int(30 * RawArraySignal.rate)))
        XCTAssertEqual(gain.gainDB, MicRawArrayGain.initialGainDB)
        XCTAssertTrue(zeros.allSatisfy { $0 == 0 })

        let input = signal.speech(seconds: 40, speechDBFS: -70)
        let output = run(gain, input.samples)
        XCTAssertEqual(
            speechLevel(output, input.isSpeech, lastSeconds: 5), MicRawArrayGain.targetSpeechDBFS,
            accuracy: MicRawArrayGain.deadbandDB + 1,
        )
    }

    /// A click or a knock on the desk is one window, not speech.
    func testIsolatedImpulsesDoNotMoveTheGain() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        var input = signal.floorOnly(seconds: 30, speechDBFS: -70)
        for second in stride(from: 1, to: 30, by: 2) {
            let at = second * Int(RawArraySignal.rate)
            for index in at ..< at + 80 {
                input[index] = 0.3
            }
        }
        _ = run(gain, input)
        XCTAssertEqual(gain.gainDB, MicRawArrayGain.initialGainDB)
    }

    /// While the user's mute is on, the audio is zeroed after the gain, and
    /// what the room does meanwhile must not set the level for afterwards.
    func testHoldingKeepsTheGainWhileStillApplyingIt() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        let input = signal.speech(seconds: 20, speechDBFS: -80).samples
        let output = run(gain, input, holding: true)
        XCTAssertEqual(gain.gainDB, MicRawArrayGain.initialGainDB)
        XCTAssertEqual(output[100], input[100] * RawArraySignal.amplitude(dBFS: MicRawArrayGain.initialGainDB), accuracy: 1e-6)
    }

    /// The gain never pushes a peak over -3 dBFS, from the first sample of a
    /// loud stretch on.
    func testNoOutputSampleExceedsTheCeiling() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        // Loud for this state: +36 dB would put it far over full scale.
        let loud = signal.speech(seconds: 10, speechDBFS: -20).samples
        let output = run(gain, loud)
        let peak = output.map(abs).max() ?? 0
        XCTAssertLessThanOrEqual(peak, MicRawArrayGain.peakCeiling)
        XCTAssertGreaterThan(peak, MicRawArrayGain.peakCeiling * 0.9, "the limiter caps, it does not mute")
    }

    /// The ceiling comes from turning the gain down, not from clipping: a
    /// loud tone comes out as the same tone, scaled.
    func testALoudToneIsScaledNotClipped() {
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        let tone = (0 ..< 1600).map { 0.1 * sinf(2 * .pi * 220 * Float($0) / Float(RawArraySignal.rate)) }
        let output = run(gain, tone, holding: true)
        // From the second period on, where the limiter has met the first peak.
        let ratios = (160 ..< tone.count).filter { abs(tone[$0]) > 0.01 }.map { output[$0] / tone[$0] }
        let spread = (ratios.max() ?? 0) / (ratios.min() ?? 1)
        XCTAssertLessThan(spread, 1.05, "a clipped tone has a ratio that swings with the waveform")
        XCTAssertEqual(output.map(abs).max() ?? 0, MicRawArrayGain.peakCeiling, accuracy: 0.01)
    }

    /// After a loud stretch the limiter lets go, and quiet speech is not left
    /// at the reduced gain.
    func testTheLimiterRecoversAfterALoudStretch() {
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(gain, [Float](repeating: 0.5, count: 160))
        let quiet = [Float](repeating: 0.0001, count: Int(2 * RawArraySignal.rate))
        let output = run(gain, quiet, holding: true)
        XCTAssertEqual(
            output.last ?? 0, 0.0001 * RawArraySignal.amplitude(dBFS: gain.gainDB), accuracy: 1e-6,
            "back at the full gain within two seconds",
        )
    }

    func testResetReturnsToTheInitialGain() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(gain, signal.speech(seconds: 20, speechDBFS: -45).samples)
        XCTAssertNotEqual(gain.gainDB, MicRawArrayGain.initialGainDB)
        gain.reset()
        XCTAssertEqual(gain.gainDB, MicRawArrayGain.initialGainDB)
        let output = run(gain, [Float](repeating: 0.0001, count: 160), holding: true)
        XCTAssertEqual(output[0], 0.0001 * RawArraySignal.amplitude(dBFS: MicRawArrayGain.initialGainDB), accuracy: 1e-6)
    }

    /// A non-finite sample must not reach the file or poison the state.
    func testNonFiniteSamplesComeOutAsZeroAndLeaveTheStateAlone() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        var input = signal.speech(seconds: 1, speechDBFS: -70).samples
        input[10] = .nan
        input[20] = .infinity
        input[30] = -.infinity
        let output = run(gain, input)
        XCTAssertTrue(output.allSatisfy(\.isFinite))
        XCTAssertEqual(output[10], 0)
        XCTAssertEqual(output[20], 0)
        XCTAssertTrue(gain.gainDB.isFinite)
        XCTAssertLessThanOrEqual(output.map(abs).max() ?? 0, MicRawArrayGain.peakCeiling)
    }

    /// The engine's buffer size is not ours to choose, and it must not
    /// change what reaches the file.
    func testTheOutputDoesNotDependOnTheBufferSize() {
        var signal = RawArraySignal()
        let input = signal.speech(seconds: 5, speechDBFS: -30).samples
        let reference = run(MicRawArrayGain(sampleRate: RawArraySignal.rate), input, blockSize: 1600)
        for blockSize in [1, 160, 333, 4096] {
            let output = run(MicRawArrayGain(sampleRate: RawArraySignal.rate), input, blockSize: blockSize)
            XCTAssertEqual(output, reference, "block size \(blockSize)")
        }
    }

    // MARK: - Gate, deadband, dropouts and the mute edge

    /// Bursts 5 dB over the floor are not speech (the gate is 8 dB); bursts
    /// 10 dB over are. Both need the gain to move.
    func testOnlyBurstsClearOfTheFloorAdaptTheGain() {
        var signal = RawArraySignal()
        let quiet = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(quiet, signal.speech(seconds: 10, speechDBFS: -70, aboveFloorDB: 5).samples)
        XCTAssertEqual(quiet.gainDB, MicRawArrayGain.initialGainDB, "5 dB over the floor is not speech")

        let clear = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(clear, signal.speech(seconds: 10, speechDBFS: -70, aboveFloorDB: 10).samples)
        XCTAssertGreaterThan(clear.gainDB, MicRawArrayGain.initialGainDB, "10 dB over the floor is speech")
    }

    /// Speech that lands 1 dB from the target leaves the gain alone.
    func testAnErrorInsideTheDeadbandDoesNotMoveTheGain() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        let speech = MicRawArrayGain.targetSpeechDBFS - MicRawArrayGain.initialGainDB + 1
        _ = run(gain, signal.speech(seconds: 10, speechDBFS: speech).samples)
        XCTAssertEqual(gain.gainDB, MicRawArrayGain.initialGainDB)
    }

    /// A run of exact zeros (a dropout, a gap the engine filled) that covers
    /// most of a window reads far below the room's floor. Learnt as the
    /// floor, it would make the unchanged room noise count as speech after
    /// it and drive the gain to its cap.
    func testWindowsMostlyOfZerosDoNotTeachTheFloor() {
        let window = Int(MicRawArrayGain.windowSeconds * RawArraySignal.rate)
        for (offset, zeros) in [(0, 288), (1, 310), (17, 319), (0, 300), (1, Int(RawArraySignal.rate))] {
            var signal = RawArraySignal()
            let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
            var input = signal.floorOnly(seconds: 5, speechDBFS: -70)
            input += signal.floorOnly(seconds: Double(offset) / RawArraySignal.rate, speechDBFS: -70)
            input += [Float](repeating: 0, count: zeros)
            input += signal.floorOnly(seconds: 10, speechDBFS: -70)
            _ = run(gain, input)
            XCTAssertEqual(gain.gainDB, MicRawArrayGain.initialGainDB, "\(zeros) zeros \(offset) into a \(window)-sample window")
        }
    }

    /// The same at the start of a session, before any floor was learnt.
    func testLeadingZerosDoNotTeachTheFloor() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        let input = [Float](repeating: 0, count: 300) + signal.floorOnly(seconds: 10, speechDBFS: -70)
        _ = run(gain, input)
        XCTAssertEqual(gain.gainDB, MicRawArrayGain.initialGainDB)
    }

    /// A loud sound while muted must not leave the limiter turned down for
    /// the speech right after the unmute.
    func testSpeechRightAfterAnUnmuteGetsTheFullGain() {
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(gain, [Float](repeating: 0.5, count: 160), holding: true)
        let output = run(gain, [Float](repeating: 0.0001, count: 160))
        XCTAssertEqual(output[0], 0.0001 * RawArraySignal.amplitude(dBFS: gain.gainDB), accuracy: 1e-6)
    }

    // MARK: - Start gain and the gain it earned

    /// A gain a caller remembered from an earlier session is where speech
    /// starts, so the first words are not lifted by the default alone.
    func testAControllerStartsAtTheGainItIsGiven() {
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate, startGainDB: 44)
        XCTAssertEqual(gain.gainDB, 44)
        let output = run(gain, [Float](repeating: 0.0001, count: 160), holding: true)
        XCTAssertEqual(output[0], 0.0001 * RawArraySignal.amplitude(dBFS: 44), accuracy: 1e-6)
    }

    /// Whatever a caller hands in, the controller starts inside its range,
    /// and a value that is not a number at all is no value.
    func testAStartGainOutsideTheRangeIsClampedAndANonFiniteOneIgnored() {
        let cases: [(Float, Float)] = [
            (80, MicRawArrayGain.maxGainDB), (-5, MicRawArrayGain.minGainDB),
            (.nan, MicRawArrayGain.initialGainDB), (.infinity, MicRawArrayGain.initialGainDB),
            (-.infinity, MicRawArrayGain.initialGainDB),
        ]
        for (given, expected) in cases {
            XCTAssertEqual(MicRawArrayGain(sampleRate: RawArraySignal.rate, startGainDB: given).gainDB, expected, "\(given)")
        }
    }

    /// A reset starts the session over from where it started, not from the default.
    func testResetReturnsToTheGivenStartGain() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate, startGainDB: 44)
        _ = run(gain, signal.speech(seconds: 25, speechDBFS: -60).samples)
        XCTAssertNotNil(gain.earnedGainDB, "precondition: the gain was earned")
        gain.reset()
        XCTAssertEqual(gain.gainDB, 44)
        XCTAssertNil(gain.earnedGainDB, "what the session earned starts over too")
    }

    /// `count` whole measurement windows at a constant level, so a test can
    /// say exactly how many windows of speech the controller saw.
    private func windows(_ count: Int, dBFS: Float) -> [Float] {
        let length = Int(RawArraySignal.rate * MicRawArrayGain.windowSeconds)
        return [Float](repeating: RawArraySignal.amplitude(dBFS: dBFS), count: count * length)
    }

    /// A gain counts as earned after exactly `earnedSpeechSeconds` of speech
    /// windows the controller adapted on, not one window sooner, so a short
    /// recording never stands for a call.
    func testTheGainIsEarnedAtExactlyTheThresholdOfAdaptedSpeech() throws {
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        let threshold = Int((MicRawArrayGain.earnedSpeechSeconds / MicRawArrayGain.windowSeconds).rounded())
        // Bursts of 15 windows over 10 floor windows: the first two windows
        // of each burst are not yet speech (`speechWindowsToAdapt`), so each
        // burst adapts on 13, and the floor stays in the noise history.
        let burst = 15
        let adaptedPerBurst = burst - (MicRawArrayGain.speechWindowsToAdapt - 1)
        let floor = windows(10, dBFS: -90)
        var adapted = 0
        while adapted + adaptedPerBurst < threshold {
            _ = run(gain, floor + windows(burst, dBFS: -70))
            adapted += adaptedPerBurst
        }
        let missing = threshold - adapted
        _ = run(gain, floor + windows(missing + MicRawArrayGain.speechWindowsToAdapt - 2, dBFS: -70))
        XCTAssertNil(gain.earnedGainDB, "one adapted window short of the threshold")
        _ = run(gain, windows(1, dBFS: -70))
        let earned = try XCTUnwrap(gain.earnedGainDB, "at the threshold")
        XCTAssertEqual(earned, gain.gainDB, "the gain it ended at")
    }

    /// The main queue reads only what the tap block published, never the
    /// controller's live state, which a buffer still in flight may be writing.
    func testOnlyAPublishedEarnedGainIsVisibleOffTheTapThread() {
        var signal = RawArraySignal()
        let gain = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(gain, signal.speech(seconds: 25, speechDBFS: -60).samples)
        XCTAssertNotNil(gain.earnedGainDB, "precondition: earned")
        XCTAssertNil(gain.publishedEarnedGainDB, "not published yet")
        gain.publishEarned()
        XCTAssertEqual(gain.publishedEarnedGainDB, gain.earnedGainDB)
        gain.reset()
        gain.publishEarned()
        XCTAssertNil(gain.publishedEarnedGainDB, "a reset is published too")
    }

    /// Room noise and a muted recording teach the controller nothing about
    /// the speaker, so they earn nothing however long they last.
    func testSilenceAndAMutedRecordingEarnNothing() {
        var signal = RawArraySignal()
        let quiet = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(quiet, signal.floorOnly(seconds: 25, speechDBFS: -70))
        XCTAssertNil(quiet.earnedGainDB, "room noise")

        let muted = MicRawArrayGain(sampleRate: RawArraySignal.rate)
        _ = run(muted, signal.speech(seconds: 25, speechDBFS: -70).samples, holding: true)
        XCTAssertNil(muted.earnedGainDB, "speech while muted")
    }
}
