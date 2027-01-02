@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// At which time of day second 0 of a recording is: of its mix, its transcript
/// and its diarization. Each case says where that second lies by what is in the
/// files `buildRecording` wrote, not by the rule that picks it.
final class TimelineStartTests: XCTestCase {
    private static let started = Date(timeIntervalSince1970: 1_777_000_000)
    private static let rate = 16000
    private static let stem = "20260311_140000"

    private func at(_ seconds: TimeInterval) -> Date {
        Self.started.addingTimeInterval(seconds)
    }

    /// A recording whose tracks begin at these seconds after its start, each
    /// with a click at second 10 and nothing else. Nil for a track that is not there.
    private func build(
        appFrom app: TimeInterval?, micFrom mic: TimeInterval?, seconds: TimeInterval = 12,
        recorded: TimeInterval = 60, change: (inout AudioCaptureResult) -> Void = { _ in },
    ) throws -> RecordingResult {
        let dir = try makeTempDirectory(prefix: "timeline_start")
        func track(from start: TimeInterval) -> [Float] {
            var samples = [Float](repeating: 0, count: Int(seconds * Double(Self.rate)))
            samples[Int((10 - start) * Double(Self.rate))] = 0.9
            return samples
        }
        let appTemp = dir.appendingPathComponent("\(Self.stem)_app16k_raw.tmp")
        let micTrack = dir.appendingPathComponent("\(Self.stem)_mic.wav")
        if let app { try writeRawFloat32(track(from: app), to: appTemp) }
        if let mic { try AudioMixer.saveWAV(samples: track(from: mic), sampleRate: Self.rate, url: micTrack) }
        var captured = AudioCaptureResult(
            appAudioFileURL: app == nil ? nil : appTemp, micAudioFileURL: mic == nil ? nil : micTrack,
            actualSampleRate: Self.rate, actualChannels: 1,
            micDelay: app.flatMap { app in mic.map { $0 - app } } ?? 0,
        )
        captured.appStartDate = app.map(at)
        captured.micStartDate = mic.map(at)
        change(&captured)
        return try DualSourceRecorder.buildRecording(
            from: captured, recordingsDir: dir, timestamp: Self.stem,
            recordingStartDate: Self.started, recordingStopDate: at(recorded),
            format: CaptureFormat(requestedChannels: 1, requestedRate: Self.rate, targetRate: Self.rate),
        )
    }

    /// The click of second 10 has to be at second 10 by the recording's own account.
    private func assertTheClickIsAtSecondTen(_ recording: RecordingResult, line: UInt = #line) throws {
        let mix = try AudioMixer.loadAudioFileAsFloat32(url: recording.mixPath)
        let click = try XCTUnwrap(mix.indices.max { abs(mix[$0]) < abs(mix[$1]) })
        let start = try XCTUnwrap(recording.timelineStartDate, "no start", line: line)
        XCTAssertEqual(
            start.addingTimeInterval(Double(click) / Double(Self.rate)).timeIntervalSince(Self.started), 10,
            accuracy: 0.001, line: line,
        )
    }

    func testTheMicrophoneFirst() throws {
        try assertTheClickIsAtSecondTen(build(appFrom: 5, micFrom: 0.5))
    }

    func testTheAppFirst() throws {
        try assertTheClickIsAtSecondTen(build(appFrom: 0.5, micFrom: 5))
    }

    /// The app tap delivers only once the app plays something.
    func testTheAppAlone() throws {
        try assertTheClickIsAtSecondTen(build(appFrom: 7, micFrom: nil))
    }

    func testTheMicrophoneAlone() throws {
        try assertTheClickIsAtSecondTen(build(appFrom: nil, micFrom: 3))
    }

    /// A tap that ran and wrote nothing leaves its file, and no track.
    func testAnAppTrackWithoutAudioDoesNotCount() throws {
        let recording = try build(appFrom: nil, micFrom: 3) { captured in
            let temp = captured.micAudioFileURL?.deletingLastPathComponent().appendingPathComponent("empty.tmp")
            FileManager.default.createFile(atPath: temp?.path ?? "", contents: nil)
            captured = AudioCaptureResult(
                appAudioFileURL: temp, micAudioFileURL: captured.micAudioFileURL,
                actualSampleRate: Self.rate, actualChannels: 1, micDelay: 0,
            )
            captured.micStartDate = Self.started.addingTimeInterval(3)
        }

        XCTAssertNil(recording.appPath)
        try assertTheClickIsAtSecondTen(recording)
    }

    /// One of the two first buffers has a wrong time, and nobody knows which.
    func testARefusedOffsetLeavesItUnknown() throws {
        let recording = try build(appFrom: 0, micFrom: 5, recorded: 12) { captured in
            captured = AudioCaptureResult(
                appAudioFileURL: captured.appAudioFileURL, micAudioFileURL: captured.micAudioFileURL,
                actualSampleRate: Self.rate, actualChannels: 1, micDelay: 500,
            )
            captured.appStartDate = Self.started
            captured.micStartDate = Self.started.addingTimeInterval(500)
        }

        XCTAssertEqual(recording.micDelay, 0, "precondition: the offset was refused")
        XCTAssertNil(recording.timelineStartDate)
    }

    /// Nothing of the app's audio reached its file, so only the microphone is left.
    /// Its time may still be the wrong one of the two.
    func testARefusedOffsetCountsForATrackThatIsAlone() throws {
        let recording = try build(appFrom: nil, micFrom: 5, recorded: 12) { captured in
            let temp = captured.micAudioFileURL?.deletingLastPathComponent().appendingPathComponent("empty.tmp")
            FileManager.default.createFile(atPath: temp?.path ?? "", contents: nil)
            captured = AudioCaptureResult(
                appAudioFileURL: temp, micAudioFileURL: captured.micAudioFileURL,
                actualSampleRate: Self.rate, actualChannels: 1, micDelay: 500,
            )
            captured.appStartDate = Self.started
            captured.micStartDate = Self.started.addingTimeInterval(500)
        }

        XCTAssertNil(recording.appPath, "precondition: only one track is left")
        XCTAssertNil(recording.timelineStartDate)
    }

    /// The offset is made from when the first buffers arrived, which can be wrong
    /// where the times of the files are not. Then one of the tracks is misplaced.
    func testAnOffsetThatDisagreesWithTheTwoTimesLeavesItUnknown() throws {
        for (app, mic) in [(5.0, 1.0), (1.0, 5.0)] {
            for (error, isKnown) in [(0.9, true), (-0.9, true), (1.1, false), (-1.1, false)] {
                let recording = try build(appFrom: app, micFrom: mic) { captured in
                    captured = AudioCaptureResult(
                        appAudioFileURL: captured.appAudioFileURL, micAudioFileURL: captured.micAudioFileURL,
                        actualSampleRate: Self.rate, actualChannels: 1, micDelay: mic - app + error,
                    )
                    captured.appStartDate = Self.started.addingTimeInterval(app)
                    captured.micStartDate = Self.started.addingTimeInterval(mic)
                }
                XCTAssertEqual(recording.timelineStartDate != nil, isKnown, "app \(app), microphone \(mic), off by \(error)")
            }
        }
    }

    /// Without one of them the tracks are laid over each other from their file
    /// starts, which is no time of day for either.
    func testATrackWithoutAStartLeavesItUnknown() throws {
        XCTAssertNil(try build(appFrom: 2, micFrom: 2) { $0.appStartDate = nil }.timelineStartDate)
        XCTAssertNil(try build(appFrom: 2, micFrom: 2) { $0.micStartDate = nil }.timelineStartDate)
    }
}
