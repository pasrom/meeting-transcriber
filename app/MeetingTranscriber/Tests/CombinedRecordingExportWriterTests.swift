@testable import Audio
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// The write of an export and the destination rule, on files: the hidden
/// name beside the destination where the volume gives no safe-save folder,
/// the cleanup of both, and folder spelling. The audio itself is a stub; the
/// bit-exact rebuild is `CombinedRecordingExportTests`'.
final class CombinedRecordingExportWriterTests: XCTestCase {
    private let stem = "20260311_140000"
    private static let stubBytes = Data(repeating: 1, count: 64)

    /// A mixer that writes a few bytes, where a test needs a write to succeed.
    private static let writeSomeBytes: PipelineQueue.MixTracks = { _, _, output, _ in
        try stubBytes.write(to: output)
    }

    /// A mixer that writes part of a file and fails.
    private static let failPartWay: PipelineQueue.MixTracks = { _, _, output, _ in
        try Data(repeating: 1, count: 4096).write(to: output)
        throw CocoaError(.fileWriteOutOfSpace)
    }

    /// A staging folder the volume does not offer.
    private static let noStagingFolder: CombinedRecordingExportWriter.StagingFolder = { _ in
        throw CocoaError(.featureUnsupported)
    }

    private func request() -> CombinedRecordingExportPlan.Request {
        let folder = URL(fileURLWithPath: "/recordings", isDirectory: true)
        return CombinedRecordingExportPlan.Request(
            stem: stem, folder: folder,
            source: .rebuild(
                app: folder.appendingPathComponent(stem + RecordingFileSuffix.app),
                mic: folder.appendingPathComponent(stem + RecordingFileSuffix.mic), micDelay: 0.3,
            ),
        )
    }

    private func destination() throws -> URL {
        try makeTempDirectory(prefix: "export_writer").appendingPathComponent("\(stem)_mix.wav")
    }

    /// Where the volume gives no safe-save folder, the file is built under a
    /// hidden name beside the destination: the file comes out, and nothing
    /// hidden is left, after a success or a failure.
    func testWithoutASafeSaveFolderTheFileIsBuiltBesideTheDestination() throws {
        let target = try destination()
        let built = OSAllocatedUnfairLock<[URL]>(initialState: [])

        try CombinedRecordingExportWriter.write(request(), to: target, mixTracks: { app, mic, output, delay in
            built.withLock { $0.append(output) }
            try Self.writeSomeBytes(app, mic, output, delay)
        }, stagingFolder: Self.noStagingFolder)

        XCTAssertEqual(
            built.withLock { $0.map { $0.deletingLastPathComponent().standardizedFileURL } },
            [target.deletingLastPathComponent().standardizedFileURL],
            "built beside the destination",
        )
        XCTAssertEqual(try Data(contentsOf: target), Self.stubBytes)
        let failing = target.deletingLastPathComponent().appendingPathComponent("other_mix.wav")
        XCTAssertThrowsError(try CombinedRecordingExportWriter.write(
            request(), to: failing, mixTracks: Self.failPartWay, stagingFolder: Self.noStagingFolder,
        ))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path),
            [target.lastPathComponent], "no hidden file and nothing under the failed name",
        )
    }

    /// A mixer that writes nothing and reports no error is a failed export, not
    /// an empty file under the chosen name, and an earlier file there stays.
    func testAMixerThatWritesNothingFailsTheExport() throws {
        let target = try destination()
        try Data("earlier".utf8).write(to: target)

        for staging in [Self.noStagingFolder, CombinedRecordingExportWriter.liveStagingFolder] {
            XCTAssertThrowsError(try CombinedRecordingExportWriter.write(
                request(), to: target, mixTracks: { _, _, _, _ in }, stagingFolder: staging,
            ))
        }

        XCTAssertEqual(try Data(contentsOf: target), Data("earlier".utf8))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path),
            [target.lastPathComponent],
        )
    }

    /// A rename refused for a reason other than another volume (here: a
    /// folder under the chosen name) ends the export with that error, leaves
    /// the folder as it was and removes the safe-save folder.
    func testARefusedRenameFailsAndLeavesNothingBehind() throws {
        let target = try destination()
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let kept = target.appendingPathComponent("kept.txt")
        try Data("kept".utf8).write(to: kept)
        let staging = try makeTempDirectory(prefix: "export_writer_staging")

        XCTAssertThrowsError(try CombinedRecordingExportWriter.write(
            request(), to: target, mixTracks: Self.writeSomeBytes,
        ) { _ in staging }) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EISDIR, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path), "safe-save folder removed")
        XCTAssertEqual(try Data(contentsOf: kept), Data("kept".utf8))
    }

    /// A file beside the destination under the name an export would use for
    /// its hidden copy, without the UUID, is someone else's: it survives a
    /// success and a failure.
    func testAForeignHiddenFileBesideTheDestinationSurvives() throws {
        let target = try destination()
        let foreign = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.deletingPathExtension().lastPathComponent).partial.wav")
        try Data("not ours".utf8).write(to: foreign)

        try CombinedRecordingExportWriter.write(
            request(), to: target, mixTracks: Self.writeSomeBytes, stagingFolder: Self.noStagingFolder,
        )
        XCTAssertThrowsError(try CombinedRecordingExportWriter.write(
            request(), to: target, mixTracks: Self.failPartWay, stagingFolder: Self.noStagingFolder,
        ))

        XCTAssertEqual(try Data(contentsOf: foreign), Data("not ours".utf8))
    }

    /// The safe-save folder is removed after a success and after a failure.
    func testTheSafeSaveFolderIsRemovedAfterwards() throws {
        let target = try destination()
        let parent = try makeTempDirectory(prefix: "export_staging")
        let made = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let staging: CombinedRecordingExportWriter.StagingFolder = { _ in
            let folder = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            made.withLock { $0.append(folder) }
            return folder
        }

        try CombinedRecordingExportWriter.write(request(), to: target, mixTracks: Self.writeSomeBytes, stagingFolder: staging)
        XCTAssertThrowsError(try CombinedRecordingExportWriter.write(
            request(), to: target, mixTracks: Self.failPartWay, stagingFolder: staging,
        ))

        XCTAssertEqual(made.withLock { $0.count }, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [], "both folders removed")
    }

    /// The recordings folder spelled in other letter case is the same
    /// folder on a volume that ignores case, and is refused as such.
    func testTheRecordingsFolderInOtherLetterCaseIsRefused() throws {
        let output = try makeTempDirectory(prefix: "export_case")
        let recordings = CombinedRecordingExportPlan.recordingsFolder(of: output)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        let otherCase = output.appendingPathComponent("RECORDINGS", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: otherCase.path), "the temporary volume is case-sensitive")

        XCTAssertEqual(
            CombinedRecordingExportPlan.refusal(
                forDestination: otherCase.appendingPathComponent("x_mix.wav"), of: request(), outputFolders: [output],
            ),
            .insideRecordingsFolder,
        )
    }
}
