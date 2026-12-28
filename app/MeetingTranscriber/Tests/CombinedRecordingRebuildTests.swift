@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Whether the mix `DualSourceRecorder.buildRecording` writes can be rebuilt
/// exactly from the two tracks it writes beside it and the mic delay its
/// sidecar keeps, which is what lets "Keep combined recording" off remove a
/// mix at all. Each case builds a recording from synthetic tracks through
/// the recorder's own path, writes and reads back the sidecar, moves the
/// files into another folder as the relocation does, and runs
/// `KeptMixProof.prove` over them, with the tracks as WAV and as FLAC.
///
/// A systematic difference here would make the option remove nothing; a
/// proof that passes on the wrong delay would make it remove a mix the
/// tracks do not rebuild. Both directions are pinned.
final class CombinedRecordingRebuildTests: XCTestCase {
    private let stem = "20260311_140000"
    private let format = CaptureFormat(requestedChannels: 1, requestedRate: 16000, targetRate: 16000)

    // MARK: - Through the recorder

    /// The mic started after the app: the recorder keeps the positive delay
    /// and the mixer shifts the mic by it.
    func testARecorderMixWithAPositiveDelayIsRebuiltExactly() throws {
        let recording = try record(micDelay: 0.3)
        XCTAssertEqual(recording.delay, 0.3, "test premise: the positive delay reaches the sidecar")
        try assertRebuilt(recording)
    }

    /// The mic first, as on every dual recording now: the recorder pads the
    /// app track and reports zero, so the sidecar's delay is zero.
    func testARecorderMixWithANegativeDelayIsRebuiltExactly() throws {
        let recording = try record(micDelay: -0.25)
        XCTAssertEqual(recording.delay, 0, "test premise: the recorder normalises a mic lead to zero")
        try assertRebuilt(recording)
    }

    func testARecorderMixWithNoDelayIsRebuiltExactly() throws {
        try assertRebuilt(record(micDelay: 0))
    }

    /// A delay whose frame count sits next to an integer, where one ulp of
    /// drift in the sidecar would move the shift by a sample.
    func testARecorderMixWithADelayOnASampleBoundaryIsRebuiltExactly() throws {
        let delay = 4801.0 / 16000
        XCTAssertEqual(Int(delay * 16000), 4801, "test premise")
        try assertRebuilt(record(micDelay: delay))
    }

    /// An app tap that wrote nothing makes the recorder keep one track, which
    /// leaves no pair, and a sidecar that names one track: such a recording
    /// always keeps its mix.
    func testARecorderMixWithAnEmptyTrackIsASingleTrackRecording() throws {
        let dir = try makeTempDirectory(prefix: "rebuild_empty")
        let appTmp = dir.appendingPathComponent("\(stem)\(RecordingFileSuffix.appRaw)")
        try Data().write(to: appTmp)
        let mic = dir.appendingPathComponent("\(stem)\(RecordingFileSuffix.mic)")
        try AudioMixer.saveWAV(samples: bursts(seed: 2), sampleRate: 16000, url: mic)
        let result = try DualSourceRecorder.buildRecording(
            from: AudioCaptureResult(
                appAudioFileURL: appTmp, micAudioFileURL: mic, actualSampleRate: 16000, actualChannels: 1, micDelay: 0.3,
            ),
            recordingsDir: dir, timestamp: stem, recordingStartDate: Date(timeIntervalSince1970: 1000), format: format,
        )
        XCTAssertNil(result.appPath)
        XCTAssertNotNil(result.micPath)
        let sidecar = try XCTUnwrap(sidecarURL(writtenFor: result).flatMap { RecordingSidecar.read(from: $0) })
        XCTAssertNil(sidecar.files.app, "a sidecar that names a pair lets the mix be deleted")
    }

    // MARK: - By hand, what the recorder does not write

    /// A negative delay never comes out of the recorder for a dual recording,
    /// but a sidecar from an earlier build may carry one: the mixer then
    /// shifts the app track instead.
    func testAMixWithANegativeDelayIsRebuiltExactly() throws {
        try assertRebuilt(mixByHand(app: bursts(seed: 3), mic: bursts(seed: 4), delay: -0.25))
    }

    /// One track readable but empty: the mixer returns the other track as
    /// the mix, and so does the rebuild.
    func testAMixWithAnEmptyAppTrackIsRebuiltExactly() throws {
        try assertRebuilt(mixByHand(app: [], mic: bursts(seed: 5), delay: 0.3))
    }

    func testAMixWithAnEmptyMicTrackIsRebuiltExactly() throws {
        try assertRebuilt(mixByHand(app: bursts(seed: 6), mic: [], delay: 0.3))
    }

    // MARK: - The wrong delay is caught

    /// The proof with a delay one sample off, in either direction, does not
    /// pass: a sidecar that does not belong to the mix keeps the mix.
    func testADelayOneSampleOffInEitherDirectionIsAMismatch() throws {
        for delay in [0.3, -0.25] {
            let recording = try mixByHand(app: bursts(seed: 7), mic: bursts(seed: 8), delay: delay)
            for wrong in [delay + 1.0 / 16000, delay - 1.0 / 16000] {
                XCTAssertThrowsError(try prove(recording, delay: wrong), "delay \(delay) proved as \(wrong)") { error in
                    XCTAssertEqual(error as? KeptRecordingCompressor.Failure, .mismatch)
                }
            }
        }
    }

    /// A positive delay rebuilt as zero, the mistake of a proof that ignores
    /// the sidecar, differs too.
    func testAPositiveDelayRebuiltAsZeroIsAMismatch() throws {
        let recording = try record(micDelay: 0.3)
        XCTAssertThrowsError(try prove(recording, delay: 0))
    }

    // MARK: - Helpers

    private struct Recording {
        let mix: URL
        let app: URL
        let mic: URL
        /// The delay as read back from the written sidecar.
        let delay: TimeInterval
    }

    private func bursts(seed: UInt64) -> [Float] {
        EchoTestAudio.gatedBursts(seconds: 3, rate: 16000, channels: 1, seed: seed)
    }

    /// Build a recording through `buildRecording` from two 3-second tracks,
    /// write its recording sidecar as the watch loop does, and move all four
    /// files into another folder.
    private func record(micDelay: TimeInterval) throws -> Recording {
        let dir = try makeTempDirectory(prefix: "rebuild_record")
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
        let sidecar = try XCTUnwrap(sidecarURL(writtenFor: result))
        let relocated = try makeTempDirectory(prefix: "rebuild_relocated")
        func move(_ url: URL) throws -> URL {
            let target = relocated.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        let read = try XCTUnwrap(RecordingSidecar.read(from: move(sidecar)))
        return try Recording(
            mix: move(result.mixPath), app: move(XCTUnwrap(result.appPath)), mic: move(XCTUnwrap(result.micPath)),
            delay: read.micDelaySeconds,
        )
    }

    /// The recording sidecar the watch loop writes for `result`, or nil when
    /// it wrote none.
    private func sidecarURL(writtenFor result: RecordingResult) -> URL? {
        RecordingSidecar.writeRecordingSidecar(
            for: result, title: MeetingTitle(text: "Weekly Sync", origin: .meeting), appName: "Teams", trigger: .auto, participants: [],
        )
        let url = RecordingSidecar.recordingSidecarURL(besideMix: result.mixPath)
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// Two 16-bit tracks written as the recorder writes them, and their mix
    /// made by `AudioMixer.mix` with `delay`, for cases the recorder never
    /// produces. The delay goes through a sidecar round trip as well.
    private func mixByHand(app: [Float], mic: [Float], delay: TimeInterval) throws -> Recording {
        let dir = try makeTempDirectory(prefix: "rebuild_hand")
        let appURL = dir.appendingPathComponent("\(stem)\(RecordingFileSuffix.app)")
        let micURL = dir.appendingPathComponent("\(stem)\(RecordingFileSuffix.mic)")
        let mixURL = dir.appendingPathComponent("\(stem)\(RecordingFileSuffix.mix)")
        try AudioMixer.saveWAV(samples: app, sampleRate: 16000, url: appURL)
        try AudioMixer.saveWAV(samples: mic, sampleRate: 16000, url: micURL)
        try AudioMixer.mix(appAudioPath: appURL, micAudioPath: micURL, outputPath: mixURL, micDelay: delay)
        let sidecar = try RecordingSidecar.writeTestRecordingSidecar(besideMix: mixURL, micDelay: delay)
        let read = try XCTUnwrap(RecordingSidecar.read(from: sidecar))
        return Recording(mix: mixURL, app: appURL, mic: micURL, delay: read.micDelaySeconds)
    }

    private func prove(_ recording: Recording, delay: TimeInterval? = nil, mix: URL? = nil, tracks: (URL, URL)? = nil) throws {
        let folder = try makeTempDirectory(prefix: "rebuild_proof")
        try KeptMixProof.prove(
            app: tracks?.0 ?? recording.app, mic: tracks?.1 ?? recording.mic, mix: mix ?? recording.mix,
            micDelay: delay ?? recording.delay, in: folder,
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "the rebuild is removed")
    }

    /// The proof passes with the tracks and the mix as WAV, with the tracks
    /// converted to FLAC, and with all three as FLAC.
    private func assertRebuilt(_ recording: Recording, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertNoThrow(try prove(recording), "WAV tracks, WAV mix", file: file, line: line)
        let app = try flac(of: recording.app)
        let mic = try flac(of: recording.mic)
        let mix = try flac(of: recording.mix)
        XCTAssertNoThrow(try prove(recording, tracks: (app, mic)), "FLAC tracks, WAV mix", file: file, line: line)
        XCTAssertNoThrow(try prove(recording, mix: mix, tracks: (app, mic)), "FLAC tracks, FLAC mix", file: file, line: line)
    }

    /// A FLAC copy of a WAV track as the compactor makes it, beside it. An
    /// empty track stays WAV, as it does in the output folder: the encoder
    /// writes no native FLAC stream for zero frames, so its conversion is
    /// refused (`notNativeFLAC`).
    private func flac(of wav: URL) throws -> URL {
        guard AudioMixer.frameCount(of: wav) > 0 else {
            let partial = try KeptRecordingCompressor.partialURL(for: compressedTrack(wav))
            XCTAssertThrowsError(try KeptRecordingCompressor().prepare(source: wav, partial: partial)) { error in
                XCTAssertEqual(error as? KeptRecordingCompressor.Failure, .notNativeFLAC)
            }
            return wav
        }
        let target = try compressedTrack(wav)
        let partial = KeptRecordingCompressor.partialURL(for: target)
        try KeptRecordingCompressor().prepare(source: wav, partial: partial)
        try FileManager.default.moveItem(at: partial, to: target)
        return target
    }
}
