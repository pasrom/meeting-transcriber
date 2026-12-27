@testable import Audio
@testable import MeetingTranscriber
import XCTest

final class FFmpegHelperTests: XCTestCase {
    // MARK: - Detection

    func testFFmpegOnlyTypesNotEmpty() {
        XCTAssertFalse(FFmpegHelper.ffmpegOnlyTypes.isEmpty)
        let extensions = FFmpegHelper.ffmpegOnlyTypes.compactMap(\.preferredFilenameExtension)
        XCTAssertTrue(extensions.contains("mkv"))
        XCTAssertTrue(extensions.contains("webm"))
    }

    /// The ffmpeg short-circuit in `AudioMixer.loadAudioAsFloat32` skips
    /// AVAudioFile entirely, so anything listed here becomes unimportable on a
    /// machine without the CLI — not merely slower. Only MKV and WebM earn that:
    /// `AVAudioFile` fails on them with error 1954115647, while AMR, 3GPP and Ogg
    /// (`.opus`/`.ogg`/`.oga`, all `org.xiph.ogg-audio`) decode natively.
    func testFFmpegOnlyExtensionsCoverOnlyContainersAppleCannotRead() {
        XCTAssertEqual(FFmpegHelper.ffmpegOnlyExtensions, ["mkv", "webm"])
    }

    // MARK: - Error Descriptions

    func testFFmpegNotAvailableError() {
        let error = AudioMixerError.ffmpegNotAvailable
        XCTAssertEqual(error.errorDescription, "ffmpeg not found. Install: brew install ffmpeg")
    }

    func testFFmpegFailedError() {
        let error = AudioMixerError.ffmpegFailed("No such file")
        XCTAssertEqual(error.errorDescription, "ffmpeg failed: No such file")
    }

    /// The native reason becomes one sentence before the hint: a period is
    /// added, but not after a stop it already has, and trailing whitespace goes.
    func testUndecodableErrorEndsTheReasonOnceBeforeTheHint() {
        let hint = " If the file is intact, its format may need ffmpeg (brew install ffmpeg)."
        let cases: [(reason: String, sentence: String)] = [
            ("Cannot Open", "Cannot Open."),
            ("The file is damaged.", "The file is damaged."),
            ("Cannot Open \n", "Cannot Open."),
            ("Is it audio?", "Is it audio?"),
            (
                "The operation couldn't be completed. (OSStatus error -12848.)",
                "The operation couldn't be completed. (OSStatus error -12848.)",
            ),
        ]
        for (reason, sentence) in cases {
            XCTAssertEqual(
                AudioMixerError.undecodable(reason).errorDescription,
                "Could not decode the audio file: " + sentence + hint,
                reason,
            )
        }
    }

    // MARK: - Error when ffmpeg is missing

    /// Bytes no decoder reads as audio, written under an audio name.
    private static let undecodableBytes = Data(repeating: 0x5A, count: 64000)

    /// A file under an audio name that no tier can read, on a machine without
    /// ffmpeg, leads with the native decoder's failure; ffmpeg follows only as
    /// a hint. Whether the file is broken or in a format only ffmpeg reads
    /// cannot be told apart there, so "ffmpeg not found" alone would claim a
    /// cause it does not know. The native reason itself ("Cannot Open" on
    /// macOS 26) is AVFoundation's localised text and is not pinned.
    func testCorruptAudioWithoutFFmpegReportsDecodeFailure() async throws {
        let corrupt = makeTempFile(suffix: ".m4a")
        try Self.undecodableBytes.write(to: corrupt)
        do {
            _ = try await AudioMixer.loadAudioAsFloat32(url: corrupt, ffmpegBinary: nil)
            XCTFail("Expected a decode error for a file no tier can read")
        } catch let AudioMixerError.undecodable(reason) {
            XCTAssertFalse(reason.isEmpty, "the native reason is missing")
        }
    }

    /// A failing ffmpeg's own error reaches the job unchanged: only a missing
    /// ffmpeg turns into `undecodable`.
    func testFailingFFmpegKeepsItsOwnErrorThroughTheChain() async throws {
        let folder = try makeTempDirectory(prefix: "ffmpeg-chain")
        let corrupt = folder.appendingPathComponent("corrupt.m4a")
        try Self.undecodableBytes.write(to: corrupt)
        let script = try makeExecutableScript(in: folder, name: "fake-ffmpeg.sh", body: """
        echo 'Invalid data found when processing input' >&2
        exit 1
        """)
        do {
            _ = try await AudioMixer.loadAudioAsFloat32(url: corrupt, ffmpegBinary: script)
            XCTFail("Expected ffmpegFailed from a failing ffmpeg")
        } catch let AudioMixerError.ffmpegFailed(detail) {
            XCTAssertEqual(detail, "Invalid data found when processing input")
        }
    }

    /// MKV/WebM skip the native tiers, so there ffmpeg is the only decoder and
    /// its absence is the reason worth naming. Guards that the catch for a
    /// missing ffmpeg stays on the native tiers' path and does not swallow the
    /// short-circuit's `ffmpegNotAvailable`.
    func testFFmpegOnlyFormatWithoutFFmpegStillNamesFFmpeg() async throws {
        let mkv = makeTempFile(suffix: ".mkv")
        try Self.undecodableBytes.write(to: mkv)
        do {
            _ = try await AudioMixer.loadAudioAsFloat32(url: mkv, ffmpegBinary: nil)
            XCTFail("Expected ffmpegNotAvailable for an MKV without ffmpeg")
        } catch AudioMixerError.ffmpegNotAvailable {}
    }

    // MARK: - detectFFmpegPath

    func testDetectFFmpegPathReturnsEnvVarWhenSet() {
        // FFMPEG_BINARY takes precedence over searchPaths. The env path
        // is honored verbatim — no normalization or canonicalization.
        let result = FFmpegHelper.detectFFmpegPath(
            environment: ["FFMPEG_BINARY": "/opt/custom/ffmpeg"],
            searchPaths: ["/opt/homebrew/bin"],
        ) { $0 == "/opt/custom/ffmpeg" }
        XCTAssertEqual(result, "/opt/custom/ffmpeg")
    }

    func testDetectFFmpegPathSkipsEnvVarWhenNotExecutable() {
        // Env-var path that doesn't exist / isn't executable falls through
        // to the search-path cascade so a stale value doesn't break detection.
        let result = FFmpegHelper.detectFFmpegPath(
            environment: ["FFMPEG_BINARY": "/nonexistent/ffmpeg"],
            searchPaths: ["/opt/homebrew/bin"],
        ) { $0 == "/opt/homebrew/bin/ffmpeg" }
        XCTAssertEqual(result, "/opt/homebrew/bin/ffmpeg")
    }

    func testDetectFFmpegPathReturnsFirstSearchPathHit() {
        // Search-path order matters: the first executable hit wins, even
        // if later paths would also resolve.
        let result = FFmpegHelper.detectFFmpegPath(
            environment: [:],
            searchPaths: ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"],
        ) { path in
            path == "/opt/homebrew/bin/ffmpeg" || path == "/usr/local/bin/ffmpeg"
        }
        XCTAssertEqual(result, "/opt/homebrew/bin/ffmpeg")
    }

    func testDetectFFmpegPathFallsThroughToLaterSearchPath() {
        let result = FFmpegHelper.detectFFmpegPath(
            environment: [:],
            searchPaths: ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"],
        ) { $0 == "/usr/local/bin/ffmpeg" }
        XCTAssertEqual(result, "/usr/local/bin/ffmpeg")
    }

    func testDetectFFmpegPathReturnsNilWhenNothingFound() {
        let result = FFmpegHelper.detectFFmpegPath(
            environment: [:],
            searchPaths: ["/a", "/b", "/c"],
        ) { _ in false }
        XCTAssertNil(result)
    }

    func testDetectFFmpegPathIgnoresEmptySearchPathList() {
        // No env-var, empty search list → nil. The cascade must not crash
        // or return a default.
        let result = FFmpegHelper.detectFFmpegPath(
            environment: [:],
            searchPaths: [],
        ) { _ in true }
        XCTAssertNil(result)
    }

    func testDetectFFmpegPathEmptyEnvVarFallsThrough() {
        // Empty string is a key-present case but not a real path; the
        // isExecutable check rejects it so the cascade continues.
        let result = FFmpegHelper.detectFFmpegPath(
            environment: ["FFMPEG_BINARY": ""],
            searchPaths: ["/opt/homebrew/bin"],
        ) { $0 == "/opt/homebrew/bin/ffmpeg" }
        XCTAssertEqual(result, "/opt/homebrew/bin/ffmpeg")
    }

    // MARK: - buildConversionArguments

    func testBuildConversionArgumentsHasCorrectShape() {
        // Use a non-default sample rate so this test also pins that the
        // `-ar` slot is parameterized, not baked.
        let input = URL(fileURLWithPath: "/tmp/in.mkv")
        let output = URL(fileURLWithPath: "/tmp/out.wav")
        let args = FFmpegHelper.buildConversionArguments(input: input, output: output, sampleRate: 48000)
        XCTAssertEqual(args, [
            "-nostdin",
            "-protocol_whitelist", "file",
            "-i", "/tmp/in.mkv",
            "-map", "0:a:0",
            "-ac", "1",
            "-ar", "48000",
            "-f", "wav",
            "/tmp/out.wav",
            "-y",
            "-loglevel", "error",
        ])
    }

    func testBuildConversionArgumentsPassesPathsThroughUnquoted() {
        // Process handles argv quoting; the helper must NOT pre-quote. A
        // path with spaces flows through verbatim.
        let input = URL(fileURLWithPath: "/tmp/has spaces.mkv")
        let output = URL(fileURLWithPath: "/tmp/out file.wav")
        let args = FFmpegHelper.buildConversionArguments(input: input, output: output, sampleRate: 16000)
        XCTAssertTrue(args.contains("/tmp/has spaces.mkv"))
        XCTAssertTrue(args.contains("/tmp/out file.wav"))
    }

    // MARK: - makeFFmpegFailureError

    func testMakeFFmpegFailureErrorWrapsTrimmedStderr() {
        let err = FFmpegHelper.makeFFmpegFailureError(
            stderrData: Data("  Unsupported codec\n".utf8),
        )
        guard case let .ffmpegFailed(stderr) = err else {
            XCTFail("Expected .ffmpegFailed, got \(err)")
            return
        }
        XCTAssertEqual(stderr, "Unsupported codec")
    }

    func testMakeFFmpegFailureErrorEmptyStderrPassesThrough() {
        let err = FFmpegHelper.makeFFmpegFailureError(stderrData: Data())
        guard case let .ffmpegFailed(stderr) = err else {
            XCTFail("Expected .ffmpegFailed, got \(err)")
            return
        }
        XCTAssertEqual(stderr, "")
    }

    func testMakeFFmpegFailureErrorInvalidUTF8FallsBackToEmpty() {
        let invalid = Data([0xFF, 0xFE, 0xFD])
        let err = FFmpegHelper.makeFFmpegFailureError(stderrData: invalid)
        guard case let .ffmpegFailed(stderr) = err else {
            XCTFail("Expected .ffmpegFailed, got \(err)")
            return
        }
        XCTAssertEqual(stderr, "")
    }

    // MARK: - CI gate for the ffmpeg-tier tests

    func testGitHubRunnerIsRecognisedByEitherRunnerVariable() {
        XCTAssertFalse(isGitHubRunner(env: ["CI": "true"]))
        XCTAssertTrue(isGitHubRunner(env: ["RUNNER_NAME": "mini-1"]))
        XCTAssertTrue(isGitHubRunner(env: ["RUNNER_ENVIRONMENT": "github-hosted"]))
    }

    /// On a GitHub runner the gate never answers "skip": only the pinned
    /// FFMPEG_BINARY in use passes, anything else throws.
    func testCIGateAcceptsOnlyThePinnedBuild() throws {
        let runner = ["RUNNER_ENVIRONMENT": "github-hosted"]
        let pinned = runner.merging(["FFMPEG_BINARY": "/pinned/ffmpeg"]) { $1 }

        XCTAssertTrue(try ffmpegAvailableForTests(env: pinned, path: "/pinned/ffmpeg"))
        assertGate(env: pinned, path: "/opt/homebrew/bin/ffmpeg", throws: .notThePinnedBuild(
            found: "/opt/homebrew/bin/ffmpeg", pinned: "/pinned/ffmpeg",
        ))
        assertGate(env: pinned, path: nil, throws: .notThePinnedBuild(found: nil, pinned: "/pinned/ffmpeg"))
        // An ffmpeg found without the action is a job that forgot it.
        assertGate(env: runner, path: "/opt/homebrew/bin/ffmpeg", throws: .notPinned)
        assertGate(env: runner, path: nil, throws: .notPinned)
    }

    func testOffCIGateReportsAvailability() throws {
        XCTAssertTrue(try ffmpegAvailableForTests(env: [:], path: "/opt/homebrew/bin/ffmpeg"))
        XCTAssertFalse(try ffmpegAvailableForTests(env: [:], path: nil))
    }

    private func assertGate(
        env: [String: String], path: String?, throws expected: FFmpegMissingOnCI,
        line: UInt = #line,
    ) {
        XCTAssertThrowsError(try ffmpegAvailableForTests(env: env, path: path), line: line) { error in
            XCTAssertEqual(error as? FFmpegMissingOnCI, expected, line: line)
        }
    }

    // MARK: - Audio Loading from Fixtures (requires ffmpeg)

    func testLoadAudioFromMKV() async throws {
        try requireFFmpeg()

        let (samples, sampleRate) = try await FFmpegHelper.loadAudioWithFFmpeg(url: fixtureURL("two_speakers_de.mkv"))
        XCTAssertEqual(sampleRate, 16000)
        // ~15s speech at 16kHz ≈ 240000 samples
        XCTAssertGreaterThan(samples.count, 200_000)
    }

    func testLoadAudioFromWebM() async throws {
        try requireFFmpeg()

        let (samples, sampleRate) = try await FFmpegHelper.loadAudioWithFFmpeg(url: fixtureURL("two_speakers_de.webm"))
        XCTAssertEqual(sampleRate, 16000)
        XCTAssertGreaterThan(samples.count, 200_000)
    }

    func testLoadAudioFromOGG() async throws {
        try requireFFmpeg()

        let (samples, sampleRate) = try await FFmpegHelper.loadAudioWithFFmpeg(url: fixtureURL("two_speakers_de.ogg"))
        XCTAssertEqual(sampleRate, 16000)
        XCTAssertGreaterThan(samples.count, 200_000)
    }

    /// Every kind of file the import offers, read by ffmpeg itself: MKV and
    /// WebM only it can read, the others reach it when both native tiers fail.
    /// None of them needs more than the file.
    func testEveryImportedKindIsReadFromTheFileAlone() async throws {
        try requireFFmpeg()

        for name in [
            "two_speakers_de.wav", "two_speakers_de.mp3", "two_speakers_de.m4a", "two_speakers_de.mp4",
            "two_speakers_de.mkv", "two_speakers_de.webm", "two_speakers_de.ogg", "two_speakers_de.opus",
            "two_speakers_de.3gp", "synthetic_amrnb.amr",
        ] {
            let (samples, _) = try await FFmpegHelper.loadAudioWithFFmpeg(url: fixtureURL(name))
            XCTAssertGreaterThan(samples.count, 16000, name)
        }
    }

    /// A list whose part is a file is read, one whose part is an address is
    /// not. That the protocol list itself is passed is pinned by
    /// `testBuildConversionArgumentsHasCorrectShape`.
    func testAPlaylistLeadsToFilesOnly() async throws {
        try requireFFmpeg()
        let dir = try makeTempDirectory(prefix: "playlist")
        try FileManager.default.copyItem(at: fixtureURL("sine_440hz_44k.mp3"), to: dir.appendingPathComponent("part.mp3"))
        func list(_ part: String) throws -> URL {
            let url = dir.appendingPathComponent("list.m3u8")
            try Data("#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\n\(part)\n#EXT-X-ENDLIST\n".utf8).write(to: url)
            return url
        }

        let (samples, _) = try await FFmpegHelper.loadAudioWithFFmpeg(url: list("part.mp3"))
        XCTAssertFalse(samples.isEmpty)

        do {
            _ = try await FFmpegHelper.loadAudioWithFFmpeg(url: list("data:text/plain,x.ts"))
            XCTFail("Expected ffmpeg to refuse the list")
        } catch AudioMixerError.ffmpegFailed {}
    }

    /// Counting the tracks opens the same file as reading it does.
    func testCountingTracksOpensFilesOnly() async throws {
        let dir = try makeTempDirectory(prefix: "track-count")
        let binary = dir.appendingPathComponent("ffmpeg")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$0.args\"\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)

        _ = await FFmpegHelper.audioTrackCount(url: URL(fileURLWithPath: "/tmp/in.mkv"), binary: binary.path)

        let arguments = try String(contentsOf: dir.appendingPathComponent("ffmpeg.args"), encoding: .utf8)
        XCTAssertEqual(
            arguments.split(separator: "\n"),
            ["-hide_banner", "-nostdin", "-protocol_whitelist", "file", "-i", "/tmp/in.mkv"],
        )
    }

    func testMacPortsIsSearched() throws {
        XCTAssertTrue(try appSourceText("Audio/FFmpegHelper.swift").contains("\"/opt/local/bin\","))
    }

    // MARK: - Full Fallback Chain (AVAudioFile → AVAsset → ffmpeg)

    func testLoadAudioAsFloat32FallsBackToFFmpegForMKV() async throws {
        try requireFFmpeg()

        let (samples, sampleRate) = try await AudioMixer.loadAudioAsFloat32(url: fixtureURL("two_speakers_de.mkv"))
        XCTAssertEqual(sampleRate, 16000)
        XCTAssertGreaterThan(samples.count, 200_000)
    }

    func testLoadAudioAsFloat32FallsBackToFFmpegForWebM() async throws {
        try requireFFmpeg()

        let (samples, sampleRate) = try await AudioMixer.loadAudioAsFloat32(url: fixtureURL("two_speakers_de.webm"))
        XCTAssertEqual(sampleRate, 16000)
        XCTAssertGreaterThan(samples.count, 200_000)
    }

    // MARK: - Audio Quality

    func testFFmpegExtractedAudioHasEnergy() async throws {
        try requireFFmpeg()

        let (samples, _) = try await FFmpegHelper.loadAudioWithFFmpeg(url: fixtureURL("two_speakers_de.mkv"))
        let energy: Float = samples.reduce(0) { $0 + $1 * $1 }
        let rms = sqrt(energy / Float(samples.count))
        XCTAssertGreaterThan(rms, 0.01, "Extracted speech audio should not be silent")
    }

    func testMKVAndWAVProduceSimilarDuration() async throws {
        try requireFFmpeg()

        let (wavSamples, wavRate) = try await AudioMixer.loadAudioAsFloat32(url: fixtureURL("two_speakers_de.wav"))
        let (mkvSamples, mkvRate) = try await AudioMixer.loadAudioAsFloat32(url: fixtureURL("two_speakers_de.mkv"))

        let wavDuration = Double(wavSamples.count) / Double(wavRate)
        let mkvDuration = Double(mkvSamples.count) / Double(mkvRate)
        XCTAssertEqual(wavDuration, mkvDuration, accuracy: 0.5, "MKV should preserve original duration")
    }
}
