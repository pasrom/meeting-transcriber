@testable import Audio
@testable import MeetingTranscriber
import XCTest

final class AudioMixerDelayTests: XCTestCase {
    private let sampleRate = 16000
    private let sampleCount = 16000 // 1 second at 16kHz

    private func mixWithDelay(
        _ micDelay: TimeInterval,
        trackSeconds: Int = 1,
    ) throws -> [Float] {
        let appURL = makeTempFile(suffix: ".wav")
        let micURL = makeTempFile(suffix: ".wav")
        let outURL = makeTempFile(suffix: ".wav")

        let count = sampleRate * trackSeconds
        try AudioMixer.saveWAV(
            samples: [Float](repeating: 0.5, count: count),
            sampleRate: sampleRate,
            url: appURL,
        )
        try AudioMixer.saveWAV(
            samples: [Float](repeating: 0.3, count: count),
            sampleRate: sampleRate,
            url: micURL,
        )

        try AudioMixer.mix(
            appAudioPath: appURL,
            micAudioPath: micURL,
            outputPath: outURL,
            micDelay: micDelay,
            sampleRate: sampleRate,
        )

        return try AudioMixer.loadAudioFileAsFloat32(url: outURL)
    }

    func testMixPositiveMicDelay() throws {
        let output = try mixWithDelay(0.2)
        let delaySamples = Int(0.2 * Double(sampleRate))
        XCTAssertGreaterThanOrEqual(output.count, sampleCount)
        XCTAssertLessThanOrEqual(output.count, sampleCount + delaySamples)
    }

    func testMixNegativeMicDelay() throws {
        let output = try mixWithDelay(-0.2)
        let delaySamples = Int(0.2 * Double(sampleRate))
        XCTAssertGreaterThanOrEqual(output.count, sampleCount)
        XCTAssertLessThanOrEqual(output.count, sampleCount + delaySamples)
    }

    func testMixZeroDelay() throws {
        let output = try mixWithDelay(0)
        XCTAssertEqual(output.count, sampleCount)
    }

    // MARK: - Any size, both directions

    func testMixAppliesADelayLongerThanTheTracks() throws {
        // The shorter, later track may well be shorter than the gap in front
        // of it. Both tracks are 60 s here, so the mix spans delay plus track.
        for delay in [50.0, -50, 90, -90] {
            let output = try mixWithDelay(delay, trackSeconds: 60)
            XCTAssertEqual(output.count, (60 + Int(abs(delay))) * sampleRate, "\(delay)")
        }
    }

    func testMixAppliesNoDelayToAnEmptyTrack() throws {
        let appURL = makeTempFile(suffix: ".wav")
        let micURL = makeTempFile(suffix: ".wav")
        let outURL = makeTempFile(suffix: ".wav")
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.5, count: sampleCount), sampleRate: sampleRate, url: appURL)
        try AudioMixer.saveWAV(samples: [], sampleRate: sampleRate, url: micURL)

        for (app, mic, delay) in [(appURL, micURL, 5.0), (micURL, appURL, -5)] {
            try AudioMixer.mix(appAudioPath: app, micAudioPath: mic, outputPath: outURL, micDelay: delay, sampleRate: sampleRate)
            XCTAssertEqual(try AudioMixer.loadAudioFileAsFloat32(url: outURL).count, sampleCount, "\(delay)")
        }
    }
}
