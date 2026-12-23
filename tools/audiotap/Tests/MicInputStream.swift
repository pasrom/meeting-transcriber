import CMicInput
import CoreAudio
import Foundation

/// One stream of a device's input as the HAL hands it to an IO proc:
/// interleaved samples, or no data for a stream the device left out.
struct MicInputStream {
    var channels: UInt32 = 1
    /// Nil for a null buffer pointer.
    var samples: [Float]? // swiftlint:disable:this discouraged_optional_collection
}

/// Call the production IO proc the way the HAL does, on the calling thread.
@discardableResult
func callMicIOProc(
    _ gate: OpaquePointer, streams: [MicInputStream], hostTime: UInt64 = 1, sampleTime: Double = 0,
    flags: AudioTimeStampFlags = [.hostTimeValid, .sampleTimeValid],
) -> OSStatus {
    let list = AudioBufferList.allocate(maximumBuffers: max(streams.count, 1))
    defer { free(list.unsafeMutablePointer) }
    var storage: [UnsafeMutableBufferPointer<Float>] = []
    defer { storage.forEach { $0.deallocate() } }
    list.count = streams.count
    for (index, stream) in streams.enumerated() {
        guard let samples = stream.samples else {
            list[index] = AudioBuffer(mNumberChannels: stream.channels, mDataByteSize: 0, mData: nil)
            continue
        }
        let copy = UnsafeMutableBufferPointer<Float>.allocate(capacity: samples.count)
        _ = copy.initialize(from: samples)
        storage.append(copy)
        list[index] = AudioBuffer(
            mNumberChannels: stream.channels,
            mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size), mData: copy.baseAddress,
        )
    }
    var stamp = AudioTimeStamp()
    stamp.mHostTime = hostTime
    stamp.mSampleTime = sampleTime
    stamp.mFlags = flags
    var none = AudioTimeStamp()
    var output = AudioBufferList()
    return withUnsafePointer(to: &none) { now in
        MicInputGateIOProc(
            0, now, list.unsafePointer, &stamp, &output, now, UnsafeMutableRawPointer(gate),
        )
    }
}

/// The same without input buffers and without their time, which Swift's view of
/// the signature does not allow.
func callMicIOProcWithoutInput(_ gate: OpaquePointer) {
    var stamp = AudioTimeStamp()
    var output = AudioBufferList()
    _ = MicInputGateIOProc(
        0, &stamp, unsafeBitCast(nil as UnsafePointer<AudioBufferList>?, to: UnsafePointer<AudioBufferList>.self),
        unsafeBitCast(nil as UnsafePointer<AudioTimeStamp>?, to: UnsafePointer<AudioTimeStamp>.self), &output, &stamp, UnsafeMutableRawPointer(gate),
    )
}
