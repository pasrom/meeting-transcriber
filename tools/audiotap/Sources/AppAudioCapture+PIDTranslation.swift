import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// Translates PIDs to CoreAudio process `AudioObjectID`s for `CATapDescription`.
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// Translate every stored PID and return (pid, audioObjectID) pairs.
    /// PIDs that fail translation (helper has no audio-object entry, process
    /// exited between enumeration and tap creation) are dropped — that's
    /// expected for Electron helper trees where only the audio-emitting
    /// renderer owns an audio object. Throws when no PID at all could be
    /// translated, since the resulting tap would have nothing to listen to.
    ///
    /// Adds the processes that carry the app's call audio (`callAudio`), and
    /// says in the log whether they were there: a phone recording without the
    /// far end is explained by that line alone (issue #1148).
    ///
    /// Returns pairs (not parallel arrays) so callers can log per-PID
    /// without re-zipping against `pids` — `compactMap` would otherwise
    /// silently mis-align the two sequences. `TappedProcess` is that pair
    /// named, and it is what the tap session stores (issue #672).
    func translatePIDs() throws -> [TappedProcess] {
        let own: [TappedProcess] = pids.compactMap { pid in
            guard let objectID = buildHAL.translate(pid) else { return nil }
            return TappedProcess(pid: pid, audioObjectID: objectID)
        }
        let translated = callAudio.lookup.adding(to: own)
        if !callAudio.lookup.bundleIDs.isEmpty {
            // The bundle IDs come from the app's own table, not from the user's machine.
            let added = translated.dropFirst(own.count).map(\.pid)
            let state = added.isEmpty ? "no process object now" : "tapped as [\(pidSummary(added))]"
            logger.info(
                "App audio tap: call audio process \(self.callAudio.lookup.bundleIDs.joined(separator: ", "), privacy: .public): \(state, privacy: .public)",
            )
        }
        guard !translated.isEmpty else {
            throw NSError(
                domain: Self.errorDomain, code: -1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Failed to translate any of \(pids.count) PIDs to audio objects",
                ],
            )
        }
        return translated
    }

    static func translatePID(_ pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var mutablePid = pid
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &mutablePid, &size, &objectID,
        )
        guard status == noErr, objectID != kAudioObjectUnknown else { return nil }
        return objectID
    }
}
