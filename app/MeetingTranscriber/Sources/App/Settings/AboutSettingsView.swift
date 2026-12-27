import AppKit
import Core
import SwiftUI

struct AboutSettingsView: View {
    @Bindable var settings: AppSettings
    var updateChecker: UpdateChecker?
    /// Where "Copy Command" writes; tests pass a private one so they never
    /// clobber the user's clipboard.
    var pasteboard: NSPasteboard = .general

    var body: some View {
        Form {
            Section(.about) {
                LabeledContent("Version", value: Self.versionString)
                    .textSelection(.enabled)
                SettingsFoldRows(fold: .buildDetails, settings: settings) {
                    LabeledContent("Identifier", value: Bundle.main.bundleID)
                        .textSelection(.enabled)
                    LabeledContent("Build date", value: Self.buildDate)
                        .textSelection(.enabled)
                }
                Link("GitHub", destination: Self.githubURL)
            }

            #if !APPSTORE
                if let updateChecker {
                    updatesSection(updateChecker: updateChecker)
                }
            #endif
        }
        .formStyle(.grouped)
    }

    // swiftlint:disable:next force_unwrapping
    private static let githubURL = URL(string: "https://github.com/\(GitHubReleaseProvider.owner)/\(GitHubReleaseProvider.repo)")!

    private static let versionString: String = {
        let version = Bundle.main.appVersion
        let commit = Bundle.main.gitCommitHash
        #if APPSTORE
            let variant = "App Store"
        #else
            let variant = "Homebrew"
        #endif
        return "\(version) (\(commit)) · \(variant)"
    }()

    private static let buildDate: String = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        guard let url = Bundle.main.executableURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date
        else { return "unknown" }
        return fmt.string(from: date)
    }()

    #if !APPSTORE
        private func updatesSection(updateChecker: UpdateChecker) -> some View {
            Section(.updates) {
                SettingToggle(.checkForUpdates, isOn: $settings.checkForUpdates)

                if settings.checkForUpdates {
                    SettingToggle(.includePreReleases, isOn: $settings.includePreReleases)
                }

                HStack {
                    checkNowButton(updateChecker: updateChecker)

                    if let error = updateChecker.lastError {
                        Label(error, systemImage: "xmark.circle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                    } else if let update = updateChecker.availableUpdate {
                        Label(
                            "Update available: \(update.tagName)",
                            systemImage: "arrow.down.circle.fill",
                        )
                        .foregroundStyle(.blue)
                        .font(.caption)
                    } else if updateChecker.lastCheckDate != nil {
                        Label("Up to date", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                    }
                }

                updateAction(updateChecker: updateChecker)
            }
        }

        private func checkNowButton(updateChecker: UpdateChecker) -> some View {
            Button {
                updateChecker.checkNow(
                    includePreReleases: settings.includePreReleases,
                )
            } label: {
                HStack(spacing: 4) {
                    if updateChecker.isChecking {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(.checkNow)
                }
            }
            .disabled(updateChecker.isChecking)
            .accessibilityIdentifier(A11yID.checkNowButton)
            .settingRow(.checkNow)
        }

        /// A Homebrew install gets the brew command instead of the DMG, so the
        /// update keeps Homebrew's record in step with the installed app.
        @ViewBuilder
        private func updateAction(updateChecker: UpdateChecker) -> some View {
            if let update = updateChecker.availableUpdate {
                let route = updateChecker.installRoute(for: update)
                switch route {
                case let .homebrew(command):
                    Text(command)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Button {
                        route.perform(pasteboard: pasteboard)
                    } label: {
                        Label("Copy Command", systemImage: "doc.on.doc")
                    }
                    .accessibilityIdentifier(A11yID.updateCopyBrewCommand)

                case .download:
                    Button {
                        route.perform()
                    } label: {
                        Label(
                            "Download \(update.tagName)",
                            systemImage: "arrow.down.to.line",
                        )
                    }
                    .accessibilityIdentifier(A11yID.updateDownload)
                }
            }
        }
    #endif
}
