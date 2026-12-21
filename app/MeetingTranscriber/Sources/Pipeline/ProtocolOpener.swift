import AppKit

/// Open Notion pages in the existing desktop session when one is running.
@MainActor
package struct ProtocolOpener {
    var runningNotionApplicationURL: () -> URL?
    var openDefault: (URL) -> Bool
    var openInApplication: (URL, URL) async throws -> Void

    package init(
        runningNotionApplicationURL: @escaping () -> URL? = {
            NSRunningApplication.runningApplications(withBundleIdentifier: "notion.id").first?.bundleURL
        },
        openDefault: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        openInApplication: @escaping (URL, URL) async throws -> Void = { page, application in
            _ = try await NSWorkspace.shared.open(
                [page], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration(),
            )
        },
    ) {
        self.runningNotionApplicationURL = runningNotionApplicationURL
        self.openDefault = openDefault
        self.openInApplication = openInApplication
    }

    package func open(_ target: JobOpenTarget) async -> Bool {
        if case let .notion(page) = target, let application = runningNotionApplicationURL() {
            do {
                try await openInApplication(page, application)
                return true
            } catch {
                // Notion may have quit between the running-app check and handoff.
                return openDefault(page)
            }
        }
        return openDefault(target.url)
    }
}
