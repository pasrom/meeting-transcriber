import AVFoundation
@testable import MeetingTranscriber
import XCTest

/// With `sleep` and `false` in place of the player: nothing here makes a sound.
@MainActor
final class TestSoundPlayerTests: XCTestCase {
    func testTheSoundIsAReadableFileOfItsLengthThatIsNeitherSilentNorLoud() throws {
        let url = try makeTempDirectory(prefix: "test-sound").appendingPathComponent("sound.wav")
        try TestSound.wav().write(to: url)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.length, AVAudioFramePosition(TestSound.seconds * TestSound.sampleRate))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length),
        ))
        try file.read(into: buffer)
        let samples = try UnsafeBufferPointer(start: XCTUnwrap(buffer.floatChannelData)[0], count: Int(buffer.frameLength))
        let peak = try XCTUnwrap(samples.lazy.map(abs).max())
        XCTAssertGreaterThan(peak, 0.05)
        XCTAssertLessThan(peak, 0.11)
    }

    /// The player gets the file as its argument, so the stand-in is a script that
    /// ignores it.
    private func standInPlayer(_ script: String) throws -> URL {
        let url = try makeTempDirectory(prefix: "test-player").appendingPathComponent("player.sh")
        try "#!/bin/sh\n\(script)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    func testStoppingEndsThePlayerAndRemovesTheFile() async throws {
        let file = try makeTempDirectory(prefix: "test-sound").appendingPathComponent("sound.wav")
        let sound = try await TestSoundPlayer.play(player: standInPlayer("exec sleep 30"), file: file) { _ in true }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(kill(sound.pid, 0), 0)
        sound.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        for _ in 0 ..< 100 where kill(sound.pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotEqual(kill(sound.pid, 0), 0)
    }

    func testAPlayerThatEndsAtOnceCountsAsNotPlayedAndLeavesNoFile() async throws {
        let file = try makeTempDirectory(prefix: "test-sound").appendingPathComponent("sound.wav")
        let player = try standInPlayer("exit 1")
        do {
            _ = try await TestSoundPlayer.play(player: player, file: file) { _ in false }
            XCTFail("it did not play")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    /// A tap on a process Core Audio does not know fails, so it is not handed out.
    func testAPlayerThatCoreAudioNeverSeesCountsAsNotPlayed() async throws {
        let file = try makeTempDirectory(prefix: "test-sound").appendingPathComponent("sound.wav")
        let player = try standInPlayer("exec sleep 30")
        do {
            _ = try await TestSoundPlayer.play(player: player, file: file, attempts: 2) { _ in false }
            XCTFail("it was never audible")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }
}
