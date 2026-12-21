/// Matches the JSON status file written by the Python status emitter.
package struct TranscriberStatus: Codable {
    let version: Int
    let timestamp: String
    package let state: TranscriberState
    package let detail: String
    package let meeting: MeetingInfo?
    package let protocolPath: String?
    package let error: String?
    let audioPath: String?
    let pid: Int?

    package init(
        version: Int,
        timestamp: String,
        state: TranscriberState,
        detail: String,
        meeting: MeetingInfo?,
        protocolPath: String?,
        error: String?,
        audioPath: String?,
        pid: Int?,
    ) {
        self.version = version
        self.timestamp = timestamp
        self.state = state
        self.detail = detail
        self.meeting = meeting
        self.protocolPath = protocolPath
        self.error = error
        self.audioPath = audioPath
        self.pid = pid
    }

    enum CodingKeys: String, CodingKey {
        case version, timestamp, state, detail, meeting, error, pid
        case protocolPath = "protocol_path"
        case audioPath = "audio_path"
    }
}

package enum TranscriberState: String, Codable {
    case idle
    case watching
    case recording
    case transcribing
    case generatingProtocol = "generating_protocol"
    case waitingForSpeakerCount = "waiting_for_speaker_count"
    case waitingForSpeakerNames = "waiting_for_speaker_names"
    case recordingDone = "recording_done"
    case protocolReady = "protocol_ready"
    case error

    package var label: String {
        switch self {
        case .idle: "Idle"
        case .watching: "Watching for Meetings..."
        case .recording: "Recording"
        case .transcribing: "Transcribing..."
        case .generatingProtocol: "Generating Meeting Notes..."
        case .waitingForSpeakerCount: "Speaker Count"
        case .waitingForSpeakerNames: "Name Speakers"
        case .recordingDone: "Transcribing (Native)..."
        case .protocolReady: "Meeting Notes Ready"
        case .error: "Error"
        }
    }

    package var icon: String {
        switch self {
        case .idle: "waveform.circle"
        case .watching: "eye.fill"
        case .recording: "record.circle.fill"
        case .transcribing: "waveform"
        case .generatingProtocol: "waveform"
        case .waitingForSpeakerCount: "person.2.wave.2"
        case .waitingForSpeakerNames: "person.2.fill"
        case .recordingDone: "waveform"
        case .protocolReady: "checkmark.circle.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }
}

package struct MeetingInfo: Codable {
    package let app: String
    package let title: String
    /// The process being recorded, or nil for a microphone-only recording,
    /// which has no owning process. Encodes as an absent key rather than a
    /// sentinel, so a reader cannot mistake it for a real PID.
    package let pid: Int?

    package init(app: String, title: String, pid: Int?) {
        self.app = app
        self.title = title
        self.pid = pid
    }
}
