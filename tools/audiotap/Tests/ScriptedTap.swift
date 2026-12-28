@testable import AudioTapLib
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

    private struct Registration {
        let queue: DispatchQueue
        let block: AudioDeviceIOBlock
    }

    /// The capture its own attempts build on. Set before the first one runs.
    private final class Owner {
        weak var capture: AppAudioCapture?
    }

    /// One per tap built, the newest last.
    private let registrations = OSAllocatedUnfairLock<[Registration]>(uncheckedState: [])
    private static let ioProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }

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
            createIOProc: { [self] procID, _, queue, block in
                registrations.withLockUnchecked { $0.append(Registration(queue: queue, block: block)) }
                procID.pointee = Self.ioProc
                return noErr
            },
            startDevice: { _, _ in noErr },
            rateQueries: { _ in DeviceRateQueries(nominal: { Self.rate }, stream: { Self.rate }) },
            measuredRate: { _ in Self.rate },
            logLayout: { _, _ in },
            release: AppTapSessionHAL(
                stopDevice: { _, _ in }, destroyIOProc: { _, _ in }, destroyAggregate: { _ in }, destroyTap: { _ in },
            ),
        )
    }

    /// A capture whose attempts build their tap here, the way production does
    /// from the tap on. The attempt seam keeps the host's devices out of it.
    func makeCapture(writingTo fd: Int32?, debugLogging: Bool = false, liveSink: LiveAudioSink? = nil) -> AppAudioCapture {
        let owner = Owner()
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
        )
        owner.capture = capture
        return capture
    }

    /// One IO cycle of a constant level, as the HAL delivers it: it returns
    /// when the callback does.
    func deliver(_ level: Float, stamped hostTicks: UInt64, frames: Int = framesPerCycle) {
        guard let registration = registrations.withLockUnchecked({ $0.last }) else {
            XCTFail("no tap was built")
            return
        }
        var samples = [Float](repeating: level, count: frames * 2)
        samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress,
            ))
            var stamp = AudioTimeStamp()
            stamp.mHostTime = hostTicks
            stamp.mFlags = .hostTimeValid
            var output = AudioBufferList()
            registration.queue.sync { registration.block(&stamp, &list, &stamp, &output, &stamp) }
        }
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

    var samples: [Float] {
        let size = Int(lseek(fd, 0, SEEK_END))
        var floats = [Float](repeating: .nan, count: size / MemoryLayout<Float>.size)
        XCTAssertEqual(pread(fd, &floats, size, 0), size)
        return floats
    }
}
