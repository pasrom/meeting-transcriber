@testable import Audio
import AudioTapLib
import AVFoundation
@testable import Core
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// A recording whose stop could not write its mix, on a full disk say, keeps
/// its audio until a later recovery has mixed it, and its user hears of it.
///
/// The disk is not filled here. A folder that sits where the app track belongs
/// makes the same write fail, every time until it is moved away.
@MainActor
final class FailedStopAudioTests: XCTestCase {
    private let stem = "20260311_140000"

    private func exists(_ suffix: String, in dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(stem + suffix).path)
    }

    private func blockTheAppTrack(in dir: URL) throws -> URL {
        let obstacle = dir.appendingPathComponent(stem + RecordingFileSuffix.app, isDirectory: true)
        try FileManager.default.createDirectory(at: obstacle, withIntermediateDirectories: true)
        return obstacle
    }

    private func makeLedger() throws -> ProcessedRecordingsLedger {
        try ProcessedRecordingsLedger(logDir: makeTempDirectory(prefix: "failed_stop_log"))
    }

    /// The far end of the call was deleted here: the recovery failed as the
    /// stop had, the cleanup right after it took the raw temp for litter, and
    /// the next recovery made a microphone-only recording. Each try costs a
    /// read of the whole track, so a launch makes one.
    func testTheAppAudioOfARecordingThatCannotBeMixedWaitsForTheNextRecovery() async throws {
        let dir = try makeTempDirectory(prefix: "failed_stop")
        let ledger = try makeLedger()
        try makeCrashedRecording(stem: stem, in: dir)
        let obstacle = try blockTheAppTrack(in: dir)

        let thisLaunch = FailedRecoveries { _ in 0 }
        let failed = await StagingRecoveryGate.recover(in: dir, seeding: ledger, failures: thisLaunch)

        XCTAssertEqual(failed, [stem])
        XCTAssertFalse(exists(RecordingFileSuffix.mix, in: dir), "test premise: the mix could not be written")
        XCTAssertTrue(exists(RecordingFileSuffix.appRaw, in: dir), "the only copy of the app audio was deleted")

        try FileManager.default.moveItem(at: obstacle, to: dir.appendingPathComponent("moved_away"))
        let failedAgain = await StagingRecoveryGate.recover(in: dir, seeding: ledger, failures: thisLaunch)

        XCTAssertEqual(failedAgain, [])
        XCTAssertFalse(exists(RecordingFileSuffix.mix, in: dir), "tried twice in one launch")
        XCTAssertTrue(exists(RecordingFileSuffix.appRaw, in: dir))

        let failedAfterALaunch = await StagingRecoveryGate.recover(in: dir, seeding: ledger, failures: FailedRecoveries())

        XCTAssertEqual(failedAfterALaunch, [])
        XCTAssertTrue(exists(RecordingFileSuffix.mix, in: dir))
        XCTAssertTrue(exists(RecordingFileSuffix.app, in: dir), "the recovered recording lost its app track")
        XCTAssertFalse(exists(RecordingFileSuffix.appRaw, in: dir), "a mixed recording needs its raw temp no more")
    }

    /// The usual reason is a full disk, so room on it is a reason to try again
    /// without a launch. The user has heard of the recording by then.
    func testAFailedRecoveryIsTriedAgainOnceTheDiskHasRoom() async throws {
        let dir = try makeTempDirectory(prefix: "failed_stop_room")
        let ledger = try makeLedger()
        try makeCrashedRecording(stem: stem, in: dir)
        let obstacle = try blockTheAppTrack(in: dir)
        let free = OSAllocatedUnfairLock(initialState: Int64(5000))
        let failures = FailedRecoveries { _ in free.withLock(\.self) }
        let first = await StagingRecoveryGate.recover(in: dir, seeding: ledger, failures: failures)
        XCTAssertEqual(first, [stem])

        free.withLock { $0 += FailedRecoveries.clearlyMoreBytes }
        let second = await StagingRecoveryGate.recover(in: dir, seeding: ledger, failures: failures)
        XCTAssertEqual(second, [], "reported twice in one launch")

        try FileManager.default.moveItem(at: obstacle, to: dir.appendingPathComponent("moved_away"))
        free.withLock { $0 += FailedRecoveries.clearlyMoreBytes - 1 }
        await StagingRecoveryGate.recover(in: dir, seeding: ledger, failures: failures)
        XCTAssertFalse(exists(RecordingFileSuffix.mix, in: dir), "the second try is what the space is compared with")

        free.withLock { $0 += 1 }
        await StagingRecoveryGate.recover(in: dir, seeding: ledger, failures: failures)
        XCTAssertTrue(exists(RecordingFileSuffix.mix, in: dir))
    }

    /// A crash and a relaunch within the age guard. The recovery leaves the
    /// recording alone because one of its tracks is fresh, and the cleanup
    /// judged the raw temp by its own age.
    func testTheRawTempOfARecordingTheRecoverySkippedStays() async throws {
        let dir = try makeTempDirectory(prefix: "failed_stop_relaunch")
        try makeCrashedRecording(stem: stem, in: dir, backdated: false)
        try backdate([dir.appendingPathComponent(stem + RecordingFileSuffix.appRaw)])

        let failed = try await StagingRecoveryGate.recover(in: dir, seeding: makeLedger())

        XCTAssertEqual(failed, [], "a recording that only has to wait did not fail")
        XCTAssertFalse(exists(RecordingFileSuffix.mix, in: dir), "test premise: the recovery skipped it")
        XCTAssertTrue(exists(RecordingFileSuffix.appRaw, in: dir))
    }

    /// One sample is audio. A temp with less, and one whose mix holds the
    /// whole recording, would otherwise stay for good. A mix without any audio
    /// is no such mix, and the marker of its recording stays for the recovery.
    func testTheCleanupRemovesOnlyRawTempsNobodyNeeds() throws {
        let dir = try makeTempDirectory(prefix: "failed_stop_cleanup")
        func temp(_ stem: String, samples: Int, extraBytes: Int = 0) throws -> URL {
            let url = dir.appendingPathComponent(stem + RecordingFileSuffix.appRaw)
            let bytes = samples * MemoryLayout<Float>.size + extraBytes
            try Data(repeating: 1, count: bytes).write(to: url)
            try backdate([url])
            return url
        }
        let oneSample = try temp("20260311_100000", samples: 1)
        let noSample = try temp("20260311_110000", samples: 0, extraBytes: 3)
        func mix(_ stem: String, samples: Int) throws {
            try AudioMixer.saveWAV(
                samples: [Float](repeating: 0.2, count: samples), sampleRate: 16000,
                url: dir.appendingPathComponent(stem + RecordingFileSuffix.mix),
            )
        }
        let mixed = try temp("20260311_120000", samples: 100)
        try mix("20260311_120000", samples: 100)
        let besideAnUnreadableMix = try temp("20260311_130000", samples: 100)
        try Data("mix".utf8).write(to: dir.appendingPathComponent("20260311_130000" + RecordingFileSuffix.mix))
        let besideAnEmptyMix = try temp("20260311_140000", samples: 100)
        try mix("20260311_140000", samples: 0)
        let markers = ["20260311_120000", "20260311_130000"].map { DualSourceRecorder.inProgressMarker(stem: $0, in: dir) }
        for marker in markers {
            try Data().write(to: marker)
        }
        try backdate(markers)

        DualSourceRecorder.cleanupTempFiles(recordingsDir: dir, reapMarkersWrittenBefore: Date())

        func left(_ files: [URL]) -> [Bool] {
            files.map { FileManager.default.fileExists(atPath: $0.path) }
        }
        XCTAssertEqual(left([oneSample, noSample, mixed, besideAnUnreadableMix, besideAnEmptyMix]), [true, false, false, true, true])
        XCTAssertEqual(left(markers), [false, true])
    }

    /// A power cut can leave a mix under its final name whose content never
    /// reached the disk. The recording of two seconds is mixed again, and the
    /// damaged mix goes only when the new one is complete.
    func testAMixThatDoesNotHoldItsRecordingIsMixedAgain() async throws {
        func wav(seconds: Double) throws -> Data {
            let url = try makeTempDirectory(prefix: "failed_stop_mix").appendingPathComponent("mix.wav")
            try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: Int(seconds * 16000)), sampleRate: 16000, url: url)
            return try Data(contentsOf: url)
        }
        let full = try wav(seconds: 2)
        let damaged: [(String, Data)] = try [
            ("empty", Data()), ("not a WAV", Data("mix".utf8)), ("without a frame", wav(seconds: 0)),
            ("short", wav(seconds: 1.5)), ("cut behind its header", full.prefix(full.count / 2)),
        ]
        for (label, bytes) in damaged {
            let dir = try makeTempDirectory(prefix: "failed_stop_damaged_mix")
            let ledger = try makeLedger()
            ledger.markProcessed(mixPath: dir)
            try makeCrashedRecording(stem: stem, in: dir)
            let mix = dir.appendingPathComponent(stem + RecordingFileSuffix.mix)
            try bytes.write(to: mix)
            let obstacle = try blockTheAppTrack(in: dir)
            let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "failed_stop_queue"), stagingDir: dir)

            let failed = await StagingRecoveryGate.recover(in: dir, seeding: ledger)
            let scanned = await queue.scanForOrphanedRecordings(recordingsDir: dir)

            XCTAssertEqual(failed, [stem], label)
            XCTAssertTrue(exists(RecordingFileSuffix.appRaw, in: dir), "\(label): the only complete copy was deleted")
            XCTAssertEqual(try Data(contentsOf: mix), bytes, "\(label): replaced by a mix that was not complete")
            XCTAssertTrue(scanned.isEmpty, "\(label): the damaged mix would be processed as the recording")

            try FileManager.default.moveItem(at: obstacle, to: dir.appendingPathComponent("moved_away"))
            await StagingRecoveryGate.recover(in: dir, seeding: ledger, failures: FailedRecoveries())

            XCTAssertEqual(AudioMixer.duration(of: mix), 2, label)
            XCTAssertFalse(exists(RecordingFileSuffix.appRaw, in: dir), label)
        }
    }

    /// The other side: every mix a stop makes counts, whatever its microphone
    /// did. A process that ended before the raw temp was deleted leaves both.
    func testTheMixOfAStopHoldsItsRecording() async throws {
        let twoSeconds = 32000
        let cases: [(label: String, legacy: Bool, mic: [Float], delay: TimeInterval)] = [
            ("no microphone", false, [], 0),
            ("muted", false, [Float](repeating: 0, count: twoSeconds), 0),
            ("microphone late", false, [Float](repeating: 0.1, count: twoSeconds), 0.7),
            ("app late", false, [Float](repeating: 0.1, count: twoSeconds), -0.7),
            ("microphone short", false, [Float](repeating: 0.1, count: 4800), 0),
            ("older temp", true, [], 0),
            ("older temp, muted", true, [Float](repeating: 0, count: twoSeconds), 0),
            ("older temp, microphone late", true, [Float](repeating: 0.1, count: twoSeconds), 0.3),
        ]
        for (label, legacy, mic, delay) in cases {
            let dir = try makeTempDirectory(prefix: "failed_stop_whole_mix")
            let temp = dir.appendingPathComponent(stem + (legacy ? RecordingFileSuffix.legacyAppRaw : RecordingFileSuffix.appRaw))
            try writeRawFloat32([Float](repeating: 0.3, count: legacy ? 2 * 48000 * 2 : twoSeconds), to: temp)
            let raw = try Data(contentsOf: temp)
            let micWav = dir.appendingPathComponent(stem + RecordingFileSuffix.mic)
            if !mic.isEmpty { try AudioMixer.saveWAV(samples: mic, sampleRate: 16000, url: micWav) }
            let rate = legacy ? 48000 : 16000
            let channels = legacy ? 2 : 1
            let start = Date(timeIntervalSince1970: 1_797_000_000)
            let mix = try DualSourceRecorder.buildRecording(
                from: AudioCaptureResult(
                    appAudioFileURL: temp, micAudioFileURL: mic.isEmpty ? nil : micWav,
                    actualSampleRate: rate, actualChannels: channels, micDelay: delay,
                ),
                recordingsDir: dir, timestamp: stem,
                recordingStartDate: start, recordingStopDate: start.addingTimeInterval(3),
                format: CaptureFormat(requestedChannels: channels, requestedRate: rate, targetRate: 16000),
            ).mixPath
            let made = try Data(contentsOf: mix)
            try raw.write(to: temp)
            try backdate([temp, mix])

            try await StagingRecoveryGate.recover(in: dir, seeding: makeLedger())

            XCTAssertEqual(try Data(contentsOf: mix), made, "\(label): a complete mix was made again")
            XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path), label)
        }
    }

    /// The system can take a part of a track and report no error. The mix then
    /// counted as finished, and the raw temp it was made from was deleted.
    func testATrackThatWasOnlyWrittenInPartIsAnError() throws {
        let url = try makeTempDirectory(prefix: "failed_stop_short").appendingPathComponent("track.wav")
        for landed in [0, 7000] {
            XCTAssertThrowsError(
                try AudioMixer.saveWAV(
                    samples: [Float](repeating: 0.2, count: 16000), sampleRate: 16000, url: url,
                ) { file, buffer in
                    buffer.frameLength = AVAudioFrameCount(landed)
                    if landed > 0 { try file.write(from: buffer) }
                },
            ) { error in
                guard case AudioMixerError.writeCutShort(landed, of: 16000) = error else {
                    return XCTFail("unexpected error: \(error)")
                }
                XCTAssertEqual(error.localizedDescription, "Not all of the audio could be written. The disk may be full.")
            }
        }
    }

    /// The other side: the system holds the end of a large write back until
    /// the file is closed, which is no short write. The sizes around that.
    func testATrackThatWasWrittenInFullIsNoError() throws {
        let url = try makeTempDirectory(prefix: "failed_stop_full").appendingPathComponent("track.wav")
        for frames in [0, 1, 4096, 4097, 8191, 8192, 21384, 1_477_803] {
            try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: frames), sampleRate: 16000, url: url)
            XCTAssertEqual(try AVAudioFile(forReading: url).length, AVAudioFramePosition(frames))
        }
    }

    /// The sidecar is written before the mix, so a mix that never came leaves
    /// one behind. It goes when the audio is gone, whoever took it, and as long
    /// as one track is left the next recovery needs it.
    func testASidecarGoesOnlyOnceItsAudioIsGone() throws {
        let dir = try makeTempDirectory(prefix: "failed_stop_sidecar")
        var sidecars: [String: URL] = [:]
        func leave(_ name: String, _ stem: String, beside track: String?, backdated: Bool = true) throws {
            let sidecar = dir.appendingPathComponent(stem + RecordingSidecar.recordingFilenameSuffix)
            try Data("{}".utf8).write(to: sidecar)
            if backdated { try backdate([sidecar]) }
            if let track { try Data(repeating: 1, count: 100).write(to: dir.appendingPathComponent(stem + track)) }
            sidecars[name] = sidecar
        }
        try leave("mic", "20260311_100000", beside: RecordingFileSuffix.mic)
        try leave("app", "20260311_110000", beside: RecordingFileSuffix.app)
        try leave("raw", "20260311_120000", beside: RecordingFileSuffix.appRaw)
        try leave("older raw", "20260311_130000", beside: RecordingFileSuffix.legacyAppRaw)
        try leave("mix", "20260311_140000", beside: RecordingFileSuffix.mix)
        try leave("nothing", "20260311_150000", beside: nil)
        try leave("just written", "20260311_160000", beside: nil, backdated: false)

        DualSourceRecorder.cleanupTempFiles(recordingsDir: dir)

        let gone = sidecars.filter { !FileManager.default.fileExists(atPath: $0.value.path) }.map(\.key)
        XCTAssertEqual(gone, ["nothing"])
    }

    /// An owner-only write that a crash cut off just before its rename leaves
    /// its hidden file, which can hold a title and participants. Nothing else
    /// is taken for one, and a write that may still be going on is left alone.
    func testWhatACutOffWriteLeftBehindGoesFromTheAppsFolders() async throws {
        let ledger = try makeLedger()
        let folders = try [
            makeTempDirectory(prefix: "failed_stop_cut_write"), ledger.logDir, makeTempDirectory(prefix: "failed_stop_data"),
        ]
        func recover(requestedAt: Date) async {
            await StagingRecoveryGate.recover(
                in: folders[0], seeding: ledger, otherOwnFolders: [folders[2]], requestedAt: requestedAt,
            )
        }
        let lastWeek = Date(timeIntervalSinceNow: -7 * 86400)
        let id = UUID().uuidString
        let others = [
            ".\(UUID().uuidString.lowercased()).nosync", ".\(id)", "\(id).nosync", ".\(id).tmp", ".a\(id).nosync",
            ".\(id).nosync.nosync", ".notes.nosync", ".DS_Store",
        ]
        let leftover = ".\(id).nosync"
        let fresh = ".\(UUID().uuidString).nosync"
        let folderOfThatName = ".\(UUID().uuidString).nosync"
        let linkOfThatName = ".\(UUID().uuidString).nosync"
        for folder in folders {
            for name in others + [leftover, fresh] {
                try Data("{}".utf8).write(to: folder.appendingPathComponent(name))
            }
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent(folderOfThatName), withIntermediateDirectories: false,
            )
            // Dated itself, not through it, and to an old file: only being a
            // link keeps it.
            let link = folder.appendingPathComponent(linkOfThatName)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent(others[0]))
            var linkDate = URLResourceValues()
            linkDate.contentModificationDate = lastWeek
            var datedLink = link
            try datedLink.setResourceValues(linkDate)
            for name in others + [leftover, folderOfThatName] {
                try FileManager.default.setAttributes(
                    [.modificationDate: lastWeek], ofItemAtPath: folder.appendingPathComponent(name).path,
                )
            }
        }
        func gone() -> [[String]] {
            folders.map { folder in
                (others + [leftover, fresh, folderOfThatName, linkOfThatName]).filter { name in
                    (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)) == nil
                }
            }
        }

        await recover(requestedAt: lastWeek.addingTimeInterval(10))
        XCTAssertEqual(gone(), [[], [], []], "written ten seconds before the recovery was asked for")

        // Asked for a minute from now, so the fresh one is past the age guard
        // and only being younger than this process keeps it.
        await recover(requestedAt: Date(timeIntervalSinceNow: 60))
        XCTAssertEqual(gone(), [[leftover], [leftover], [leftover]])
    }

    /// The recovery of the app's queue looks through the folder with the token.
    func testTheAppsRecoveryAlsoCleansItsDataFolder() async throws {
        let dataDir = try makeTempDirectory(prefix: "failed_stop_token")
        let leftover = dataDir.appendingPathComponent(".\(UUID().uuidString).nosync")
        try Data("token".utf8).write(to: leftover)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -7 * 86400)], ofItemAtPath: leftover.path,
        )
        let queue = try PipelineQueue(
            logDir: makeTempDirectory(prefix: "failed_stop_log"), stagingDir: makeTempDirectory(prefix: "failed_stop_staging"),
        )

        PipelineController.QueueEnvironment.stagingRecovery(dataDir: dataDir)(queue)

        await waitFor({ !FileManager.default.fileExists(atPath: leftover.path) }, timeout: .seconds(10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
    }

    /// A recording with nothing in it cannot be recovered either, and that is
    /// no loss to report.
    func testARecordingWithoutAudioIsNotReportedAsFailed() async throws {
        let dir = try makeTempDirectory(prefix: "failed_stop_empty")
        let temp = dir.appendingPathComponent(stem + RecordingFileSuffix.appRaw)
        try Data().write(to: temp)
        try backdate([temp])

        let failed = try await StagingRecoveryGate.recover(in: dir, seeding: makeLedger())

        XCTAssertEqual(failed, [])
        XCTAssertFalse(exists(RecordingFileSuffix.appRaw, in: dir))
    }

    /// A temp that can never be mixed is retried at every launch and never
    /// deleted, so somebody has to be told that it is there. Once: a watch
    /// start builds a queue too, and its recovery leaves the recording alone.
    func testAFailedRecoveryIsReportedOncePerLaunch() async throws {
        let logDir = try makeTempDirectory(prefix: "failed_stop_report")
        var environment = IsolatedQueueEnvironment.make(logDir: logDir)
        environment.recoverStagedRecordings = PipelineController.QueueEnvironment.production.recoverStagedRecordings
        let staging = environment.stagingDir
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try makeCrashedRecording(stem: stem, in: staging)
        let obstacle = try blockTheAppTrack(in: staging)
        let notifier = RecordingNotifier()
        let engine = MockEngine()
        let controller = PipelineController(
            settings: AppSettings(defaults: InMemoryDefaults()), notifier: notifier, queueEnvironment: environment,
        )
        controller.activate { engine }

        controller.rebuild()
        await waitFor({ !notifier.calls.isEmpty }, timeout: .seconds(10))
        try FileManager.default.moveItem(at: obstacle, to: staging.appendingPathComponent("moved_away"))
        try makeCrashedRecording(stem: "20260311_150000", in: staging)
        controller.rebuild()
        // The job of the other recording comes from the second recovery, which
        // reports what failed before it looks for jobs.
        await waitFor({ !controller.queue.jobs.isEmpty }, timeout: .seconds(10))

        XCTAssertEqual(controller.queue.jobs.map(\.mixPath?.lastPathComponent), ["20260311_150000_mix.wav"])
        XCTAssertFalse(exists(RecordingFileSuffix.mix, in: staging), "tried twice in one launch")
        // The other recording's job may fail and say so as well.
        let reports = notifier.calls.filter { $0.title == "Recording not recovered" }
        XCTAssertEqual(reports.count, 1)
        let body = try XCTUnwrap(reports.first?.body)
        XCTAssertTrue(body.contains(stem), body)
        XCTAssertTrue(body.contains(staging.path), body)
    }
}
