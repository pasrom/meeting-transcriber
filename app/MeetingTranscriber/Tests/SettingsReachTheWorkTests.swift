@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// Settings go in, the objects the app builds from them come out: the queue,
/// the diarizer, the notes generator and the watch loop, each made by the
/// production factory. Every value differs from its default, or a dropped line
/// would pass.
@MainActor
final class SettingsReachTheWorkTests: XCTestCase {
    private func makePipeline(_ settings: AppSettings) throws -> PipelineController {
        let pipeline = try PipelineController(
            settings: settings, notifier: SilentNotifier(), queueEnvironment: makeIsolatedPipelineEnvironment(),
        )
        pipeline.activate { MockEngine() }
        return pipeline
    }

    // MARK: - Queue

    /// One switch at a time, so that two options in each other's place show.
    func testEachOutputOptionReachesTheNextJob() throws {
        let settings = try makeIsolatedSettings()
        let queue = try XCTUnwrap(makePipeline(settings).makeQueue())
        // swiftlint:disable:next discouraged_optional_boolean
        let options: [(ReferenceWritableKeyPath<AppSettings, Bool>, KeyPath<PipelineJob, Bool?>)] = [
            (\.includeFullTranscriptInProtocol, \.includeFullTranscriptInProtocol),
            (\.saveRawTranscriptSeparately, \.saveRawTranscriptSeparately),
            (\.useAITitleForFilenames, \.useAITitleForFilenames),
            (\.addFrontmatterToNotes, \.addFrontmatterToNotes),
        ]

        for (changed, _) in options {
            settings[keyPath: changed].toggle()
            var job = PipelineJob(meetingTitle: "Sync", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            queue.stampTranscriptOutputOptions(on: &job)

            for (setting, stamped) in options {
                XCTAssertEqual(job[keyPath: stamped], settings[keyPath: setting], "\(setting) after a change of \(changed)")
            }
            settings[keyPath: changed].toggle()
        }
    }

    // MARK: - Diarizer

    func testTheTuningReachesBothDiarizersOfAQueue() throws {
        let settings = try makeIsolatedSettings()
        let queue = try XCTUnwrap(makePipeline(settings).makeQueue())
        settings.clusterThreshold = 0.71
        settings.warmStartFa = 0.12
        settings.warmStartFb = 0.83
        settings.minSegmentDurationSeconds = 0.4
        settings.excludeOverlap = false
        let expected = OfflineDiarizerTuning(
            clusterThreshold: 0.71, warmStartFa: 0.12, warmStartFb: 0.83,
            minSegmentDurationSeconds: 0.4, excludeOverlap: false,
        )

        XCTAssertEqual(try tuning(of: XCTUnwrap(queue.diarizationFactory)()), expected)
        XCTAssertEqual(try tuning(of: XCTUnwrap(queue.diarizationFactoryWithMode)(.offline)), expected)
    }

    /// Read by reflection: the diarizer keeps its tuning to itself.
    private func tuning(of diarizer: any DiarizationProvider) throws -> OfflineDiarizerTuning {
        let processor = try XCTUnwrap(Mirror(reflecting: diarizer).descendant("offlineProcessor"))
        return try XCTUnwrap(Mirror(reflecting: processor).descendant("tuning") as? OfflineDiarizerTuning)
    }

    // MARK: - Meeting notes

    func testTheOpenAICompatibleSettingsReachTheGenerator() async throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        settings.openAIEndpoint = "https://llm.example/v2"
        settings.openAIModel = "model-a"
        settings.openAIAPIKey = "test-key"
        settings.openAITemperature = 0.3
        settings.openAITopP = 0.6
        settings.protocolLanguage = "Spanish"

        let stored = try XCTUnwrap(makePipeline(settings).makeProtocolGenerator() as? StoredKeyProtocolGenerator)
        let key = await stored.key.read().value
        let generator = try XCTUnwrap(stored.generator(key) as? OpenAIProtocolGenerator)

        XCTAssertEqual(generator.endpoint.absoluteString, "https://llm.example/v2")
        XCTAssertEqual(generator.model, "model-a")
        XCTAssertEqual(generator.apiKey, "test-key")
        XCTAssertEqual(generator.temperature, 0.3)
        XCTAssertEqual(generator.topP, 0.6)
        XCTAssertEqual(generator.language, "Spanish")
    }

    /// macOS asks about the key, and meanwhile the user corrects the address and
    /// saves its key, or selects another connection. The save answers the read, so
    /// the job has the new key.
    func testNothingIsSentOnceTheConnectionChangedDuringTheKeyQuestion() async throws {
        let changes: [(String, (AppSettings) -> Void)] = [
            ("address", { $0.openAIEndpoint = "http://127.0.0.1:10/v1" }),
            ("connection", { $0.addOpenAIConnection() }),
        ]
        for (name, change) in changes {
            let keychain = StandInKeychain()
            let settings = try makeIsolatedSettings(keychain: keychain)
            settings.protocolProvider = .openAICompatible
            settings.openAIEndpoint = "http://127.0.0.1:9/v1"
            let key = settings.storedOpenAIKey
            keychain[key.account] = "sk-a"
            let generator = try XCTUnwrap(makePipeline(settings).makeProtocolGenerator() as? StoredKeyProtocolGenerator)
            keychain.ask(about: key.account)
            addTeardownBlock { keychain.answer(about: key.account) }
            let run = Task { try await generator.generate(transcript: "Speaker 1: hello", title: nil, diarized: false) }
            await waitFor(keychain.waiting == 1)

            change(settings)
            key.save("sk-b")

            switch await run.result {
            case .success: XCTFail("sent: \(name)")
            case let .failure(error): XCTAssertEqual(MeetingNotesFailure(error), .connectionChanged, name)
            }
        }
    }

    /// Neither the default server nor any other gets the key of this connection.
    func testNothingIsSentToAnAddressThatIsNoURL() async throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        settings.openAIAPIKey = "test-key"
        for endpoint in ["https://[invalid", "llm.example/v1", "ftp://llm.example/v1", "http:///v1", ""] {
            settings.openAIEndpoint = endpoint
            let generator = try XCTUnwrap(makePipeline(settings).makeProtocolGenerator() as? UnusableEndpointGenerator, endpoint)
            do {
                _ = try await generator.generate(transcript: "Speaker 1: hello", title: nil, diarized: false)
                XCTFail("sent: \(endpoint)")
            } catch {
                XCTAssertEqual(MeetingNotesFailure(error), .unusableEndpoint, endpoint)
            }
        }
    }

    #if !APPSTORE
        /// Through a run, so it is the started program that is asked: which one
        /// it is, its arguments, its environment and its prompt.
        func testTheClaudeCLISettingsReachTheStartedProgram() async throws {
            let folder = try makeTempDirectory(prefix: "fake-claude")
            let settings = try makeIsolatedSettings()
            settings.protocolProvider = .claudeCLI
            settings.claudeBin = try makeExecutableScript(in: folder, name: "claude-of-the-settings", body: """
            if [ "$1" = "--help" ]; then
            printf '%s\\n' '  -p, --print  Print response and exit'
            exit 0
            fi
            printf '%s\\n' "$@" > '\(folder.path)/arguments'
            printf '%s' "$ANTHROPIC_API_KEY" > '\(folder.path)/key'
            cat > '\(folder.path)/prompt'
            \(FakeClaudeOutput.lines("notes"))
            """)
            settings.claudeAPIKey = "test-key"
            settings.protocolLanguage = "Spanish"
            // A key in the environment of the test run would win over the setting.
            if let inherited = getenv("ANTHROPIC_API_KEY").map({ String(cString: $0) }) {
                unsetenv("ANTHROPIC_API_KEY")
                addTeardownBlock { setenv("ANTHROPIC_API_KEY", inherited, 1) }
            }
            func written(_ name: String) throws -> String {
                try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            }

            let stored = try XCTUnwrap(makePipeline(settings).makeProtocolGenerator() as? StoredKeyProtocolGenerator)
            // Before the run: any other program would be the real one, with the
            // account of whoever runs the tests.
            let program = (stored.generator(nil) as? ClaudeCLIProtocolGenerator)?.claudeBin
            XCTAssertEqual(program, settings.claudeBin)
            guard program == settings.claudeBin else { return }
            let notes = try await stored.generate(transcript: "Speaker 1: hello", title: "Sync", diarized: false)

            XCTAssertEqual(notes, "notes")
            let arguments = try written("arguments").split(separator: "\n")
            XCTAssertTrue(arguments.contains("-p"), "\(arguments)")
            XCTAssertEqual(try written("key"), "test-key")
            let prompt = try written("prompt")
            XCTAssertTrue(prompt.contains("Spanish"), prompt)
        }
    #endif

    // MARK: - Watch loop

    func testTheDetectionSettingsReachTheWatchLoopAndItsRecorder() async throws {
        let recorder = makeMockRecorder()
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "settings_reach"),
            makeDetector: { FixedMeetingDetector() }, makeRecorder: { recorder },
        )
        addTeardownBlock { await controller.finishForQuit() }
        controller.settings.pollInterval = 1.5
        controller.settings.endGrace = 42
        controller.settings.verboseDiagnostics = true

        await controller.startWatching()

        let loop = try XCTUnwrap(controller.watchLoop)
        XCTAssertEqual(loop.pollInterval, 1.5)
        XCTAssertEqual(loop.endGracePeriod, 42)
        await waitFor(recorder.startCalled, timeout: regressionCeiling)
        XCTAssertTrue(recorder.capturedDebugLogging)
    }

    func testTheDetectionSettingsReachAManualRecording() async throws {
        let recorder = makeMockRecorder()
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "settings_reach"),
            makeDetector: { makeSilentDetector() }, makeRecorder: { recorder },
        )
        addTeardownBlock { await controller.finishForQuit() }
        controller.settings.pollInterval = 1.5
        controller.settings.verboseDiagnostics = true

        let start = try XCTUnwrap(controller.beginManualRecording(.microphone))
        let result = await start.value

        XCTAssertEqual(result, .started)
        XCTAssertEqual(controller.watchLoop?.pollInterval, 1.5)
        XCTAssertTrue(recorder.capturedDebugLogging)
    }
}
