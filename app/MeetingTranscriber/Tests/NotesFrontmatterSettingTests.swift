@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import Pipeline
import ViewInspector
import XCTest

@MainActor
final class NotesFrontmatterSettingTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var settings: AppSettings!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var apiKeyAccount: String!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var claudeAPIKeyAccount: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "NotesFrontmatterSettingTests-\(getpid())-\(UUID().uuidString)"
        apiKeyAccount = "NotesFrontmatterSettingTests-openAIAPIKey-\(getpid())-\(UUID().uuidString)"
        claudeAPIKeyAccount = "\(suiteName ?? "")-claude"
        defaults = DefaultsSuite.open(suiteName)
        settings = AppSettings(
            defaults: defaults, apiKeyAccount: apiKeyAccount, claudeAPIKeyAccount: claudeAPIKeyAccount,
        )
    }

    override func tearDown() async throws {
        settings = nil
        DefaultsSuite.remove(suiteName)
        defaults = nil
        suiteName = nil
        KeychainHelper.delete(key: apiKeyAccount)
        KeychainHelper.delete(key: claudeAPIKeyAccount)
        apiKeyAccount = nil
        claudeAPIKeyAccount = nil
        try await super.tearDown()
    }

    func testAddFrontmatterToNotesDefaultsToOffAndPersists() {
        XCTAssertFalse(settings.addFrontmatterToNotes)

        settings.addFrontmatterToNotes = true
        XCTAssertEqual(defaults.object(forKey: "addFrontmatterToNotes") as? Bool, true)
        XCTAssertTrue(AppSettings(defaults: defaults, apiKeyAccount: apiKeyAccount).addFrontmatterToNotes)
    }

    func testAddFrontmatterToNotesToggleWritesBackToSettings() throws {
        let toggle = try MeetingNotesSettingsView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.addFrontmatterToNotesToggle)
            .find(ViewType.Toggle.self)
        try toggle.tap()

        XCTAssertTrue(settings.addFrontmatterToNotes)
    }

    #if !APPSTORE
        func testTheStateSnapshotFollowsTheSetting() {
            XCTAssertFalse(settings.rpcSettingsSnapshot().output.addFrontmatterToNotes)

            settings.addFrontmatterToNotes = true

            XCTAssertTrue(settings.rpcSettingsSnapshot().output.addFrontmatterToNotes)
        }
    #endif

    /// A job admitted after the setting is switched on keeps it, as the other
    /// notes options do.
    func testANewJobIsStampedWithTheSetting() throws {
        let dir = try makeTempDirectory(prefix: "notes-frontmatter-stamp")
        let queue = PipelineQueue(
            engine: MockEngine(),
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { nil },
            outputDir: dir,
            logDir: dir,
            stagingDir: dir,
            transcriptOutputOptionsProvider: {
                TranscriptOutputOptions(
                    includeFullTranscriptInProtocol: true, saveRawTranscriptSeparately: true,
                    useAITitleForFilenames: false, addFrontmatterToNotes: true,
                )
            },
            inFlightRuns: InFlightRunRegistry(),
        )
        var job = PipelineJob(meetingTitle: "Sync", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)

        queue.stampTranscriptOutputOptions(on: &job)

        XCTAssertTrue(try XCTUnwrap(job.addFrontmatterToNotes))
    }
}
