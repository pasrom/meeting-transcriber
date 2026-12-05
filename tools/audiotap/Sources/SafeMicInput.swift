import CoreAudio
import Foundation

/// Selects physical inputs without consulting the system default route.
enum SafeMicInput {
    enum SelectionError: Error {
        case propertyUnavailable
        case noSafeInput
    }

    struct Device {
        let id: AudioDeviceID
        let uid: String
        let transport: UInt32
        let isAlive: Bool
        let hasInput: Bool
    }

    static func resolve(preferredUID: String?) throws -> AudioDeviceID {
        let devices = try deviceIDs().compactMap { try? readDevice($0) }
        guard let selected = select(devices, preferredUID: preferredUID) else {
            throw SelectionError.noSafeInput
        }
        // Recheck after enumeration, since devices can disappear or change.
        try validate(selected.id, preferredUID: preferredUID)
        return selected.id
    }

    static func resolveExact(uid: String) throws -> AudioDeviceID {
        let devices = try deviceIDs().compactMap { try? readDevice($0) }
        guard let device = selectExact(devices, uid: uid) else {
            throw SelectionError.noSafeInput
        }
        try validateExact(device.id, uid: uid)
        return device.id
    }

    static func selectExact(_ devices: [Device], uid: String) -> Device? {
        devices.first { $0.uid == uid && isAllowed($0, preferredUID: uid) }
    }

    static func catalog() -> [RankedMicDevice] {
        guard let ids = try? deviceIDs() else { return [] }
        return ids.compactMap { id in
            guard let device = try? readDevice(id), isAllowed(device, preferredUID: device.uid),
                  let name = readCFStringAudioProperty(id, kAudioObjectPropertyName) else { return nil }
            return RankedMicDevice(uid: device.uid, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func validate(_ deviceID: AudioDeviceID, preferredUID: String?) throws {
        guard deviceID != kAudioObjectUnknown,
              try isAllowed(readDevice(deviceID), preferredUID: preferredUID) else {
            throw SelectionError.noSafeInput
        }
    }

    static func validateExact(_ deviceID: AudioDeviceID, uid: String) throws {
        let device = try readDevice(deviceID)
        guard device.uid == uid, isAllowed(device, preferredUID: uid) else {
            throw SelectionError.noSafeInput
        }
    }

    /// Pure policy shared by resolution and validation.
    static func isAllowed(_ device: Device, preferredUID: String?) -> Bool {
        guard device.id != kAudioObjectUnknown, !device.uid.isEmpty,
              device.isAlive, device.hasInput else { return false }
        switch device.transport {
        case kAudioDeviceTransportTypeBuiltIn:
            return true

        case kAudioDeviceTransportTypeUSB:
            return preferredUID == device.uid

        default:
            return false
        }
    }

    static func select(_ devices: [Device], preferredUID: String?) -> Device? {
        var preferred: Device?
        var builtIn: Device?
        for device in devices where isAllowed(device, preferredUID: preferredUID) {
            if device.uid == preferredUID, preferred.map({ deviceOrder(device, $0) }) ?? true {
                preferred = device
            }
            if device.transport == kAudioDeviceTransportTypeBuiltIn, builtIn.map({ deviceOrder(device, $0) }) ?? true {
                builtIn = device
            }
        }
        return preferred ?? builtIn
    }

    private static func deviceOrder(_ lhs: Device, _ rhs: Device) -> Bool {
        lhs.uid == rhs.uid ? lhs.id < rhs.id : lhs.uid < rhs.uid
    }

    private static func deviceIDs() throws -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size.isMultiple(of: UInt32(MemoryLayout<AudioDeviceID>.size)) else {
            throw SelectionError.propertyUnavailable
        }
        guard size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        let status = ids.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(system, &address, 0, nil, &size, baseAddress)
        }
        guard status == noErr,
              size.isMultiple(of: UInt32(MemoryLayout<AudioDeviceID>.size)),
              Int(size) <= ids.count * MemoryLayout<AudioDeviceID>.size else {
            throw SelectionError.propertyUnavailable
        }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }

    private static func readDevice(_ id: AudioDeviceID) throws -> Device {
        guard let uid = readCFStringAudioProperty(id, kAudioDevicePropertyDeviceUID), !uid.isEmpty else {
            throw SelectionError.propertyUnavailable
        }
        let transport = try uint32Property(id, selector: kAudioDevicePropertyTransportType)
        let alive = try uint32Property(id, selector: kAudioDevicePropertyDeviceIsAlive)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain,
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size.isMultiple(of: UInt32(MemoryLayout<AudioStreamID>.size)) else {
            throw SelectionError.propertyUnavailable
        }
        return Device(id: id, uid: uid, transport: transport, isAlive: alive != 0, hasInput: size > 0)
    }

    private static func uint32Property(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              size == UInt32(MemoryLayout<UInt32>.size) else {
            throw SelectionError.propertyUnavailable
        }
        return value
    }
}
