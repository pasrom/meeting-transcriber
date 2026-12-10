import CoreAudio
import Foundation

/// A helper `ChromiumHelperFilter` left out of the tap, with the executable
/// name and Chromium role (`ChromiumHelperFilter.roleLabel`, nil without a
/// `--type=`) it had when the filter selected the tap. The name is what lets
/// a later probe tell the helper from an unrelated process that was given
/// its pid after it exited.
public struct DroppedHelper: Equatable, Sendable {
    public let pid: pid_t
    public let name: String
    public let role: String?

    public init(pid: pid_t, name: String, role: String? = nil) {
        self.pid = pid
        self.name = name
        self.role = role
    }
}

/// What one helper `ChromiumHelperFilter` left out of the tap says about its
/// output (issue #1096).
///
/// A Feishu/Lark tap delivered no buffer while both tapped processes read
/// `isRunningOutput=false`, so the audio was rendered somewhere the tap did not
/// cover, and nothing said where: every probe read only the tapped processes.
/// This is the reading that names the left-out helper that renders.
///
/// Kept apart from `ProbeSnapshot.processes` on purpose. The opt-in watchdog
/// asks whether any process in that list runs output, and a left-out helper
/// rendering would make it rebuild a tap that cannot hear that helper however
/// often it is rebuilt, each rebuild exposed to the restart wedge of issue #588.
struct DroppedHelperState: Equatable, Sendable {
    let helper: DroppedHelper
    /// Nil when there is nothing to ask: the pid translates to no Core Audio
    /// process object (most Electron helpers have none, and neither does one
    /// that exited), or it now belongs to a process of another name.
    let isRunningOutput: ProcessOutputState.Reading<Bool>?

    /// The probe line's text after its fixed prefix, which carries the
    /// reason: the left-out helpers that read `isRunningOutput=true`, each with
    /// its role, or `none`, then how many were asked and how many could not
    /// be. One line per probe whatever the count, which is what keeps it
    /// inside the bound `AppAudioCapture+SilentTrackDiagnostics` sets for
    /// unconditional lines, and one string under `maxLogLineBytes`, since the
    /// unified log cuts a call's arguments after 1015 UTF-8 bytes in all: past
    /// that the list stops with `+N more`, and the counts at the end stay.
    static func line(for reason: String, _ states: [Self]) -> String {
        let head = "(\(reason)): isRunningOutput=true for "
        var counts = ["\(states.count) left out"]
        let withoutObject = states.count { $0.isRunningOutput == nil }
        if withoutObject > 0 {
            counts.append("\(withoutObject) without a process object")
        }
        let unreadable = states.count { state in
            if case .failed = state.isRunningOutput { true } else { false }
        }
        if unreadable > 0 {
            counts.append("\(unreadable) unreadable")
        }
        let tail = "; " + counts.joined(separator: ", ")
        let entries = states.filter { $0.isRunningOutput == .value(true) }
            .map { "\(pidLabel($0.helper.name, $0.helper.pid)) \($0.helper.role ?? "?")" }
        guard !entries.isEmpty else { return head + "none" + tail }
        // Each entry is taken only if the line still fits with it and with
        // the count of the entries after it, so stopping anywhere fits.
        let listed = logEntriesThatFit(
            entries, budget: maxLogLineBytes - head.utf8.count - tail.utf8.count,
        ) { leftOver in
            leftOver > 0 ? ", +\(leftOver) more".utf8.count : 0
        }
        let unlisted = entries.count - listed
        let more = unlisted > 0 ? (listed == 0 ? "+\(unlisted) more" : ", +\(unlisted) more") : ""
        return head + entries.prefix(listed).joined(separator: ", ") + more + tail
    }

    /// The reading, with the HAL and the name lookup injected so every branch
    /// is testable. Translated at every probe rather than once at start:
    /// whether a helper has a process object can change while the recording
    /// runs (presumably when it first uses Core Audio; not measured), and a
    /// translation kept from start would keep its answer.
    ///
    /// A helper whose pid now carries another executable name is read as
    /// having no process object, never named: its pid was given to an
    /// unrelated process after it exited. So is one whose name cannot be read
    /// now (the lookup's `?`), since that says nothing about who holds the
    /// pid. A pid reused by a process of the same name would still be read
    /// as the helper.
    ///
    /// The production reads are synchronous HAL round trips, so like
    /// `ProcessOutputProbe` this belongs on the diagnostics queue only.
    static func readAll(
        _ helpers: [DroppedHelper],
        name: (pid_t) -> String = { getExecutableName(pid: $0) },
        objectID: (pid_t) -> AudioObjectID? = liveObjectID,
        isRunningOutput: (AudioObjectID) -> ProcessOutputState.Reading<Bool> = ProcessOutputProbe.readIsRunningOutput,
    ) -> [Self] {
        helpers.map { helper in
            // `?` is what the lookup returns when it fails, so it matches
            // nothing, not even a helper whose name read `?` at selection.
            let current = name(helper.pid)
            guard current != "?", current == helper.name, let object = objectID(helper.pid) else {
                return Self(helper: helper, isRunningOutput: nil)
            }
            return Self(helper: helper, isRunningOutput: isRunningOutput(object))
        }
    }

    private static func liveObjectID(_ pid: pid_t) -> AudioObjectID? {
        guard #available(macOS 14.2, *) else { return nil }
        return AppAudioCapture.translatePID(pid)
    }
}
