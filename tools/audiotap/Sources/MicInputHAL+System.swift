import CMicInput
import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicInputSession")

extension MicInputHAL {
    /// The real device calls.
    static let system = Self(
        deviceForUID: { deviceIDForUID($0) },
        defaultInputDevice: {
            guard case let .value(device) = defaultDeviceReading(selector: kAudioHardwarePropertyDefaultInputDevice),
                  device != kAudioObjectUnknown else { return nil }
            return device
        },
        configuration: { inputConfiguration(of: $0) },
        inputLayoutTag: { inputLayoutTag(of: $0) },
        outputStreamCount: { UInt32(streams(of: $0, scope: kAudioObjectPropertyScopeOutput)?.count ?? 0) },
        isAlive: { read($0, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) == 1 },
        isRunning: { read($0, kAudioDevicePropertyDeviceIsRunning, initial: UInt32(0)) == 1 },
        describe: { device in
            MicInputDevice(
                uid: readCFStringAudioProperty(device, kAudioDevicePropertyDeviceUID),
                name: readCFStringAudioProperty(device, kAudioObjectPropertyName),
                transportType: readDeviceTransportType(device),
                inputVolume: readInputVolumeScalar(device),
            )
        },
        pause: { Thread.sleep(forTimeInterval: 0.1) },
        createIOProc: { device, reference in
            var procID: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcID(
                device, MicInputGateIOProc, UnsafeMutableRawPointer(reference.gate), &procID,
            )
            return (status, procID)
        },
        disableOutputStreams: { MicInputDisableOutputStreams($0, $1, $2) },
        start: { AudioDeviceStart($0, $1) },
        stop: { AudioDeviceStop($0, $1) },
        destroyIOProc: { AudioDeviceDestroyIOProcID($0, $1) },
        observe: { observe($0, $1) },
    )

    private static func address(
        _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<Value: BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, initial: Value,
    ) -> Value? {
        var address = address(selector)
        var value = initial
        var size = UInt32(MemoryLayout<Value>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// Nil when the device did not answer, empty when it has none.
    private static func streams(
        of device: AudioDeviceID, scope: AudioObjectPropertyScope,
    ) -> [AudioStreamID]? { // swiftlint:disable:this discouraged_optional_collection
        var address = address(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var ids = [AudioStreamID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioStreamID>.size))
    }

    private static func inputConfiguration(of device: AudioDeviceID) -> MicEngineConfiguration? {
        guard let rate = read(device, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)),
              let streams = streams(of: device, scope: kAudioObjectPropertyScopeInput) else { return nil }
        var formats: [AudioStreamBasicDescription] = []
        for stream in streams {
            guard let format = read(stream, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription())
            else { return nil }
            formats.append(format)
        }
        return MicInputFormat.configuration(deviceID: device, sampleRate: rate, streams: formats)
    }

    private static func inputLayoutTag(of device: AudioDeviceID) -> AudioChannelLayoutTag? {
        var address = address(kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioChannelLayoutTag>.size) else { return nil }
        let layout = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment,
        )
        defer { layout.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, layout) == noErr else { return nil }
        // The tag is the layout's first field.
        return layout.load(as: AudioChannelLayoutTag.self)
    }

    private static func observe(
        _ device: AudioDeviceID, _ report: @escaping @Sendable (MicInputDeviceEvent) -> Void,
    ) -> @Sendable () -> Void {
        let id = MicInputListeners.shared.add { selector in
            report(selector == kAudioDevicePropertyIOStoppedAbnormally ? .stoppedAbnormally : .configuration)
        }
        var watched = [
            (device, address(kAudioDevicePropertyNominalSampleRate)),
            (device, address(kAudioDevicePropertyDeviceIsAlive)),
            (device, address(kAudioDevicePropertyIOStoppedAbnormally)),
            (device, address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)),
            (device, address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)),
        ]
        for stream in streams(of: device, scope: kAudioObjectPropertyScopeInput) ?? [] {
            watched.append((stream, address(kAudioStreamPropertyVirtualFormat)))
        }
        let registered = watched.filter { object, address in
            var address = address
            return AudioObjectAddPropertyListener(
                object, &address, MicInputListeners.listenerProc, UnsafeMutableRawPointer(bitPattern: id),
            ) == noErr
        }
        if registered.count < watched.count {
            logger.warning(
                "Mic: \(watched.count - registered.count, privacy: .public) of \(watched.count, privacy: .public) device listeners could not be registered; such a change goes unnoticed",
            )
        }
        return {
            MicInputListeners.shared.remove(id)
            for (object, address) in registered {
                var address = address
                AudioObjectRemovePropertyListener(
                    object, &address, MicInputListeners.listenerProc, UnsafeMutableRawPointer(bitPattern: id),
                )
            }
        }
    }
}
