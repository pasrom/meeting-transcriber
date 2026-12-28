import CMicInput
import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// The HAL calls that build one attempt, injectable so that a test can fail any
/// of them without opening a tap or a device. `AppTapSessionHAL` gives back what
/// they built.
@available(macOS 14.2, *)
struct AppTapBuildHAL: Sendable {
    /// A process's Core Audio object, nil for a process without one.
    var translate: @Sendable (pid_t) -> AudioObjectID?
    var createTap: @Sendable (CATapDescription, UnsafeMutablePointer<AudioObjectID>) -> OSStatus
    var createAggregate: @Sendable (CFDictionary, UnsafeMutablePointer<AudioObjectID>) -> OSStatus
    /// Register `MicInputGateIOProc` with the given gate as its client data.
    var createIOProc: @Sendable (
        UnsafeMutablePointer<AudioDeviceIOProcID?>, AudioObjectID, MicInputGateReference,
    ) -> OSStatus
    var startDevice: @Sendable (AudioObjectID, AudioDeviceIOProcID) -> OSStatus
    /// What the rate is resolved from before the device runs, and what the
    /// running one measures, 0 for no answer.
    var rateQueries: @Sendable (AudioObjectID) -> DeviceRateQueries
    var measuredRate: @Sendable (AudioObjectID) -> Int
    /// Reads and logs the aggregate's streams, given the output's UID.
    var logLayout: @Sendable (AudioObjectID, String) -> Void
    var release: AppTapSessionHAL

    static let real = Self(
        translate: { AppAudioCapture.translatePID($0) },
        createTap: { AudioHardwareCreateProcessTap($0, $1) },
        createAggregate: { AudioHardwareCreateAggregateDevice($0, $1) },
        createIOProc: { AudioDeviceCreateIOProcID($1, MicInputGateIOProc, UnsafeMutableRawPointer($2.gate), $0) },
        startDevice: { AudioDeviceStart($0, $1) },
        rateQueries: { .real(deviceID: $0) },
        measuredRate: { AppAudioCapture.queryActualSampleRate(deviceID: $0) },
        logLayout: { AppAudioCapture.logTapLayout(aggregateID: $0, anchorUID: $1) },
        release: .real,
    )
}

/// Whether an attempt whose build failed with a call audio process in the tap
/// may build once more without it.
enum CallAudioFallback {
    /// No: the retry that follows asks for the process again.
    case never
    /// Yes, if the second build starts by then, on the capture's clock.
    case until(TimeInterval)

    /// Nothing retries a first start, and it has no deadline. One that waited
    /// for a Bluetooth output has both, and takes `callAudioFallbackForRestart`.
    static let firstStart = Self.until(.infinity)
}

@available(macOS 14.2, *)
extension AppAudioCapture {
    /// For the restart attempt about to be launched. Main queue.
    ///
    /// Once a tap of this recording held the process, macOS allows it, and a
    /// failure is most likely a device that has not settled. Falling back then
    /// would cost the call's far end until the next device change, so the retries
    /// ask for the process again and only the last one gives it up rather than
    /// the app's track.
    ///
    /// Missing the attempt's deadline ends the track for good, while a thrown
    /// error is retried. So the second build may start in the first half of the
    /// deadline only, which leaves it at least the time the first one took. The
    /// last attempt has nothing to lose by trying: its error ends the track too.
    func callAudioFallbackForRestart() -> CallAudioFallback {
        if deviceChangeCoordinator.isLastAttempt { return .until(watchdogNow + RestartArbiter.attemptTimeout) }
        return hasTappedCallAudio ? .never : .until(watchdogNow + RestartArbiter.attemptTimeout / 2)
    }

    /// Build an attempt on `processes`. If any stage of it fails with a call
    /// audio process among them (issue #1148) and `fallback` allows it, it is
    /// made once more, from the tap on, with the app's own alone: whether macOS
    /// lets a sandboxed app record a system daemon is not measured, and at the
    /// first start the throw would end the whole recording, the microphone's
    /// track included. What the failed one built is gone by then:
    /// `buildSession` destroys it before it throws.
    func buildSessionOrFallBack(
        on processes: [TappedProcess], outputUID: String, fallback: CallAudioFallback,
    ) throws -> AppTapSession {
        do {
            return try buildSession(on: processes, leavingOut: [], outputUID: outputUID)
        } catch {
            let own = processes.filter { pids.contains($0.pid) }
            guard !own.isEmpty, own.count < processes.count,
                  case let .until(latest) = fallback, watchdogNow <= latest else { throw error }
            logger.error(
                "App audio tap: failed with the call audio process in it (\(error.logText, privacy: .public)); trying the app's own \(own.count, privacy: .public) PID(s), so calls it carries will be missing",
            )
            return try buildSession(on: own, leavingOut: processes.filter { !own.contains($0) }, outputUID: outputUID)
        }
    }

    /// The error of a HAL call that failed while an attempt was built.
    static func buildError(_ what: String, _ status: OSStatus) -> NSError {
        NSError(
            domain: errorDomain, code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: "Failed to \(what) (status: \(status))"],
        )
    }

    func createProcessTap(on processes: [TappedProcess]) throws -> (id: AudioObjectID, uuid: String) {
        // For Electron apps this covers the helper tree so the renderer holding
        // the audio handle is included; for native apps it is a single PID.
        let description = CATapDescription(stereoMixdownOfProcesses: processes.map(\.audioObjectID))
        description.uuid = UUID()
        description.name = "MeetingTranscriber-tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = buildHAL.createTap(description, &tapID)
        guard status == noErr else {
            let hint = Self.describeTapError(status)
            logger.error(
                "Failed to create process tap (pids=\(processes.map(\.pid), privacy: .public)): \(hint, privacy: .public)",
            )
            throw NSError(
                domain: Self.errorDomain, code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: hint],
            )
        }
        logger.info("Created process tap: \(tapID)")
        return (tapID, description.uuid.uuidString)
    }
}
