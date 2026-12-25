import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "ChromiumHelperFilter")

/// Keeps a Chromium-based app's audio service in the tap set and drops its
/// other helpers (issue #791), keeping renderers too when the caller asks.
///
/// A Chromium browser (Chrome, Brave, Edge, Comet) renders every output
/// stream in one utility process, `--utility-sub-type=
/// audio.mojom.AudioService`. Electron apps are not all alike: Discord's
/// renderer was measured running output (below), and other Electron apps are
/// not measured. The bundle-rooted enumeration also returns the helpers that
/// merely talked to CoreAudio, and on macOS 14.6.1 the reporter of #791
/// measured that a `stereoMixdownOfProcesses` tap over the audio
/// service *and* the video-capture service (`video_capture.mojom.
/// VideoCaptureService`) never runs its first IO cycle: tap, aggregate and
/// `AudioDeviceStart` all succeed, the aggregate stays not running, the app
/// track stays empty. The same tap over the audio service alone, or with the
/// browser root, delivers. Which HAL interaction stalls the aggregate is not
/// known, so the selection is an allow-list rather than a deny-list of the
/// one helper measured: every `--type=` child other than the audio service
/// goes, including ones not yet seen to stall. What that trades away: a child
/// that renders through a native add-on instead of the audio service (an
/// Electron app with node integration could) would be dropped too.
///
/// Discord is the reason for `includeRenderers`. Measured with Discord
/// 0.0.423 on macOS 27.2.1 during a voice call of about 16 minutes, polling
/// the Core Audio process objects each second: the renderer
/// (`com.hnc.Discord.helper.Renderer`) ran input and output for the whole
/// call, while the audio service ran output only in blips of about a second
/// (presumably interface sounds) and for about 12 s after leaving
/// (presumably the leave sound). So the renderer presumably carries the call
/// audio, and a tap over the audio service alone presumably misses it. Not
/// measured: the tap's own signal with or without the renderers, including
/// whether a set that holds them delivers its first buffer, given #791.
///
/// Rejected: selecting by `kAudioProcessPropertyIsRunningOutput`. It says
/// whether the process has an output stream running at the moment of the read
/// (`ProcessOutputState`; a stream rendering zeroes still counts), and a
/// Chromium audio service has one only while something plays. A tap built
/// before the far end's audio has started would read false on the audio
/// service itself and drop the one process that matters.
///
/// The filter only acts when it has found an audio service, so an app with no
/// such helper (a native app, a WebKit app, a Chromium with in-process audio)
/// keeps its set untouched, with or without `includeRenderers`. A process
/// whose arguments cannot be read has no `--type=` either and is kept as well.
public enum ChromiumHelperFilter {
    /// What a process's arguments say it is, as far as this filter cares.
    enum Role {
        /// No `--type=` argument: the browser or app itself, any non-Chromium
        /// process, or an argv the kernel would not give out.
        case notAChild
        /// `--type=utility --utility-sub-type=audio.mojom.AudioService`.
        case audioService
        /// `--type=renderer`, kept only with `includeRenderers`; why, see the type comment.
        case renderer
        /// Any other Chromium child: GPU, network, video capture.
        case otherChild
    }

    static func role(of arguments: [String]) -> Role {
        guard let type = value(of: "--type", in: arguments) else { return .notAChild }
        if type == "utility",
           value(of: "--utility-sub-type", in: arguments) == "audio.mojom.AudioService" {
            return .audioService
        }
        return type == "renderer" ? .renderer : .otherChild
    }

    /// The Chromium role as the log line names it: the `--type=` value and,
    /// for a utility process, its `--utility-sub-type=`, as
    /// `utility/network.mojom.NetworkService`. Nil without a `--type=`.
    ///
    /// No other argument is read, because the line is unconditional and an
    /// argv can carry paths, ids and ports. A value that is not a plain
    /// identifier (letters, digits, `.`, `_`, `-`, at most 64 characters) is
    /// rendered `?` rather than passed on, which every role Chromium writes is.
    static func roleLabel(of arguments: [String]) -> String? {
        guard let type = value(of: "--type", in: arguments) else { return nil }
        guard type == "utility", let subType = value(of: "--utility-sub-type", in: arguments) else {
            return loggable(type)
        }
        return loggable(type) + "/" + loggable(subType)
    }

    private static let roleCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))

    private static func loggable(_ value: String) -> String {
        let plain = !value.isEmpty && value.count <= 64 && value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && roleCharacters.contains(scalar)
        }
        return plain ? value : "?"
    }

    private static func value(of flag: String, in arguments: [String]) -> String? {
        let prefix = flag + "="
        guard let match = arguments.first(where: { $0.hasPrefix(prefix) }) else { return nil }
        return String(match.dropFirst(prefix.count))
    }

    /// What a selection keeps in the tap, the helpers it leaves out, which the
    /// capture's silent-track probes read without tapping them (issue #1096),
    /// the renderers it keeps, which the tap log line names, and the bundle IDs
    /// of processes outside the app that carry its call audio (issue #1148),
    /// which this filter does not decide and the capture looks up by itself.
    public struct Selection: Equatable, Sendable {
        public let kept: [pid_t]
        public let dropped: [DroppedHelper]
        public let keptRenderers: [pid_t]
        public var callAudioBundleIDs: [String]

        public init(
            kept: [pid_t],
            dropped: [DroppedHelper] = [],
            keptRenderers: [pid_t] = [],
            callAudioBundleIDs: [String] = [],
        ) {
            self.kept = kept
            self.dropped = dropped
            self.keptRenderers = keptRenderers
            self.callAudioBundleIDs = callAudioBundleIDs
        }
    }

    /// `pids` with every Chromium child other than the audio service removed,
    /// and other than the renderers when `includeRenderers` is set, in the
    /// original order, plus what was removed and which renderers were kept.
    /// Unchanged when no audio service is among them.
    ///
    /// Each process's arguments are asked for once, so the role a left-out
    /// helper carries is the argv the selection used; its name is read here
    /// too, which is what a later probe checks a reused pid against.
    static func select(
        _ pids: [pid_t],
        includeRenderers: Bool = false,
        arguments: (pid_t) -> [String],
        name: (pid_t) -> String = { getExecutableName(pid: $0) },
    ) -> Selection {
        let processes = pids.map { pid in
            let argv = arguments(pid)
            return (pid: pid, argv: argv, role: role(of: argv))
        }
        guard processes.contains(where: { $0.role == .audioService }) else {
            return Selection(kept: pids)
        }
        var kept: [pid_t] = []
        var dropped: [DroppedHelper] = []
        var keptRenderers: [pid_t] = []
        for (pid, argv, role) in processes {
            switch role {
            case .notAChild, .audioService:
                kept.append(pid)

            case .renderer where includeRenderers:
                kept.append(pid)
                keptRenderers.append(pid)

            case .renderer, .otherChild:
                dropped.append(DroppedHelper(pid: pid, name: name(pid), role: roleLabel(of: argv)))
            }
        }
        return Selection(kept: kept, dropped: dropped, keptRenderers: keptRenderers)
    }

    /// The live form of `select`, reading each process's arguments from the
    /// kernel and logging what it drops, and the renderers it keeps, at the
    /// same level as the tap summary, so a silent-track report shows which
    /// helpers the tap did and did not cover.
    public static func tapSelection(_ pids: [pid_t], includeRenderers: Bool = false) -> Selection {
        let selection = select(pids, includeRenderers: includeRenderers, arguments: ProcessArguments.live)
        for line in logLines(for: selection) {
            logger.info("App audio tap: \(line, privacy: .public)")
        }
        return selection
    }

    /// The tap log lines' text, none when the selection changed nothing. Each
    /// left-out helper carries its role (`roleLabel`), so a report shows which
    /// kinds of helper the tap did not cover (issue #1096).
    ///
    /// One line while it fits in `maxLogLineBytes`, the unified log's limit
    /// with headroom, which is in UTF-8 bytes: a CJK helper name costs three a
    /// character, and Chrome runs a renderer per tab, so the full list can
    /// outgrow one line with about twenty helpers. Past that the left-out
    /// helpers go out in lines of their own (numbered when there are several)
    /// and the kept renderers in lines of their own, so a long left-out list
    /// cannot push them out of the log. Bounded: this runs once per tap selection.
    ///
    /// A left-out helper is named as `select` read it; `name` reads the kept
    /// renderers', which the selection keeps only as pids.
    static func logLines(
        for selection: Selection,
        name: (pid_t) -> String = { getExecutableName(pid: $0) },
    ) -> [String] {
        let lead = "tapping the Chromium audio service, "
        let dropped = selection.dropped.map { "\(pidLabel($0.name, $0.pid)) \($0.role ?? "?")" }
        let kept = selection.keptRenderers.map { pidLabel(name($0), $0) }
        let leaving = "leaving out \(dropped.count) other helper(s)"
        let keeping = "keeping \(kept.count) renderer(s)"
        var parts: [String] = []
        if !dropped.isEmpty {
            parts.append("\(leaving) [\(dropped.joined(separator: ", "))]")
        }
        if !kept.isEmpty {
            parts.append("\(keeping) [\(kept.joined(separator: ", "))]")
        }
        guard !parts.isEmpty else { return [] }
        let single = lead + parts.joined(separator: ", ")
        if single.utf8.count <= maxLogLineBytes {
            return [single]
        }
        return chunked(dropped, heading: lead + leaving) + chunked(kept, heading: lead + keeping)
    }

    /// `entries` in as few lines under `maxLogLineBytes` as it takes, each
    /// `heading` then the entries in brackets, numbered once there are several.
    private static func chunked(_ entries: [String], heading: String) -> [String] {
        // Room for the longest part label this can produce, so packing never
        // needs to know the part count it is computing.
        let budget = maxLogLineBytes - heading.utf8.count - ", part 999 of 999 []".utf8.count
        var groups: [ArraySlice<String>] = []
        var rest = entries[...]
        while !rest.isEmpty {
            // At least one: an entry too long for any line still goes out, alone.
            let count = max(1, logEntriesThatFit(rest, budget: budget))
            groups.append(rest.prefix(count))
            rest = rest.dropFirst(count)
        }
        return groups.enumerated().map { index, group in
            let part = groups.count > 1 ? ", part \(index + 1) of \(groups.count)" : ""
            return "\(heading)\(part) [\(group.joined(separator: ", "))]"
        }
    }
}
