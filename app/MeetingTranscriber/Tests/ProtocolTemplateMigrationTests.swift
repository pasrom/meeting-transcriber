@testable import Core
@testable import MeetingTranscriber
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// The one-time carry-over of the custom prompt from before templates, against
/// a temp folder and scratch defaults suites standing in for the dev and the
/// release build, which share the folder but not their defaults.
final class ProtocolTemplateMigrationTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var root: URL!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var store: ProtocolTemplateStore!

    private let key = AppSettings.defaultProtocolTemplateKey
    private let legacyText = "My committee prompt in {LANGUAGE}.\n"

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = try makeTempDirectory(prefix: "protocol-template-migration")
        store = ProtocolTemplateStore(directory: root.appendingPathComponent("Protocol Templates", isDirectory: true))
    }

    private var legacyPrompt: URL {
        root.appendingPathComponent("protocol_prompt.md")
    }

    private var marker: URL {
        store.directory.appendingPathComponent(ProtocolTemplateMigration.markerFilename)
    }

    /// A fresh defaults domain, standing in for one build's UserDefaults.
    private func makeDefaults() throws -> UserDefaults {
        let name = "ProtocolTemplateMigrationTests-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        return try XCTUnwrap(DefaultsSuite.open(name))
    }

    private func migrate(_ defaults: UserDefaults) {
        ProtocolTemplateMigration.run(defaults: defaults, legacyPrompt: legacyPrompt, store: store)
    }

    private func markerText() throws -> String {
        try String(contentsOf: marker, encoding: .utf8)
    }

    // MARK: - First launch

    func testWithoutALegacyPromptTheBuiltInIsTheDefault() throws {
        let defaults = try makeDefaults()

        migrate(defaults)

        XCTAssertEqual(defaults.string(forKey: key), "")
        XCTAssertEqual(try markerText(), "")
        XCTAssertEqual(store.names(), [])
        XCTAssertEqual(AppSettings(defaults: defaults).defaultProtocolTemplate, .builtIn)
    }

    func testABlankLegacyPromptIsNotCopied() throws {
        try " \n\t\n".write(to: legacyPrompt, atomically: true, encoding: .utf8)
        let defaults = try makeDefaults()

        migrate(defaults)

        XCTAssertEqual(store.names(), [])
        XCTAssertEqual(defaults.string(forKey: key), "")
    }

    func testTheLegacyPromptBecomesTheDefaultTemplateAndStaysUntouched() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        let legacyBytes = try Data(contentsOf: legacyPrompt)
        let defaults = try makeDefaults()

        migrate(defaults)

        XCTAssertEqual(store.names(), ["Custom Prompt"])
        XCTAssertEqual(try Data(contentsOf: store.fileURL(named: "Custom Prompt")), legacyBytes)
        XCTAssertEqual(try markerText(), "Custom Prompt")
        XCTAssertEqual(AppSettings(defaults: defaults).defaultProtocolTemplate, .file(name: "Custom Prompt"))
        XCTAssertEqual(try Data(contentsOf: legacyPrompt), legacyBytes, "the legacy prompt was modified")
    }

    /// Settings may create the folder, and a template in it, before the
    /// migration ever ran; the folder existing must not count as migrated.
    func testAFolderCreatedBeforeTheMigrationStillMigratesUnderAFreeName() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try store.create(name: "custom prompt")
        let defaults = try makeDefaults()

        migrate(defaults)

        XCTAssertEqual(store.names(), ["custom prompt", "Custom Prompt 2"])
        XCTAssertEqual(store.text(for: .file(name: "Custom Prompt 2")), legacyText)
        XCTAssertEqual(defaults.string(forKey: key), "Custom Prompt 2")
    }

    /// The marker records completion: a later launch neither copies the
    /// prompt again nor brings back a template the user deleted.
    func testALaterLaunchCopiesNothingAgain() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        let defaults = try makeDefaults()
        migrate(defaults)
        try FileManager.default.removeItem(at: store.fileURL(named: "Custom Prompt"))

        migrate(defaults)

        XCTAssertEqual(store.names(), [])
    }

    // MARK: - Failure and retry

    func testAFailedCopyWritesNoMarkerAndTheNextLaunchMigrates() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        let fm = FileManager.default
        let folder = store.directory.path
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // Read-only: the folder exists, as Settings would leave it, but the copy cannot be written.
        try makeReadOnly(folder)
        let defaults = try makeDefaults()

        migrate(defaults)

        XCTAssertFalse(fm.fileExists(atPath: marker.path), "a marker was written although nothing was copied")
        XCTAssertNil(defaults.object(forKey: key), "the failed launch fixed the default at the built-in")
        XCTAssertEqual(AppSettings(defaults: defaults).defaultProtocolTemplate, .builtIn)
        XCTAssertEqual(try String(contentsOf: legacyPrompt, encoding: .utf8), legacyText)

        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        migrate(defaults)

        XCTAssertEqual(store.names(), ["Custom Prompt"])
        XCTAssertEqual(defaults.string(forKey: key), "Custom Prompt")
    }

    /// A marker that is there but cannot be read as text names no copy, so
    /// this build neither copies the legacy prompt nor settles on a default;
    /// once the marker reads again, the next launch adopts as usual.
    func testAnUnreadableMarkerLeavesTheDefaultUnsetUntilItReadsAgain() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let notUTF8 = Data([0xFF, 0xFE, 0xFD])
        try notUTF8.write(to: marker)
        let defaults = try makeDefaults()

        migrate(defaults)

        XCTAssertNil(defaults.object(forKey: key), "an unreadable marker fixed the default")
        XCTAssertEqual(store.names(), [], "an unreadable marker made a copy")
        XCTAssertEqual(try Data(contentsOf: marker), notUTF8, "the marker was rewritten")

        // Readable again, naming the copy the other build made.
        try legacyText.write(to: store.fileURL(named: "Custom Prompt"), atomically: true, encoding: .utf8)
        try "Custom Prompt".write(to: marker, atomically: true, encoding: .utf8)
        migrate(defaults)

        XCTAssertEqual(defaults.string(forKey: key), "Custom Prompt")
        XCTAssertEqual(store.names(), ["Custom Prompt"], "the named copy was copied again")
    }

    // MARK: - The other build

    /// The second build finds the marker: it adopts the migrated default
    /// without copying the prompt a second time.
    func testTheOtherBuildTakesTheDefaultFromTheMarker() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try migrate(makeDefaults())
        let otherBuild = try makeDefaults()

        migrate(otherBuild)

        XCTAssertEqual(store.names(), ["Custom Prompt"])
        XCTAssertEqual(otherBuild.string(forKey: key), "Custom Prompt")
    }

    /// The copy was deleted in the build that made it, which keeps its own
    /// default. The other build never chose anything and, as before templates,
    /// still uses the legacy prompt: it copies it again and adopts the copy.
    func testTheOtherBuildCopiesTheLegacyPromptAgainWhenTheMigratedFileIsGone() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        let firstBuild = try makeDefaults()
        migrate(firstBuild)
        try FileManager.default.removeItem(at: store.fileURL(named: "Custom Prompt"))
        firstBuild.set("", forKey: key)
        let otherBuild = try makeDefaults()

        migrate(otherBuild)

        XCTAssertEqual(otherBuild.string(forKey: key), "Custom Prompt")
        XCTAssertEqual(store.text(for: .file(name: "Custom Prompt")), legacyText)
        migrate(firstBuild)
        XCTAssertEqual(firstBuild.string(forKey: key), "", "the build that deleted it keeps its choice")
    }

    /// Without a usable legacy prompt there is nothing to copy again.
    func testTheOtherBuildTakesTheBuiltInWhenTheCopyAndTheLegacyPromptAreGone() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try migrate(makeDefaults())
        try FileManager.default.removeItem(at: store.fileURL(named: "Custom Prompt"))
        try FileManager.default.removeItem(at: legacyPrompt)
        let otherBuild = try makeDefaults()

        migrate(otherBuild)

        XCTAssertEqual(otherBuild.string(forKey: key), "")
        XCTAssertEqual(store.names(), [])
    }

    /// An older build sharing the folder edited the legacy prompt after the
    /// copy was made: the build that adopts a default now takes the prompt
    /// as it is, in a copy of its own, and the earlier copy stays as it was.
    func testTheOtherBuildTakesALegacyPromptEditedSinceTheCopy() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try migrate(makeDefaults())
        let copy = store.fileURL(named: "Custom Prompt")
        try setModified(copy, Date(timeIntervalSince1970: 1_000_000))
        let edited = "My edited committee prompt in {LANGUAGE}.\n"
        try edited.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try setModified(legacyPrompt, Date(timeIntervalSince1970: 2_000_000))
        let otherBuild = try makeDefaults()

        migrate(otherBuild)

        XCTAssertEqual(otherBuild.string(forKey: key), "Custom Prompt 2")
        XCTAssertEqual(store.text(for: .file(name: "Custom Prompt 2")), edited)
        XCTAssertEqual(store.text(for: .file(name: "Custom Prompt")), legacyText)
    }

    /// The copy was edited in this app after the legacy prompt: the copy is
    /// the newer prompt, so the other build adopts it and copies nothing.
    func testTheOtherBuildKeepsACopyEditedAfterTheLegacyPrompt() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try setModified(legacyPrompt, Date(timeIntervalSince1970: 1_000_000))
        try migrate(makeDefaults())
        let copy = store.fileURL(named: "Custom Prompt")
        try "Edited in the app.".write(to: copy, atomically: true, encoding: .utf8)
        try setModified(copy, Date(timeIntervalSince1970: 2_000_000))
        let otherBuild = try makeDefaults()

        migrate(otherBuild)

        XCTAssertEqual(otherBuild.string(forKey: key), "Custom Prompt")
        XCTAssertEqual(store.names(), ["Custom Prompt"])
    }

    /// The copy was written and the marker was not: the next launch finds the
    /// prompt already in the folder and makes no second copy.
    func testACopyWhoseMarkerWasNotWrittenIsReusedNotDuplicated() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: legacyPrompt, to: store.fileURL(named: "Custom Prompt"))
        let defaults = try makeDefaults()

        migrate(defaults)

        XCTAssertEqual(store.names(), ["Custom Prompt"])
        XCTAssertEqual(try markerText(), "Custom Prompt")
        XCTAssertEqual(defaults.string(forKey: key), "Custom Prompt")
    }

    /// A template of the user's own that happens to hold the same text, as a
    /// New Template does when the legacy prompt is the built-in one, is not
    /// taken for the migrated copy: editing it later would change the default.
    func testAUserTemplateWithTheSameTextIsNotTakenForTheCopy() throws {
        try ProtocolGenerator.protocolPrompt.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try store.create(name: "Board")
        let defaults = try makeDefaults()

        migrate(defaults)

        XCTAssertEqual(store.names(), ["Board", "Custom Prompt"])
        XCTAssertEqual(defaults.string(forKey: key), "Custom Prompt")
    }

    /// There was no prompt to copy when the marker was written, and an older
    /// build sharing the folder wrote one since: the build that adopts a
    /// default now takes it, in a copy of its own.
    func testTheOtherBuildTakesALegacyPromptWrittenAfterAnEmptyMarker() throws {
        let firstBuild = try makeDefaults()
        migrate(firstBuild)
        XCTAssertEqual(try markerText(), "", "test premise: nothing to copy at first")
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        let otherBuild = try makeDefaults()

        migrate(otherBuild)

        XCTAssertEqual(otherBuild.string(forKey: key), "Custom Prompt")
        XCTAssertEqual(store.text(for: .file(name: "Custom Prompt")), legacyText)
        XCTAssertEqual(firstBuild.string(forKey: key), "", "a build with a default keeps it")
    }

    /// The copy is gone and making it again fails: this launch writes no
    /// default, so the next one tries again instead of staying on the
    /// built-in template for good.
    func testAFailedRecopyLeavesTheDefaultUnsetForTheNextLaunch() throws {
        try migrate(makeDefaults())
        XCTAssertEqual(try markerText(), "", "test premise: nothing to copy at first")
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        let folder = store.directory.path
        try makeReadOnly(folder)
        let otherBuild = try makeDefaults()

        migrate(otherBuild)

        XCTAssertNil(otherBuild.object(forKey: key), "the failed launch fixed the default at the built-in")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        migrate(otherBuild)

        XCTAssertEqual(otherBuild.string(forKey: key), "Custom Prompt")
    }

    /// The legacy prompt was edited after the copy and the fresh copy cannot
    /// be written: no default is written either, so the next launch takes the
    /// edited prompt rather than settling on the older copy for good.
    func testAFailedRecopyOfAnEditedLegacyPromptAlsoRetries() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try migrate(makeDefaults())
        try setModified(store.fileURL(named: "Custom Prompt"), Date(timeIntervalSince1970: 1_000_000))
        let edited = "My edited committee prompt in {LANGUAGE}.\n"
        try edited.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        try setModified(legacyPrompt, Date(timeIntervalSince1970: 2_000_000))
        let folder = store.directory.path
        try makeReadOnly(folder)
        let otherBuild = try makeDefaults()

        migrate(otherBuild)

        XCTAssertNil(otherBuild.object(forKey: key), "the failed launch settled on the older copy")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        migrate(otherBuild)

        XCTAssertEqual(otherBuild.string(forKey: key), "Custom Prompt 2")
        XCTAssertEqual(store.text(for: .file(name: "Custom Prompt 2")), edited)
    }

    private func setModified(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    func testADefaultAlreadyChosenIsLeftAlone() throws {
        try legacyText.write(to: legacyPrompt, atomically: true, encoding: .utf8)
        let defaults = try makeDefaults()
        defaults.set("Workshop", forKey: key)

        migrate(defaults)

        XCTAssertEqual(store.names(), ["Custom Prompt"], "the copy itself still happens")
        XCTAssertEqual(defaults.string(forKey: key), "Workshop")
    }
}
