@preconcurrency import AVFoundation
import ObjectiveC
import XCTest

/// Fails a test that asks macOS about the real microphone.
///
/// The app's permission check and the start of a recording ask
/// `AVCaptureDevice` for the grant before they open the microphone or raise the
/// permission prompt. A test that gets there without a stand-in depends on the
/// machine: where the grant is there, it opens the real input. Both questions
/// are answered with a refusal here, after which the app opens nothing, and the
/// test fails on every machine alike.
///
/// Installed by `TestBundleLoad` when the test bundle is loaded, not from a
/// helper: the test that needs it is the one that forgot the helper.
@objc(LiveMicrophoneGuard)
final class LiveMicrophoneGuard: NSObject {
    static let message = "Something asked macOS about the real microphone: this test, or a task that an earlier "
        + "test left running. Give the code under test a stand-in, such as PermissionHooks.standIn(), "
        + "or readPermissions for the Settings views."

    @objc
    static func install() {
        let status: @convention(block) (AnyObject, AVMediaType) -> AVAuthorizationStatus = { _, _ in
            XCTFail(message)
            return .denied
        }
        answer(#selector(AVCaptureDevice.authorizationStatus(for:)), with: status)

        let request: @convention(block) (AnyObject, AVMediaType, @Sendable (Bool) -> Void) -> Void = { _, _, answer in
            XCTFail(message)
            answer(false)
        }
        answer(#selector(AVCaptureDevice.requestAccess(for:completionHandler:)), with: request)
    }

    private static func answer(_ question: Selector, with block: Any) {
        guard let method = class_getClassMethod(AVCaptureDevice.self, question) else {
            fatalError("AVCaptureDevice does not answer \(question)")
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
}
