@testable import Audio
@testable import Core
import Foundation
@testable import MeetingTranscriber
import os
@testable import Pipeline
import ProtocolGen
import XCTest

/// Files that hold what was said, or who said it, belong to their owner from
/// the first moment, not only once the write is over.
final class OwnerOnlyWriteTests: XCTestCase {
    /// Runs `write` 300 times, unless told otherwise, while another thread keeps
    /// reading the mode of `url`, and returns the modes it saw. A write that restricts the file only
    /// afterwards leaves a gap this meets; one that does not has no gap to meet,
    /// so the test cannot fail by chance.
    private static func modesSeen(at url: URL, times: Int = 300, during write: () throws -> Void) rethrows -> Set<String> {
        let seen = OSAllocatedUnfairLock<Set<mode_t>>(initialState: [])
        let running = OSAllocatedUnfairLock(initialState: true)
        let done = DispatchSemaphore(value: 0)
        let path = url.path
        Thread.detachNewThread {
            var modes: Set<mode_t> = []
            // The flag is read before the file, so the last look comes after
            // the last write however late this thread starts.
            var goOn: Bool
            repeat {
                goOn = running.withLock { $0 }
                var info = stat()
                if stat(path, &info) == 0 { modes.insert(info.st_mode & 0o777) }
            } while goOn
            seen.withLock { [modes] in $0 = modes }
            done.signal()
        }
        defer { running.withLock { $0 = false } }
        for _ in 0 ..< times { try write() }
        running.withLock { $0 = false }
        done.wait()
        return Set(seen.withLock { $0 }.map { String($0, radix: 8) })
    }

    private func mode(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    // MARK: - The writers

    func testTheTranscriptIsNeverReadableByOthers() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        let modes = try Self.modesSeen(at: dir.appendingPathComponent("a.txt")) {
            _ = try ProtocolGenerator.saveTranscript("[00:00] Speaker A: hello", basename: "a", dir: dir)
        }
        XCTAssertEqual(modes, ["600"])
    }

    func testTheNotesAreNeverReadableByOthers() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        let modes = try Self.modesSeen(at: dir.appendingPathComponent("a.md")) {
            _ = try ProtocolGenerator.saveProtocol("# Notes", basename: "a", dir: dir)
        }
        XCTAssertEqual(modes, ["600"])
    }

    @MainActor
    func testTheNamingDataIsNeverReadableByOthers() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        let store = SpeakerNamingStore(outputDir: dir)
        let data = NamingSessionFixture.namingData(jobID: UUID())
        let modes = try Self.modesSeen(at: dir.appendingPathComponent("recordings/a_naming.json")) {
            try store.save(data, slug: "a")
        }
        XCTAssertEqual(modes, ["600"])
    }

    func testTheRecordingSidecarIsNeverReadableByOthers() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        let sidecar = RecordingSidecar(
            title: "Standup", appName: "Teams",
            startedAt: Date(timeIntervalSince1970: 0), stoppedAt: Date(timeIntervalSince1970: 60),
            participants: ["Speaker A"], micDelaySeconds: 0, trigger: .auto,
            mixFilename: "a_mix.wav", appFilename: nil, micFilename: nil,
        )
        let url = dir.appendingPathComponent("a.json")
        let modes = try Self.modesSeen(at: url) { try sidecar.write(to: url) }
        XCTAssertEqual(modes, ["600"])
    }

    /// Fewer rounds than for a text: an encode and its check take long enough to
    /// be met. The flush to the disk is left out, it changes no mode.
    func testTheFLACCopyIsNeverReadableByOthers() throws {
        let wav = try writeTrack("a_mix.wav", in: makeTempDirectory(prefix: "owner_only"))
        let partial = try KeptRecordingCompressor.partialURL(for: XCTUnwrap(KeptRecordingCompressor.compressedURL(for: wav)))
        let modes = try Self.modesSeen(at: partial, times: 10) {
            try KeptRecordingCodecProbe.unsynced.prepare(source: wav, partial: partial)
        }
        XCTAssertEqual(modes, ["600"])
    }

    /// Where the volume gives no folder of its own for a safe save, a rebuilt
    /// recording is written straight into the folder the user chose. Several whole
    /// exports, each with a new file, since a loaded machine can miss the moment
    /// in one of them.
    func testARebuiltExportIsNeverReadableByOthers() throws {
        let tracks = try makeTempDirectory(prefix: "owner_only")
        let request = try CombinedRecordingExportPlan.Request(
            stem: "a", folder: tracks,
            source: .rebuild(app: writeTrack("a_app.wav", in: tracks), mic: writeTrack("a_mic.wav", in: tracks), micDelay: 0),
        )
        let target = try makeTempDirectory(prefix: "owner_only").appendingPathComponent("a_mix.wav")
        let seen = OSAllocatedUnfairLock<Set<String>>(initialState: [])

        for _ in 0 ..< 10 {
            try CombinedRecordingExportWriter.write(request, to: target, mixTracks: { app, mic, output, delay in
                let modes = try Self.modesSeen(at: output, times: 1) {
                    try PipelineQueue.liveMixTracks(app, mic, output, delay)
                }
                seen.withLock { $0.formUnion(modes) }
            }, stagingFolder: { _ in throw CocoaError(.featureUnsupported) })
        }

        XCTAssertEqual(seen.withLock { $0 }, ["600"])
        XCTAssertEqual(try mode(of: target), 0o600)
    }

    /// The pipeline moves this file into the output folder as it is, and nothing
    /// on the way sets a mode, so the one it was created with is the one it keeps.
    func testTheEchoCancelledTrackIsReadableByItsOwnerOnly() async throws {
        let model = try requireLocalVQEModel()
        let dir = try makeTempDirectory(prefix: "owner_only")
        let output = dir.appendingPathComponent("cancelled.wav")
        _ = try await LocalVQECanceller(modelPath: model).cancelEcho(
            micURL: writeTrack("mic.wav", in: dir), referenceURL: writeTrack("app.wav", in: dir),
            outputURL: output, referenceLead: 0,
        )
        XCTAssertEqual(try mode(of: output), 0o600)
    }

    /// The output folder can be on another volume, where the move is a copy.
    func testAMoveToAnotherVolumeKeepsTheMode() throws {
        let track = try writeTrack("mic.wav", in: makeTempDirectory(prefix: "owner_only"))
        let target = try makeTempDirectory(prefix: "owner_only").appendingPathComponent("a_mic_16k.wav")
        try PipelineQueue.moveIntoPlace(track, to: target, asIfAcrossVolumes: true)
        XCTAssertEqual(try mode(of: target), 0o600)
    }

    private func writeTrack(_ name: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let rate = AudioConstants.targetSampleRate
        let samples = (0 ..< 20 * rate).map { Float($0 % 200) / 400 }
        try AudioMixer.saveWAV(samples: samples, sampleRate: rate, url: url)
        return url
    }

    // MARK: - The helper

    func testReplacesAnEarlierFileAndLeavesNothingElseBehind() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        let url = dir.appendingPathComponent("a.txt")
        try "earlier, longer text".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNotEqual(try mode(of: url), 0o600, "the earlier file was meant to be readable by others")

        try FileManager.default.writeForOwnerOnly("new", to: url)

        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new")
        XCTAssertEqual(try mode(of: url), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["a.txt"])
    }

    /// The marker tells Quick Look and TextEdit that a text file without a BOM
    /// is UTF-8. `String.write` sets it, a plain `Data` write does not.
    func testATextFileKeepsItsEncodingMarker() throws {
        let url = try makeTempDirectory(prefix: "owner_only").appendingPathComponent("a.txt")
        try FileManager.default.writeForOwnerOnly("für später", to: url)
        XCTAssertGreaterThan(getxattr(url.path, "com.apple.TextEncoding", nil, 0, 0, 0), 0)
    }

    /// A meeting title can make a file name as long as the file system allows,
    /// so the temporary file must not be named after it.
    func testAFileNameOfFullLengthIsWritten() throws {
        let url = try makeTempDirectory(prefix: "owner_only")
            .appendingPathComponent(String(repeating: "n", count: 255))
        try FileManager.default.writeForOwnerOnly(Data("x".utf8), to: url)
        XCTAssertEqual(try Data(contentsOf: url), Data("x".utf8))
    }

    /// The error is the one a plain write gives, because it ends up in front of
    /// the user, and nothing is left behind.
    func testAFolderThatRefusesTheFileGivesTheUsualError() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        try makeReadOnly(dir.path)
        let url = dir.appendingPathComponent("a.txt")
        XCTAssertThrowsError(try FileManager.default.writeForOwnerOnly("new", to: url)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission)
            XCTAssertTrue(error.localizedDescription.contains("a.txt"), error.localizedDescription)
        }
        XCTAssertThrowsError(
            try FileManager.default.writeForOwnerOnly("new", to: dir.appendingPathComponent("missing/a.txt")),
        ) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileNoSuchFile) }
    }

    /// A write that stops halfway, here at a file size limit, names the file
    /// the user knows and not the temporary one.
    func testAnErrorWhileFillingNamesTheRealFile() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        let url = dir.appendingPathComponent("a.txt")
        var before = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_FSIZE, &before), 0)
        let handler = signal(SIGXFSZ, SIG_IGN)
        var limit = before
        limit.rlim_cur = 64 << 20 // far above what the test log holds
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &limit), 0)
        defer {
            setrlimit(RLIMIT_FSIZE, &before)
            signal(SIGXFSZ, handler)
        }

        XCTAssertThrowsError(try FileManager.default.writeForOwnerOnly(Data(count: 65 << 20), to: url)) { error in
            XCTAssertEqual((error as NSError).userInfo[NSFilePathErrorKey] as? String, url.path)
            XCTAssertFalse("\(error)".contains("nosync"), "\(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    /// The temporary file has a name that iCloud Drive does not upload. Seen
    /// by listing the folder during writes, until it was there once.
    func testTheTemporaryFileIsNotSynced() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        let done = OSAllocatedUnfairLock(initialState: false)
        let ended = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while !done.withLock({ $0 }) {
                try? FileManager.default.writeForOwnerOnly(Data(count: 4 << 20), to: dir.appendingPathComponent("a"))
            }
            ended.signal()
        }
        var names: Set<String> = []
        let deadline = Date().addingTimeInterval(20)
        while names.isEmpty, Date() < deadline {
            names = try Set(FileManager.default.contentsOfDirectory(atPath: dir.path)).subtracting(["a"])
        }
        done.withLock { $0 = true }
        ended.wait()
        XCTAssertFalse(names.isEmpty, "never saw the temporary file")
        XCTAssertTrue(names.allSatisfy { $0.hasPrefix(".") && $0.hasSuffix(".nosync") }, "\(names)")
    }

    /// Something that cannot be replaced keeps its place, and the temporary
    /// file goes.
    func testAFailedReplacementLeavesNoTemporaryFile() throws {
        let dir = try makeTempDirectory(prefix: "owner_only")
        let taken = dir.appendingPathComponent("taken")
        try FileManager.default.createDirectory(at: taken, withIntermediateDirectories: true)
        XCTAssertThrowsError(try FileManager.default.writeForOwnerOnly("new", to: taken))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["taken"])
    }
}
