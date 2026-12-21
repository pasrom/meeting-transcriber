import Foundation

/// Wire shape for `GET /v1/jobs/<id>/naming` — the speaker-naming choice awaiting
/// resolution for a job: per-speaker auto-name suggestion + speaking time, plus
/// meeting participants. Excludes embeddings (large + PII) and audio/segments.
package struct NamingStatusDTO: Codable, Equatable {
    package struct Speaker: Codable, Equatable {
        let label: String
        let suggested: String
        let speakingSeconds: Double

        package init(label: String, suggested: String, speakingSeconds: Double) {
            self.label = label
            self.suggested = suggested
            self.speakingSeconds = speakingSeconds
        }
    }

    let jobID: String
    let meetingTitle: String
    let speakers: [Speaker]
    let participants: [String]

    package init(
        jobID: String,
        meetingTitle: String,
        speakers: [Speaker],
        participants: [String],
    ) {
        self.jobID = jobID
        self.meetingTitle = meetingTitle
        self.speakers = speakers
        self.participants = participants
    }
}
