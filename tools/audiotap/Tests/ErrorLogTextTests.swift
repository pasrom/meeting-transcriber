@testable import AudioTapLib
import XCTest

/// What the capture log says about an error in the clear.
final class ErrorLogTextTests: XCTestCase {
    /// A system error's own text names the recording's file.
    func testASystemErrorShowsDomainAndCodeOnly() {
        let error = CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: "/Users/speaker/Budget talk_mic.wav"])
        XCTAssertTrue(error.localizedDescription.contains("Budget talk"), "the text it must not show")

        XCTAssertEqual(error.logText, "NSCocoaErrorDomain 513")
    }

    /// An AVFoundation error says little; the status underneath says which call refused.
    func testTheErrorsUnderneathAreNamedToo() {
        let status = NSError(domain: NSOSStatusErrorDomain, code: -50)
        let error = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: status])
        XCTAssertEqual(error.logText, "AVFoundationErrorDomain -11800 <- NSOSStatusErrorDomain -50")
    }

    /// The app tells this package's errors apart by these domains.
    func testThePackagesDomainsStayAsTheAppReadsThem() {
        XCTAssertEqual(AppAudioCapture.errorDomain, "audiotap")
        XCTAssertEqual((MicInputError.notPrepared as NSError).domain, "AudioTapLib.MicInputError")
    }

    /// The stage that failed is what these lines are read for.
    func testThePackagesOwnErrorsKeepTheirText() {
        XCTAssertEqual(
            AppAudioCapture.buildError("start the device", -50).logText, "Failed to start the device (status: -50)",
        )
        XCTAssertEqual(MicCaptureError.noInputDevice.logText, "No microphone hardware available")
        XCTAssertEqual(MicInputError.callFailed("AudioDeviceStart", -50).logText, "Opening the microphone failed: AudioDeviceStart returned -50")
    }
}
