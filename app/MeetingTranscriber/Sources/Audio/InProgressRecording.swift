import Core
import Foundation

/// What a recording is about, as far as whoever starts it knows. Handed to the
/// recorder so a crash does not lose it (`RecordingProvider.noteContext`).
package struct RecordingContext: Codable, Equatable {
    let title: String
    let titleOrigin: MeetingTitleOrigin
    let appName: String
    let trigger: RecordingSidecar.Trigger
    package var participants: [String]
    /// Whether record-only mode was on when the recording started. Nil in a
    /// marker from before the field, which reads as off.
    let recordOnly: Bool? // swiftlint:disable:this discouraged_optional_boolean

    package init(
        title: MeetingTitle, appName: String, trigger: RecordingSidecar.Trigger, participants: [String] = [],
        recordOnly: Bool = false,
    ) {
        self.title = title.text
        titleOrigin = title.origin
        self.appName = appName
        self.trigger = trigger
        self.participants = participants
        self.recordOnly = recordOnly
    }

    /// Write this beside the mix of `recording`, as its recording sidecar.
    func writeSidecar(for recording: RecordingResult) {
        RecordingSidecar.writeRecordingSidecar(
            for: recording, title: MeetingTitle(text: title, origin: titleOrigin),
            appName: appName, trigger: trigger, participants: participants,
            recordOnly: recordOnly ?? false,
        )
    }
}

/// The content of the in-progress marker (`RecordingFileSuffix.inProgress`):
/// what crash recovery needs and only the stop would otherwise write down.
///
/// That the marker is there is the crash signal; what it holds is a bonus. A
/// marker from an older version is empty, so is one that could not be written
/// in full, and one that cannot be read counts as empty.
struct InProgressRecording: Codable, Equatable {
    let startedAt: Date
    /// Nil when the recorder was not told what it records.
    let context: RecordingContext?
    /// Microphone minus app. Nil until both tracks have begun, and for a
    /// recording with one track.
    let micDelaySeconds: TimeInterval?

    /// Replaces the marker in one step, owner-only: it holds the meeting's
    /// title and participants. A failed write leaves the marker as it was, and
    /// an empty one where there was none: the crash signal does not depend on
    /// what it says.
    func write(to marker: URL) {
        guard let data = try? JSONEncoder().encode(self),
              (try? FileManager.default.writeForOwnerOnly(data, to: marker)) != nil else {
            try? Data().write(to: marker, options: .withoutOverwriting)
            return
        }
    }

    static func read(from marker: URL) -> Self? {
        guard let data = try? Data(contentsOf: marker) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}
