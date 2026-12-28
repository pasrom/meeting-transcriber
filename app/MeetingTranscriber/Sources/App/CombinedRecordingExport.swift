import Audio
import Core
import Foundation
import Observation
import os.log
import Pipeline

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "CombinedRecordingExport")

/// The two panels of "Export Combined Recording". A protocol so a test never
/// builds a real `NSOpenPanel` or `NSSavePanel` (see
/// `docs/architecture/gui-testing.md`).
@MainActor
protocol CombinedRecordingExportPanels {
    /// The files of one recording, picked in a panel that starts in `folder`;
    /// empty when the user cancelled. Async, so a panel can run without a
    /// nested modal run loop, which would hold every other main-actor task.
    func chooseRecording(startingIn folder: URL) async -> [URL]
    /// Where to save, offering `suggestedName`; nil when the user cancelled.
    func chooseDestination(suggestedName: String, fileExtension: String) async -> URL?
}

/// "Export Combined Recording" (Settings → Recordings → Recording Storage):
/// one export at a time, its state for the row that shows it. The files are read
/// and written off the main actor, under the output folder's security scope
/// so a sidecar beside picked tracks there can be read in the sandbox. The
/// exported file is the user's: nothing registers it, so retention and the
/// storage limit never see it. See `docs/architecture/pipeline.md`.
@MainActor
@Observable
final class CombinedRecordingExport {
    enum State: Equatable {
        case idle
        case exporting(name: String)
        /// Cancelled while the rebuild runs, which it does to its end.
        case cancelling(name: String)
        case saved(URL)
        case refused(String)
        case failed(String)
        case cancelled
    }

    private(set) var state: State = .idle
    private var task: Task<Void, Never>?
    @ObservationIgnored private let mixTracks: PipelineQueue.MixTracks
    @ObservationIgnored private let securityScope: SecurityScopeAccess

    /// `mixTracks` builds a rebuild, injectable so a test can see where it
    /// runs and stop it part way; `securityScope` so a test can see the
    /// output folder's scope held around the plan and the write.
    init(
        mixTracks: @escaping PipelineQueue.MixTracks = PipelineQueue.liveMixTracks,
        securityScope: SecurityScopeAccess = .live,
    ) {
        self.mixTracks = mixTracks
        self.securityScope = securityScope
    }

    /// From the button to the end of the write.
    var isExporting: Bool {
        task != nil
    }

    /// The whole action: pick the recording, plan, pick the destination,
    /// plan again, write. Returns the task that does it, nil while an
    /// export is running.
    /// `outputFolder` is read when each step needs it: the panels do not
    /// hold the app, so the output folder can change while one is open.
    @discardableResult
    func run(
        panels: any CombinedRecordingExportPanels, outputFolder: @autoclosure @escaping @MainActor () -> URL,
    ) -> Task<Void, Never>? {
        guard !isExporting else { return nil }
        // The last export's line would read as this one's until it ends.
        state = .idle
        let task = Task { await finish(outcome(panels: panels, outputFolder: outputFolder)) }
        self.task = task
        return task
    }

    /// Stop the write. A rebuild in progress runs to its end and is then
    /// discarded; nothing is left under the chosen name. The Cancel button
    /// is shown only while writing: picking and planning are not cancelled,
    /// the panels have their own Cancel.
    func cancel() {
        task?.cancel()
        if case let .exporting(name) = state { state = .cancelling(name: name) }
    }

    /// The state an export ends in.
    private func outcome(panels: any CombinedRecordingExportPanels, outputFolder: @MainActor () -> URL) async -> State {
        let picked = await panels.chooseRecording(startingIn: CombinedRecordingExportPlan.recordingsFolder(of: outputFolder()))
        guard !picked.isEmpty else { return .idle }
        // The plan reads the files beside the picks under this folder's
        // scope, and the write reads them again, so it holds the same one.
        let scopeFolder = outputFolder()
        let plan: @Sendable () -> Result<CombinedRecordingExportPlan.Request, CombinedRecordingExportPlan.Refusal> = {
            CombinedRecordingExportPlan.request(
                for: picked,
                isFile: CombinedRecordingExportPlan.isRegularFile,
                readSidecar: RecordingSidecar.readForReimport(fromDirectory:basename:),
            )
        }
        let planned = await offMain(scope: scopeFolder, plan)
        let request: CombinedRecordingExportPlan.Request
        switch planned {
        case let .failure(refusal): return .refused(refusal.message)
        case let .success(planned): request = planned
        }
        guard let destination = await panels.chooseDestination(
            suggestedName: request.suggestedName, fileExtension: request.fileExtension,
        ) else { return .idle }
        state = .exporting(name: destination.lastPathComponent)
        let mixTracks = mixTracks
        // Refused: the recordings folder of the output folder as it was for
        // the plan and as it is now, after the save panel.
        let outputFolders = [scopeFolder, outputFolder()]
        do {
            // The destination check resolves links: off the main actor too,
            // since the output folder can sit on a volume that stalls.
            try await offMain(scope: scopeFolder) {
                Result {
                    if let refusal = CombinedRecordingExportPlan.refusal(
                        forDestination: destination, of: request, outputFolders: outputFolders,
                    ) {
                        throw refusal
                    }
                    // Planned again: the save panel does not hold the app,
                    // so the compactor or the mix drop may have converted or
                    // removed a file the first plan named.
                    let current = try plan().get()
                    // The save panel named the file after the first plan's
                    // container; content of another would make its
                    // extension wrong.
                    guard current.fileExtension == request.fileExtension else {
                        throw CombinedRecordingExportPlan.Refusal.containerChanged(
                            stem: current.stem, from: request.fileExtension, to: current.fileExtension,
                        )
                    }
                    try CombinedRecordingExportWriter.write(current, to: destination, mixTracks: mixTracks)
                }
            }.get()
            return .saved(destination)
        } catch let refusal as CombinedRecordingExportPlan.Refusal {
            return .refused(refusal.message)
        } catch is CancellationError {
            return .cancelled
        } catch {
            logger.warning("Combined recording export failed: \(error.localizedDescription, privacy: .private)")
            return .failed("The combined recording could not be saved: \(error.localizedDescription)")
        }
    }

    private func finish(_ state: State) {
        self.state = state
        task = nil
    }

    /// `work` on a detached task, inside the security scope of `scope`, with
    /// a cancel of the calling task passed on to it.
    nonisolated private func offMain<T: Sendable>(scope: URL, _ work: @escaping @Sendable () -> T) async -> T {
        let access = securityScope
        let detached = Task.detached(priority: .utility) {
            let accessing = access.start(scope)
            defer { if accessing { access.stop(scope) } }
            return work()
        }
        return await withTaskCancellationHandler { await detached.value } onCancel: { detached.cancel() }
    }
}

/// Writes the file of an export: built in the folder the system gives for
/// a safe save on the destination's volume (`.itemReplacementDirectory`, as
/// a document's save does), then renamed over the destination in one step.
/// Where there is no such folder (a volume that offers none) the file is
/// built under a hidden name of its own beside the destination instead
/// (with a UUID, so it is never a file this export did not make), and where the
/// folder is on another volume (`EXDEV`) it is copied there before the
/// rename. A cut-off or failed export leaves nothing under the chosen name
/// and an earlier file there as it was.
enum CombinedRecordingExportWriter {
    /// The safe-save folder for a destination; injectable so a test can take
    /// the hidden-name path.
    typealias StagingFolder = @Sendable (_ destination: URL) throws -> URL

    static let liveStagingFolder: StagingFolder = { destination in
        try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true,
        )
    }

    static func write(
        _ request: CombinedRecordingExportPlan.Request,
        to destination: URL,
        mixTracks: PipelineQueue.MixTracks,
        stagingFolder: StagingFolder = liveStagingFolder,
    ) throws {
        let fm = FileManager.default
        // Ending in the container's extension, whatever the user typed: the
        // mixer picks the format from it.
        let beside = destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.deletingPathExtension().lastPathComponent).\(UUID().uuidString).partial.\(request.fileExtension)",
        )
        let staging = try? stagingFolder(destination)
        defer {
            if let staging { try? fm.removeItem(at: staging) }
            try? fm.removeItem(at: beside)
        }
        let file = staging?.appendingPathComponent("combined.\(request.fileExtension)") ?? beside
        try Task.checkCancellation()
        switch request.source {
        case let .rebuild(app, mic, micDelay):
            // The mixer sets the mode when it is done, too late for a file
            // built beside the destination, in a folder others may open.
            try fm.createForOwnerOnly(file, reportedAs: destination)
            try mixTracks(app, mic, file, micDelay)

        case let .copy(mix):
            // The file a link points at: copying the link would export a link.
            try fm.copyItem(at: mix.resolvingSymlinksInPath(), to: file)
        }
        try Task.checkCancellation()
        // A rebuild's file is there before the mixer runs, so that it exists
        // says nothing: an empty one must not take the chosen name.
        guard let size = try fm.attributesOfItem(atPath: file.path)[.size] as? Int, size > 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
        }
        if rename(file.path, destination.path) == 0 { return }
        let code = errno
        guard code == EXDEV, file != beside else { throw posixError(code) }
        try fm.copyItem(at: file, to: beside)
        try Task.checkCancellation()
        guard rename(beside.path, destination.path) == 0 else { throw posixError(errno) }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
