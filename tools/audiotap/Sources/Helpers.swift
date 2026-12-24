import AVFoundation
import CoreAudio
import Foundation

/// Target sample rate for speech recognition (WhisperKit).
/// Must match `AudioConstants.targetSampleRate` in the app target.
public let speechSampleRate: Double = 16000

/// Cached mach timebase info (constant per boot session).
private let machTimebaseInfo: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

/// Convert mach_absolute_time() ticks to seconds.
func machTicksToSeconds(_ ticks: UInt64) -> Double {
    let nanos = Double(ticks) * Double(machTimebaseInfo.numer) / Double(machTimebaseInfo.denom)
    return nanos / 1_000_000_000.0
}

/// Convert seconds to mach_absolute_time() ticks (inverse of machTicksToSeconds).
func secondsToMachTicks(_ seconds: Double) -> UInt64 {
    let nanos = seconds * 1_000_000_000
    return UInt64(nanos * Double(machTimebaseInfo.denom) / Double(machTimebaseInfo.numer))
}

/// Average interleaved multi-channel samples to mono. Passthrough for mono
/// input; an incomplete trailing frame is dropped. `public` so the app module's
/// `DualSourceRecorder` can delegate to the same implementation
/// `StreamingMonoResampler` uses (the app depends on this library, not the
/// other way round).
public func downmixToMono(_ samples: [Float], channels: Int) -> [Float] {
    guard channels >= 2, samples.count >= channels else { return samples }
    let n = samples.count - (samples.count % channels)
    var mono = [Float](repeating: 0, count: n / channels)
    let scale = 1.0 / Float(channels)
    for i in 0 ..< mono.count {
        var sum: Float = 0
        for ch in 0 ..< channels {
            sum += samples[i * channels + ch]
        }
        mono[i] = sum * scale
    }
    return mono
}

/// Output-buffer frame capacity for a sample-rate conversion, with a fixed
/// headroom margin. `AVAudioConverter` retains a fractional output sample on
/// each `convert` call; sizing the output buffer to exactly `floor(inputFrames
/// * ratio)` strands that remainder, and it accumulates into a growing backlog
/// the converter can never flush — the written track then under-runs wall-clock
/// and `TimelineAnchor` papers over the deficit by injecting silence mid-speech.
/// The `headroom` lets the converter emit its retained samples every call so no
/// backlog builds. Single source of truth for both the mic and app capture
/// paths. Note `floor(x + headroom) == floor(x) + headroom` for integer
/// headroom, so this matches a `* ratio + headroom`-then-truncate form exactly.
func resampleOutputCapacity(
    inputFrames: AVAudioFrameCount, ratio: Double, headroom: AVAudioFrameCount = 16,
) -> AVAudioFrameCount {
    AVAudioFrameCount(Double(inputFrames) * ratio) + headroom
}

/// Write all bytes to a file descriptor using POSIX write() — no Data copy, no Foundation overhead.
/// Stops at the first error other than an interruption and reports it with what was written until then.
func writeAllToFileHandle(
    _ fd: Int32, _ ptr: UnsafeRawPointer, count: Int,
    using write: PosixWrite = { Darwin.write($0, $1, $2) },
) -> FileWriteOutcome {
    var remaining = count
    var offset = 0
    while remaining > 0 {
        let written = write(fd, ptr + offset, remaining)
        if written < 0 {
            let code = errno
            if code == EINTR { continue }
            return FileWriteOutcome(written: offset, errorCode: code)
        }
        if written == 0 { return FileWriteOutcome(written: offset, errorCode: 0) }
        remaining -= written
        offset += written
    }
    return FileWriteOutcome(written: offset, errorCode: nil)
}

/// Resolve a device UID to its current `AudioDeviceID`, or
/// `kAudioObjectUnknown` when the device is gone. Plain CoreAudio, no engine
/// involved: the mic restart policy asks "is my device still there" without
/// going anywhere near the calls that can wedge, and the app-audio tap build
/// finds the output device its aggregate was bound to by this UID, rather than
/// asking for the default output again and possibly getting another device.
func deviceIDForUID(_ uid: String) -> AudioDeviceID {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
    var deviceID: AudioDeviceID = kAudioObjectUnknown
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    // A UID of 15 bytes or fewer bridges to a fresh CFString that nothing else
    // holds, and `passUnretained` does not hold it either, so without the
    // extended lifetime it can be freed before the HAL reads the qualifier.
    let cfUID = uid as CFString
    var qualifier: Unmanaged<CFString>? = .passUnretained(cfUID)
    let qualifierSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    _ = withExtendedLifetime(cfUID) {
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, qualifierSize, &qualifier,
            &size, &deviceID,
        )
    }
    return deviceID
}

/// Get the UID of the current default output device.
func getDefaultOutputDeviceUID() -> String? {
    defaultDeviceUID(kAudioHardwarePropertyDefaultOutputDevice)
}

/// The UID of the system default device `selector` names (input or output),
/// nil when there is none or a read failed.
func defaultDeviceUID(_ selector: AudioObjectPropertySelector) -> String? {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID,
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }

    var uidAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
    var uid: Unmanaged<CFString>?
    var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let uidStatus = AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &uid)
    guard uidStatus == noErr, let cfUID = uid?.takeRetainedValue() else { return nil }
    return cfUID as String
}

/// Read a CFString-valued audio property. Returns nil if the property is unavailable.
public func readCFStringAudioProperty(
    _ id: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
) -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain,
    )
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &s)
    guard status == noErr, let cf = s?.takeRetainedValue() else { return nil }
    return cf as String
}

/// Bundle ID of a CoreAudio process AudioObject (e.g. "com.microsoft.teams2").
public func getProcessBundleID(_ processObjectID: AudioObjectID) -> String? {
    readCFStringAudioProperty(processObjectID, kAudioProcessPropertyBundleID)
}

/// Human-readable name of the default output device (e.g. "AirPods Pro", "MacBook Pro Speakers").
public func getDefaultOutputDeviceName() -> String? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID,
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
    return readCFStringAudioProperty(deviceID, kAudioObjectPropertyName)
}

/// Process executable name (e.g. "MSTeams") for a PID. Returns "?" on lookup failure.
public func getExecutableName(pid: pid_t) -> String {
    var name = [CChar](repeating: 0, count: 1024)
    let result = proc_name(pid, &name, UInt32(name.count))
    guard result > 0 else { return "?" }
    return stringFromNullTerminated(name)
}

/// The most UTF-8 bytes an unconditional line hands the unified log as its
/// interpolated arguments. The log cuts them after 1015 bytes in all, shared
/// by every argument of one call and not counting the literal text (measured:
/// 1015 ASCII bytes kept, 1016 cut; with CJK text 1014 bytes kept, 1018 cut).
/// The `ChromiumHelperFilter` tap line and the left-out-helpers probe line
/// (`DroppedHelperState.line`) are built to stay under this, each in a single
/// argument, which leaves headroom below the cut. Other lines are not bounded
/// by it.
let maxLogLineBytes = 900

/// How many of `entries`, taken from the front and joined with `", "`, fit
/// in `budget` UTF-8 bytes while `reserve(n)` bytes stay free, `n` being how
/// many entries would be left over. Zero when not even the first fits. The
/// lines bounded by `maxLogLineBytes` pack their lists through this, with a
/// running byte count, so the list is never joined again to measure it.
func logEntriesThatFit(
    _ entries: some Collection<String>,
    budget: Int,
    reserve: (_ leftOver: Int) -> Int = { _ in 0 },
) -> Int {
    var used = 0
    var taken = 0
    for entry in entries {
        let next = used + (taken > 0 ? 2 : 0) + entry.utf8.count
        guard next + reserve(entries.count - taken - 1) <= budget else { break }
        used = next
        taken += 1
    }
    return taken
}

/// `Name(pid)`, one process as a log line names it.
func pidLabel(_ name: String, _ pid: pid_t) -> String {
    "\(name)(\(pid))"
}

/// `Name(pid), Name(pid)` for a log line. The tap summary and the helpers the
/// tap leaves out (`ChromiumHelperFilter`) are read side by side, so both
/// render their entries through `pidLabel`.
func pidSummary(_ pids: [pid_t]) -> String {
    pids.map { pidLabel(getExecutableName(pid: $0), $0) }.joined(separator: ", ")
}

/// Decodes a null-terminated `[CChar]` into a Swift `String`. Replaces the
/// deprecated `String(cString: [CChar])` initializer with the buffer-pointer
/// variant; the precondition is that `buffer` is non-empty (the only callers
/// are fixed-size stack buffers populated by a `proc_*` BSD syscall).
func stringFromNullTerminated(_ buffer: [CChar]) -> String {
    buffer.withUnsafeBufferPointer { buf in
        // swiftlint:disable:next force_unwrapping
        String(cString: buf.baseAddress!)
    }
}

/// Resolve the AudioObjectID of the system default input or output device,
/// keeping "the system could not answer" apart from "there is no default".
///
/// The distinction only matters to the diagnostics (`AggregateRunProbe`), which
/// has to render the two differently or a reader draws the first conclusion
/// from the second. Everything else wants one optional and gets it below.
func defaultDeviceReading(
    selector: AudioObjectPropertySelector,
) -> ProcessOutputState.Reading<AudioObjectID> {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID,
    )
    guard status == noErr else { return .failed(status) }
    return .value(deviceID)
}

/// The default output device as a reading. Named separately because it is the
/// one the aggregate binds against, and every caller of it means that one.
func defaultOutputDeviceReading() -> ProcessOutputState.Reading<AudioObjectID> {
    defaultDeviceReading(selector: kAudioHardwarePropertyDefaultOutputDevice)
}

/// Nominal sample rate as a reading, for the same reason as above: a device
/// reporting 0 and a property that could not be read are different findings.
func nominalSampleRateReading(deviceID: AudioObjectID) -> ProcessOutputState.Reading<Int> {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
    guard status == noErr else { return .failed(status) }
    return .value(Int(rate))
}

/// How many input streams `deviceID` exposes, as a reading: on the private
/// aggregate, how many buffers its IOProc hands over per callback (issue #803).
/// Sized with `GetPropertyDataSize` alone, the ids are not needed; a device
/// that is gone answers a status, not 0.
func inputStreamCountReading(deviceID: AudioObjectID) -> ProcessOutputState.Reading<Int> {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams,
        mScope: kAudioObjectPropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain,
    )
    var size: UInt32 = 0
    let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
    guard status == noErr else { return .failed(status) }
    return .value(Int(size) / MemoryLayout<AudioStreamID>.size)
}

/// Resolve the AudioObjectID of the system default input or output device.
/// Folds both "could not ask" and "no default device" into nil, which is what
/// every caller here wants; `defaultDeviceReading` keeps them apart.
private func resolveDefaultDevice(selector: AudioObjectPropertySelector) -> AudioObjectID? {
    guard case let .value(deviceID) = defaultDeviceReading(selector: selector),
          deviceID != kAudioObjectUnknown else { return nil }
    return deviceID
}

/// Transport type of the default output device as a short string
/// (e.g. "Bluetooth", "USB", "Built-In", "AirPlay", "Aggregate").
func getDefaultOutputDeviceTransportType() -> String? {
    guard let deviceID = resolveDefaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice),
          let raw = readDeviceTransportType(deviceID)
    else { return nil }
    return transportTypeName(raw)
}

/// A transport type as the log lines name it; `?` when it could not be read.
func transportTypeName(_ raw: UInt32?) -> String {
    guard let raw else { return "?" }
    return transportTypeNames[raw] ?? "Unknown(\(raw))"
}

/// The input volume scalar (0...1) of a device, from its main element or, for
/// a device that only has per-channel controls, channel 1. Nil when it has no
/// such control or CoreAudio declines.
func readInputVolumeScalar(_ deviceID: AudioObjectID) -> Float? {
    for element in [kAudioObjectPropertyElementMain, 1] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: element,
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { continue }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value) == noErr { return value }
    }
    return nil
}

/// `kAudioDevicePropertyTransportType` of a device, nil when CoreAudio declines.
func readDeviceTransportType(_ deviceID: AudioObjectID) -> UInt32? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
    var raw: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &raw) == noErr else { return nil }
    return raw
}

private let transportTypeNames: [UInt32: String] = [
    kAudioDeviceTransportTypeBuiltIn: "Built-In",
    kAudioDeviceTransportTypeUSB: "USB",
    kAudioDeviceTransportTypeBluetooth: "Bluetooth",
    kAudioDeviceTransportTypeBluetoothLE: "Bluetooth-LE",
    kAudioDeviceTransportTypeHDMI: "HDMI",
    kAudioDeviceTransportTypeDisplayPort: "DisplayPort",
    kAudioDeviceTransportTypeAirPlay: "AirPlay",
    kAudioDeviceTransportTypeAVB: "AVB",
    kAudioDeviceTransportTypeThunderbolt: "Thunderbolt",
    kAudioDeviceTransportTypeAggregate: "Aggregate",
    kAudioDeviceTransportTypeVirtual: "Virtual",
    kAudioDeviceTransportTypeContinuityCaptureWired: "ContinuityCapture-Wired",
    kAudioDeviceTransportTypeContinuityCaptureWireless: "ContinuityCapture-Wireless",
]

func getDefaultOutputDeviceSampleRate() -> Double? {
    guard let deviceID = resolveDefaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
        return nil
    }
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr else { return nil }
    return rate
}
