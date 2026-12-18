@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// What the handler does with a remembered start gain and with the gain a
/// raw-array session earned (issue #1090): the memory itself lives in the
/// app, the capture only starts where it is told and reports what it settled at.
final class MicRawArrayGainMemoryTests: XCTestCase {
    private var url = URL(fileURLWithPath: "/")
    private let builtIn = RawArrayFixture.builtInMic.uid ?? ""

    override func setUp() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mic_gain_memory_\(UUID().uuidString).wav")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }

    private func start(
        startGains: [String: Float],
        device: MicInputDevice = RawArrayFixture.builtInMic,
        boost: Bool = true,
    ) throws -> (MicCaptureHandler, MicTapSession) {
        let session = try MicTapSession(format: RawArrayFixture.discrete(3))
        session.reportedInputDevice = device
        let makeSession: () -> any MicEngineSessionProviding = { session }
        let handler = MicCaptureHandler(
            outputURL: url, boostsQuietBuiltInMic: boost, rawArrayStartGains: startGains, sessionFactory: makeSession,
        )
        try handler.start()
        return (handler, session)
    }

    private func writtenLevelDBFS() throws -> Double {
        try writtenTrackLevelDBFS(url)
    }

    private func speak(_ session: MicTapSession, seconds: Double) throws {
        try deliverBursts(seconds: seconds) { level, duration in
            try session.deliver(levels: [level], seconds: duration)
        }
    }

    // MARK: - The memory

    func testOnlyAGainRememberedForThisDeviceIsReturned() {
        let memory = MicRawArrayGainMemory(startGains: ["built-in": 44])
        XCTAssertEqual(memory.startGain(deviceUID: "built-in"), 44)
        XCTAssertNil(memory.startGain(deviceUID: "usb"), "another device")
        XCTAssertNil(memory.startGain(deviceUID: nil), "a device that could not be identified")
    }

    func testAnEarnedGainIsKeptAndANewSessionStartsThere() {
        var memory = MicRawArrayGainMemory(startGains: ["built-in": 40])
        memory.keep(earned: nil, deviceUID: "built-in")
        XCTAssertNil(memory.settled, "nothing earned")
        XCTAssertEqual(memory.startGain(deviceUID: "built-in"), 40, "the earlier value stays")

        memory.keep(earned: 46, deviceUID: "built-in")
        XCTAssertEqual(memory.settled, MicRawArraySettledGain(deviceUID: "built-in", gainDB: 46))
        XCTAssertEqual(memory.startGain(deviceUID: "built-in"), 46)

        memory.keep(earned: 30, deviceUID: nil)
        XCTAssertEqual(memory.settled?.gainDB, 46, "a device without a UID has nowhere to be kept")
    }

    /// What the tracker keeps is what the tap block published, not the
    /// controller's live state.
    func testTheTrackerCollectsOnlyThePublishedGain() {
        let tracker = MicRawArrayGainTracker(startGains: [:])
        let gain = tracker.makeGain(device: RawArrayFixture.builtInMic, sampleRate: 16000)
        var samples = [Float](repeating: 0, count: 16000)
        deliverBursts(seconds: 25) { level, seconds in
            for index in 0 ..< Int(seconds * 16000) {
                samples[index] = level
            }
            samples.withUnsafeMutableBufferPointer { buffer in
                // swiftlint:disable:next force_unwrapping
                gain.process(buffer.baseAddress!, count: Int(seconds * 16000), holding: false)
            }
        }
        XCTAssertNotNil(gain.earnedGainDB, "precondition: earned")
        tracker.adopt(gain)
        tracker.collect()
        XCTAssertNil(tracker.settled, "never published")

        gain.publishEarned()
        tracker.adopt(gain)
        tracker.collect()
        XCTAssertEqual(tracker.settled?.gainDB, gain.earnedGainDB)
    }

    // MARK: - Through the handler

    /// -100 dBFS on channel 0, lifted by the remembered 44 dB, not the default 36.
    func testARememberedGainForTheBoundDeviceIsWhereTheArraySessionStarts() throws {
        let (handler, session) = try start(startGains: [builtIn: 44])
        try session.deliver(levels: [0.000_01, 0.000_02, 0.000_02], seconds: 2)
        handler.stop()
        XCTAssertEqual(try writtenLevelDBFS(), -100 + 44, accuracy: 1)
    }

    func testAGainRememberedForAnotherDeviceLeavesTheDefault() throws {
        let (handler, session) = try start(startGains: ["another-device": 44])
        try session.deliver(levels: [0.000_01, 0.000_02, 0.000_02], seconds: 2)
        handler.stop()
        XCTAssertEqual(try writtenLevelDBFS(), -100 + Double(MicRawArrayGain.initialGainDB), accuracy: 1)
    }

    func testWithTheBoostOffARememberedGainIsNotApplied() throws {
        let (handler, session) = try start(startGains: [builtIn: 44], boost: false)
        try session.deliver(levels: [0.001], seconds: 2)
        handler.stop()
        XCTAssertEqual(try writtenLevelDBFS(), -60, accuracy: 1)
    }

    /// Speech at -60 dBFS on channel 0 wants 32 dB to reach the -28 dBFS
    /// target, so from 36 dB the controller comes down to the deadband's edge.
    func testTheGainAnArraySessionEarnedIsReportedForItsDeviceOnceItEnds() throws {
        let (handler, session) = try start(startGains: [:])
        try speak(session, seconds: 25)
        XCTAssertNil(handler.rawArraySettledGain, "read when the session ends, not from the running tap")
        handler.stop()
        let settled = try XCTUnwrap(handler.rawArraySettledGain)
        XCTAssertEqual(settled.deviceUID, builtIn)
        XCTAssertEqual(settled.gainDB, 32 + MicRawArrayGain.deadbandDB, accuracy: 0.5)
    }

    func testTooLittleSpeechReportsNothing() throws {
        let (handler, session) = try start(startGains: [builtIn: 44])
        try speak(session, seconds: 10)
        handler.stop()
        XCTAssertNil(handler.rawArraySettledGain)
    }

    func testWithTheBoostOffNothingIsReported() throws {
        let (handler, session) = try start(startGains: [:], boost: false)
        try speak(session, seconds: 25)
        handler.stop()
        XCTAssertNil(handler.rawArraySettledGain)
    }

    /// The same channel-0 path on another device is not the array: no gain, nothing to report.
    func testASessionOffTheArrayReportsNothing() throws {
        let (handler, session) = try start(startGains: [:], device: RawArrayFixture.usbMic)
        try speak(session, seconds: 25)
        handler.stop()
        XCTAssertNil(handler.rawArraySettledGain)
    }
}
