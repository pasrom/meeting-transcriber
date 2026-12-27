import Core
import Darwin
import Foundation
import os.log
import Security

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ProcessSigner")

/// Who signed the program a running process was started from.
enum ProcessSigner: Equatable {
    case team(String)
    /// Not signed through Apple: by nobody, or by the machine that built it.
    case nobody
    /// macOS did not say, with its status. That is no answer about the process.
    case unreadable(OSStatus)

    static func of(_ pid: pid_t) -> Self {
        var code: SecCode?
        var appleIssued: SecRequirement?
        var program: SecStaticCode?
        var info: CFDictionary?
        var status = SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code)
        guard status == errSecSuccess, let code else { return .unreadable(status) }
        status = SecRequirementCreateWithString("anchor apple generic" as CFString, [], &appleIssued)
        guard status == errSecSuccess else { return .unreadable(status) }
        // Before the team is read: a signature nobody vouches for can name any.
        status = SecCodeCheckValidity(code, [], appleIssued)
        if [errSecCSUnsigned, errSecCSReqFailed].contains(status) { return .nobody }
        guard status == errSecSuccess else { return .unreadable(status) }
        status = SecCodeCopyStaticCode(code, [], &program)
        guard status == errSecSuccess, let program else { return .unreadable(status) }
        status = SecCodeCopySigningInformation(program, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        guard status == errSecSuccess else { return .unreadable(status) }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String].flatMap { $0 as? String }.map(Self.team) ?? .nobody
    }
}

/// What is asked of macOS about a process. Replaced in tests.
struct ProcessReader {
    var signer: (pid_t) -> ProcessSigner
    /// Tells a process from a later one with the same ID; nil when there is
    /// no such process.
    var startTime: (pid_t) -> TimeInterval?

    static var system: Self {
        Self(signer: ProcessSigner.of) { pid in
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
            let time = info.kp_proc.p_starttime
            return TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000
        }
    }

    /// None in the App Store build: whether its sandbox lets it read Zoom and
    /// Webex has not been measured, and a refusal would have every call of
    /// theirs asked about.
    static var standard: Self? {
        #if APPSTORE
            nil
        #else
            system
        #endif
    }
}

/// Which processes are the app their name says, by the team that signed them.
///
/// "Known" is kept until the process ends, also when the app is replaced on
/// disk by an update meanwhile, after which macOS cannot check it any more.
/// Anything else holds for one call only.
struct KnownProcesses {
    enum Standing: Int {
        /// Not readable yet; tried once more before anyone is asked.
        case unread
        case unknown
        case known
    }

    private struct Process: Hashable {
        let pid: pid_t
        let name: String
    }

    private struct Entry {
        var standing: Standing
        let startTime: TimeInterval?
        let pattern: PowerAssertionDetector.AssertionPattern
        var retryAt: Date
    }

    static let retryDelay: TimeInterval = 5

    var reader = ProcessReader.standard
    private var entries: [Process: Entry] = [:]
    /// Unknown processes with a call the watch loop asked about, seen since the
    /// last round of detection. A short gap in such a call must not have the
    /// process checked again: known by then, it would be recorded after a no.
    private var followed: Set<pid_t> = []

    mutating func follow(_ meeting: DetectedMeeting) {
        if meeting.pattern.isFromUnknownProcess { followed.insert(meeting.windowPID) }
    }

    /// Drop the processes that ended, and what is not known with its call.
    mutating func forgetEnded(in assertions: [Int32: [[String: Any]]], startsRound: Bool = false) {
        guard let reader else { return }
        entries = entries.filter { process, entry in
            guard entry.startTime == reader.startTime(process.pid) else { return false }
            return entry.standing == .known || followed.contains(process.pid)
                || assertions[process.pid, default: []].contains { entry.pattern.isHeld(by: process.name, $0) }
        }
        if startsRound { followed = [] }
    }

    mutating func standing(
        of pid: pid_t, name: String, for pattern: PowerAssertionDetector.AssertionPattern, now: Date,
    ) -> Standing {
        guard let reader, !pattern.signingTeams.isEmpty else { return .known }
        let process = Process(pid: pid, name: name)
        let last = entries[process]
        if let last, last.standing != .unread || now < last.retryAt { return last.standing }

        let signer = reader.signer(pid)
        let standing: Standing = switch signer {
        case let .team(team): pattern.signingTeams.contains(team) ? .known : .unknown
        case .nobody: .unknown
        case .unreadable: last == nil ? .unread : .unknown
        }
        entries[process] = Entry(
            standing: standing, startTime: reader.startTime(pid), pattern: pattern,
            retryAt: now.addingTimeInterval(Self.retryDelay),
        )
        logger.info("""
        Process \(pid, privacy: .public) (\(name, privacy: .public)), signed by \(String(describing: signer), privacy: .public): \
        \(String(describing: standing), privacy: .public) as \(pattern.appName, privacy: .public)
        """)
        return standing
    }
}

private extension PowerAssertionDetector.AssertionPattern {
    func isHeld(by processName: String, _ assertion: [String: Any]) -> Bool {
        guard assertion["Process Name"] as? String == processName, let name = assertion["AssertName"] as? String else { return false }
        return PowerAssertionDetector.matches(
            pattern: self, processName: processName, assertName: name, assertType: assertion["AssertType"] as? String ?? "",
        )
    }
}

package extension PowerAssertionDetector {
    /// Whether calls of an app set to record automatically can be asked about,
    /// see `KnownProcesses`.
    static var checksWhoSigned: Bool {
        ProcessReader.standard != nil
    }
}
