@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

@MainActor
final class MicPriorityCaptureTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(condition())
    }

    private func handler(_ factory: ScriptedSessionFactory, _ clock: ManualMainClock, _ url: URL) -> MicCaptureHandler {
        let make: () -> any MicEngineSessionProviding = { factory.make() }
        return MicCaptureHandler(
            outputURL: url, sessionFactory: make, priorityFactory: make,
            scheduleOnMain: clock.scheduler, clock: clock.reading,
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("priority-\(UUID().uuidString).wav")
    }

    private func samples(at url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length),
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private func deliver(_ block: AVAudioNodeTapBlock, format: AVAudioFormat, sample: Float) throws {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        buffer.floatChannelData?[0].update(repeating: sample, count: 480)
        block(buffer, AVAudioTime(hostTime: mach_absolute_time()))
    }

    func testFailedFirstDeviceAdvancesDirectlyToSecond() {
        let factory = ScriptedSessionFactory()
        factory.script([{ $0.shouldThrow = true }, { _ in }])
        let clock = ManualMainClock()
        let url = temporaryURL()
        let capture = handler(factory, clock, url)
        defer { capture.stop(); try? FileManager.default.removeItem(at: url) }
        capture.startPriorityCapture(["missing", "usb"])
        waitUntil { factory.sessions.count >= 3 && capture.priorityState?.adopted == true }
        XCTAssertEqual(factory.sessions[1].requestedUID, "missing")
        XCTAssertEqual(factory.sessions[2].requestedUID, "usb")
        factory.sessions[2].deliver(sample: 0)
        XCTAssertNotNil(capture.savedFramesGeneration.withLock { $0 })
    }

    func testWedgedCandidateCannotWriteAfterDeadline() throws {
        let factory = ScriptedSessionFactory()
        factory.script([{ $0.shouldWedgeInStart = true }, { _ in }])
        let clock = ManualMainClock()
        let url = temporaryURL()
        let capture = handler(factory, clock, url)
        defer {
            factory.sessions.forEach { $0.release() }
            capture.stop()
            try? FileManager.default.removeItem(at: url)
        }
        capture.startPriorityCapture(["wedged", "next"])
        waitUntil { factory.sessions.count >= 2 && factory.sessions[1].tapBlock != nil }
        let stale = try XCTUnwrap(factory.sessions[1].tapBlock)
        clock.advance(by: RestartArbiter.attemptTimeout)
        waitUntil { factory.sessions.count >= 3 && capture.priorityState?.adopted == true }
        try deliver(stale, format: factory.sessions[1].format, sample: -0.9)
        factory.sessions[2].deliver(sample: 0.5)
        factory.sessions[1].release()
        waitUntil { factory.sessions[1].teardowns > 0 }
        try deliver(stale, format: factory.sessions[1].format, sample: -0.9)
        capture.stop()
        let recorded = try samples(at: url)
        XCTAssertGreaterThan(recorded.max() ?? 0, 0.1)
        XCTAssertGreaterThan(recorded.min() ?? -1, -0.1)
        XCTAssertEqual(factory.sessions[2].requestedUID, "next")
    }

    func testNoFramesExhaustsAndRemovesEmptyFile() {
        let factory = ScriptedSessionFactory()
        let clock = ManualMainClock()
        let url = temporaryURL()
        let capture = handler(factory, clock, url)
        var gaveUp = 0
        capture.onGiveUp = { gaveUp += 1 }
        defer { capture.stop(); try? FileManager.default.removeItem(at: url) }
        capture.startPriorityCapture(["silent"])
        waitUntil { capture.priorityState?.adopted == true }
        clock.advance(by: RestartArbiter.attemptTimeout)
        XCTAssertEqual(gaveUp, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAllFailedCandidatesReportExhaustionOnce() {
        let factory = ScriptedSessionFactory()
        factory.script([{ $0.shouldThrow = true }, { $0.shouldThrow = true }])
        let clock = ManualMainClock()
        let url = temporaryURL()
        let capture = handler(factory, clock, url)
        var gaveUp = 0
        capture.onGiveUp = { gaveUp += 1 }
        defer { capture.stop(); try? FileManager.default.removeItem(at: url) }
        capture.startPriorityCapture(["missing", "broken"])
        waitUntil { gaveUp == 1 }
        XCTAssertEqual(factory.sessions[1].requestedUID, "missing")
        XCTAssertEqual(factory.sessions[2].requestedUID, "broken")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @available(macOS 14.2, *)
    func testEmptyPriorityReportsExhaustionButKeepsAppTrack() throws {
        let appURL = temporaryURL()
        let micURL = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: appURL)
            try? FileManager.default.removeItem(at: micURL)
        }
        let factory = ScriptedSessionFactory()
        let config = AudioCaptureConfiguration(
            pids: [1], appOutputURL: appURL, micOutputURL: micURL,
            sampleRate: 48000, channels: 2, micDevicePriority: [],
        )
        let session = AudioCaptureSession(config, appAttemptBody: { nil }, micSessionFactory: { factory.make() })
        try session.start()
        XCTAssertTrue(session.micCaptureGaveUp)
        let result = session.stop()
        XCTAssertEqual(result.appAudioFileURL, appURL)
        XCTAssertNil(result.micAudioFileURL)
        XCTAssertEqual(factory.sessions.count, 1, "no candidate or default input may be opened")
    }

    func testMidCallFailureKeepsEarlierFrames() throws {
        let factory = ScriptedSessionFactory()
        let clock = ManualMainClock()
        let url = temporaryURL()
        let capture = handler(factory, clock, url)
        defer { capture.stop(); try? FileManager.default.removeItem(at: url) }
        capture.startPriorityCapture(["first", "second"])
        waitUntil { capture.priorityState?.adopted == true }
        factory.sessions[1].deliver(sample: 0.3)
        clock.advance(by: 1)
        clock.advance(by: MicCaptureProgressPolicy.firstBufferDeadline)
        waitUntil { factory.sessions.count >= 3 && capture.priorityState?.adopted == true }
        factory.sessions[2].deliver(sample: -0.5)
        capture.stop()
        let recorded = try samples(at: url)
        XCTAssertGreaterThan(recorded.max() ?? 0, 0.1)
        XCTAssertLessThan(recorded.min() ?? 0, -0.1)
        XCTAssertEqual(factory.sessions[2].requestedUID, "second")
    }
}
