import Foundation

/// The blocking-transcribe seam behind `POST /v1/transcribe`: file, wait in
/// seconds, and a callback the job id is handed to once the job exists.
package typealias BlockingTranscribe = (URL, Double, @MainActor (UUID) -> Void) async -> BlockingTranscribeResult

/// Outcome of a blocking `transcribeAndWait`. The RPC layer maps `noFile` → 400,
/// `completed` → 200, `timedOut` → 202.
package enum BlockingTranscribeResult {
    case noFile
    case completed(JobStatusDTO)
    case timedOut(JobStatusDTO?)
}
