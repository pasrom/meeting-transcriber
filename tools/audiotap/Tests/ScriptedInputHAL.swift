@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import XCTest

/// Input devices that exist only here, behind the HAL calls `MicInputSession`
/// makes. Callbacks go through the production IO proc with the client data
/// the session registered, so what a test sees at the tap block took the whole
/// way there.
final class ScriptedInputHAL: @unchecked Sendable {
    enum Call: Equatable {
        case createIOProc(AudioDeviceID)
        case disableOutputStreams(AudioDeviceID, UInt32)
        case observe(AudioDeviceID)
        case start(AudioDeviceID)
        case stopObserving(AudioDeviceID)
        case stop(AudioDeviceID)
        case destroyIOProc(AudioDeviceID)
    }

    static let builtIn: AudioDeviceID = 50
    static let headset: AudioDeviceID = 60

    private struct State {
        var calls: [Call] = []
        var uids = ["built-in": ScriptedInputHAL.builtIn, "headset": ScriptedInputHAL.headset]
        var defaultInput: AudioDeviceID? = ScriptedInputHAL.builtIn
        var configurations = [
            ScriptedInputHAL.builtIn: MicEngineConfiguration(
                deviceID: ScriptedInputHAL.builtIn, sampleRate: 48000, channelCount: 1,
            ),
            ScriptedInputHAL.headset: MicEngineConfiguration(
                deviceID: ScriptedInputHAL.headset, sampleRate: 16000, channelCount: 1,
            ),
        ]
        var unreadable: Set<AudioDeviceID> = []
        var dead: Set<AudioDeviceID> = []
        var outputStreams: [AudioDeviceID: UInt32] = [:]
        var layoutTags: [AudioDeviceID: AudioChannelLayoutTag] = [:]
        var createStatus: OSStatus = noErr
        var startStatus: OSStatus = noErr
        var refusing: Set<AudioDeviceID> = []
        var gates: [OpaquePointer] = []
        var observers: [AudioDeviceID: @Sendable (MicInputDeviceEvent) -> Void] = [:]
        var sampleTime = 0.0
        var stoppedOnMain = false
        var onPause: (@Sendable () -> Void)?
        var onStart: (@Sendable () -> Void)?
        var onStop: (@Sendable () -> Void)?
        var onStopObserving: (@Sendable () -> Void)?
    }

    private let lock = NSLock()
    private var state = State()
    let events = DispatchQueue(label: "scripted-mic-events", qos: .userInitiated)
    /// Fulfilled once an IO proc was given back completely.
    let released = XCTestExpectation(description: "the IO proc was destroyed")

    private func with<Result>(_ body: (inout State) -> Result) -> Result {
        lock.withLock { body(&state) }
    }

    var calls: [Call] {
        with { $0.calls }
    }

    var stoppedOnMain: Bool {
        with { $0.stoppedOnMain }
    }

    func set<Value>(_ path: WritableKeyPath<MicEngineConfiguration, Value>, of device: AudioDeviceID, to value: Value) {
        with { $0.configurations[device]?[keyPath: path] = value }
    }

    /// The device does not answer any more, as in the middle of a change.
    func makeUnreadable(_ device: AudioDeviceID) {
        _ = with { $0.unreadable.insert(device) }
    }

    func makeReadableAgain() {
        with { $0.unreadable.removeAll() }
    }

    func setDefaultInput(_ device: AudioDeviceID?) {
        with { $0.defaultInput = device }
    }

    func setOutputStreams(_ count: UInt32, of device: AudioDeviceID) {
        with { $0.outputStreams[device] = count }
    }

    func setLayoutTag(_ tag: AudioChannelLayoutTag, of device: AudioDeviceID) {
        with { $0.layoutTags[device] = tag }
    }

    func failCreate(with status: OSStatus) {
        with { $0.createStatus = status }
    }

    func failStart(with status: OSStatus) {
        with { $0.startStatus = status }
    }

    /// This device alone does not open.
    func refuseToOpen(_ device: AudioDeviceID) {
        _ = with { $0.refusing.insert(device) }
    }

    func openAgain(_ device: AudioDeviceID) {
        _ = with { $0.refusing.remove(device) }
    }

    /// Runs each time the session waits before asking a device again.
    func whileWaiting(_ body: @escaping @Sendable () -> Void) {
        with { $0.onPause = body }
    }

    /// Runs inside `AudioDeviceStart`, on the attempt's queue.
    func whileStarting(_ body: @escaping @Sendable () -> Void) {
        with { $0.onStart = body }
    }

    /// Runs inside `AudioDeviceStop`.
    func whileStopping(_ body: @escaping @Sendable () -> Void) {
        with { $0.onStop = body }
    }

    /// Runs inside the removal of the listeners.
    func whileStoppingToObserve(_ body: @escaping @Sendable () -> Void) {
        with { $0.onStopObserving = body }
    }

    /// The device went away: its UID resolves to nothing and it is not alive.
    func disconnect(_ device: AudioDeviceID) {
        with { state in
            state.dead.insert(device)
            state.uids = state.uids.filter { $0.value != device }
        }
        raise(.configuration, on: device)
    }

    /// The headset was switched off and its UID still resolves.
    func switchOff(_ device: AudioDeviceID) {
        _ = with { $0.dead.insert(device) }
    }

    /// Back after `disconnect`.
    func reconnect(_ device: AudioDeviceID, as uid: String) {
        with { state in
            state.dead.remove(device)
            state.uids[uid] = device
        }
    }

    func raise(_ event: MicInputDeviceEvent, on device: AudioDeviceID) {
        with { $0.observers[device] }?(event)
    }

    /// The gate of the `index`th IO proc created.
    func gate(_ index: Int = 0) -> OpaquePointer {
        with { $0.gates[index] }
    }

    /// One device callback of `frames` frames, every sample of a channel at
    /// its level, continuing the device's sample clock; `skipping` frames the
    /// device did not deliver first.
    func callBack(
        frames: Int = 512, levels: [Float] = [0.5], hostTime: UInt64 = mach_absolute_time(), skipping: Int = 0,
        gate index: Int = 0,
    ) {
        let (gate, sampleTime) = with { state in
            state.sampleTime += Double(skipping)
            defer { state.sampleTime += Double(frames) }
            return (state.gates[index], state.sampleTime)
        }
        callMicIOProc(
            gate, streams: levels.map { MicInputStream(samples: Array(repeating: $0, count: frames)) },
            hostTime: hostTime, sampleTime: sampleTime,
        )
    }

    /// Any non-null function pointer: only this type ever sees it.
    private static let procID: AudioDeviceIOProcID = { _, _, _, _, _, _, _ in noErr }

    var hal: MicInputHAL {
        MicInputHAL(
            deviceForUID: { uid in self.with { $0.uids[uid] ?? kAudioObjectUnknown } },
            defaultInputDevice: { self.with { $0.defaultInput } },
            configuration: { device in
                self.with { $0.unreadable.contains(device) ? nil : $0.configurations[device] }
            },
            inputLayoutTag: { device in self.with { $0.layoutTags[device] } },
            outputStreamCount: { device in self.with { $0.outputStreams[device] ?? 0 } },
            isAlive: { device in self.with { !$0.dead.contains(device) } },
            isRunning: { _ in true },
            describe: { MicInputDevice(uid: "uid-\($0)", name: nil, transportType: kAudioDeviceTransportTypeBuiltIn, inputVolume: nil) },
            pause: { self.with { $0.onPause }?() },
            createIOProc: { device, reference in
                self.with { state in
                    state.calls.append(.createIOProc(device))
                    state.gates.append(reference.gate)
                    return (state.createStatus, state.createStatus == noErr ? Self.procID : nil)
                }
            },
            disableOutputStreams: { device, _, count in
                self.with { $0.calls.append(.disableOutputStreams(device, count)) }
                return noErr
            },
            start: { device, _ in
                let (status, during) = self.with { state in
                    state.calls.append(.start(device))
                    return (state.refusing.contains(device) ? kAudioHardwareNotRunningError : state.startStatus, state.onStart)
                }
                during?()
                return status
            },
            stop: { device, _ in
                let during = self.with { state in
                    state.calls.append(.stop(device))
                    state.stoppedOnMain = Thread.isMainThread
                    return state.onStop
                }
                during?()
                return noErr
            },
            destroyIOProc: { device, _ in
                self.with { $0.calls.append(.destroyIOProc(device)) }
                self.released.fulfill()
                return noErr
            },
            observe: { device, report in
                self.with { state in
                    state.calls.append(.observe(device))
                    state.observers[device] = report
                }
                return {
                    let during = self.with { state in
                        state.calls.append(.stopObserving(device))
                        return state.onStopObserving
                    }
                    during?()
                }
            },
        )
    }
}

extension ScriptedInputHAL {
    /// A session that judges this device's events on `events`.
    func makeSession() -> MicInputSession {
        MicInputSession(hal: hal, events: events)
    }

    /// Everything the device reported up to now was judged, and what came of
    /// it ran on the main queue: a report to the handler, the reading it takes
    /// and the look that asks for.
    @MainActor
    func drainEvents(rounds: Int = 3) {
        for _ in 0 ..< rounds {
            events.sync {}
            let mainRan = TestCounter()
            DispatchQueue.main.async { mainRan.increment() }
            while mainRan.total == 0 {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
            }
        }
    }

    /// A block's worth of callback, again until `log` has `count` blocks: an
    /// input that was suspended throws away what waits in its ring on its own
    /// thread, which may still be about to.
    @MainActor
    func deliver(
        to log: TapLog, frames: Int, levels: [Float] = [0.5], hostTime: UInt64 = 1, count: Int = 1,
    ) -> Bool {
        for _ in 0 ..< 20 {
            callBack(frames: frames, levels: levels, hostTime: hostTime)
            if log.wait(for: count, timeout: 0.25) { return true }
        }
        return false
    }

    /// A session recording from this device into `log`.
    func startedSession(uid: String? = nil, log: TapLog = TapLog()) throws -> MicInputSession {
        let session = makeSession()
        let format = try session.hardwareFormat(deviceUID: uid)
        try session.installTap(format: format) { log.append($0, $1) }
        try session.start()
        return session
    }
}

/// Runs the main queue until `done`, or for `timeout` to show that something
/// does not happen. For what a device reported, see `drainEvents`.
@MainActor
func settleEvents(until done: () -> Bool = { false }, timeout: TimeInterval = 0.2) {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !done(), Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
    }
}

/// What a tap block received, collected across the worker's thread.
final class TapLog: @unchecked Sendable {
    struct Entry {
        let frames: Int
        let hostTime: UInt64
        let firstSamples: [Float]
    }

    private let lock = NSLock()
    private var stored: [Entry] = []

    var entries: [Entry] {
        lock.withLock { stored }
    }

    func append(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        let first = (0 ..< Int(buffer.format.channelCount)).compactMap { buffer.floatChannelData?[$0][0] }
        lock.withLock {
            stored.append(Entry(frames: Int(buffer.frameLength), hostTime: time.hostTime, firstSamples: first))
        }
    }

    /// Wait for the worker to have delivered `count` blocks.
    func wait(for count: Int, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while entries.count < count, Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        return entries.count >= count
    }
}
