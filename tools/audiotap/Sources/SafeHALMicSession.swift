import AudioToolbox
@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os.log

private let halMicLogger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "SafeHALMicSession")

private enum SafeHALMicError: LocalizedError {
    case audioStatus(String, OSStatus)
    case componentUnavailable
    case invalidState(String)
    case deviceMismatch(expected: AudioDeviceID, actual: AudioDeviceID)
    case bufferAllocation

    var errorDescription: String? {
        switch self {
        case let .audioStatus(operation, status):
            "Microphone \(operation) failed (OSStatus \(status))"

        case .componentUnavailable:
            "Microphone HAL audio unit is unavailable"

        case let .invalidState(reason):
            "Microphone HAL session: \(reason)"

        case let .deviceMismatch(expected, actual):
            "Microphone HAL device binding changed (expected \(expected), got \(actual))"

        case .bufferAllocation:
            "Could not allocate microphone capture buffer"
        }
    }
}

private func checkHALStatus(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw SafeHALMicError.audioStatus(operation, status) }
}

/// Owned separately from the session because the HAL holds an unretained C
/// callback pointer. Its explicit retain ends only after the unit is disposed.
private final class SafeHALMicCallback {
    let unit: AudioUnit
    let format: AVAudioFormat
    let block: AVAudioNodeTapBlock
    var buffer: AVAudioPCMBuffer
    private var lastError: OSStatus = noErr

    init(unit: AudioUnit, format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock, buffer: AVAudioPCMBuffer) {
        self.unit = unit
        self.format = format
        self.block = block
        self.buffer = buffer
    }

    func render(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        frames: UInt32,
    ) -> OSStatus {
        guard frames <= buffer.frameCapacity else {
            return report(kAudioUnitErr_TooManyFramesToProcess)
        }
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, timestamp, 1, frames, buffer.mutableAudioBufferList)
        guard status == noErr else { return report(status) }
        lastError = noErr
        let hostTime = timestamp.pointee.mFlags.contains(.hostTimeValid)
            ? timestamp.pointee.mHostTime : mach_absolute_time()
        block(buffer, AVAudioTime(hostTime: hostTime))
        return noErr
    }

    private func report(_ status: OSStatus) -> OSStatus {
        if status != lastError {
            halMicLogger.error("Microphone HAL render failed (OSStatus \(status, privacy: .public))")
            lastError = status
        }
        return status
    }
}

/// Input-only AUHAL bound explicitly to a safe physical device before any
/// stream format is queried. Constructing a session does not touch hardware.
final class SafeHALMicSession: MicEngineSessionProviding {
    private let exactUID: Bool

    init(exactUID: Bool = false) {
        self.exactUID = exactUID
    }

    let followsSystemDefaultInput = true
    var notificationObject: AnyObject {
        self
    }

    private(set) var boundInputDevice: MicInputDevice?

    private var unit: AudioUnit?
    private var deviceID: AudioDeviceID?
    private var preferredUID: String?
    private var clientFormat: AVAudioFormat?
    private var callbackPointer: UnsafeMutableRawPointer?
    private var initialized = false
    private var started = false

    func hardwareFormat(deviceUID: String?) throws -> AVAudioFormat {
        guard unit == nil else { throw SafeHALMicError.invalidState("hardware format already requested") }
        let selected: AudioDeviceID
        if exactUID {
            guard let deviceUID else { throw SafeMicInput.SelectionError.noSafeInput }
            selected = try SafeMicInput.resolveExact(uid: deviceUID)
        } else {
            selected = try SafeMicInput.resolve(preferredUID: deviceUID)
        }
        let instance = try makeBoundUnit(device: selected, uid: deviceUID)

        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkHALStatus(AudioUnitGetProperty(
            instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
            &hardware, &size,
        ), "read hardware format")
        guard hardware.mSampleRate.isFinite, hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else {
            throw MicCaptureError.invalidHardwareFormat(
                sampleRate: hardware.mSampleRate, channelCount: hardware.mChannelsPerFrame,
            )
        }
        var client = AudioStreamBasicDescription(
            mSampleRate: hardware.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float32>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float32>.size),
            mChannelsPerFrame: hardware.mChannelsPerFrame,
            mBitsPerChannel: 32,
            mReserved: 0,
        )
        guard let format = AVAudioFormat(streamDescription: &client) else {
            throw SafeHALMicError.invalidState("could not construct client format")
        }
        self.deviceID = selected
        preferredUID = deviceUID
        clientFormat = format
        boundInputDevice = MicInputDevice(
            uid: readCFStringAudioProperty(selected, kAudioDevicePropertyDeviceUID),
            name: readCFStringAudioProperty(selected, kAudioObjectPropertyName),
        )
        return format
    }

    private func makeBoundUnit(device: AudioDeviceID, uid: String?) throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0,
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw SafeHALMicError.componentUnavailable
        }
        var instance: AudioComponentInstance?
        try checkHALStatus(AudioComponentInstanceNew(component, &instance), "create audio unit")
        guard let instance else { throw SafeHALMicError.componentUnavailable }
        unit = instance

        var enabled: UInt32 = 1
        try checkHALStatus(AudioUnitSetProperty(
            instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
            &enabled, UInt32(MemoryLayout<UInt32>.size),
        ), "enable input")
        enabled = 0
        try checkHALStatus(AudioUnitSetProperty(
            instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
            &enabled, UInt32(MemoryLayout<UInt32>.size),
        ), "disable output")
        var binding = device
        try checkHALStatus(AudioUnitSetProperty(
            instance, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &binding, UInt32(MemoryLayout<AudioDeviceID>.size),
        ), "bind device")
        try confirmBinding(instance, expected: device)
        try validateBinding(device, uid: uid)
        return instance
    }

    func installTap(format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) throws {
        guard let unit, let clientFormat, callbackPointer == nil, format == clientFormat else {
            throw SafeHALMicError.invalidState("invalid or duplicate tap format")
        }
        var description = clientFormat.streamDescription.pointee
        try checkHALStatus(AudioUnitSetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
            &description, UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
        ), "set client format")
        let maxFrames = try maximumFrames(unit)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: clientFormat, frameCapacity: maxFrames) else {
            throw SafeHALMicError.bufferAllocation
        }
        let context = SafeHALMicCallback(unit: unit, format: clientFormat, block: block, buffer: buffer)
        let pointer = Unmanaged.passRetained(context).toOpaque()
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timestamp, _, frames, _ in
                Unmanaged<SafeHALMicCallback>.fromOpaque(refCon).takeUnretainedValue()
                    .render(flags: flags, timestamp: timestamp, frames: frames)
            },
            inputProcRefCon: pointer,
        )
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size),
        )
        guard status == noErr else {
            Unmanaged<SafeHALMicCallback>.fromOpaque(pointer).release()
            throw SafeHALMicError.audioStatus("install input callback", status)
        }
        callbackPointer = pointer
    }

    func start() throws {
        guard let unit, let deviceID, let callbackPointer, !initialized else {
            throw SafeHALMicError.invalidState("start without a configured tap")
        }
        try checkHALStatus(AudioUnitInitialize(unit), "initialize audio unit")
        initialized = true
        try confirmBinding(unit, expected: deviceID)
        try validateBinding(deviceID, uid: preferredUID)
        // Initialization may raise the maximum. Resize before starting, when
        // the HAL cannot yet be using the callback's buffer.
        let context = Unmanaged<SafeHALMicCallback>.fromOpaque(callbackPointer).takeUnretainedValue()
        let maxFrames = try maximumFrames(unit)
        if maxFrames > context.buffer.frameCapacity {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: context.format, frameCapacity: maxFrames) else {
                throw SafeHALMicError.bufferAllocation
            }
            context.buffer = buffer
        }
        try checkHALStatus(AudioOutputUnitStart(unit), "start audio unit")
        started = true
    }

    func teardown() {
        guard let unit else { return }
        if started {
            logTeardownStatus(AudioOutputUnitStop(unit), operation: "stop")
            started = false
        }
        if initialized {
            logTeardownStatus(AudioUnitUninitialize(unit), operation: "uninitialize")
            initialized = false
        }
        let status = AudioComponentInstanceDispose(unit)
        logTeardownStatus(status, operation: "dispose")
        // On a failed dispose the HAL may still own the callback pointer. Keep
        // its retain in that case rather than risk an audio-thread use-after-free.
        if status == noErr, let callbackPointer {
            Unmanaged<SafeHALMicCallback>.fromOpaque(callbackPointer).release()
        }
        callbackPointer = nil
        self.unit = nil
        deviceID = nil
        preferredUID = nil
        clientFormat = nil
        boundInputDevice = nil
    }

    deinit {
        teardown()
    }

    private func validateBinding(_ device: AudioDeviceID, uid: String?) throws {
        if exactUID {
            guard let uid else { throw SafeMicInput.SelectionError.noSafeInput }
            try SafeMicInput.validateExact(device, uid: uid)
        } else {
            try SafeMicInput.validate(device, preferredUID: uid)
        }
    }

    private func confirmBinding(_ unit: AudioUnit, expected: AudioDeviceID) throws {
        var actual = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try checkHALStatus(AudioUnitGetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &actual, &size,
        ), "read device binding")
        guard actual == expected else { throw SafeHALMicError.deviceMismatch(expected: expected, actual: actual) }
    }

    private func maximumFrames(_ unit: AudioUnit) throws -> UInt32 {
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        try checkHALStatus(AudioUnitGetProperty(
            unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
            &frames, &size,
        ), "read maximum frames")
        guard frames > 0 else { throw SafeHALMicError.invalidState("maximum frames is zero") }
        return frames
    }

    private func logTeardownStatus(_ status: OSStatus, operation: String) {
        if status != noErr {
            halMicLogger.error("Microphone HAL \(operation, privacy: .public) failed (OSStatus \(status, privacy: .public))")
        }
    }
}
