@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Which listed recordings a mix proof is tried on. Every answer but
/// `attempt` keeps the mix; these pin each condition on its own.
final class KeptMixPolicyTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/out")
    private var recordings: URL {
        root.appendingPathComponent("recordings", isDirectory: true)
    }

    private let stem = "20270115_120000_ab12cd34"

    private var environment: RecordingRetentionPolicy.Environment {
        .init(
            excludedPaths: [], scopedRoot: nil, fileExists: { _ in true }, hasContent: { _ in true },
            resolve: { $0 }, canList: { _ in true },
        )
    }

    private func url(_ suffix: String, stem: String? = nil, in folder: URL? = nil) -> URL {
        (folder ?? recordings).appendingPathComponent((stem ?? self.stem) + suffix)
    }

    private var mix: URL {
        url(RecordingFileSuffix.mix)
    }

    private var app: URL {
        url(RecordingFileSuffix.app)
    }

    private var mic: URL {
        url(RecordingFileSuffix.mic)
    }

    private var sidecar: URL {
        url(RecordingSidecar.recordingFilenameSuffix)
    }

    private func dualSidecar(delay: TimeInterval = 0.3, app: String? = "a_app.wav", mic: String? = "a_mic.wav") -> RecordingSidecar {
        RecordingSidecar(
            title: "Weekly Sync", appName: "Teams", startedAt: Date(), stoppedAt: Date(), participants: [],
            micDelaySeconds: delay, trigger: .auto, mixFilename: "a_mix.wav", appFilename: app, micFilename: mic,
        )
    }

    private func decide(_ paths: [URL], sidecar: RecordingSidecar? = nil) -> KeptMixPolicy.Decision {
        KeptMixPolicy.decide(
            KeptMixPolicy.files(of: paths, root: root, environment: environment), sidecar: sidecar ?? dualSidecar(),
        )
    }

    func testAListedTwoTrackRecordingWithItsSidecarIsAttemptedWithTheSidecarsDelay() {
        XCTAssertEqual(
            decide([mix, app, mic, sidecar], sidecar: dualSidecar(delay: -0.25)),
            .attempt(.init(mix: mix, app: app, mic: mic, sidecar: sidecar), micDelay: -0.25),
        )
    }

    func testTracksInEitherContainerAreTaken() {
        let flacApp = url(RecordingFileSuffix.kept(RecordingFileSuffix.app, extension: "flac"))
        let flacMix = url(RecordingFileSuffix.kept(RecordingFileSuffix.mix, extension: "flac"))
        XCTAssertEqual(
            decide([flacMix, flacApp, mic, sidecar]),
            .attempt(.init(mix: flacMix, app: flacApp, mic: mic, sidecar: sidecar), micDelay: 0.3),
        )
    }

    func testASingleTrackRecordingKeepsItsMix() {
        XCTAssertEqual(decide([mix]), .skip(.singleTrack))
        XCTAssertEqual(decide([mix, mic, sidecar]), .skip(.singleTrack))
        XCTAssertEqual(decide([mix, app, sidecar]), .skip(.singleTrack))
    }

    func testNoListedSidecarKeepsTheMix() {
        XCTAssertEqual(decide([mix, app, mic]), .skip(.noSidecar))
    }

    func testAnUnreadableSidecarKeepsTheMix() {
        XCTAssertEqual(
            KeptMixPolicy.decide(KeptMixPolicy.files(of: [mix, app, mic, sidecar], root: root, environment: environment), sidecar: nil),
            .skip(.sidecarUnreadable),
        )
    }

    func testASidecarThatNamesNoPairKeepsTheMix() {
        XCTAssertEqual(decide([mix, app, mic, sidecar], sidecar: dualSidecar(app: nil)), .skip(.sidecarUnreadable))
        XCTAssertEqual(decide([mix, app, mic, sidecar], sidecar: dualSidecar(mic: nil)), .skip(.sidecarUnreadable))
    }

    func testTwoMixesOrAMissingTrackKeepTheMix() {
        let flacMix = url(RecordingFileSuffix.kept(RecordingFileSuffix.mix, extension: "flac"))
        XCTAssertEqual(decide([mix, flacMix, app, mic, sidecar]), .skip(.ambiguous))
        XCTAssertEqual(decide([app, mic, sidecar]), .skip(.noMix))
    }

    func testFilesOfAnotherStemKeepTheMix() {
        XCTAssertEqual(decide([mix, url(RecordingFileSuffix.app, stem: "other"), mic, sidecar]), .skip(.stemsDiffer))
        XCTAssertEqual(decide([mix, app, mic, url(RecordingSidecar.recordingFilenameSuffix, stem: "other")]), .skip(.stemsDiffer))
    }

    func testAFileOutsideTheRecordingsFolderKeepsTheMix() {
        XCTAssertEqual(decide([mix, app, url(RecordingFileSuffix.mic, in: root), sidecar]), .skip(.outsideFolder))
    }

    /// Only a regular file whose content is here passes; a gone track keeps
    /// the mix for good, since the mix may be its only copy.
    func testTheFileFactsBeforeTheProof() {
        let stamp = RecordingCompactionPlan.TrackFacts.Stamp(size: 1, modified: Date())
        let regular = RecordingCompactionPlan.TrackFacts(source: .regular(stamp))
        var evicted = regular
        evicted.evicted = true
        XCTAssertNil(KeptMixPolicy.skip(for: [regular, regular]))
        XCTAssertEqual(KeptMixPolicy.skip(for: [regular, .init(source: .missing)]), .trackMissing)
        XCTAssertEqual(KeptMixPolicy.skip(for: [regular, .init(source: .notRegular)]), .notRegularFile)
        XCTAssertEqual(KeptMixPolicy.skip(for: [regular, .init(source: .unreadable)]), .unreadable)
        XCTAssertEqual(KeptMixPolicy.skip(for: [evicted]), .evicted)
        let empty = RecordingCompactionPlan.TrackFacts(source: .regular(.init(size: 0, modified: Date())))
        XCTAssertEqual(KeptMixPolicy.skip(for: [regular, empty]), .emptyFile)
    }

    /// What may change by the next run keeps the mark; what repeats does not.
    func testWhichReasonsKeepTheMark() {
        let retried = KeptMixPolicy.Skip.allCases.filter { !$0.isPermanent }
        XCTAssertEqual(Set(retried), [.ambiguous, .evicted, .unreadable, .lowSpace, .rebuildFailed, .recheckFailed, .unlinkFailed, .cancelled])
    }
}
