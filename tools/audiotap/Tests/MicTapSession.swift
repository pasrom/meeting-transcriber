@testable import AudioTapLib
@preconcurrency import AVFoundation

/// A microphone engine session that reports a fixed hardware format and keeps
/// the tap block the handler installs, so a test can drive real buffers through
/// the production tap block and read back what reached the file.
final class MicTapSession: MicEngineSessionProviding {
    let followsSystemDefaultInput = false
    let notificationObject: AnyObject = NSObject()
    let format: AVAudioFormat
    var tapBlock: AVAudioNodeTapBlock?

    init(format: AVAudioFormat) {
        self.format = format
    }

    // swiftlint:disable:next unneeded_throws_rethrows
    func hardwareFormat(deviceUID _: String?) throws -> AVAudioFormat {
        format
    }

    func installTap(format _: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) {
        tapBlock = block
    }

    func start() {}
    func teardown() {}
}
