@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// The session reports what its microphone handler decided, which is what the
/// app's polling path reads (issue #1090).
@available(macOS 14.2, *)
final class AudioCaptureSessionRawArrayTests: XCTestCase {
    private func micOnlySession(
        _ format: AVAudioFormat, boost: Bool = true, startGains: [String: Float] = [:],
    ) throws -> (AudioCaptureSession, MicTapSession) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("session_raw_array_\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let micSession = MicTapSession(format: format)
        micSession.reportedInputDevice = RawArrayFixture.builtInMic
        // A typed local, not a trailing closure: SwiftFormat restyles a
        // labelled closure argument into a trailing one.
        let makeSession: () -> any MicEngineSessionProviding = { micSession }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [], appOutputURL: nil, micOutputURL: url, sampleRate: 48000, channels: 2,
                boostQuietBuiltInMic: boost, micRawArrayStartGains: startGains,
            ),
            appAttemptBody: nil,
            micSessionFactory: makeSession,
        )
        try session.start()
        return (session, micSession)
    }

    func testAMicrophoneOnTheRawArrayIsReported() throws {
        let (session, mic) = try micOnlySession(RawArrayFixture.discrete(3))
        XCTAssertTrue(session.micOnRawArray, "live from the adoption")
        try mic.deliver(levels: [0.01], seconds: RawArrayFixture.pastTheWindow)
        XCTAssertTrue(session.micEnteredRawArrayState)
        _ = session.stop()
    }

    func testAMonoMicrophoneIsNot() throws {
        let (session, mic) = try micOnlySession(RawArrayFixture.plain(channels: 1))
        try mic.deliver(levels: [0.01], seconds: RawArrayFixture.pastTheWindow)
        XCTAssertFalse(session.micEnteredRawArrayState)
        XCTAssertFalse(session.micOnRawArray)
        _ = session.stop()
    }

    /// What the notice needs to say: the track in that state was boosted.
    func testARawArrayRecordingWithTheBoostOnReportsItBoosted() throws {
        let (session, mic) = try micOnlySession(RawArrayFixture.discrete(3))
        XCTAssertFalse(session.micRawArrayBoosted, "no audio in the state yet")
        try mic.deliver(levels: [0.01], seconds: RawArrayFixture.pastTheWindow)
        XCTAssertTrue(session.micRawArrayBoosted)
        _ = session.stop()
    }

    func testWithTheBoostOffItIsNotReportedBoosted() throws {
        let (session, mic) = try micOnlySession(RawArrayFixture.discrete(3), boost: false)
        try mic.deliver(levels: [0.01], seconds: RawArrayFixture.pastTheWindow)
        XCTAssertTrue(session.micEnteredRawArrayState)
        XCTAssertFalse(session.micRawArrayBoosted)
        _ = session.stop()
    }

    /// The app's remembered gains reach the handler through the configuration.
    func testARememberedStartGainReachesTheMicrophone() throws {
        let uid = try XCTUnwrap(RawArrayFixture.builtInMic.uid)
        let (session, mic) = try micOnlySession(RawArrayFixture.discrete(3), startGains: [uid: 44])
        try mic.deliver(levels: [0.001], seconds: 1)
        XCTAssertEqual(session.micLevelDBFS, -60 + 44, accuracy: 1)
        _ = session.stop()
    }

    /// And what the microphone earned comes back in the result, for the app to keep.
    func testTheEarnedGainIsReportedAfterTheStop() throws {
        let (session, mic) = try micOnlySession(RawArrayFixture.discrete(3))
        try deliverBursts(seconds: 25) { level, seconds in
            try mic.deliver(levels: [level], seconds: seconds)
        }
        let settled = session.stop().micRawArraySettledGain
        XCTAssertEqual(settled?.deviceUID, RawArrayFixture.builtInMic.uid)
        XCTAssertEqual(settled?.gainDB ?? 0, 34, accuracy: 0.5)
    }
}
