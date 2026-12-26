@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import XCTest

/// The input the permission check opens, on scripted devices: what counts as
/// audio, what is an error, and that the device is given back.
@MainActor
final class MicInputProbeTests: XCTestCase {
    private typealias Device = ScriptedInputHAL

    /// The default input, as the check asks about access and not about the
    /// configured microphone. Silence is handed on like any other audio.
    func testAudioOfTheDefaultInputIsHandedOnSilentOrNot() throws {
        let device = ScriptedInputHAL()
        device.setDefaultInput(Device.headset)
        let log = TapLog()
        let probe = try open(device, log: log)
        defer { probe.close() }

        device.callBack(frames: 1600, levels: [0])
        device.callBack(frames: 1600, levels: [0.5])

        XCTAssertTrue(log.wait(for: 2))
        XCTAssertEqual(log.entries.map(\.firstSamples), [[0], [0.5]])
        XCTAssertEqual(device.calls, [
            .createIOProc(Device.headset), .observe(Device.headset), .start(Device.headset),
        ])
        XCTAssertFalse(probe.isHoldingAudioBack)
    }

    /// An IO proc that is called without samples is running and delivers
    /// nothing, which must not pass for silence.
    func testCallbacksWithoutSamplesHandNothingOn() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let probe = try open(device, log: log)
        defer { probe.close() }

        for _ in 0 ..< 10 {
            callMicIOProc(device.gate(), streams: [MicInputStream(samples: nil)])
        }

        XCTAssertFalse(log.wait(for: 1, timeout: 0.5))
    }

    // MARK: - Failures

    func testWithoutAnInputDeviceNothingIsOpened() {
        let device = ScriptedInputHAL()
        device.setDefaultInput(nil)

        guard case let .notOpened(error)? = failure(of: device), case MicCaptureError.noInputDevice = error
        else { XCTFail("not reported as a missing device")
            return
        }
        XCTAssertEqual(device.calls, [])
    }

    func testAnInputThatRefusesToStartIsNotOpened() {
        let device = ScriptedInputHAL()
        device.failStart(with: kAudioHardwareNotRunningError)

        guard case .notOpened? = failure(of: device) else { XCTFail("a refusal passed for something else")
            return
        }
    }

    /// A headset between two profiles answers nothing, or no channels.
    func testADeviceInTheMiddleOfAChangeIsReportedAsChanging() {
        let unreadable = ScriptedInputHAL()
        unreadable.makeUnreadable(ScriptedInputHAL.builtIn)
        let withoutChannels = ScriptedInputHAL()
        withoutChannels.set(\.channelCount, of: ScriptedInputHAL.builtIn, to: 0)

        for device in [unreadable, withoutChannels] {
            guard case .deviceChanging? = failure(of: device) else { XCTFail("a change passed for something else")
                return
            }
        }
    }

    func testADefaultThatMovesOnWhileItOpensIsReportedAsChangingAndGivenBack() {
        let device = ScriptedInputHAL()
        device.whileStarting { device.setDefaultInput(Device.headset) }

        guard case .deviceChanging? = failure(of: device) else { XCTFail("the old default passed for the microphone")
            return
        }
        wait(for: [device.released], timeout: 5)
    }

    /// A device that went away refuses to start, which says nothing about
    /// the one that takes its place.
    func testADeviceThatGoesAwayWhileItOpensIsReportedAsChanging() {
        let device = ScriptedInputHAL()
        device.failStart(with: kAudioHardwareBadDeviceError)
        device.whileStarting { device.switchOff(Device.builtIn) }

        guard case .deviceChanging? = failure(of: device) else { XCTFail("a change passed for a refusal")
            return
        }
    }

    func testSamplesTheRecorderDoesNotReadAreToldApart() {
        let device = ScriptedInputHAL()
        device.set(\.bitsPerChannel, of: Device.builtIn, to: 16)

        guard case .unsupportedSampleFormat? = failure(of: device) else { XCTFail("not told apart")
            return
        }
    }

    // MARK: - Changes of the open device

    /// The session holds back what a changed device delivers, so whoever waits
    /// for audio has to be told why none comes. The main run loop does not run
    /// in here: a check at launch waits while the main thread is busy.
    func testADeviceThatChangedIsReportedWithoutTheMainQueue() throws {
        let device = ScriptedInputHAL()
        let probe = try open(device)
        defer { probe.close() }

        device.set(\.sampleRate, of: Device.builtIn, to: 24000)
        device.raise(.configuration, on: Device.builtIn)
        device.events.sync {}

        XCTAssertTrue(probe.isHoldingAudioBack)
    }

    func testADeviceThatWentBackDeliversAgain() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let probe = try open(device, log: log)
        defer { probe.close() }

        device.set(\.sampleRate, of: Device.builtIn, to: 24000)
        device.raise(.configuration, on: Device.builtIn)
        device.drainEvents()
        device.set(\.sampleRate, of: Device.builtIn, to: 48000)
        device.raise(.configuration, on: Device.builtIn)
        device.drainEvents()

        XCTAssertFalse(probe.isHoldingAudioBack)
        XCTAssertTrue(device.deliver(to: log, frames: 9600))
    }

    func testClosingGivesTheDeviceBack() throws {
        let device = ScriptedInputHAL()
        let probe = try open(device)

        probe.close()

        wait(for: [device.released], timeout: 5)
        XCTAssertFalse(device.stoppedOnMain)
    }

    private func failure(of device: ScriptedInputHAL) -> MicInputProbe.Failure? {
        do {
            try open(device).close()
            return nil
        } catch {
            return error as? MicInputProbe.Failure
        }
    }

    private func open(_ device: ScriptedInputHAL, log: TapLog = TapLog()) throws -> MicInputProbe {
        try MicInputProbe.open(on: device.makeSession()) { log.append($0, AVAudioTime(hostTime: 0)) }
    }
}
