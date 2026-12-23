import CoreAudio
import Foundation

/// One entry of Core Audio's process object list: a process that has connected
/// to Core Audio, whether or not it is running audio.
struct AudioProcessObject: Equatable, Sendable {
    let objectID: AudioObjectID
    let pid: pid_t
    /// Nil for a process without a bundle, which answers with an empty string.
    let bundleID: String?

    static let listAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )

    /// The live list, a few dozen entries. Synchronous HAL round trips, so it
    /// belongs where a call that never returns is bounded or costs only a
    /// thread of its own: a capture attempt, or a queue nothing waits on.
    static func all() -> [Self] {
        objectIDs().compactMap(read)
    }

    /// Nil when the process has gone meanwhile.
    static func read(_ objectID: AudioObjectID) -> Self? {
        guard let pid = pid(of: objectID) else { return nil }
        let bundleID = getProcessBundleID(objectID).flatMap { $0.isEmpty ? nil : $0 }
        return Self(objectID: objectID, pid: pid, bundleID: bundleID)
    }

    static func objectIDs() -> [AudioObjectID] {
        var address = listAddress
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size,
        ) == noErr, size > 0 else { return [] }

        var objects = [AudioObjectID](
            repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size,
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objects,
        ) == noErr else { return [] }
        // The list can have shrunk between the two calls.
        return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func pid(of objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var pid: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &pid) == noErr, pid > 0 else { return nil }
        return pid
    }
}
