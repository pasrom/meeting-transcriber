@testable import Audio
@testable import MeetingTranscriber
import XCTest

/// Which picked files the export rebuilds from, copies, or refuses, and why.
/// File presence and the sidecar are stand-ins here; the files themselves are
/// `CombinedRecordingExportTests`' job.
final class CombinedRecordingExportPlanTests: XCTestCase {
    private let folder = URL(fileURLWithPath: "/recordings", isDirectory: true)
    private let stem = "20260311_1400_Weekly_Sync"

    private func url(_ suffix: String, extension fileExtension: String = "wav") -> URL {
        folder.appendingPathComponent(stem + RecordingFileSuffix.kept(suffix, extension: fileExtension))
    }

    private var app: URL {
        url(RecordingFileSuffix.app)
    }

    private var mic: URL {
        url(RecordingFileSuffix.mic)
    }

    private var mix: URL {
        url(RecordingFileSuffix.mix)
    }

    private var sidecarURL: URL {
        folder.appendingPathComponent(stem + RecordingSidecar.recordingFilenameSuffix)
    }

    private func sidecar(delay: TimeInterval = 0.3, app: String? = "a", mic: String? = "m") -> RecordingSidecar {
        RecordingSidecar(
            title: "Weekly Sync", appName: "Teams", startedAt: Date(), stoppedAt: Date(), participants: [],
            micDelaySeconds: delay, trigger: .auto, mixFilename: "x", appFilename: app, micFilename: mic,
        )
    }

    /// `sidecar` stands in for what `RecordingSidecar.readForReimport`
    /// reads for a folder and stem; which file it reads first is the
    /// export tests' job, on real files.
    private func plan(
        _ picked: [URL], present: [URL] = [], sidecar: RecordingSidecar? = nil,
    ) -> Result<CombinedRecordingExportPlan.Request, CombinedRecordingExportPlan.Refusal> {
        let files = Set(picked + present)
        return CombinedRecordingExportPlan.request(
            for: picked, isFile: { files.contains($0) },
            readSidecar: { folder, stem in folder == self.folder && stem == self.stem ? sidecar : nil },
        )
    }

    // MARK: - Rebuild

    func testTwoTracksAndTheirSidecarRebuildWithTheRecordedDelay() throws {
        let request = try plan([app, mic], sidecar: sidecar(delay: 0.3)).get()
        XCTAssertEqual(request.source, .rebuild(app: app, mic: mic, micDelay: 0.3))
        XCTAssertEqual(request.suggestedName, stem + "_mix.wav")
    }

    /// The delay is the sidecar's, never zero: a negative one too.
    func testANegativeDelayIsTakenAsRecorded() throws {
        let request = try plan([app, mic], sidecar: sidecar(delay: -0.25)).get()
        XCTAssertEqual(request.source, .rebuild(app: app, mic: mic, micDelay: -0.25))
    }

    /// Picking the sidecar alone finds the tracks beside it, in either container.
    func testTheSidecarAloneFindsFLACTracksBesideIt() throws {
        let appFLAC = url(RecordingFileSuffix.app, extension: "flac")
        let micFLAC = url(RecordingFileSuffix.mic, extension: "flac")
        let request = try plan([sidecarURL], present: [appFLAC, micFLAC], sidecar: sidecar()).get()
        XCTAssertEqual(request.source, .rebuild(app: appFLAC, mic: micFLAC, micDelay: 0.3))
        XCTAssertEqual(request.suggestedName, stem + "_mix.wav", "a rebuild is always a WAV")
    }

    /// One track picked, its partner beside it: still one recording.
    func testOneTrackPickedFindsItsPartnerBesideIt() throws {
        let request = try plan([app], present: [mic], sidecar: sidecar()).get()
        XCTAssertEqual(request.source, .rebuild(app: app, mic: mic, micDelay: 0.3))
    }

    /// A track in both containers: the WAV, as an import takes it.
    func testBothSpellingsOfATrackTakeTheWAV() throws {
        let appFLAC = url(RecordingFileSuffix.app, extension: "flac")
        let request = try plan([appFLAC, app, mic], sidecar: sidecar()).get()
        XCTAssertEqual(request.source, .rebuild(app: app, mic: mic, micDelay: 0.3))
    }

    // MARK: - A recording that still has its mix

    func testAMixBesideTheTracksIsCopied() throws {
        let request = try plan([app, mic], present: [mix], sidecar: sidecar()).get()
        XCTAssertEqual(request.source, .copy(mix: mix))
        XCTAssertEqual(request.suggestedName, mix.lastPathComponent)
    }

    /// Kept as FLAC, the copy keeps its container and its name says so.
    func testAFLACMixIsCopiedUnderItsOwnExtension() throws {
        let mixFLAC = url(RecordingFileSuffix.mix, extension: "flac")
        let request = try plan([mixFLAC]).get()
        XCTAssertEqual(request.source, .copy(mix: mixFLAC))
        XCTAssertEqual(request.suggestedName, stem + "_mix.flac")
    }

    /// A single-track recording keeps its mix: copied, no sidecar needed.
    func testASingleTrackRecordingWithItsMixIsCopied() throws {
        XCTAssertEqual(try plan([mic], present: [mix]).get().source, .copy(mix: mix))
    }

    /// A picked mix that is no file to copy (a crash left it at zero
    /// bytes) is passed over like one found beside: the tracks are rebuilt.
    func testAPickedMixThatIsNoFileIsRebuiltFromTheTracks() throws {
        let present: Set<URL> = [app, mic, sidecarURL]
        let request = try CombinedRecordingExportPlan.request(
            for: [app, mic, sidecarURL, mix], isFile: { present.contains($0) },
            readSidecar: { _, _ in self.sidecar(delay: 0.3) },
        ).get()
        XCTAssertEqual(request.source, .rebuild(app: app, mic: mic, micDelay: 0.3))
    }

    // MARK: - Refusals

    func testASingleTrackWithoutAMixIsRefused() {
        XCTAssertEqual(plan([mic], sidecar: sidecar()), .failure(.oneTrack(stem: stem)))
    }

    /// Without the sidecar the delay is unknown; zero would be a shifted file.
    func testTwoTracksWithoutASidecarAreRefused() {
        XCTAssertEqual(plan([app, mic]), .failure(.noSidecar(stem: stem)))
    }

    func testASidecarWithoutBothTrackNamesIsRefused() {
        XCTAssertEqual(
            plan([app, mic], sidecar: sidecar(app: nil)), .failure(.sidecarWithoutTwoTracks(stem: stem)),
        )
        XCTAssertEqual(
            plan([app, mic], sidecar: sidecar(delay: .nan)), .failure(.impossibleOffset(stem: stem)),
        )
    }

    func testTwoRecordingsAreRefused() {
        let other = folder.appendingPathComponent("20260312_0900_Standup_mic.wav")
        XCTAssertEqual(plan([app, other], sidecar: sidecar()), .failure(.severalRecordings))
    }

    /// The same stem in two folders is two recordings.
    func testOneStemInTwoFoldersIsTwoRecordings() {
        let elsewhere = URL(fileURLWithPath: "/elsewhere").appendingPathComponent(mic.lastPathComponent)
        XCTAssertEqual(plan([app, elsewhere], sidecar: sidecar()), .failure(.severalRecordings))
    }

    func testAFileThatIsNoTrackIsRefused() {
        XCTAssertEqual(plan([folder.appendingPathComponent("notes.md")]), .failure(.notARecording))
        XCTAssertEqual(plan([]), .failure(.notARecording))
    }

    /// Every refusal says what to do, in a sentence the row shows.
    func testEveryRefusalHasAMessage() {
        let refusals: [CombinedRecordingExportPlan.Refusal] = [
            .notARecording, .severalRecordings, .oneTrack(stem: stem), .noSidecar(stem: stem),
            .sidecarWithoutTwoTracks(stem: stem), .impossibleOffset(stem: stem), .insideRecordingsFolder,
        ]
        XCTAssertEqual(Set(refusals.map(\.message)).count, refusals.count)
        XCTAssertTrue(CombinedRecordingExportPlan.Refusal.noSidecar(stem: stem).message.contains(stem + "_recording.json"))
    }

    // MARK: - Destination

    func testADestinationInTheRecordingsFolderIsRefused() throws {
        let output = URL(fileURLWithPath: "/out", isDirectory: true)
        let request = try plan([app, mic], sidecar: sidecar()).get()
        func refusal(_ path: String) -> CombinedRecordingExportPlan.Refusal? {
            CombinedRecordingExportPlan.refusal(forDestination: URL(fileURLWithPath: path), of: request, outputFolders: [output])
        }
        XCTAssertEqual(refusal("/out/recordings/x_mix.wav"), .insideRecordingsFolder)
        XCTAssertNil(refusal("/out/x_mix.wav"))
    }

    /// A recording from another folder (an earlier output folder): its own
    /// folder is refused too, which also keeps the export off its tracks.
    func testADestinationBesideTheRecordingIsRefused() throws {
        let output = URL(fileURLWithPath: "/out", isDirectory: true)
        let request = try plan([app, mic], sidecar: sidecar()).get()
        for destination in [folder.appendingPathComponent("x_mix.wav"), app] {
            XCTAssertEqual(
                CombinedRecordingExportPlan.refusal(forDestination: destination, of: request, outputFolders: [output]),
                .insideRecordingsFolder, destination.lastPathComponent,
            )
        }
    }
}
