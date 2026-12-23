import CoreAudio
import Foundation

/// Decides whether a capture that has delivered nothing is missing a call that
/// another process carries (issue #1148), early enough to act on during the
/// call.
///
/// Only on positive evidence, because "nothing has arrived" alone is normal: an
/// app that is ringing, in a lobby or not playing yet delivers nothing either.
/// All of this has to hold at two readings in a row:
///
/// - no buffer has arrived in this recording (the caller's part)
/// - every tapped process was read, and none runs output. One that does is a
///   tap that fails, which is the watchdog's and `ChannelFault.noBuffers`'
/// - none of them runs input either. An app that holds the microphone is in a
///   call or a lobby of its own, where the far end has not spoken yet
/// - the same process outside the tap runs input and output at once, as a
///   call does: measured for the daemon that carries phone calls (macOS 27.3),
///   from the call's first sound to its end but for one reading at a device change.
///   Microphone or playback alone is dictation, or music
///
/// Two in a row means on the same tap: a rebuild can put minutes between two
/// readings. A call confirmed once needs one reading to be there still, and
/// two in a row without it to be over: a single one is a pause, or a read that
/// failed.
///
/// A read that failed counts against reporting. So do the cases it cannot
/// tell: ringing is quiet as long as the ringing process only plays, and
/// whether a call app opens the microphone while it still rings is not
/// measured. Reported by mistake is a recording of an idle app beside a process
/// that runs both for another reason: a call that is not the one being
/// recorded, a virtual machine, an audio tool that routes the microphone,
/// another recorder.
struct MissedCallPolicy: Sendable {
    enum Verdict: Equatable {
        case quiet
        /// Seen once; the next reading decides.
        case suspected([RunningCall])
        /// Seen twice in a row. Once per recording.
        case missed([RunningCall])
    }

    private var lastTap: AudioObjectID?
    private var suspects: [RunningCall] = []
    private var confirmed: [RunningCall] = []
    /// The confirmed calls that ran at one of the last two readings. Empty again
    /// when they ended, or when the recorded app joined a call of its own after
    /// all.
    private(set) var missing: [RunningCall] = []
    /// Those of `missing` the last reading did not find.
    private var fading: [RunningCall] = []

    var hasReported: Bool {
        !confirmed.isEmpty
    }

    /// Whether the last reading leaves something to settle: a call seen once, or
    /// one that was reported and may be over.
    var isOpen: Bool {
        hasReported || !suspects.isEmpty
    }

    /// `tap` tells the taps of a recording apart, by their aggregate device.
    /// The two readings are asked in this order and only as far as needed,
    /// since the second one walks Core Audio's whole process list.
    mutating func note(
        tap: AudioObjectID,
        tapped: [ProcessOutputState],
        tappedInput: () -> [ProcessOutputState.Reading<Bool>],
        untappedCalls: () -> [RunningCall],
    ) -> Verdict {
        let previous = tap == lastTap ? suspects : []
        lastTap = tap
        suspects = []
        let held = missing.filter { !fading.contains($0) }
        missing = held
        fading = held
        guard !tapped.isEmpty, tapped.allSatisfy({ $0.isRunningOutput == .value(false) }),
              tappedInput().allSatisfy({ $0 == .value(false) })
        else { return .quiet }
        suspects = untappedCalls()
        guard !suspects.isEmpty else { return .quiet }
        let found = suspects.filter { confirmed.contains($0) || previous.contains($0) }
        fading = held.filter { !found.contains($0) }
        missing = found + fading
        let isFirstReport = !hasReported
        confirmed += found.filter { !confirmed.contains($0) }
        guard isFirstReport else { return .quiet }
        return found.isEmpty ? .suspected(suspects) : .missed(found)
    }
}

/// A process that runs input and output at once, and the app it belongs to.
struct RunningCall: Equatable, Sendable {
    let process: AudioProcessObject
    /// The name of the app's bundle, nil for a process of no app, a system
    /// daemon, or one whose app cannot be told.
    let appName: String?
}

/// The readings `MissedCallPolicy` decides on, each lookup injected in tests.
/// Synchronous HAL round trips, so only ever on the diagnostics queue, like
/// `ProcessOutputProbe`.
struct CallActivityProbe: Sendable {
    var objectIDs: @Sendable () -> [AudioObjectID] = { AudioProcessObject.objectIDs() }
    var process: @Sendable (AudioObjectID) -> AudioProcessObject? = { AudioProcessObject.read($0) }
    var isRunningInput: @Sendable (AudioObjectID) -> ProcessOutputState.Reading<Bool> = { objectID in
        ProcessOutputProbe.readFlag(kAudioProcessPropertyIsRunningInput, of: objectID)
    }

    var isRunningOutput: @Sendable (AudioObjectID) -> ProcessOutputState.Reading<Bool> = { objectID in
        ProcessOutputProbe.readIsRunningOutput(objectID)
    }

    var executablePath: @Sendable (pid_t) -> String? = { ProcessTreeEnumerator.liveExecutablePath(for: $0) }
    /// 0 when unknown, and always in the App Store build (`ProcessResponsibility`).
    var responsiblePID: @Sendable (pid_t) -> pid_t = { ProcessResponsibility.responsiblePID(of: $0) }
    var ownPID = getpid()

    func input(of tapped: [TappedProcess]) -> [ProcessOutputState.Reading<Bool>] {
        tapped.map { isRunningInput($0.audioObjectID) }
    }

    /// The processes outside the tap that run input and output at once. Not
    /// this one, since a recording runs the microphone and the tap's
    /// aggregate, and not those of the recorded app itself: a helper it
    /// started after the tap was built, or one the tap leaves out, is no other
    /// app's call.
    func calls(outside tapped: [TappedProcess]) -> [RunningCall] {
        objectIDs()
            .filter { isRunningInput($0) == .value(true) && isRunningOutput($0) == .value(true) }
            .compactMap(process)
            .filter { $0.pid != ownPID && !belongs($0.pid, toAppOf: tapped.map(\.pid)) }
            .map { RunningCall(process: $0, appName: appName(of: $0.pid)) }
    }

    /// Whether `pid` runs from the same outermost app bundle as one of `pids`,
    /// or macOS holds one of them responsible for it, as Safari for WebKit's
    /// processes.
    private func belongs(_ pid: pid_t, toAppOf pids: [pid_t]) -> Bool {
        if pids.contains(pid) || pids.contains(responsiblePID(pid)) { return true }
        guard let app = outermostApp(of: pid) else { return false }
        return pids.contains { outermostApp(of: $0) == app }
    }

    private func appName(of pid: pid_t) -> String? {
        let owner = responsiblePID(pid)
        guard let app = outermostApp(of: pid) ?? (owner > 0 ? outermostApp(of: owner) : nil) else { return nil }
        return URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent
    }

    /// The path of the app bundle `pid` runs from, the outer one of nested ones.
    private func outermostApp(of pid: pid_t) -> String? {
        guard let path = executablePath(pid), let end = path.range(of: ".app/")?.upperBound else { return nil }
        return String(path[..<end])
    }
}
