@testable import Core
@testable import MeetingTranscriber
@testable import ProtocolGen
import ViewInspector
import XCTest

/// Settings → Meeting Notes → Meeting Notes Templates: what deleting, the default picker
/// and the folder do to the folder and the default setting, then one wiring test
/// per control. The New Template window's behaviour is pinned in
/// `ProtocolTemplatesNewTemplateTests`, opening a template in
/// `ProtocolTemplatesOpeningTests`. Every test runs on `ProtocolTemplatesFixture`.
@MainActor
final class ProtocolTemplatesSettingsTests: XCTestCase {
    // MARK: - Model

    func testDeleteTrashesThroughTheInjectedTrashAndResetsADeletedDefault() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board", "Retro"])
        fixture.settings.defaultProtocolTemplate = .file(name: "Retro")
        let model = fixture.makeModel()

        model.requestDelete("Board")
        XCTAssertEqual(model.pendingDeletion, "Board")
        model.confirmDelete("Board")
        XCTAssertNil(model.pendingDeletion)
        XCTAssertEqual(fixture.settings.defaultProtocolTemplate, .file(name: "Retro"), "deleting another template keeps the default")

        model.confirmDelete("Retro")

        XCTAssertEqual(fixture.trashed, [fixture.store.fileURL(named: "Board"), fixture.store.fileURL(named: "Retro")])
        XCTAssertEqual(fixture.settings.defaultProtocolTemplate, .builtIn)
        XCTAssertEqual(model.names, [])
        XCTAssertNil(model.notice)
    }

    func testAFailedDeleteShowsTheErrorAndKeepsTheTemplateAndTheDefault() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        fixture.settings.defaultProtocolTemplate = .file(name: "Board")
        let model = fixture.makeModel { url in
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        }

        model.confirmDelete("Board")

        guard case .error = model.notice else {
            XCTFail("a failed delete shows a red line, got \(String(describing: model.notice))")
            return
        }
        XCTAssertEqual(fixture.files, ["Board.md"])
        XCTAssertEqual(model.names, ["Board"])
        XCTAssertEqual(fixture.settings.defaultProtocolTemplate, .file(name: "Board"))
    }

    /// A default whose file is gone stays selected under its own name, marked
    /// missing: jobs are still stamped with it and warn, so the picker must
    /// not pretend the built-in one is chosen, and picking the built-in one
    /// has to be a change the setting sees.
    func testAMissingDefaultIsShownAsMissingAndCanBeReplacedByTheBuiltIn() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        fixture.settings.defaultProtocolTemplate = .file(name: "Gone")
        let model = fixture.makeModel()

        XCTAssertEqual(model.defaultSelection, .file(name: "Gone"))
        XCTAssertEqual(model.missingDefaultName, "Gone")
        XCTAssertEqual(ProtocolTemplatesModel.missingLabel("Gone"), "Gone (missing)")

        model.defaultSelection = .builtIn

        XCTAssertEqual(fixture.settings.defaultProtocolTemplate, .builtIn)
        XCTAssertNil(model.missingDefaultName)

        model.defaultSelection = .file(name: "Board")
        XCTAssertEqual(fixture.settings.defaultProtocolTemplate, .file(name: "Board"))
        XCTAssertEqual(model.defaultSelection, .file(name: "Board"))
        XCTAssertNil(model.missingDefaultName)
    }

    /// The first body evaluation already has the folder's rows: a model that
    /// listed nothing until `onAppear` would show an existing default as
    /// missing.
    func testANewModelListsTheFolderBeforeItsFirstReload() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        fixture.settings.defaultProtocolTemplate = .file(name: "Board")

        let model = ProtocolTemplatesModel(store: fixture.store, settings: fixture.settings, opener: fixture.apps.opener)

        XCTAssertEqual(model.names, ["Board"])
        XCTAssertNil(model.missingDefaultName)
    }

    /// A default whose file is blank (or not UTF-8) is listed, yet every job
    /// falls back from it, so the picker marks it, by the rule jobs use.
    func testABlankDefaultIsMarkedEmptyUntilItHasText() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        try " \n\t\n".write(to: fixture.store.fileURL(named: "Blank"), atomically: true, encoding: .utf8)
        fixture.settings.defaultProtocolTemplate = .file(name: "Blank")
        let model = fixture.makeModel()

        XCTAssertEqual(model.emptyDefaultName, "Blank")
        XCTAssertEqual(ProtocolTemplatesModel.emptyLabel("Blank"), "Blank (empty)")

        model.defaultSelection = .file(name: "Board")
        XCTAssertNil(model.emptyDefaultName)

        try "Now with text.".write(to: fixture.store.fileURL(named: "Blank"), atomically: true, encoding: .utf8)
        model.defaultSelection = .file(name: "Blank")
        XCTAssertNil(model.emptyDefaultName)
    }

    /// Text written into the blank default in another app shows when the
    /// section reloads, as it does when the app becomes active again.
    func testAReloadSeesTextWrittenIntoABlankDefault() throws {
        let fixture = try ProtocolTemplatesFixture(self)
        try "".write(to: fixture.store.fileURL(named: "Blank"), atomically: true, encoding: .utf8)
        fixture.settings.defaultProtocolTemplate = .file(name: "Blank")
        let model = fixture.makeModel()
        XCTAssertEqual(model.emptyDefaultName, "Blank", "test premise: marked empty")

        try "Now with text.".write(to: fixture.store.fileURL(named: "Blank"), atomically: true, encoding: .utf8)
        model.reload()

        XCTAssertNil(model.emptyDefaultName)
    }

    func testThePickerMarksAnEmptyDefault() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        try "".write(to: fixture.store.fileURL(named: "Blank"), atomically: true, encoding: .utf8)
        fixture.settings.defaultProtocolTemplate = .file(name: "Blank")
        let view = ProtocolTemplatesSettingsView(model: fixture.makeModel())

        XCTAssertNoThrow(try view.inspect().find(text: "Blank (empty)"))
        XCTAssertNoThrow(try view.inspect().find(text: "Board"))
    }

    /// The picker offers the missing default as an entry of its own.
    func testThePickerListsAMissingDefault() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        fixture.settings.defaultProtocolTemplate = .file(name: "Gone")
        let view = ProtocolTemplatesSettingsView(model: fixture.makeModel())

        XCTAssertNoThrow(try view.inspect().find(text: "Gone (missing)"))
    }

    /// Finder renames the default `Board.md` to `board.md`. On the default
    /// case-insensitive volume the stored "Board" still resolves, so the
    /// picker must select the listed "board", and deleting it resets the default.
    func testACaseOnlyRenameOfTheDefaultStaysSelectedAndDeletable() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        let store = fixture.store
        let caseSensitive = try store.directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames
        try XCTSkipIf(caseSensitive == true, "a case-only rename only keeps the old name resolving on a case-insensitive volume")
        fixture.settings.defaultProtocolTemplate = .file(name: "Board")
        try FileManager.default.moveItem(at: store.fileURL(named: "Board"), to: store.fileURL(named: "board"))
        let model = fixture.makeModel()

        XCTAssertEqual(model.names, ["board"])
        XCTAssertEqual(model.defaultSelection, .file(name: "board"))

        model.confirmDelete("board")

        XCTAssertEqual(fixture.settings.defaultProtocolTemplate, .builtIn)
    }

    func testOpenFolderCreatesAMissingFolderWithoutTheMigrationMarker() throws {
        let fixture = try ProtocolTemplatesFixture(self)
        try FileManager.default.removeItem(at: fixture.store.directory)
        let model = fixture.makeModel()

        model.openFolder()

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(fixture.files, [], "the migration marker is the migration's to write")
        XCTAssertEqual(fixture.openedFolders, [fixture.store.directory])
        XCTAssertNil(model.notice)
    }

    /// A file where the folder should be: the folder cannot be created, the
    /// error shows, nothing opens, and the next open that works clears it.
    func testAFolderThatCannotBeCreatedShowsTheErrorAndOpensNothing() throws {
        let fixture = try ProtocolTemplatesFixture(self)
        try FileManager.default.removeItem(at: fixture.store.directory)
        try Data().write(to: fixture.store.directory)
        let model = fixture.makeModel()

        model.openFolder()

        guard case .error = model.notice else {
            XCTFail("a folder that cannot be made shows a red line, got \(String(describing: model.notice))")
            return
        }
        XCTAssertEqual(fixture.openedFolders, [])

        try FileManager.default.removeItem(at: fixture.store.directory)
        model.openFolder()

        XCTAssertNil(model.notice)
    }

    func testReloadPicksUpAFileAddedOnDisk() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        let model = fixture.makeModel()
        XCTAssertEqual(model.names, ["Board"])

        try fixture.write(["Retro"])
        model.reload()

        XCTAssertEqual(model.names, ["Board", "Retro"])
    }

    // MARK: - Wiring

    /// The section over a folder holding the templates "Board" and "Retro".
    private func makeView() throws -> (ProtocolTemplatesSettingsView, ProtocolTemplatesModel, ProtocolTemplatesFixture) {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board", "Retro"])
        let model = fixture.makeModel()
        return (ProtocolTemplatesSettingsView(model: model), model, fixture)
    }

    private func button(_ identifier: String, in view: ProtocolTemplatesSettingsView) throws -> InspectableView<ViewType.Button> {
        try view.inspect().find(viewWithAccessibilityIdentifier: identifier).button()
    }

    /// The New Template window, opened with its button.
    private func newTemplateSheet(in view: ProtocolTemplatesSettingsView) throws -> InspectableView<ViewType.Sheet> {
        try button(A11yID.protocolTemplateNewButton, in: view).tap()
        return try view.inspect().find(ViewType.Sheet.self)
    }

    /// Row 0's delete confirmation, opened with its Delete button.
    private func deleteConfirmation(in view: ProtocolTemplatesSettingsView) throws -> InspectableView<ViewType.ConfirmationDialog> {
        try button(A11yID.protocolTemplateDelete(0), in: view).tap()
        return try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateDelete(0))
            .confirmationDialog()
    }

    func testDefaultPickerWritesTheSetting() throws {
        let (view, _, fixture) = try makeView()

        try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateDefaultPicker)
            .find(ViewType.Picker.self)
            .select(value: ProtocolTemplateID.file(name: "Retro"))

        XCTAssertEqual(fixture.settings.defaultProtocolTemplate, .file(name: "Retro"))
    }

    func testNewTemplatePresentsTheWindow() throws {
        let (view, model, _) = try makeView()
        XCTAssertThrowsError(try view.inspect().find(ViewType.Sheet.self), "no window before the click")

        let sheet = try newTemplateSheet(in: view)

        XCTAssertTrue(model.isNewTemplateShown)
        XCTAssertNoThrow(try sheet.find(text: "New Template"))
    }

    func testTheWindowsNameFieldWritesTheModel() throws {
        let (view, model, _) = try makeView()

        try newTemplateSheet(in: view)
            .find(ViewType.TextField.self) { try $0.accessibilityIdentifier() == A11yID.protocolTemplateNewNameField }
            .setInput("Workshop")

        XCTAssertEqual(model.newTemplateName, "Workshop")
    }

    func testTheWindowsCancelClosesItWithoutWriting() throws {
        let (view, model, fixture) = try makeView()
        let sheet = try newTemplateSheet(in: view)
        model.newTemplateName = "Workshop"

        try sheet.find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateNewCancelButton).button().tap()

        XCTAssertFalse(model.isNewTemplateShown)
        XCTAssertEqual(fixture.files, ["Board.md", "Retro.md"])
    }

    func testTheWindowsCreateCreatesTheTypedTemplateAndOpensNothing() async throws {
        let (view, model, fixture) = try makeView()
        let sheet = try newTemplateSheet(in: view)
        model.newTemplateName = "Workshop"

        try sheet.find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateNewCreateButton).button().tap()

        XCTAssertEqual(model.names, ["Board", "Retro", "Workshop"])
        await fixture.settle()
        XCTAssertEqual(fixture.apps.openAttempts, 0)
        XCTAssertEqual(fixture.apps.opened, [])
    }

    /// The window shows the note, which names no app; the help text names
    /// the editor app, here the Mac's default.
    func testTheWindowShowsTheNoteAndTheHelpTextNamesTheEditorApp() throws {
        let (view, _, _) = try makeView()
        let sheet = try newTemplateSheet(in: view)

        XCTAssertNoThrow(try sheet.find(text: ProtocolTemplatesModel.newTemplateNote(name: "")))
        let body = try view.inspect()
        XCTAssertEqual(try body.find(HelpBadge.self).actualView().text, TemplateEditor.app(FakeTemplateOpener.textEdit).helpText)
        XCTAssertNoThrow(try body.find(text: "A template is a Markdown file that tells the AI provider how to write the notes."))
    }

    func testEditOfRowZeroOpensItInTheEditorApp() async throws {
        let (view, _, fixture) = try makeView()

        try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateEdit(0))
            .find(ViewType.Menu.self)
            .callPrimaryAction()
        await fixture.waitForOpens(1)

        XCTAssertEqual(fixture.apps.opened, [.init(file: fixture.store.fileURL(named: "Board"), app: "com.apple.TextEdit")])
    }

    func testOpenInTheEditorAppOfRowOneOpensIt() async throws {
        let (view, _, fixture) = try makeView()

        let item = try button(A11yID.protocolTemplateOpenInEditor(1), in: view)
        XCTAssertEqual(try item.labelView().text().string(), "Open in TextEdit")
        try item.tap()
        await fixture.waitForOpens(1)

        XCTAssertEqual(fixture.apps.opened, [.init(file: fixture.store.fileURL(named: "Retro"), app: "com.apple.TextEdit")])
    }

    /// Open With lists the default app first, then Visual Studio Code.
    func testAnOpenWithAppOfRowZeroOpensItAndBecomesTheEditor() async throws {
        let (view, _, fixture) = try makeView()

        try button(A11yID.protocolTemplateOpenWithApp(0, 1), in: view).tap()
        await fixture.waitForOpens(1)

        XCTAssertEqual(fixture.apps.opened, [.init(file: fixture.store.fileURL(named: "Board"), app: "com.microsoft.VSCode")])
        XCTAssertEqual(fixture.settings.templateEditorBundleIdentifier, "com.microsoft.VSCode")
    }

    func testOtherOfRowZeroAsksForAnApp() async throws {
        let (view, _, fixture) = try makeView()
        fixture.apps.chosen = FakeTemplateOpener.typora

        try button(A11yID.protocolTemplateOpenWithOther(0), in: view).tap()
        await fixture.waitForOpens(1)

        XCTAssertEqual(fixture.apps.pickerShown, 1)
        XCTAssertEqual(fixture.apps.opened, [.init(file: fixture.store.fileURL(named: "Board"), app: "abnerworks.Typora")])
    }

    func testShowInFinderOfRowZeroRevealsIt() throws {
        let (view, _, fixture) = try makeView()

        try button(A11yID.protocolTemplateShowInFinder(0), in: view).tap()

        XCTAssertEqual(fixture.apps.revealed, [fixture.store.fileURL(named: "Board")])
    }

    func testDeleteOfRowZeroAsksForConfirmation() throws {
        let (view, model, fixture) = try makeView()

        try button(A11yID.protocolTemplateDelete(0), in: view).tap()

        XCTAssertEqual(model.pendingDeletion, "Board")
        XCTAssertEqual(fixture.files, ["Board.md", "Retro.md"], "nothing is deleted before the confirmation")
    }

    /// The confirmation says what deleting does to queued jobs, and its Move
    /// to Trash trashes the row's template.
    func testMoveToTrashInRowZerosConfirmationTrashesIt() throws {
        let (view, model, fixture) = try makeView()
        let dialog = try deleteConfirmation(in: view)
        XCTAssertEqual(try dialog.message().text().string(), ProtocolTemplatesModel.deleteConfirmationMessage)
        try dialog.find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateConfirmDelete(0)).button().tap()

        XCTAssertEqual(fixture.trashed, [fixture.store.fileURL(named: "Board")])
        XCTAssertEqual(model.names, ["Retro"])
        XCTAssertNil(model.pendingDeletion)
    }

    /// Drawing the section asks no app lookups: they ran in `reload()`, and
    /// the body reads what it found.
    func testDrawingTheSectionAsksForNoApps() throws {
        let (view, _, fixture) = try makeView()
        let afterReload = fixture.apps.lookups

        _ = try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateEdit(0))
        _ = try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateEdit(1))

        XCTAssertGreaterThan(afterReload, 0, "test premise: reload asked")
        XCTAssertEqual(fixture.apps.lookups, afterReload)
    }

    func testOpenFolderButtonOpensTheFolder() throws {
        let (view, _, fixture) = try makeView()

        try button(A11yID.protocolTemplatesOpenFolderButton, in: view).tap()

        XCTAssertEqual(fixture.openedFolders, [fixture.store.directory])
    }

    /// Dismissing the confirmation without Move to Trash (Escape, a click
    /// outside) ends the pending deletion and trashes nothing.
    func testDismissingTheDeleteConfirmationEndsThePendingDeletion() throws {
        let (view, model, fixture) = try makeView()
        let dialog = try deleteConfirmation(in: view)
        XCTAssertEqual(model.pendingDeletion, "Board", "test premise: the confirmation is up")

        try dialog.dismiss()

        XCTAssertNil(model.pendingDeletion)
        XCTAssertEqual(fixture.files, ["Board.md", "Retro.md"])
    }

    /// The section reloads when the app becomes active again, so a template
    /// added in Finder meanwhile shows without reopening Settings.
    func testTheAppBecomingActiveAgainReloadsTheSection() throws {
        let (view, model, fixture) = try makeView()
        ViewHosting.host(view: view)
        defer { ViewHosting.expel() }
        // One run-loop turn, so a subscription SwiftUI makes late is in place.
        RunLoop.current.run(until: Date())
        try fixture.write(["Workshop"])
        XCTAssertEqual(model.names, ["Board", "Retro"], "test premise: not listed yet")

        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(model.names, ["Board", "Retro", "Workshop"])
    }

    /// The window shows the store's refusal while the typed name is refused,
    /// and no longer once it is accepted.
    func testTheWindowShowsARefusedNamesProblemUntilTheNameIsAccepted() throws {
        let model = try ProtocolTemplatesFixture(self, templates: ["Board"]).makeModel()
        let sheet = NewProtocolTemplateSheet(model: model)
        let refusal = try XCTUnwrap(ProtocolTemplateName.Refusal.forbiddenCharacter.errorDescription)

        model.newTemplateName = "a/b"
        XCTAssertNoThrow(try sheet.inspect().find(text: refusal))

        model.newTemplateName = "Workshop"
        XCTAssertThrowsError(try sheet.inspect().find(text: refusal))
    }

    /// Outside a `Form` the title of a text field is no name for VoiceOver.
    func testTheNameFieldOfTheWindowHasALabel() throws {
        let sheet = try NewProtocolTemplateSheet(model: ProtocolTemplatesFixture(self).makeModel())
        let field = try sheet.inspect().find(viewWithAccessibilityIdentifier: A11yID.protocolTemplateNewNameField)
        XCTAssertEqual(try field.accessibilityLabel().string(), "Name")
    }

    /// A failed delete shows its error as a plain line, and the next action
    /// that succeeds removes it.
    func testTheNoticeLineShowsAnErrorUntilAnActionSucceeds() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        let model = fixture.makeModel { url in
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        }
        let view = ProtocolTemplatesSettingsView(model: model)
        model.confirmDelete("Board")
        guard case let .error(text) = model.notice else {
            XCTFail("test premise: a failed delete sets an error, got \(String(describing: model.notice))")
            return
        }

        let line = try view.inspect().find(text: text)
        XCTAssertThrowsError(try line.find(ViewType.Label.self, relation: .parent), "an error is no warning label")
        assertTheNextSuccessRemovesTheLine(text, view: view, model: model)
    }

    /// A template shown in Finder because no app opens it says so in a
    /// warning label, and the next action that succeeds removes it.
    func testTheNoticeLineShowsAWarningUntilAnActionSucceeds() throws {
        let fixture = try ProtocolTemplatesFixture(self, templates: ["Board"])
        fixture.apps.defaultApp = nil
        fixture.apps.offered = []
        let model = fixture.makeModel()
        let view = ProtocolTemplatesSettingsView(model: model)
        model.edit("Board")
        guard case let .warning(text) = model.notice else {
            XCTFail("test premise: Edit without an app sets a warning, got \(String(describing: model.notice))")
            return
        }

        XCTAssertNoThrow(try view.inspect().find(text: text).find(ViewType.Label.self, relation: .parent))
        assertTheNextSuccessRemovesTheLine(text, view: view, model: model)
    }

    /// Runs a folder open that succeeds and checks the line is gone. Call it
    /// only after finding the line: an absence check alone passes whether or
    /// not the view draws the line at all.
    private func assertTheNextSuccessRemovesTheLine(
        _ text: String, view: ProtocolTemplatesSettingsView, model: ProtocolTemplatesModel,
        file: StaticString = #filePath, line: UInt = #line,
    ) {
        model.openFolder()
        XCTAssertNil(model.notice, "test premise: the open cleared the notice", file: file, line: line)
        XCTAssertThrowsError(try view.inspect().find(text: text), file: file, line: line)
    }
}
