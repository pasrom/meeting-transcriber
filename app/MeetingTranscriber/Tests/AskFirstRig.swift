@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Parks every question, like the real notification, until it is answered.
final class AskFirstPrompt: AppNotifying {
    private(set) var bodies: [String] = []
    private(set) var offeredNever: [Bool] = []
    private var continuation: CheckedContinuation<ConsentAnswer, Never>?

    var count: Int {
        bodies.count
    }

    var isOpen: Bool {
        continuation != nil
    }

    func notify(title _: String, body _: String, urgency _: NotificationUrgency) {}

    @MainActor
    func askToRecord(title _: String, body: String, offersNever: Bool) async -> ConsentAnswer {
        bodies.append(body)
        offeredNever.append(offersNever)
        return await withCheckedContinuation { continuation = $0 }
    }

    @discardableResult
    func answer(_ answer: ConsentAnswer) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: answer)
        return true
    }

    func resolveBrowserConsent(granted: Bool) -> Bool {
        answer(granted ? .granted : .declined)
    }
}

/// What the "Ask before recording" tests drive the loop with: a fake Core Audio
/// and IOKit under the production detectors, and what the loop did with it.
///
/// Time is virtual (`now`), and the loop's sleeps only count the polls, so
/// "the call ended" is a number of polls with the clock moved past the grace
/// period, not a real wait.
@MainActor
final class AskFirstRig {
    static let whatsAppID = "net.whatsapp.WhatsApp"
    static let faceTimeID = "com.apple.avconferenced"
    static let slackID = "com.tinyspeck.slackmacgap"
    static let grace: TimeInterval = 15
    /// Just over the time a detector leaves an app alone after its recording.
    static let cooldown: TimeInterval = 6

    /// Bundle IDs of the processes capturing the microphone.
    var microphone: Set<String> = []
    var assertions: [Int32: [[String: Any]]] = [:]
    /// Who signed the processes that hold assertions.
    var signers: [pid_t: ProcessSigner] = [700: .team(PowerAssertionFixture.microsoft)]
    var now = Date()
    var polls = 0
    /// The recorders that were started, in order, and the apps they record.
    var recorders: [MockRecorder] = []
    var recorded: [String] = []
    var settings: AppSettings?
    let prompt = AskFirstPrompt()
    /// Run while a recorder starts, before `start` returns.
    var onStart: (() throws -> Void)?

    /// The resets the loop asked the detectors for; nil is every app at once.
    var resets: [String?] = []

    /// Keeps the next recorder from being handed over, as standalone
    /// captions that still close their capture would.
    var holdFactory = false
    var heldFactory: CheckedContinuation<Void, Never>?

    /// Keeps the next stop from returning, as a long mix would.
    var holdStops = false
    var heldStop: CheckedContinuation<Void, Never>?

    func releaseFactory() {
        holdFactory = false
        heldFactory?.resume()
        heldFactory = nil
    }

    func releaseStop() {
        holdStops = false
        heldStop?.resume()
        heldStop = nil
    }

    /// A browser holding a WebRTC connection open.
    static let browserCall: [Int32: [[String: Any]]] = [
        800: [[
            "Process Name": "Google Chrome",
            "AssertName": "WebRTC has active PeerConnections",
            "AssertType": "NoIdleSleepAssertion",
            "AssertionId": 90,
        ]],
    ]

    /// A native Teams call, identified by its assertion ID.
    static func teamsCall(id: Int) -> [Int32: [[String: Any]]] {
        [700: [[
            "Process Name": "MSTeams",
            "AssertName": "Microsoft Teams Call in progress",
            "AssertType": "PreventUserIdleDisplaySleep",
            "AssertionId": id,
        ]]]
    }

    func drive(_ detector: PowerAssertionDetector) {
        detector.assertionProvider = { self.assertions }
        detector.knownProcesses.reader = PowerAssertionFixture.reader { self.signers[$0] ?? .nobody }
        detector.windowListProvider = { [] }
        detector.nowProvider = { self.now }
    }

    /// Let the loop poll `count` more times. Fails when it does not: "nothing
    /// was recorded" is also true of a loop that stalled.
    func waitForPolls(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let target = polls + count
        let deadline = ContinuousClock.now + regressionCeiling
        while polls < target, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThanOrEqual(polls, target, "the loop stopped polling", file: file, line: line)
    }

    /// Let what an answer started on the main actor run.
    func waitUntilIdle() async {
        for _ in 0 ..< 20 {
            await Task.yield()
        }
    }

    /// Make a call go away for longer than the grace period.
    func endCall(_ remove: () -> Void, beforeTheLastPolls: () -> Void = {}) async {
        remove()
        await waitForPolls(3)
        now += Self.grace + 1
        beforeTheLastPolls()
        await waitForPolls(3)
    }

    /// The same for every call on the microphone.
    func endCalls() async {
        await endCall { microphone = [] }
    }
}

/// Finds nothing; notes the resets.
private final class ResetProbe: MeetingDetecting {
    private let onReset: (String?) -> Void

    init(onReset: @escaping (String?) -> Void) {
        self.onReset = onReset
    }

    func checkOnce() -> DetectedMeeting? {
        nil
    }

    func isMeetingActive(_: DetectedMeeting) -> Bool {
        false
    }

    func reset(appName: String?) {
        onReset(appName)
    }
}

@MainActor
extension XCTestCase {
    /// The loop over the stored setting, `WatchingController.defaultDetectors`
    /// and the rig.
    func makeAskFirstLoop(
        _ rig: AskFirstRig, watching: [ReferenceWritableKeyPath<AppSettings, Bool>], askingFirst: [String],
        addedApps: [String] = [], maxDuration: TimeInterval = 14400, gracePeriod: TimeInterval = AskFirstRig.grace,
    ) throws -> WatchLoop {
        let settings = try makeIsolatedSettings()
        for app in [\.watchTeams, \.watchZoom, \.watchWebex] as [ReferenceWritableKeyPath<AppSettings, Bool>] {
            settings[keyPath: app] = false
        }
        for app in watching {
            settings[keyPath: app] = true
        }
        settings.watchCustomApps = addedApps
        settings.askBeforeRecordingApps = askingFirst
        rig.settings = settings

        let detectors = WatchingController.defaultDetectors(settings: settings)
        let assertions = try XCTUnwrap(detectors.lazy.compactMap { $0 as? PowerAssertionDetector }.first)
        rig.drive(assertions)
        let microphone = try XCTUnwrap(detectors.lazy.compactMap { $0 as? MicInputDetector }.first)
        microphone.processProvider = {
            rig.microphone.sorted().enumerated().map { index, bundleID in
                .init(bundleID: bundleID, pid: pid_t(100 + index), isRunningInput: true)
            }
        }
        microphone.windowListProvider = { [] }
        microphone.nowProvider = { rig.now }
        microphone.mainAppPIDProvider = { _ in nil }

        let outputDir = try makeTempDirectory(prefix: "ask_first_audio")
        var built: WatchLoop?
        let loop = WatchLoop(
            detector: CompositeMeetingDetector(detectors + [ResetProbe { rig.resets.append($0) }]),
            recorderFactory: {
                if rig.holdFactory { await withCheckedContinuation { rig.heldFactory = $0 } }
                let recorder = MockRecorder()
                recorder.canMuteMic = true
                recorder.mixPath = outputDir.appendingPathComponent("\(UUID().uuidString).wav")
                recorder.stopGate = {
                    guard rig.holdStops else { return }
                    await withCheckedContinuation { rig.heldStop = $0 }
                }
                recorder.onStart = { [weak recorder] in
                    try rig.onStart?()
                    if let recorder { rig.recorders.append(recorder) }
                    rig.recorded.append(built?.currentMeeting?.pattern.appName ?? "?")
                }
                return recorder
            },
            pollInterval: 1,
            endGracePeriod: gracePeriod,
            maxDuration: maxDuration,
            notifier: rig.prompt,
            nowProvider: { rig.now },
            sleepProvider: { _ in
                rig.polls += 1
                try await Task.sleep(for: .milliseconds(2))
            },
            denyListStore: ConsentDenyListStore(settings: settings),
        )
        loop.permissionChecker = {
            HealthCheckResult(screenRecording: .healthy, microphone: .healthy)
        }
        built = loop
        return loop
    }
}
