import Foundation
@testable import SpeechProcessing

extension TranscribingEngine {
    /// With what the engine holds now, as a job that starts now would.
    func transcribeSegments(audioPath: URL) async throws -> [TimestampedSegment] {
        try await transcribeSegments(audioPath: audioPath, choices: transcriptionChoices)
    }
}
