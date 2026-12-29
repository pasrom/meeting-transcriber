@testable import AudioTapLib
@preconcurrency import AVFoundation
import os
import XCTest

/// A recorder's handler on scripted devices: session, IO proc, ring, writer
/// and file are the real ones, only the HAL and the system's default-input
/// listener are not.
@MainActor
final class MicRecordingFixture {
    let device = ScriptedInputHAL()
    let sink = StallingSink()
    let defaultInput = ScriptedDefaultInput()
    let clock = ManualHostClock()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mic-input-\(UUID().uuidString).wav")
    private(set) var handler: MicCaptureHandler

    /// `givesUpOn` ends the main thread's wait for the first start, once the
    /// test has the attempt where it wants it.
    init(givesUpOn: DispatchSemaphore? = nil) {
        let (device, sink) = (device, sink)
        let makeSession: () -> any MicEngineSessionProviding = { device.makeSession() }
        let wait: @Sendable (DispatchGroup, TimeInterval) -> Bool = { done, timeout in
            guard let givesUpOn else { return done.wait(timeout: .now() + timeout) == .success }
            _ = givesUpOn.wait(timeout: .now() + timeout)
            return false
        }
        let receive: LiveAudioSink = { sink.receive($0) }
        handler = MicCaptureHandler(
            outputURL: url, liveSink: receive, sessionFactory: makeSession, decideRetry: Self.quickRetry,
            awaitFirstStart: wait, inputListenerRegistrar: defaultInput.registrar,
        )
        let clock = clock
        handler.startSeams.hostTicks = { clock.ticks }
        handler.startSeams.resolveDeviceID = device.hal.deviceForUID
    }

    /// As often as in the app, without its backoff.
    private static let quickRetry: @Sendable (Int) -> CaptureRestartRetryAction = { attemptsSoFar in
        attemptsSoFar < CaptureRestartRetryPolicy.maxAttempts ? .retry(afterSeconds: 0.01) : .giveUp
    }

    func tearDown() {
        sink.release()
        handler.stop()
        try? FileManager.default.removeItem(at: url)
    }

    /// The system default input moves, and its listener says so.
    func switchDefaultInput(to id: AudioDeviceID) {
        device.setDefaultInput(id)
        defaultInput.notify()
    }

    /// `count` callbacks of 10 ms each, the last one captured just now, as a
    /// device stamps them. The clock moves on by what they last.
    func capture(_ count: Int, level: Float, rate: Double = 48000, gate: Int = 0) {
        let start = clock.ticks
        clock.advance(Double(count) * 0.01)
        for index in 0 ..< count {
            device.callBack(
                frames: Int(rate / 100), levels: [level],
                hostTime: start + AVAudioTime.hostTime(forSeconds: Double(index) * 0.01), gate: gate,
            )
        }
    }

    /// The IO proc opened last.
    var latestGate: Int {
        device.calls.filter { if case .createIOProc = $0 { true } else { false } }.count - 1
    }

    func wait(_ timeout: TimeInterval = 10, until done: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !done(), Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        return done()
    }

    func track() throws -> [Float] {
        try readWrittenMono(url)
    }
}

/// The live sink runs inside the block that writes the track, so holding it
/// holds the writer where a stuck volume would.
final class StallingSink: Sendable {
    private struct State {
        var samples: [Float] = []
        var capturedSince: [UInt64] = []
        var held = false
        var inside = 0
        var mostInside = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let gate = DispatchSemaphore(value: 0)
    let entered = DispatchSemaphore(value: 0)

    /// The next buffer does not return before `release()`.
    func hold() {
        state.withLock { $0.held = true }
    }

    func release() {
        let wasHeld = state.withLock { state in
            defer { state.held = false }
            return state.held
        }
        if wasHeld { gate.signal() }
    }

    var samples: [Float] {
        state.withLock { $0.samples }
    }

    /// One per buffer.
    var capturedSince: [UInt64] {
        state.withLock { $0.capturedSince }
    }

    /// The most buffers ever being written at once.
    var mostInside: Int {
        state.withLock { $0.mostInside }
    }

    func receive(_ buffer: LiveAudioBuffer) {
        let first = state.withLock { state in
            state.samples += buffer.samples
            state.capturedSince.append(buffer.capturedSince)
            state.inside += 1
            state.mostInside = max(state.mostInside, state.inside)
            return state.held && state.inside == 1
        }
        if first {
            entered.signal()
            gate.wait()
        }
        state.withLock { $0.inside -= 1 }
    }
}

/// The system's listeners for the default input and the device list, without
/// the system.
final class ScriptedDefaultInput: Sendable {
    private let listener = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let listListener = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let onMain = OSAllocatedUnfairLock<[String]>(initialState: [])

    var callsOnMain: [String] {
        onMain.withLock { $0 }
    }

    var isRegistered: Bool {
        listener.withLock { $0 != nil }
    }

    private func note(_ call: String) {
        guard Thread.isMainThread else { return }
        onMain.withLock { $0.append(call) }
    }

    var registrar: DefaultInputListenerRegistrar {
        DefaultInputListenerRegistrar(
            add: { block in
                self.note("add")
                self.listener.withLock { $0 = block }
                return {
                    self.note("remove")
                    self.listener.withLock { $0 = nil }
                }
            },
            readDefaultInputUID: {
                self.note("readDefaultInputUID")
                return "default"
            },
            addDeviceList: { block in
                self.listListener.withLock { $0 = block }
                return { self.listListener.withLock { $0 = nil } }
            },
        )
    }

    @MainActor
    func notify() {
        listener.withLock { $0 }?()
    }

    var watchesDeviceList: Bool {
        listListener.withLock { $0 != nil }
    }

    @MainActor
    func notifyDeviceList() {
        listListener.withLock { $0 }?()
    }
}
