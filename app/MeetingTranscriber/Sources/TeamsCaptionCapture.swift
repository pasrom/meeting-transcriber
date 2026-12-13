import Foundation

struct TeamsCaption: Codable, Equatable, Sendable {
    let speaker: String
    let text: String
}

struct TeamsAXSnapshot: Sendable {
    let muted: Bool?
    // nil means unavailable or incomplete, not an empty caption history.
    let captions: [TeamsCaption]?
    var meetingTitle: String? = nil
    var scanComplete = false
    var meetingWindows = 0
    var windows = 0
    var nodes = 0
    var matches = 0
    var elapsedMilliseconds = 0
    var captionGroups = 0
    var reason = "UNAVAILABLE"
}

struct TeamsCaptionEvent: Codable, Sendable {
    let observedAtUnix: Double
    let observedUptime: Double
    let captions: [TeamsCaption]?
    let available: Bool
}

struct TeamsCaptionMetadata: Codable, Sendable {
    var recordingStartedAtUnix: Double? = nil
    let events: [TeamsCaptionEvent]
    let truncated: Bool
    var axDiagnostics: TeamsAXDiagnostics? = nil
}

@MainActor
final class TeamsCaptionCapture {
    private var events: [TeamsCaptionEvent] = []
    private var previous: [TeamsCaption]?
    private var hasObservation = false
    private var bytes = 0
    private var truncated = false

    func observe(_ captions: [TeamsCaption]?) {
        guard !truncated, !hasObservation || previous != captions else { return }
        let size = (captions ?? []).reduce(0) { $0 + $1.speaker.utf8.count + $1.text.utf8.count + 128 }
        guard events.count < 10000, bytes + size < 8 * 1024 * 1024 else {
            truncated = true
            return
        }
        bytes += size
        events.append(TeamsCaptionEvent(
            observedAtUnix: Date().timeIntervalSince1970,
            observedUptime: ProcessInfo.processInfo.systemUptime,
            captions: captions, available: captions != nil
        ))
        previous = captions
        hasObservation = true
    }

    func finish(diagnostics: TeamsAXDiagnostics? = nil) -> TeamsCaptionMetadata {
        TeamsCaptionMetadata(events: events, truncated: truncated, axDiagnostics: diagnostics)
    }
}
