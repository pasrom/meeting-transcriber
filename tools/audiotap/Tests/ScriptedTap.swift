@testable import AudioTapLib
import CMicInput
import CoreAudio
import os
import XCTest

/// A process tap that exists only here, behind the HAL calls that build one.
/// The callbacks go through what `buildSession` registered, so what a test
/// finds in the file took the whole way there.
@available(macOS 14.2, *)
final class ScriptedTap: Sendable {
    static let rate = 48000
    static let framesPerCycle = 512
    static let cycleSeconds = Double(framesPerCycle) / Double(rate)

    /// The capture its own attempts build on. Set before the first one runs.
    private final class Owner {
        weak var capture: AppAudioCapture?
    }

    /// One per tap built, the newest last.
    private let gates = OSAllocatedUnfairLock<[MicInputGateReference]>(initialState: [])
    private let rateReadings = OSAllocatedUnfairLock(initialState: 0)
    private let rateReading = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    /// The device rate of each tap, `rate` for one without an entry.
    let rates = OSAllocatedUnfairLock<[Int]>(initialState: [])
    private let destroyed = OSAllocatedUnfairLock(initialState: 0)
    private let stoppedWithAnOpenGate = OSAllocatedUnfairLock(initialState: 0)
    private static let ioProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }

    /// For its captures. With one, their silent-track watchdog is on, which reads it.
    private let clock: (@Sendable () -> TimeInterval)?

    init(clock: (@Sendable () -> TimeInterval)? = nil) {
        self.clock = clock
    }

    private var hal: AppTapBuildHAL {
        AppTapBuildHAL(
            translate: { _ in 11 },
            createTap: { _, tapID in
                tapID.pointee = 100
                return noErr
            },
            createAggregate: { _, aggregateID in
                aggregateID.pointee = 0xFFFF_FF00
                return noErr
            },
            createIOProc: { [self] procID, _, gate in
                gates.withLock { $0.append(gate) }
                procID.pointee = Self.ioProc
                return noErr
            },
            startDevice: { _, _ in noErr },
            rateQueries: { [self] _ in
                let rate = rate(ofTap: tapsBuilt)
                return DeviceRateQueries(nominal: { rate }, stream: { rate })
            },
            measuredRate: { [self] _ in
                rateReadings.withLock { $0 += 1 }
                rateReading.withLock { $0 }?()
                return rate(ofTap: tapsBuilt - 1)
            },
            logLayout: { _, _ in },
            release: AppTapSessionHAL(
                stopDevice: { [self] _, _ in
                    if !gateIsShut(ofTap: tapsBuilt - 1) { stoppedWithAnOpenGate.withLock { $0 += 1 } }
                },
                destroyIOProc: { _, _ in }, destroyAggregate: { _ in },
                destroyTap: { [self] _ in destroyed.withLock { $0 += 1 } },
            ),
        )
    }

    /// A capture whose attempts build their tap here, the way production does
    /// from the tap on. The attempt seam keeps the host's devices out of it.
    func makeCapture(writingTo fd: Int32?, debugLogging: Bool = false, liveSink: LiveAudioSink? = nil) -> AppAudioCapture {
        let owner = Owner()
        // What the taps are built on, so that the look after a restart finds no
        // change and does not ask this machine's audio server.
        let readOutputUID: @Sendable () -> String? = { "scripted" }
        let capture = AppAudioCapture(
            pids: [1], outputFileDescriptor: fd, debugLogging: debugLogging, liveSink: liveSink,
            attemptBody: {
                try owner.capture?.buildSession(
                    on: [TappedProcess(pid: 1, audioObjectID: 11)], leavingOut: [], outputUID: "scripted",
                )
            },
            buildHAL: hal,
            silentTrackDiagnostics: SilentTrackDiagnostics(
                probe: { _, _ in SilentTrackDiagnostics.ProbeSnapshot(processes: [], device: nil) }, sink: { _, _ in },
            ),
            silentTrackWatchdog: clock != nil,
            clockOverride: clock,
            readDefaultOutputUID: readOutputUID,
        )
        owner.capture = capture
        return capture
    }

    /// Runs inside every question for a running device's rate, on the write queue.
    func whileReadingTheRate(_ body: @escaping @Sendable () -> Void) {
        rateReading.withLock { $0 = body }
    }

    /// One IO cycle of a constant level, as the HAL delivers it to the
    /// `index`th tap built, by default the newest: it returns when the
    /// callback does.
    func deliver(_ level: Float, stamped hostTicks: UInt64, toTap index: Int? = nil, frames: Int = framesPerCycle) {
        guard let gate = gates.withLock({ gates in index.map { gates[$0] } ?? gates.last }) else {
            XCTFail("no tap was built")
            return
        }
        callMicIOProc(
            gate.gate,
            streams: [MicInputStream(channels: 2, samples: [Float](repeating: level, count: frames * 2))],
            hostTime: hostTicks,
        )
    }

    private func rate(ofTap index: Int) -> Int {
        rates.withLock { index < $0.count ? $0[index] : Self.rate }
    }

    /// A callback of the newest tap that is inside for `seconds` and only then
    /// hands over what it has, a cycle for each stamp. Returns once it is inside.
    func deliverSlowly(_ level: Float, stamped hostTicks: [UInt64], after seconds: TimeInterval) throws {
        nonisolated(unsafe) let gate = try XCTUnwrap(gates.withLock { $0.last }).gate
        let ring = try XCTUnwrap(MicInputGateEnter(gate))
        // The IO proc wants to go through a gate, and the tap's may be shut by then.
        nonisolated(unsafe) let inside = try XCTUnwrap(MicInputGateCreate(ring))
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            let samples = [Float](repeating: level, count: Self.framesPerCycle * 2)
            for ticks in hostTicks {
                callMicIOProc(inside, streams: [MicInputStream(channels: 2, samples: samples)], hostTime: ticks)
            }
            MicInputGateLeave(gate)
        }
    }

    /// Whether a callback of the `index`th tap would find no ring any more.
    func gateIsShut(ofTap index: Int) -> Bool {
        let gate = gates.withLock { $0[index] }
        guard MicInputGateEnter(gate.gate) != nil else { return true }
        MicInputGateLeave(gate.gate)
        return false
    }

    var tapsBuilt: Int {
        gates.withLock { $0.count }
    }

    /// How often a device was told to stop while its callbacks still found a ring.
    var devicesStoppedWithAnOpenGate: Int {
        stoppedWithAnOpenGate.withLock { $0 }
    }

    var tapsDestroyed: Int {
        destroyed.withLock { $0 }
    }

    /// How often a running device was asked for its rate.
    var measuredRateReadings: Int {
        rateReadings.withLock { $0 }
    }
}

/// The raw app track of one test.
@available(macOS 14.2, *)
struct ScriptedTrack {
    let fd: Int32

    init(for test: XCTestCase) {
        let path = NSTemporaryDirectory() + "scripted_tap_\(UUID().uuidString).f32"
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0, "couldn't open temp file")
        test.addTeardownBlock {
            close(fd)
            unlink(path)
        }
        self.fd = fd
    }

    /// Also while the capture writes: the position belongs to the writer, so
    /// this never moves it.
    var samples: [Float] {
        var status = stat()
        XCTAssertEqual(fstat(fd, &status), 0)
        let size = Int(status.st_size) / MemoryLayout<Float>.size * MemoryLayout<Float>.size
        var floats = [Float](repeating: .nan, count: size / MemoryLayout<Float>.size)
        XCTAssertEqual(pread(fd, &floats, size, 0), size)
        return floats
    }
}
