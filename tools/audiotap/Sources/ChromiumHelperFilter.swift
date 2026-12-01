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
        /// `--type=renderer`, kept only with `includeRenderers` (Discord's
        /// renderer ran input and output for a whole call, see the type comment).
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

    private static func value(of flag: String, in arguments: [String]) -> String? {
        let prefix = flag + "="
        guard let match = arguments.first(where: { $0.hasPrefix(prefix) }) else { return nil }
        return String(match.dropFirst(prefix.count))
    }

    /// `pids` with every Chromium child other than the audio service removed,
    /// and other than the renderers when `includeRenderers` is set, in the
    /// original order, plus what was removed and which renderers were kept.
    /// Unchanged when no audio service is among them.
    static func select(
        _ pids: [pid_t],
        includeRenderers: Bool = false,
        arguments: (pid_t) -> [String],
    ) -> (kept: [pid_t], dropped: [pid_t], keptRenderers: [pid_t]) {
        let roles = pids.map { (pid: $0, role: role(of: arguments($0))) }
        guard roles.contains(where: { $0.role == .audioService }) else {
            return (kept: pids, dropped: [], keptRenderers: [])
        }
        var selection: (kept: [pid_t], dropped: [pid_t], keptRenderers: [pid_t]) = ([], [], [])
        for (pid, role) in roles {
            switch role {
            case .notAChild, .audioService:
                selection.kept.append(pid)

            case .renderer where includeRenderers:
                selection.kept.append(pid)
                selection.keptRenderers.append(pid)

            case .renderer, .otherChild:
                selection.dropped.append(pid)
            }
        }
        return selection
    }

    /// The live form of `select`, reading each process's arguments from the
    /// kernel and logging what it drops, and the renderers it keeps, at the
    /// same level as the tap summary, so a silent-track report shows which
    /// helpers the tap did and did not cover.
    public static func audioRelevantPIDs(_ pids: [pid_t], includeRenderers: Bool = false) -> [pid_t] {
        let selection = select(pids, includeRenderers: includeRenderers, arguments: ProcessArguments.live)
        var parts: [String] = []
        if !selection.dropped.isEmpty {
            parts.append("leaving out \(selection.dropped.count) other helper(s) [\(pidSummary(selection.dropped))]")
        }
        if !selection.keptRenderers.isEmpty {
            parts.append("keeping \(selection.keptRenderers.count) renderer(s) [\(pidSummary(selection.keptRenderers))]")
        }
        if !parts.isEmpty {
            logger.info(
                "App audio tap: tapping the Chromium audio service, \(parts.joined(separator: ", "), privacy: .public)",
            )
        }
        return selection.kept
    }
}
