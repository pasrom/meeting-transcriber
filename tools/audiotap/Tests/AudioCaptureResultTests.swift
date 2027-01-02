@testable import AudioTapLib
import Foundation
import XCTest

final class AudioCaptureResultTests: XCTestCase {
    func testFieldsStored() {
        let appURL = URL(fileURLWithPath: "/tmp/app.raw")
        let micURL = URL(fileURLWithPath: "/tmp/mic.wav")
        let result = AudioCaptureResult(
            appAudioFileURL: appURL,
            micAudioFileURL: micURL,
            actualSampleRate: 48000,
            actualChannels: 2,
            micDelay: 0.123,
        )

        XCTAssertEqual(result.appAudioFileURL, appURL)
        XCTAssertEqual(result.micAudioFileURL, micURL)
        XCTAssertEqual(result.actualSampleRate, 48000)
        XCTAssertEqual(result.actualChannels, 2)
        XCTAssertEqual(result.micDelay, 0.123, accuracy: 1e-9)
    }

    func testNilMicURL() {
        let result = AudioCaptureResult(
            appAudioFileURL: URL(fileURLWithPath: "/tmp/app.raw"),
            micAudioFileURL: nil,
            actualSampleRate: 16000,
            actualChannels: 2,
            micDelay: 0,
        )

        XCTAssertNil(result.micAudioFileURL)
        XCTAssertEqual(result.micDelay, 0)
    }

    func testMonoChannelCount() {
        let result = AudioCaptureResult(
            appAudioFileURL: URL(fileURLWithPath: "/tmp/app.raw"),
            micAudioFileURL: nil,
            actualSampleRate: 16000,
            actualChannels: 1,
            micDelay: 0,
        )

        XCTAssertEqual(result.actualChannels, 1)
    }

    // MARK: - AudioCaptureResult.make (stop() delay/rate/channel arithmetic)

    private static let appURL = URL(fileURLWithPath: "/tmp/app.raw")
    private static let micURL = URL(fileURLWithPath: "/tmp/mic.wav")

    private func make(
        appURL: URL? = AudioCaptureResultTests.appURL,
        micRecorded: Bool = true,
        appTicks: UInt64 = 1000,
        micTicks: UInt64 = 5000,
        appRate: Int = 16000,
        appChannels: Int = 1,
        configuredRate: Int = 48000,
        configuredChannels: Int = 2,
    ) -> AudioCaptureResult {
        AudioCaptureResult.make(
            appOutputURL: appURL,
            micOutputURL: Self.micURL,
            configured: (sampleRate: configuredRate, channels: configuredChannels),
            app: .init(firstFrameTicks: appTicks, sampleRate: appRate, channels: appChannels),
            mic: .init(recorded: micRecorded, firstFrameTicks: micTicks),
        )
    }

    func testMakePositiveMicDelayWhenMicStartsLater() {
        // mic ticks > app ticks → mic started later → positive delay. Pins the
        // subtraction order (a sign flip is the #99 "mix.wav 2× duration" class).
        let result = make(appTicks: 1000, micTicks: 5000)
        XCTAssertGreaterThan(result.micDelay, 0)
        XCTAssertEqual(
            result.micDelay,
            machTicksToSeconds(5000) - machTicksToSeconds(1000),
            accuracy: 1e-12,
        )
    }

    func testMakeNegativeMicDelayWhenMicStartsEarlier() {
        XCTAssertLessThan(make(appTicks: 5000, micTicks: 1000).micDelay, 0)
    }

    func testMakeZeroDelayWhenAppNeverDeliveredAFrame() {
        // app tick 0 (no app frame) → the guard skips the delta, no bogus delay.
        XCTAssertEqual(make(appTicks: 0, micTicks: 5000).micDelay, 0)
    }

    func testMakeZeroDelayWhenMicNeverDeliveredAFrame() {
        XCTAssertEqual(make(appTicks: 1000, micTicks: 0).micDelay, 0)
    }

    func testMakeZeroDelayAndNilMicURLWhenMicNotRecorded() {
        // Valid ticks but no mic recorded → no delay and no mic URL.
        let result = make(micRecorded: false, appTicks: 1000, micTicks: 5000)
        XCTAssertEqual(result.micDelay, 0)
        XCTAssertNil(result.micAudioFileURL)
    }

    func testMakeIncludesMicURLWhenRecorded() {
        XCTAssertEqual(make(micRecorded: true).micAudioFileURL, Self.micURL)
    }

    func testMakeFallsBackToConfiguredRateWhenAppReportedZero() {
        XCTAssertEqual(make(appRate: 0, configuredRate: 48000).actualSampleRate, 48000)
    }

    func testMakeUsesAppReportedRateWhenNonZero() {
        XCTAssertEqual(make(appRate: 16000, configuredRate: 48000).actualSampleRate, 16000)
    }

    func testMakeFallsBackToConfiguredChannelsWhenAppReportedZero() {
        XCTAssertEqual(make(appChannels: 0, configuredChannels: 2).actualChannels, 2)
    }

    func testMakeUsesAppReportedChannelsWhenNonZero() {
        XCTAssertEqual(make(appChannels: 1, configuredChannels: 2).actualChannels, 1)
    }

    // MARK: - Sessions with no app track (microphone-only recordings)

    func testMakeCarriesNoAppURLWhenNoAppTrackWasRequested() {
        // Distinct from "the tap ran and wrote nothing", which still yields a
        // URL to an empty file. Downstream reads the nil as "this recording
        // never had a second track", not as a capture failure.
        XCTAssertNil(make(appURL: nil).appAudioFileURL)
    }

    func testMakeStillCarriesTheMicURLWithoutAnAppTrack() {
        XCTAssertEqual(make(appURL: nil, micRecorded: true).micAudioFileURL, Self.micURL)
    }

    func testMakeFallsBackToConfiguredFormatWithoutAnAppTrack() {
        // No app capture ever reports a rate or a channel count, so the
        // configured values are all there is; a zero here would make
        // `buildRecording` divide by it downstream.
        let result = make(appURL: nil, appRate: 0, appChannels: 0, configuredRate: 48000, configuredChannels: 2)

        XCTAssertEqual(result.actualSampleRate, 48000)
        XCTAssertEqual(result.actualChannels, 2)
    }

    func testMakeReportsNoMicDelayWithoutAnAppTrack() {
        // There is no app first frame to measure the mic against, so the delay
        // must stay 0 rather than becoming the mic's own absolute timestamp.
        XCTAssertEqual(make(appURL: nil, appTicks: 0, micTicks: 5000).micDelay, 0)
    }

    func testMakeReportsNoMicDelayWhenEitherOutputURLIsNil() {
        XCTAssertEqual(make(appURL: nil, appTicks: 1000, micTicks: 5000).micDelay, 0)
        let micNilResult = AudioCaptureResult.make(
            appOutputURL: Self.appURL,
            micOutputURL: nil,
            configured: (sampleRate: 48000, channels: 2),
            app: .init(firstFrameTicks: 1000, sampleRate: 16000, channels: 1),
            mic: .init(recorded: true, firstFrameTicks: 5000),
        )
        XCTAssertEqual(micNilResult.micDelay, 0)
        XCTAssertNil(micNilResult.micAudioFileURL)
    }

    // MARK: - When the tracks begin

    /// Ten seconds by both clocks, from 1000 s on.
    private static let time = RecordedTime(
        start: ClockReading(date: Date(timeIntervalSince1970: 1000), ticks: secondsToMachTicks(50)),
        end: ClockReading(date: Date(timeIntervalSince1970: 1010), ticks: secondsToMachTicks(60)),
    )

    /// The app's first buffer comes at second 4, the microphone's at second 1,
    /// each a little after the device recorded it.
    private func started(appURL: URL? = AudioCaptureResultTests.appURL, micRecorded: Bool = true, time: RecordedTime? = time) -> AudioCaptureResult {
        var result = make(appURL: appURL, micRecorded: micRecorded)
        result.setStartDates(
            app: .init(firstFrameTicks: secondsToMachTicks(54), sampleRate: 16000, channels: 1, fileStart: 53.9),
            mic: .init(recorded: micRecorded, firstFrameTicks: secondsToMachTicks(51), fileStart: 50.8), time: time,
        )
        return result
    }

    func testEachTrackBeginsAtItsFirstSample() throws {
        XCTAssertEqual(try XCTUnwrap(started().appStartDate).timeIntervalSince1970, 1003.9, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(started().micStartDate).timeIntervalSince1970, 1000.8, accuracy: 0.001)
    }

    func testATrackThatWasNotRecordedHasNoStart() {
        XCTAssertNil(started(micRecorded: false).micStartDate)
        XCTAssertNil(started(appURL: nil).appStartDate)
    }

    func testASessionThatWasNeverStartedHasNoStarts() {
        XCTAssertNil(started(time: nil).appStartDate)
        XCTAssertNil(started(time: nil).micStartDate)
    }
}
