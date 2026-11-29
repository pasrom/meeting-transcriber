import Foundation
@testable import MeetingTranscriber

/// A `TemplateOpener` that answers from its properties and records what the
/// templates section asked for, so no test launches an app, shows a panel or
/// reveals a file.
@MainActor
final class FakeTemplateOpener {
    struct OpenFailure: Error {}

    /// A file opened in the app with this bundle identifier.
    struct Opened: Equatable {
        let file: URL
        let app: String
    }

    static let textEdit = app("TextEdit", "com.apple.TextEdit")
    static let code = app("Visual Studio Code", "com.microsoft.VSCode")
    static let typora = app("Typora", "abnerworks.Typora")

    static func app(_ name: String, _ bundleIdentifier: String) -> TemplateEditorApp {
        TemplateEditorApp(
            bundleIdentifier: bundleIdentifier, url: URL(fileURLWithPath: "/Applications/\(name).app"), name: name,
        )
    }

    /// The Mac's default app for Markdown files.
    var defaultApp: TemplateEditorApp? = textEdit
    /// The apps macOS offers for Markdown files.
    var offered: [TemplateEditorApp] = [textEdit, code]
    /// Every installed app, by bundle identifier.
    var installed: [TemplateEditorApp] = [textEdit, code, typora]
    /// Apps whose open throws.
    var failing: Set<String> = []
    /// What a reveal throws; nil reveals.
    var revealError: (any Error)?
    /// What the app picker answers.
    var chosen: TemplateEditorApp?

    private(set) var opened: [Opened] = []
    private(set) var revealed: [URL] = []
    private(set) var pickerShown = 0
    /// How often the section tried to open a file. An open runs to its end
    /// without suspending once the fake answers, so a test that sees the
    /// count has also seen what the section did with the answer.
    private(set) var openAttempts = 0
    /// How often the section asked which apps there are.
    private(set) var lookups = 0

    var opener: TemplateOpener {
        TemplateOpener(
            defaultMarkdownApp: {
                self.lookups += 1
                return self.defaultApp
            },
            markdownApps: {
                self.lookups += 1
                return self.offered
            },
            installedApp: { id in
                self.lookups += 1
                return self.installed.first { $0.bundleIdentifier == id }
            },
            open: { file, app in
                self.openAttempts += 1
                if self.failing.contains(app.bundleIdentifier) { throw OpenFailure() }
                self.opened.append(Opened(file: file, app: app.bundleIdentifier))
            },
            reveal: { file in
                if let error = self.revealError { throw error }
                self.revealed.append(file)
            },
            chooseApp: {
                self.pickerShown += 1
                return self.chosen
            },
        )
    }
}
