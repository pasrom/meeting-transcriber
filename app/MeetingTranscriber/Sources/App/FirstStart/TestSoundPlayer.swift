import AudioTapLib
import Foundation

/// A test sound on its way out of the speakers, by the process to tap for it.
struct PlayingTestSound {
    let pid: pid_t
    let stop: @MainActor () -> Void
}

/// Plays the sound the test recording listens for on the app side.
///
/// `afplay` plays it and not this app: the tap has to reach into another process,
/// as in a call, or the test could pass where a call stays silent. It comes with
/// macOS. Whether the sandboxed build may start it was not tried; if not, the test
/// says that the app side was not tested.
enum TestSoundPlayer {
    enum Failure: Error {
        case neverPlayed
    }

    /// One name for every test, so a crash leaves at most this one file.
    static let fileURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeetingTranscriberTestSound.wav")

    /// Returns once Core Audio knows the player: a tap on a process it does not
    /// know fails.
    nonisolated static func play(
        player: URL = URL(fileURLWithPath: "/usr/bin/afplay"),
        file: URL = fileURL,
        attempts: Int = 40,
        isAudible: @Sendable (pid_t) -> Bool = { ProcessResponsibility.audioCapablePIDs().contains($0) },
    ) async throws -> PlayingTestSound {
        try TestSound.wav().write(to: file, options: .atomic)
        let process = Process()
        process.executableURL = player
        process.arguments = [file.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            for _ in 0 ..< attempts where process.isRunning {
                if isAudible(process.processIdentifier) {
                    return PlayingTestSound(pid: process.processIdentifier) { end(process, file: file) }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure.neverPlayed
        } catch {
            end(process, file: file)
            throw error
        }
    }

    private static func end(_ process: Process, file: URL) {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: file)
    }
}

/// The sound itself: soft two-note chimes, one a second.
enum TestSound {
    static let sampleRate = 44100
    /// Longer than the longest test, so it does not run out while one listens.
    static let seconds = 12
    /// Loud enough to hear, quiet enough for a headset: a peak of about -20 dBFS.
    private static let amplitude = 0.1

    static func samples() -> [Int16] {
        (0 ..< seconds * sampleRate).map { index in
            let inSecond = Double(index % sampleRate) / Double(sampleRate)
            let isSecondNote = inSecond >= 0.4
            let inNote = isSecondNote ? inSecond - 0.4 : inSecond
            let frequency = isSecondNote ? 659.26 : 523.25
            let envelope = min(inNote / 0.01, 1) * exp(-inNote * 6)
            return Int16(amplitude * envelope * sin(2 * .pi * frequency * inNote) * Double(Int16.max))
        }
    }

    /// 16-bit mono, header and all.
    static func wav() -> Data {
        let samples = samples()
        let byteCount = UInt32(samples.count * 2)
        var data = Data()
        func append(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(36 + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(byteCount)
        samples.forEach(append)
        return data
    }
}
