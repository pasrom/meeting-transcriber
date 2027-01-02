import Foundation
import SpeechProcessing

/// A job's status plus its result paths, for either a live (in-flight) job or a
/// finished job already reaped from the queue. Served by the `/v1/jobs` reads and
/// persisted in `TerminalJobStore` (the wire shape and the stored shape are the
/// same; if they ever need to diverge, split then).
package struct JobStatusDTO: Codable, Equatable {
    package let jobID: String
    package let state: JobState
    let meetingTitle: String
    package let transcriptPath: String?
    let protocolPath: String?
    /// Absent when no export was attempted, including export switched on but
    /// not configured, which the job's warnings explain.
    let export: JobExportDTO?
    let error: String?
    let warnings: [String]
    /// UTC ISO 8601. Absent for legacy records with no recorded finish time.
    package let finishedAt: String?
    /// Absent when the job was not dual-source, or when no honest verdict was
    /// possible (a silent track, or less than one analysis window).
    let echo: EchoDetectionDTO?

    /// Spelled out rather than left to the memberwise init so `echo` and
    /// `finishedAt` can default to nil: both are additions to an existing wire
    /// shape, and every caller that predates them means exactly "no verdict"
    /// and "no recorded finish time".
    init(
        jobID: String,
        state: JobState,
        meetingTitle: String,
        transcriptPath: String?,
        protocolPath: String?,
        error: String?,
        warnings: [String],
        echo: EchoDetectionDTO? = nil,
        export: JobExportDTO? = nil,
        finishedAt: String? = nil,
    ) {
        self.jobID = jobID
        self.state = state
        self.meetingTitle = meetingTitle
        self.transcriptPath = transcriptPath
        self.protocolPath = protocolPath
        self.error = error
        self.warnings = warnings
        self.echo = echo
        self.export = export
        self.finishedAt = finishedAt
    }
}

/// Where a job's protocol was exported. Destination-neutral on the wire so a
/// second destination is not a breaking change to `/v1`.
package struct JobExportDTO: Codable, Equatable {
    let destination: String
    let status: String
    /// Present as soon as the page exists, so a partial export can be retried.
    let id: String?
    /// Present only once the export completed, so nobody opens a partial page.
    let url: String?

    init(status: String, id: String?, url: String?, destination: String = "notion") {
        self.destination = destination
        self.status = status
        self.id = id
        self.url = url
    }

    package init?(job: PipelineJob) {
        guard let status = job.notionExportStatus else { return nil }
        self.init(
            status: status.rawValue,
            id: job.notionPageID,
            url: job.hasCompletedNotionExport ? job.notionPageURL?.absoluteString : nil,
        )
    }

    var isInProgress: Bool {
        status == NotionExportStatus.inProgress.rawValue
    }
}

package extension JobStatusDTO {
    /// Map a live pipeline job to its status shape (URL paths flattened to
    /// strings). Single source of the job→status mapping, shared by the live
    /// `GET /v1/jobs/<id>` lookup and the terminal-record persistence.
    init(job: PipelineJob) {
        self.init(
            jobID: job.id.uuidString,
            state: job.state,
            meetingTitle: job.meetingTitle,
            transcriptPath: job.publishedTranscriptPath?.path,
            protocolPath: job.protocolPath?.path,
            error: job.error,
            warnings: job.warnings,
            echo: job.echo,
            export: JobExportDTO(job: job),
            finishedAt: job.finishedAt,
        )
    }
}
