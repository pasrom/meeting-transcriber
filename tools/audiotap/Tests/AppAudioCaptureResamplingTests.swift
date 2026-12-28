@testable import AudioTapLib
import XCTest

/// Pins the written-file format `AudioCaptureSession` relies on. The way there
/// from the IO proc is in `AppTapIntakeTests`, the buffers' stamps in
/// `MicInputGateTests`.
@available(macOS 14.2, *)
final class AppAudioCaptureResamplingTests: XCTestCase {
    func testOutputFormatIsSpeechRateMono() {
        // AudioCaptureSession reports this as the produced file's format —
        // buildRecording trusts it (and skips the rate cross-check on it).
        let capture = AppAudioCapture(pids: [], outputFileDescriptor: nil)
        XCTAssertEqual(capture.outputSampleRate, Int(speechSampleRate))
        XCTAssertEqual(capture.outputChannels, 1)
    }
}
