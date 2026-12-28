@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import os
import XCTest

/// A log line names an audio device by the capture event log's token. Its UID
/// must not get into a line: a Bluetooth one carries the device's MAC address,
/// a USB one its serial number, and users attach the log to public issues.
/// Each test runs the code that logs and reads what the app's log would get.
@available(macOS 14.2, *)
@MainActor
final class DeviceTokenLogTests: XCTestCase {
    nonisolated private static let outputUID = "00-00-5E-00-53-01:output"
    nonisolated private static let inputUID = "00-00-5E-00-53-01:input"

    /// The lines `body` logs. None of them may hold a UID of these tests.
    private func lines(of body: () throws -> Void) rethrows -> [String] {
        let received = OSAllocatedUnfairLock<[String]>(initialState: [])
        AudioTapLogSink.install { record in received.withLock { $0.append(record.message) } }
        defer { AudioTapLogSink.install(nil) }
        try body()
        let lines = received.withLock { $0 }
        XCTAssertEqual(lines.filter { $0.contains("00-00-5E") }, [], "a UID is in the log")
        return lines
    }

    private func makeCapture(
        reads: OSAllocatedUnfairLock<Int> = OSAllocatedUnfairLock(initialState: 0),
        attemptBody: (() throws -> AppTapSession?)?,
    ) -> AppAudioCapture {
        let ioProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }
        let hal = AppTapBuildHAL(
            translate: { _ in 11 },
            createTap: { _, tapID in
                tapID.pointee = 100
                return noErr
            },
            createAggregate: { _, aggregateID in
                aggregateID.pointee = 0xFFFF_FF00
                return noErr
            },
            createIOProc: { procID, _, _, _ in
                procID.pointee = ioProc
                return noErr
            },
            startDevice: { _, _ in noErr },
            rateQueries: { _ in DeviceRateQueries(nominal: { 0 }, stream: { 0 }) },
            measuredRate: { _ in 0 },
            logLayout: { _, _ in },
            release: AppTapSessionHAL(
                stopDevice: { _, _ in }, destroyIOProc: { _, _ in }, destroyAggregate: { _ in }, destroyTap: { _ in },
            ),
        )
        // Typed local, not a trailing closure, which SwiftFormat mangles here.
        let readUID: @Sendable () -> String? = {
            reads.withLock { $0 += 1 }
            return Self.outputUID
        }
        return AppAudioCapture(
            pids: [1], outputFileDescriptor: nil, debugLogging: true, attemptBody: attemptBody, buildHAL: hal,
            silentTrackDiagnostics: SilentTrackDiagnostics(
                probe: { _, _ in SilentTrackDiagnostics.ProbeSnapshot(processes: [], device: nil) }, sink: { _, _ in },
            ),
            readDefaultOutputUID: readUID,
        )
    }

    func testBuildingTheTapNamesTheOutputByItsToken() throws {
        let capture = makeCapture(attemptBody: nil)
        let token = try XCTUnwrap(capture.eventLog.deviceToken(forUID: Self.outputUID))

        let lines = try lines { try capture.performAttempt()?.destroy() }

        XCTAssertEqual(lines.filter { $0.hasPrefix("System output device: \(token) transport=") }.count, 1, "\(lines)")
        let verbose = "[debug] Default output device: name=<private> device=\(token) transport="
        XCTAssertEqual(lines.filter { $0.hasPrefix(verbose) }.count, 1, "\(lines)")
    }

    /// The line and the event of one change name the same device alike.
    func testAChangeOfTheOutputIsLoggedWithTheTokenOfItsEvent() throws {
        let attempt = ScriptedAppAttempt()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let capture = makeCapture(reads: reads) { try attempt.run() }
        try capture.start()
        defer { capture.stop() }

        let lines = lines { capture.handleOutputDeviceChanged() }

        guard case let .outputDeviceChange(_, after?) = capture.eventLog.snapshot().events.first?.detail else {
            XCTFail("precondition: the change is in the event log with its device")
            return
        }
        XCTAssertEqual(lines.filter { $0 == "[debug] Output device change → device=\(after)" }.count, 1, "\(lines)")
        XCTAssertEqual(reads.withLock { $0 }, 1, "the line reads nothing of its own")
    }

    /// The microphone may be stuck in the HAL when the output changes with it
    /// (issue #588): the event then has no device, and neither has the line.
    func testAChangeWhileNoDeviceMayBeReadIsLoggedWithoutOne() throws {
        let attempt = ScriptedAppAttempt()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let capture = makeCapture(reads: reads) { try attempt.run() }
        try capture.start()
        defer { capture.stop() }
        capture.eventLog.guardDeviceReads { false }

        let lines = lines { capture.handleOutputDeviceChanged() }

        XCTAssertEqual(
            capture.eventLog.snapshot().events.first?.detail, .outputDeviceChange(deviceBefore: nil, deviceAfter: nil),
        )
        XCTAssertEqual(lines.filter { $0 == "[debug] Output device change → device=?" }.count, 1, "\(lines)")
        XCTAssertEqual(reads.withLock { $0 }, 0)
    }

    func testStartingTheMicrophoneNamesItByItsTokenAndTransport() throws {
        let session = ScriptedMicSession()
        session.reportedInputDevice = MicInputDevice(
            uid: Self.inputUID, name: "Speaker A's Headset", transportType: kAudioDeviceTransportTypeBluetooth,
            inputVolume: nil,
        )
        let makeSession: () -> any MicEngineSessionProviding = { session }
        let handler = MicCaptureHandler(outputURL: nil, debugLogging: true, sessionFactory: makeSession)
        defer { handler.stop() }
        let token = try XCTUnwrap(handler.eventLog.deviceToken(forUID: Self.inputUID))

        let lines = try lines { try handler.start() }

        let expected = "[debug] Mic input device: name=<private> device=\(token) transport=Bluetooth "
        XCTAssertEqual(lines.filter { $0.hasPrefix(expected) }.count, 1, "\(lines)")
    }

    /// Logged without verbose logging too.
    func testAConfiguredMicrophoneThatIsGoneIsNamedByItsToken() throws {
        let harness = MicWatchdogHarness()
        defer { harness.tearDown() }
        let gone: @Sendable (String) -> AudioDeviceID = { _ in AudioDeviceID(kAudioObjectUnknown) }
        let handler = try harness.makeHandler(deviceUID: Self.inputUID, resolveDeviceID: gone)
        defer { handler.stop() }
        let token = try XCTUnwrap(handler.eventLog.deviceToken(forUID: Self.inputUID))

        let lines = lines {
            harness.postConfigChange(handler)
            settle(handler)
        }

        let expected = "Mic: selected device \(token) no longer available, falling back to system default"
        XCTAssertEqual(lines.filter { $0 == expected }.count, 1, "\(lines)")
    }
}
