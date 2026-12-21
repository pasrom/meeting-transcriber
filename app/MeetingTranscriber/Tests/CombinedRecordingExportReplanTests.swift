@testable import Audio
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// "Export Combined Recording" when the recording changes while its save
/// panel is open: the compactor converting a track or the mix to FLAC, or
/// "Keep combined recording" removing the mix. The write plans again and
/// follows what is there; what it can no longer export is refused with a
/// reason. Each change is made from the fake save panel's hook, so it lands
/// between the first plan and the write.
@MainActor
final class CombinedRecordingExportReplanTests: XCTestCase {
    private let stem = "20260311_140000"

    private struct Recording {
        let mix: URL
        let app: URL
        let mic: URL
    }

    /// Two synthetic tracks in `<output>/recordings`, their mix as
    /// `AudioMixer.mix` makes it with a delay, and a sidecar with that delay:
    /// what a rebuild with the sidecar's delay gives back sample for sample.
    private func record() throws -> Recording {
        let folder = try makeTempDirectory(prefix: "replan_out").appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let app = folder.appendingPathComponent("\(stem)\(RecordingFileSuffix.app)")
        let mic = folder.appendingPathComponent("\(stem)\(RecordingFileSuffix.mic)")
        let mix = folder.appendingPathComponent("\(stem)\(RecordingFileSuffix.mix)")
        try AudioMixer.saveWAV(samples: EchoTestAudio.gatedBursts(seconds: 3, rate: 16000, channels: 1, seed: 1), sampleRate: 16000, url: app)
        try AudioMixer.saveWAV(samples: EchoTestAudio.gatedBursts(seconds: 3, rate: 16000, channels: 1, seed: 2), sampleRate: 16000, url: mic)
        try AudioMixer.mix(appAudioPath: app, micAudioPath: mic, outputPath: mix, micDelay: 0.3)
        try RecordingSidecar.writeTestRecordingSidecar(besideMix: mix, micDelay: 0.3)
        return Recording(mix: mix, app: app, mic: mic)
    }

    private func outputFolder(of recording: Recording) -> URL {
        recording.app.deletingLastPathComponent().deletingLastPathComponent()
    }

    private func destination() throws -> URL {
        try makeTempDirectory(prefix: "replan_dest").appendingPathComponent("\(stem)_mix.wav")
    }

    /// Move the mix out of the recording, as "Keep combined recording" off
    /// removes it, and return where it went.
    @discardableResult
    private func keepMixAside(_ recording: Recording) throws -> URL {
        let kept = try makeTempDirectory(prefix: "replan_kept").appendingPathComponent(recording.mix.lastPathComponent)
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

    /// The save panel does not hold the app, so the compactor can convert a
    /// track while it is open: the plan named `_app.wav`, the write finds
    /// `_app.flac`. The export reads the FLAC beside and still equals the
    /// mix, instead of failing on the WAV it was planned with.
    func testATrackConvertedWhileTheSavePanelIsOpenIsRebuiltFromItsFLAC() async throws {
        let recording = try record()
        let kept = try keepMixAside(recording)
        let target = try destination()
        let read = OSAllocatedUnfairLock<[String]>(initialState: [])
        let (state, _) = await export(recording, to: target, mixTracks: { app, mic, output, delay in
            read.withLock { $0 = [app.pathExtension, mic.pathExtension] }
            try PipelineQueue.liveMixTracks(app, mic, output, delay)
        }, changingItWith: {
            // The first plan has run by now and could only have named the
            // WAV tracks, the only ones there.
            XCTAssertTrue(FileManager.default.fileExists(atPath: recording.app.path), "test premise: planned from WAV")
            try self.compress(recording.app)
            try self.compress(recording.mic)
        })

        XCTAssertEqual(state, .saved(target))
        XCTAssertEqual(read.withLock { $0 }, ["flac", "flac"], "rebuilt from the FLAC tracks found at the write")
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: kept))
    }

    /// "Keep combined recording" off can remove the mix the plan was going
    /// to copy while the save panel is open: the write rebuilds it from the
    /// tracks with the sidecar's delay, which gives the removed file back.
    func testAMixRemovedWhileTheSavePanelIsOpenIsRebuiltFromTheTracks() async throws {
        let recording = try record()
        var aside: URL?
        let target = try destination()
        let rebuilt = OSAllocatedUnfairLock(initialState: 0)
        let (state, _) = await export(recording, to: target, mixTracks: { app, mic, output, delay in
            rebuilt.withLock { $0 += 1 }
            try PipelineQueue.liveMixTracks(app, mic, output, delay)
        }, changingItWith: { aside = try self.keepMixAside(recording) })

        XCTAssertEqual(state, .saved(target))
        XCTAssertEqual(rebuilt.withLock { $0 }, 1, "rebuilt, since the mix it planned to copy is gone")
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: XCTUnwrap(aside)))
    }

    /// Everything gone by the time the write starts: refused with the reason
    /// the plan gives, not failed with an error about an unreadable file.
    func testARecordingRemovedWhileTheSavePanelIsOpenIsRefusedWithThePlansReason() async throws {
        let recording = try record()
        try keepMixAside(recording)
        let target = try destination()
        let (state, _) = await export(recording, to: target, mixTracks: Self.neverMixes) {
            try FileManager.default.removeItem(at: recording.app)
            try FileManager.default.removeItem(at: recording.mic)
        }

        XCTAssertEqual(state, .refused(CombinedRecordingExportPlan.Refusal.oneTrack(stem: stem).message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    /// The mix converted to FLAC while the save panel, which named the file
    /// `_mix.wav`, is open: a FLAC stream under a `.wav` name would be a
    /// file its extension lies about, so the export is refused with a reason
    /// that says to export again, and nothing is written under the name.
    /// The mixer never runs: the FLAC mix is still the original.
    func testAMixConvertedWhileTheSavePanelIsOpenIsRefusedNotSavedUnderTheOldExtension() async throws {
        let recording = try record()
        let target = try destination()
        let (state, _) = await export(recording, to: target, mixTracks: Self.neverMixes) {
            try self.compress(recording.mix)
        }

        XCTAssertEqual(state, .refused(CombinedRecordingExportPlan.Refusal.containerChanged(
            stem: stem, from: RecordingFileSuffix.wavExtension, to: RecordingFileSuffix.compressedExtension,
        ).message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    /// The other direction: a copied `_mix.flac` removed while the save
    /// panel, which named the file `_mix.flac`, is open. The mixer writes
    /// WAV only, so a rebuild would put a WAV stream under the `.flac` name;
    /// refused instead, and the mixer never runs.
    func testAFLACMixRemovedWhileTheSavePanelIsOpenIsRefusedNotRebuiltAsWAV() async throws {
        let recording = try record()
        try compress(recording.mix)
        let flacMix = try compressedTrack(recording.mix)
        let target = try makeTempDirectory(prefix: "replan_dest").appendingPathComponent(flacMix.lastPathComponent)
        let (state, suggested) = await export(recording, to: target, mixTracks: Self.neverMixes) {
            try FileManager.default.removeItem(at: flacMix)
        }

        XCTAssertEqual(suggested, [flacMix.lastPathComponent], "test premise: planned as a copy of the FLAC mix")
        XCTAssertEqual(state, .refused(CombinedRecordingExportPlan.Refusal.containerChanged(
            stem: stem, from: RecordingFileSuffix.compressedExtension, to: RecordingFileSuffix.wavExtension,
        ).message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    /// A mixer for an export that must not rebuild.
    nonisolated private static let neverMixes: PipelineQueue.MixTracks = { _, _, _, _ in
        XCTFail("no rebuild expected")
    }

    /// An export of the recording's two tracks to `target`, with `change`
    /// made while the save panel is open, as the compactor or "Keep combined
    /// recording" can make it; a change that throws fails the test, since
    /// the panel's hook cannot throw. Returns the end state and the names
    /// the save panel offered.
    private func export(
        _ recording: Recording, to target: URL, mixTracks: @escaping PipelineQueue.MixTracks,
        changingItWith change: @escaping () throws -> Void,
    ) async -> (CombinedRecordingExport.State, [String]) {
        let panels = FakeCombinedRecordingExportPanels(picked: [recording.app, recording.mic], destination: target)
        panels.onChooseDestination = {
            do { try change() } catch { XCTFail("changing the recording: \(error)") }
        }
        let export = CombinedRecordingExport(mixTracks: mixTracks)
        await export.run(panels: panels, outputFolder: self.outputFolder(of: recording))?.value
        return (export.state, panels.suggestedNames)
    }
}
