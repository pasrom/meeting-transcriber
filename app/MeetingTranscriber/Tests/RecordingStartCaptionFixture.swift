@testable import Audio
import AudioTapLib
@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Coordinator, pipelines and transcript folder shared by the tests about a recording
/// that starts close to another one.
@MainActor
final class RecordingStartCaptionFixture {
    /// Emits a final naming each buffer it ingests, and "tail" when flushed. Ingesting
    /// parks until `release()` when built to, like a decode that hangs.
    actor Pipeline: LiveCaptionPipeline {
        private let sink: StreamingTranscriber.EventSink
        private var parks: Bool
        private var parksFlush = false
        private var parked: CheckedContinuation<Void, Never>?
        private(set) var isParked = false
        private(set) var heard: [Float] = []

        init(parks: Bool, sink: @escaping StreamingTranscriber.EventSink) {
            self.parks = parks
            self.sink = sink
        }

        func ingest(_ buffer: LiveAudioBuffer, backlog _: @Sendable () -> TimeInterval) async {
            if parks {
                isParked = true
                await withCheckedContinuation { parked = $0 }
            }
            heard.append(buffer.samples[0])
            sink(.finalized(text: "heard \(buffer.samples[0])", audio: []))
        }

        func reset() {}

        func flush() async {
            if !heard.isEmpty { sink(.finalized(text: "tail", audio: [])) }
            if parksFlush {
                isParked = true
                await withCheckedContinuation { parked = $0 }
            }
        }

        func park() {
            parks = true
        }

        /// Lets the buffer through and parks again once the flush emitted the tail.
        func releaseIntoFlush() {
            release()
            parksFlush = true
        }

        func release() {
            parks = false
            parksFlush = false
            isParked = false
            parked?.resume()
            parked = nil
        }
    }

    /// The app pipelines the coordinator built, and whether the next one parks.
    final class Built {
        var app: [Pipeline] = []
        var parkNext = true

        func make(_ channel: LiveCaptionChannel, _ sink: @escaping StreamingTranscriber.EventSink) -> Pipeline {
            let pipeline = Pipeline(parks: channel == .app && parkNext, sink: sink)
            if channel == .app {
                app.append(pipeline)
                parkNext = false
            }
            return pipeline
        }
    }

    /// What the coordinator reads while a test runs.
    final class Conditions {
        var recorderStarts = true
        /// A recorder that does not start, whatever `recorderStarts` says.
        var failing: DualSourceRecorder?
        var liveEnabled = true
        var overlayEnabled = true
        var transcriptFileEnabled = true
        /// Runs as a recording's reset opens its transcript.
        var onTranscriptOpen: (() -> Void)?
        /// Runs when the coordinator checks whether a recorder started, which waits for it.
        var onStartCheck: ((DualSourceRecorder) async -> Void)?
    }

    let built = Built()
    let captions = LiveCaptionsState()
    let conditions = Conditions()

    /// Owns the fixture.
    private unowned let testCase: XCTestCase
    private let directory: URL

    init(_ testCase: XCTestCase) {
        self.testCase = testCase
        directory = testCase.makeTempFile(suffix: "-RecordingStartCaption")
    }

    /// For the test's `tearDown`: no pipeline stays parked.
    func release() async {
        conditions.onTranscriptOpen = nil
        conditions.onStartCheck = nil
        for pipeline in built.app {
            await pipeline.release()
        }
    }

    /// `kept`: one streaming session serves every recording (Nemotron) instead of
    /// pipelines rebuilt for each (re-transcribe).
    func makeCoordinator(
        kept: Bool = false, engine: any TranscribingEngine = MockStreamingEngine(),
    ) async -> LiveTranscriptionCoordinator {
        let coordinator = LiveTranscriptionCoordinator(
            captions: captions,
            liveEnabled: { [conditions] in conditions.liveEnabled },
            engineSupportsLive: { true },
            engineLanguage: { kept ? "de" : nil },
            verboseDiagnostics: { false },
            transcriptFileEnabled: { [conditions] in
                conditions.onTranscriptOpen?()
                return conditions.transcriptFileEnabled
            },
            transcriptDirectory: directory,
            overlayEnabled: { [conditions] in conditions.overlayEnabled },
            recorderStarted: { [conditions] recorder in
                await conditions.onStartCheck?(recorder)
                return conditions.recorderStarts && conditions.failing !== recorder
            },
            makeController: { [built] engine, captions, language, _ in
                LiveTranscriptionController(
                    engine: engine, vad: FluidVAD(threshold: 0.5), captions: captions,
                    speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                    nemotronPipelineFactory: { _, _, makeSink in
                        (built.make(.mic, makeSink(.mic)), built.make(.app, makeSink(.app)))
                    },
                    reTranscribePipelineFactory: { channel, _, sink in built.make(channel, sink) },
                )
            },
        )
        // The pipelines `prepare()` builds serve no recording unless they are kept.
        built.parkNext = kept
        coordinator.beginPrewarm { engine }
        await testCase.waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        XCTAssertEqual(coordinator.warmup, .ready, "precondition")
        built.parkNext = !kept
        return coordinator
    }

    /// Recording 1, its app pipeline parked on a buffer until released.
    func startRecordingWithAHangingDecode(_ coordinator: LiveTranscriptionCoordinator) async throws -> (Pipeline, URL) {
        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        let pipeline = try XCTUnwrap(built.app.last)
        let sink = try XCTUnwrap(recorder.appLiveSink)
        sink(Self.buffer(0.1))
        await testCase.waitFor { await pipeline.isParked }
        let isParked = await pipeline.isParked
        XCTAssertTrue(isParked, "precondition: recording 1's decode hangs")
        return try (pipeline, XCTUnwrap(transcripts().first))
    }

    /// Fails, and releases `hanging` so the test ends, when the attach waits for it.
    @discardableResult
    func attachWithoutWaiting(
        _ coordinator: LiveTranscriptionCoordinator, hanging: Pipeline, line: UInt = #line,
    ) async -> DualSourceRecorder {
        let recorder = DualSourceRecorder()
        let attached = await StandaloneCaptionsFixture.raceTimeout(.seconds(20), operation: {
            await coordinator.attachSinks(to: recorder)
        }, onTimeout: {
            Task { await hanging.release() }
        })
        XCTAssertTrue(attached, "the recorder starts while the last recording's captions still decode", line: line)
        return recorder
    }

    /// How many recorders `attachDuringNextReset` attached.
    private(set) var attachedDuringAReset = 0

    /// Attaches `recorder` inside the next reset, where that reset opens its transcript. The
    /// attach starts in the reset's own main-actor turn and gets as far as it can without
    /// waiting, which is past the point where it decides whether to queue behind the reset.
    /// Started as an ordinary task it could also run once the reset is over, a case in which
    /// the resets never overlap. Not `captioned`: live captions are off by the time it
    /// attaches. `onNextOpen` runs as the reset after this one opens its transcript.
    @available(macOS 26.0, *)
    func attachDuringNextReset(
        _ recorder: DualSourceRecorder, to coordinator: LiveTranscriptionCoordinator,
        captioned: Bool = true, onNextOpen: (() -> Void)? = nil,
    ) {
        conditions.onTranscriptOpen = { [self] in
            conditions.onTranscriptOpen = onNextOpen
            Task.immediate { @MainActor in
                if !captioned { self.conditions.liveEnabled = false }
                await coordinator.attachSinks(to: recorder)
                self.attachedDuringAReset += 1
            }
        }
    }

    /// Sends `value` until the running pipeline heard it: its feeds open with the deferred reset.
    func assertCaptioned(_ value: Float, by recorder: DualSourceRecorder, line: UInt = #line) async throws {
        let sink = try XCTUnwrap(recorder.appLiveSink, line: line)
        let pipelines = built
        await testCase.waitFor({
            sink(Self.buffer(value))
            return await pipelines.app.last?.heard.contains(value) == true
        }, timeout: .seconds(5))
        let heard = await pipelines.app.last?.heard ?? []
        XCTAssertTrue(heard.contains(value), "the new recording's captions run once the old ones are done", line: line)
    }

    static func buffer(_ value: Float) -> LiveAudioBuffer {
        LiveAudioBuffer(samples: [value, value], channelCount: 1, sampleRate: 16000, hostTime: 0)
    }

    func transcripts() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).map(directory.appendingPathComponent)
    }

    /// Each line's text, or its type where it has none.
    func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line in
            let event = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            return try XCTUnwrap(event["text"] as? String ?? event["type"] as? String)
        }
    }
}
