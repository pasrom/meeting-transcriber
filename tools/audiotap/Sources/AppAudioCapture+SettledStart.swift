import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// Where the settled start reads the output from, and how long it waits.
@available(macOS 14.2, *)
struct OutputRouteSource: Sendable {
    var limits = OutputRouteSettle.Limits()
    let read: @Sendable () -> OutputRouteReading

    static let real = Self {
        guard case let .value(device) = defaultOutputDeviceReading() else {
            return OutputRouteReading(deviceID: nil, transport: nil, nominalRate: 0, streamRate: 0)
        }
        let nominal = if case let .value(rate) = nominalSampleRateReading(deviceID: device) { rate } else { 0 }
        return OutputRouteReading(
            deviceID: device, transport: readDeviceTransportType(device), nominalRate: nominal,
            streamRate: AppAudioCapture.queryStreamSampleRate(deviceID: device),
        )
    }
}

/// Polls the output until `OutputRouteSettle` has a verdict, on a queue of its
/// own: a read can wait on a stuck audio server for good (issue #588). The main
/// queue ends the wait then, a little after the rule would have, so that the
/// rule's own verdict comes first and with the reading it was made on.
@available(macOS 14.2, *)
final class OutputRouteWait: Sendable {
    struct Outcome: Sendable {
        let verdict: OutputRouteSettle.Verdict
        /// Nil when no read came back in time.
        let reading: OutputRouteReading?
        let seconds: TimeInterval
    }

    private let source: OutputRouteSource
    private let queue = DispatchQueue(label: "com.meetingtranscriber.audiotap.output-settle", qos: .userInitiated)
    private let started = DispatchTime.now()
    /// Nil once the wait ended, by a verdict, the bound or `cancel()`.
    private let completion: OSAllocatedUnfairLock<(@Sendable (Outcome) -> Void)?>

    /// `completion` is called on the main queue, at most once, and not after
    /// `cancel()` returned there.
    init(_ source: OutputRouteSource, completion: @escaping @Sendable (Outcome) -> Void) {
        self.source = source
        self.completion = OSAllocatedUnfairLock(initialState: completion)
        DispatchQueue.main.asyncAfter(deadline: started + source.limits.bound + 4 * source.limits.poll) { [weak self] in
            self?.finish(.timedOut, reading: nil)
        }
        queue.async { [weak self] in self?.poll(OutputRouteSettle(limits: source.limits)) }
    }

    func cancel() {
        completion.withLock { $0 = nil }
    }

    private var elapsed: TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
    }

    private func poll(_ previous: OutputRouteSettle) {
        guard completion.withLock({ $0 != nil }) else { return }
        var rule = previous
        let reading = source.read()
        if let verdict = rule.observe(reading, at: elapsed) {
            DispatchQueue.main.async { [weak self] in self?.finish(verdict, reading: reading) }
            return
        }
        queue.asyncAfter(deadline: .now() + source.limits.poll) { [weak self, rule] in self?.poll(rule) }
    }

    /// Main queue.
    private func finish(_ verdict: OutputRouteSettle.Verdict, reading: OutputRouteReading?) {
        let completion = completion.withLock { stored in
            defer { stored = nil }
            return stored
        }
        completion?(Outcome(verdict: verdict, reading: reading, seconds: elapsed))
    }
}

/// Why the app track of a recording never started (issue #693). Only a start
/// beside a Bluetooth headset can end like this; any other throws.
public enum AppStartFailure: Equatable, Sendable {
    /// The last attempt's error, in words for the user.
    case error(String)
    /// The audio system did not come back from building the tap, or not in time.
    case noAnswer
}

/// The first start beside a microphone that was just opened (issue #693).
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// `start()`, unless both the microphone in use and the output are
    /// Bluetooth: opening that input can change the output's profile, and the
    /// tap is then built once the output has settled. `inputTransport` is asked
    /// only when the output is Bluetooth; nil means no input was opened.
    ///
    /// In that case this returns before the tap exists; an app without any
    /// process to tap still throws. Nothing waits in here,
    /// because it runs on the main thread and so does the stop a user asks for
    /// meanwhile. A tap that then cannot be built does not throw: it is retried
    /// like a restart and at the end reported through `onGiveUp`, while the
    /// microphone goes on recording.
    func start(besideInput inputTransport: () -> UInt32?) throws {
        if let outputRoute {
            let output = outputRoute.read()
            if output.isBluetooth, isBluetoothTransport(inputTransport()) {
                try checkThereIsAProcessToTap()
                startOnceSettled(outputRoute, from: output)
                return
            }
        }
        try start()
    }

    private func startOnceSettled(_ source: OutputRouteSource, from output: OutputRouteReading) {
        logger.info("App audio: Bluetooth microphone and output (\(output.nominalRate) Hz), building the tap once the output has settled")
        // From here on this is a restart that has not launched yet, so a stop,
        // a device change and a failing attempt meet the code that handles
        // them there, and its log lines are a restart's. The attempt reads the default output itself.
        _ = deviceChangeCoordinator.handle(.startDeferred)
        noteStarted()
        startFailure = .noAnswer
        outputRouteWait = OutputRouteWait(source) { [weak self] outcome in
            guard let self else { return }
            outputRouteWait = nil
            Self.log(outcome)
            completeRestart(due: .settledStartDue)
        }
    }

    private static func log(_ outcome: OutputRouteWait.Outcome) {
        let millis = Int(outcome.seconds * 1000)
        let output = outcome.reading.map { reading in
            "\(transportTypeName(reading.transport)), nominal \(reading.nominalRate) Hz, stream \(reading.streamRate) Hz"
        } ?? "not read"
        switch outcome.verdict {
        case .settled:
            logger.info("App audio: output settled after \(millis) ms (\(output, privacy: .public)), building the tap")

        case .timedOut:
            logger.warning("App audio: output not settled after \(millis) ms (\(output, privacy: .public)), building the tap anyway")
        }
    }
}
