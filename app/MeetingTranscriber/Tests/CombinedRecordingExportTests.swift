@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// "Export Combined Recording" end to end on files: the picked tracks and
/// sidecar of a recording whose mix was taken away come back as that mix,
/// sample for sample; what cannot be rebuilt is refused with its reason; a
/// cut-off or cancelled export leaves nothing under the chosen name.
@MainActor
final class CombinedRecordingExportTests: XCTestCase {
    private let stem = "20260311_140000"
    private let format = CaptureFormat(requestedChannels: 1, requestedRate: 16000, targetRate: 16000)
    private typealias FakePanels = FakeCombinedRecordingExportPanels

    // MARK: - Bit-exact

    /// The mic after the app, as the recorder writes it.
    func testAnExportEqualsTheMixTheRecorderWroteWithAPositiveDelay() async throws {
        let recording = try record(micDelay: 0.3)
        XCTAssertEqual(recording.delay, 0.3, "test premise: a positive delay reaches the sidecar")
        try await assertExportEqualsTheKeptMix(recording)
    }

    func testAnExportEqualsTheMixTheRecorderWroteWithNoDelay() async throws {
        try await assertExportEqualsTheKeptMix(record(micDelay: 0))
    }

    /// The recorder normalises a mic lead to zero; a sidecar of an earlier
    /// build may still carry a negative delay, which shifts the app track.
    func testAnExportEqualsAMixMadeWithANegativeDelay() async throws {
        try await assertExportEqualsTheKeptMix(mixByHand(delay: -0.25))
    }

    // MARK: - Refusals and the mix still there

    func testAnExportWithoutASidecarIsRefusedWithAReason() async throws {
        let recording = try record(micDelay: 0.3)
        try FileManager.default.removeItem(at: recording.sidecar)
        try keepMixAside(recording)
        let panels = try FakePanels(picked: [recording.app, recording.mic], destination: destination())
        let export = CombinedRecordingExport()

        await export.run(panels: panels, outputFolder: self.outputFolder(of: recording))?.value

        XCTAssertEqual(export.state, .refused(CombinedRecordingExportPlan.Refusal.noSidecar(stem: stem).message))
        XCTAssertEqual(panels.suggestedNames.count, 0, "refused before the save panel")
        XCTAssertFalse(export.isExporting)
    }

    /// A sidecar that is there but does not read is refused alike, never
    /// taken as a delay of zero.
    func testAnExportWithAnUnreadableSidecarIsRefused() async throws {
        let recording = try record(micDelay: 0.3)
        try Data("{".utf8).write(to: recording.sidecar)
        try keepMixAside(recording)
        let export = CombinedRecordingExport()
        let target = try destination()

        await export.run(
            panels: FakePanels(picked: [recording.app, recording.mic], destination: target),
            outputFolder: self.outputFolder(of: recording),
        )?.value

        XCTAssertEqual(export.state, .refused(CombinedRecordingExportPlan.Refusal.noSidecar(stem: stem).message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    /// The sidecar a re-import goes by: a record-only `_meta.json` before
    /// the `_recording.json`.
    func testTheExportTakesTheDelayOfTheSidecarAReimportReads() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        let meta = recording.sidecar.deletingLastPathComponent().appendingPathComponent(stem + RecordingSidecar.filenameSuffix)
        try RecordingSidecar(
            title: "Weekly Sync", appName: "Teams", startedAt: Date(), stoppedAt: Date(), participants: [],
            micDelaySeconds: 0.5, trigger: .manual, mixFilename: "\(stem)_mix.wav",
            appFilename: recording.app.lastPathComponent, micFilename: recording.mic.lastPathComponent,
        ).write(to: meta)
        let delays = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let export = CombinedRecordingExport { _, _, output, delay in
            delays.withLock { $0.append(delay) }
            try Data().write(to: output)
        }

        let target = try destination()
        await export.run(
            panels: FakePanels(picked: [recording.app, recording.mic], destination: target),
            outputFolder: self.outputFolder(of: recording),
        )?.value

        XCTAssertEqual(delays.withLock { $0 }, [0.5])
    }

    /// A recording that still has its mix gets a copy of it, whatever the
    /// tracks would rebuild.
    func testARecordingThatStillHasItsMixGetsACopy() async throws {
        let recording = try record(micDelay: 0.3)
        let target = try destination()
        let export = CombinedRecordingExport { _, _, _, _ in XCTFail("no rebuild while the mix is there") }

        await export.run(
            panels: FakePanels(picked: [recording.app, recording.mic], destination: target),
            outputFolder: self.outputFolder(of: recording),
        )?.value

        XCTAssertEqual(export.state, .saved(target))
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: recording.mix))
    }

    func testADestinationInTheRecordingsFolderIsRefused() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        let inside = recording.app.deletingLastPathComponent().appendingPathComponent("copy_mix.wav")
        let export = CombinedRecordingExport()

        await export.run(
            panels: FakePanels(picked: [recording.app, recording.mic], destination: inside),
            outputFolder: self.outputFolder(of: recording),
        )?.value

        XCTAssertEqual(export.state, .refused(CombinedRecordingExportPlan.Refusal.insideRecordingsFolder.message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inside.path))
    }

    // MARK: - Cut off, cancelled, off the main actor

    /// The mixer writes part of a file and fails: nothing under the chosen
    /// name, an earlier file there unchanged, no staging folder left beside.
    func testACutOffExportLeavesNoFileUnderTheChosenName() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        let target = try destination()
        let earlier = Data("earlier".utf8)
        try earlier.write(to: target)
        let before = try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)
        let export = CombinedRecordingExport { _, _, output, _ in
            try Data(repeating: 1, count: 4096).write(to: output)
            throw CocoaError(.fileWriteOutOfSpace)
        }

        await export.run(
            panels: FakePanels(picked: [recording.app, recording.mic], destination: target),
            outputFolder: self.outputFolder(of: recording),
        )?.value

        guard case .failed = export.state else {
            XCTFail("state \(export.state)")
            return
        }
        XCTAssertEqual(try Data(contentsOf: target), earlier, "the earlier file stays as it was")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path), before)
    }

    /// A cancel while the rebuild runs: it finishes, is discarded, and the
    /// chosen name stays free.
    func testACancelledExportLeavesNoFile() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        let target = try destination()
        let started = expectation(description: "rebuild started")
        let release = DispatchSemaphore(value: 0)
        let export = CombinedRecordingExport { app, mic, output, delay in
            started.fulfill()
            release.wait()
            try PipelineQueue.liveMixTracks(app, mic, output, delay)
        }

        let task = export.run(
            panels: FakePanels(picked: [recording.app, recording.mic], destination: target),
            outputFolder: self.outputFolder(of: recording),
        )
        await fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(export.state, .exporting(name: target.lastPathComponent))
        export.cancel()
        XCTAssertEqual(export.state, .cancelling(name: target.lastPathComponent), "said at once, while the rebuild runs on")
        release.signal()
        await task?.value

        XCTAssertEqual(export.state, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testTheRebuildRunsOffTheMainActorWithTheRecordedDelay() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        struct Call {
            let onMain: Bool
            let delay: TimeInterval
        }
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        let export = CombinedRecordingExport { app, mic, output, delay in
            calls.withLock { $0.append(Call(onMain: Thread.isMainThread, delay: delay)) }
            try PipelineQueue.liveMixTracks(app, mic, output, delay)
        }

        let target = try destination()
        await export.run(
            panels: FakePanels(picked: [recording.app, recording.mic], destination: target),
            outputFolder: self.outputFolder(of: recording),
        )?.value

        XCTAssertEqual(calls.withLock { $0.map(\.onMain) }, [false])
        XCTAssertEqual(calls.withLock { $0.map(\.delay) }, [0.3])
    }

    /// A new export clears the last one's line as it starts.
    func testANewExportClearsTheLastStatus() async throws {
        let export = CombinedRecordingExport()
        let folder = try makeTempDirectory(prefix: "export_status")
        let none = FakePanels(picked: [folder.appendingPathComponent("notes.md")], destination: nil)
        await export.run(panels: none, outputFolder: folder)?.value
        XCTAssertEqual(export.state, .refused(CombinedRecordingExportPlan.Refusal.notARecording.message))

        let task = export.run(panels: none, outputFolder: folder)
        XCTAssertEqual(export.state, .idle)
        await task?.value
    }

    /// A mix that is a link is exported as the file it points at, not as a
    /// second link.
    func testAMixThatIsALinkIsExportedAsItsFile() async throws {
        let recording = try record(micDelay: 0.3)
        let real = try keepMixAside(recording)
        try FileManager.default.createSymbolicLink(at: recording.mix, withDestinationURL: real)
        let target = try destination()

        await CombinedRecordingExport().run(
            panels: FakePanels(picked: [recording.mix], destination: target),
            outputFolder: self.outputFolder(of: recording),
        )?.value

        let type = try FileManager.default.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType
        XCTAssertEqual(type, .typeRegular)
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: real))
    }

    /// A folder under the mix's name is no combined file: the tracks are
    /// rebuilt instead of the folder being copied.
    func testAFolderNamedLikeTheMixIsNotCopied() async throws {
        let recording = try record(micDelay: 0.3)
        let kept = try keepMixAside(recording)
        try FileManager.default.createDirectory(at: recording.mix, withIntermediateDirectories: false)
        let target = try destination()
        let export = CombinedRecordingExport()

        await export.run(
            panels: FakePanels(picked: [recording.app, recording.mic], destination: target),
            outputFolder: self.outputFolder(of: recording),
        )?.value

        XCTAssertEqual(export.state, .saved(target))
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: kept), "rebuilt from the tracks")
    }

    /// A mix a crash left at zero bytes is no combined file: the tracks
    /// are rebuilt instead of the empty file being copied.
    func testAnEmptyMixIsNotCopied() async throws {
        let recording = try record(micDelay: 0.3)
        let kept = try keepMixAside(recording)
        try Data().write(to: recording.mix)
        // Found beside the picked tracks, and picked itself.
        for picked in [[recording.app, recording.mic], [recording.app, recording.mic, recording.sidecar, recording.mix]] {
            let target = try destination()
            let export = CombinedRecordingExport()

            await export.run(
                panels: FakePanels(picked: picked, destination: target),
                outputFolder: self.outputFolder(of: recording),
            )?.value

            XCTAssertEqual(export.state, .saved(target), "\(picked.count) picked")
            XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: kept), "rebuilt from the tracks, \(picked.count) picked")
        }
    }

    /// The output folder is read again after the save panel: switched while
    /// the panels were open, its recordings folder is the one refused.
    func testAnOutputFolderSwitchedDuringThePanelsIsTheOneRefused() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        let newRecordings = try recordingsFolder()
        var current = outputFolder(of: recording)
        let inside = newRecordings.appendingPathComponent("x_mix.wav")
        let panels = FakePanels(picked: [recording.app, recording.mic], destination: inside)
        panels.onChooseDestination = { current = newRecordings.deletingLastPathComponent() }
        let export = CombinedRecordingExport()

        await export.run(panels: panels, outputFolder: current)?.value

        XCTAssertEqual(export.state, .refused(CombinedRecordingExportPlan.Refusal.insideRecordingsFolder.message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inside.path))
    }

    /// The output folder's scope is held around the plan and around the
    /// write, on the output folder itself, and for the write on the folder the
    /// plan found the tracks under, not on one switched while the save panel
    /// was open.
    func testTheWriteHoldsThePlansScopeWhenTheOutputFolderChanges() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let scope = SecurityScopeAccess(
            start: { url in events.withLock { $0.append("start \(url.path)") }
                return true
            },
            stop: { url in events.withLock { $0.append("stop \(url.path)") } },
        )
        let export = CombinedRecordingExport(mixTracks: { app, mic, output, delay in
            events.withLock { $0.append("mix") }
            try Self.writeSomeBytes(app, mic, output, delay)
        }, securityScope: scope)
        let planned = outputFolder(of: recording)
        let switched = try recordingsFolder().deletingLastPathComponent()
        var current = planned
        let target = try destination()
        let panels = FakePanels(picked: [recording.app, recording.mic], destination: target)
        panels.onChooseDestination = { current = switched }

        await export.run(panels: panels, outputFolder: current)?.value

        XCTAssertEqual(export.state, .saved(target))
        let path = planned.path
        XCTAssertEqual(events.withLock { $0 }, ["start \(path)", "stop \(path)", "start \(path)", "mix", "stop \(path)"])
    }

    /// A recording picked from neither output folder, and the output folder
    /// switched during the save panel: the recordings folder of the one the
    /// plan was made under is refused too.
    func testThePlansRecordingsFolderIsRefusedAfterASwitch() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        let planned = try recordingsFolder().deletingLastPathComponent()
        let switched = try recordingsFolder().deletingLastPathComponent()
        var current = planned
        let inside = CombinedRecordingExportPlan.recordingsFolder(of: planned).appendingPathComponent("x_mix.wav")
        let panels = FakePanels(picked: [recording.app, recording.mic], destination: inside)
        panels.onChooseDestination = { current = switched }
        let export = CombinedRecordingExport()

        await export.run(panels: panels, outputFolder: current)?.value

        XCTAssertEqual(export.state, .refused(CombinedRecordingExportPlan.Refusal.insideRecordingsFolder.message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inside.path))
    }

    /// A second run while one is going is not started.
    func testOneExportAtATime() async throws {
        let recording = try record(micDelay: 0.3)
        try keepMixAside(recording)
        let release = DispatchSemaphore(value: 0)
        let export = CombinedRecordingExport { _, _, output, _ in
            release.wait()
            try Data().write(to: output)
        }
        let panels = try FakePanels(picked: [recording.app, recording.mic], destination: destination())

        let first = export.run(panels: panels, outputFolder: self.outputFolder(of: recording))
        let second = export.run(panels: panels, outputFolder: self.outputFolder(of: recording))
        XCTAssertNil(second)
        // Twice: without the guard a second export would wait here too.
        release.signal()
        release.signal()
        await first?.value
        await second?.value
        XCTAssertEqual(panels.foldersOffered.count, 1)
    }

    // MARK: - Helpers

    /// A mixer for tests that need a write to succeed, not a real mix.
    nonisolated private static let writeSomeBytes: PipelineQueue.MixTracks = { _, _, output, _ in
        try Data(repeating: 1, count: 64).write(to: output)
    }

    private struct Recording {
        let mix: URL
        let app: URL
        let mic: URL
        let sidecar: URL
        let delay: TimeInterval
    }

    private func bursts(seed: UInt64) -> [Float] {
        EchoTestAudio.gatedBursts(seconds: 3, rate: 16000, channels: 1, seed: seed)
    }

    /// `<output>/recordings`, as the relocation leaves a recording.
    private func recordingsFolder() throws -> URL {
        let folder = try makeTempDirectory(prefix: "export_out").appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func outputFolder(of recording: Recording) -> URL {
        recording.app.deletingLastPathComponent().deletingLastPathComponent()
    }

    private func destination() throws -> URL {
        try makeTempDirectory(prefix: "export_dest").appendingPathComponent("\(stem)_mix.wav")
    }

    /// A recording built by `buildRecording` from two synthetic tracks, its
    /// sidecar written as the watch loop writes it, all moved into a
    /// recordings folder.
    private func record(micDelay: TimeInterval) throws -> Recording {
        let dir = try makeTempDirectory(prefix: "export_record")
        let appTmp = dir.appendingPathComponent("\(stem)\(RecordingFileSuffix.appRaw)")
        try writeRawFloat32(bursts(seed: 1), to: appTmp)
        let micWav = dir.appendingPathComponent("\(stem)\(RecordingFileSuffix.mic)")
        try AudioMixer.saveWAV(samples: bursts(seed: 2), sampleRate: 16000, url: micWav)
        let result = try DualSourceRecorder.buildRecording(
            from: AudioCaptureResult(
                appAudioFileURL: appTmp, micAudioFileURL: micWav,
                actualSampleRate: 16000, actualChannels: 1, micDelay: micDelay,
            ),
            recordingsDir: dir, timestamp: stem, recordingStartDate: Date(timeIntervalSince1970: 1000), format: format,
        )
        RecordingSidecar.writeRecordingSidecar(
            for: result, title: MeetingTitle(text: "Weekly Sync", origin: .meeting), appName: "Teams", trigger: .auto, participants: [],
        )
        let sidecar = try XCTUnwrap(RecordingSidecar.recordingSidecarURL(besideMix: result.mixPath))
        let folder = try recordingsFolder()
        func move(_ url: URL) throws -> URL {
            let target = folder.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        let moved = try move(sidecar)
        return try Recording(
            mix: move(result.mixPath), app: move(XCTUnwrap(result.appPath)), mic: move(XCTUnwrap(result.micPath)),
            sidecar: moved, delay: XCTUnwrap(RecordingSidecar.read(from: moved)).micDelaySeconds,
        )
    }

    /// Two tracks and their mix by `AudioMixer.mix` with `delay`, for a delay
    /// the recorder no longer writes.
    private func mixByHand(delay: TimeInterval) throws -> Recording {
        let folder = try recordingsFolder()
        let app = folder.appendingPathComponent("\(stem)\(RecordingFileSuffix.app)")
        let mic = folder.appendingPathComponent("\(stem)\(RecordingFileSuffix.mic)")
        let mix = folder.appendingPathComponent("\(stem)\(RecordingFileSuffix.mix)")
        try AudioMixer.saveWAV(samples: bursts(seed: 3), sampleRate: 16000, url: app)
        try AudioMixer.saveWAV(samples: bursts(seed: 4), sampleRate: 16000, url: mic)
        try AudioMixer.mix(appAudioPath: app, micAudioPath: mic, outputPath: mix, micDelay: delay)
        let sidecar = try RecordingSidecar.writeTestRecordingSidecar(besideMix: mix, micDelay: delay)
        return Recording(mix: mix, app: app, mic: mic, sidecar: sidecar, delay: delay)
    }

    /// Move the mix out of the recording, as "Keep combined recording" off
    /// leaves it, and return where it went.
    @discardableResult
    private func keepMixAside(_ recording: Recording) throws -> URL {
        let kept = try makeTempDirectory(prefix: "export_kept").appendingPathComponent(recording.mix.lastPathComponent)
        try FileManager.default.moveItem(at: recording.mix, to: kept)
        return kept
    }

    /// A FLAC copy of a WAV track as the compactor makes it, in place of it.
    private func compress(_ wav: URL) throws {
        let target = try compressedTrack(wav)
        let partial = KeptRecordingCompressor.partialURL(for: target)
        try KeptRecordingCompressor().prepare(source: wav, partial: partial)
        try FileManager.default.moveItem(at: partial, to: target)
        try FileManager.default.removeItem(at: wav)
    }

    /// Export from the WAV tracks, then from FLAC tracks picked by the
    /// sidecar alone, and compare each export with the mix kept aside: the
    /// same samples, length, rate and channel count, and the same bytes.
    private func assertExportEqualsTheKeptMix(
        _ recording: Recording, file: StaticString = #filePath, line: UInt = #line,
    ) async throws {
        let kept = try keepMixAside(recording)
        let fromWAV = try destination()
        let wavPanels = FakePanels(picked: [recording.app, recording.mic], destination: fromWAV)
        let export = CombinedRecordingExport()
        await export.run(panels: wavPanels, outputFolder: self.outputFolder(of: recording))?.value
        XCTAssertEqual(export.state, .saved(fromWAV), "WAV tracks", file: file, line: line)
        XCTAssertEqual(wavPanels.suggestedNames, ["\(stem)_mix.wav"], file: file, line: line)
        XCTAssertNoThrow(try KeptRecordingCompressor().verify(fromWAV, matches: kept), "WAV tracks", file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fromWAV), try Data(contentsOf: kept), "WAV tracks", file: file, line: line)

        try compress(recording.app)
        try compress(recording.mic)
        let fromFLAC = try destination()
        await export.run(
            panels: FakePanels(picked: [recording.sidecar], destination: fromFLAC),
            outputFolder: self.outputFolder(of: recording),
        )?.value
        XCTAssertEqual(export.state, .saved(fromFLAC), "FLAC tracks", file: file, line: line)
        XCTAssertNoThrow(try KeptRecordingCompressor().verify(fromFLAC, matches: kept), "FLAC tracks", file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fromFLAC), try Data(contentsOf: kept), "FLAC tracks", file: file, line: line)
    }
}
