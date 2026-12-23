@testable import AudioTapLib
@preconcurrency import AVFoundation
import Foundation
import XCTest

/// Regression tests for the input-less-host `deinit` crash. `stop()` (invoked
/// from `deinit`) used to call `engine.inputNode.removeTap` unconditionally, and
/// accessing `AVAudioEngine.inputNode` raises an uncatchable NSException on a
/// host with no input device (a headless CI runner / Mac mini without a mic).
/// `AudioCaptureSession.start()` reaches `stop()` on exactly that host the
/// instant `mic.start()` throws `.noInputDevice`: it stops the handler itself
/// and then drops it, and the drop runs `deinit` → `stop()` a second time.
/// The engine session must skip the tap removal when its engine never started,
/// and a handler that never started must be able to go away on any host.
final class MicCaptureHandlerStopTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("mic-stop-\(UUID().uuidString).wav")
    }

    func testAnEngineThatNeverStartedDoesNotTouchItsInputTap() {
        // Inject a spy for the tap removal so the guard is observable on ANY
        // host: a dev Mac HAS an input device, so the real `inputNode` access
        // would not crash here — only the spy makes the skip assertable.
        final class Box: @unchecked Sendable { var calls = 0 }
        let box = Box()
        // Typed local (not a trailing closure) so SwiftFormat can't restyle the
        // labelled argument into a trailing closure.
        let spyRemove: (AVAudioEngine) -> Void = { _ in box.calls += 1 }
        let session = MicEngineSession(removeInputTap: spyRemove)

        session.teardown() // never started → must not remove the input tap

        XCTAssertEqual(box.calls, 0, "teardown() must not touch the input tap when the engine never started")
    }

    func testDroppedHandlerRunsDeinitStopWithoutCrash() {
        // The exact production path: create a handler whose start() never
        // succeeded (mirrors AudioCaptureSession dropping the local `mic` after
        // `.noInputDevice`), drop it, and let `deinit` → `stop()` run on the
        // session the recorder uses. The engine raised an NSException here on an
        // input-less host; its own guard is the test above.
        autoreleasepool {
            let handler = MicCaptureHandler(outputURL: tempURL())
            _ = handler // keep alive to the end of the scope, then deinit → stop()
        }
        // Reaching here without crashing is the assertion.
    }
}
