import Foundation

/// Saved OpenAI-compatible connections: add, select, rename, delete.
///
/// The live `openAI*` settings stay what the pipeline, the RPC API and Test
/// Connection read; selecting a connection copies its values into them, and
/// the key follows because `openAIAPIKey` reads the selected connection's
/// Keychain item.
package extension AppSettings {
    /// Where the notes request goes, nil when `openAIEndpoint` is no http or https
    /// URL. Not the default server then: it would get the key of this connection.
    var usedOpenAIEndpoint: URL? {
        Self.usableEndpoint(openAIEndpoint)
    }

    internal static func usableEndpoint(_ text: String) -> URL? {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// The selected connection. Nil when what is stored does not tell which one
    /// that is or where it sends to; then nothing is sent, and nothing stored is
    /// replaced until the user selects or adds one.
    var activeOpenAIConnection: OpenAIConnection? {
        openAIConnections.first { $0.id == activeOpenAIConnectionID }
    }

    /// Whether the user chose a provider that cannot be asked: one this build does
    /// not have, or a connection that cannot be told from what is stored.
    var isNotesProviderUnavailable: Bool {
        isStoredProviderUnknown || (protocolProvider == .openAICompatible && activeOpenAIConnection == nil)
    }

    /// The selection as the picker shows it, nil while no connection is selected.
    var chosenOpenAIConnectionID: UUID? {
        activeOpenAIConnection?.id
    }

    /// Add a connection with the current settings but no API key, and select it.
    func addOpenAIConnection(named name: String? = nil) {
        storeLiveValuesInActiveConnection()
        var connection = liveConnectionValues(id: UUID())
        connection.name = name ?? nextOpenAIConnectionName()
        openAIConnections.append(connection)
        applyOpenAIConnection(connection)
    }

    func selectOpenAIConnection(_ id: UUID) {
        guard id != activeOpenAIConnectionID,
              let target = openAIConnections.first(where: { $0.id == id }) else { return }
        storeLiveValuesInActiveConnection()
        applyOpenAIConnection(target)
    }

    /// Make `target` the selected connection and its values the live settings.
    /// No connection is selected in between: if the app ends there, the next launch
    /// finds none, rather than the key of one with the address of the other.
    private func applyOpenAIConnection(_ target: OpenAIConnection) {
        if activeOpenAIConnection == nil { replacedUnreadableConnection = true }
        activeOpenAIConnectionID = UUID()
        openAIEndpoint = target.endpoint
        openAIModel = target.model
        openAITemperature = target.temperature
        openAITopP = target.topP
        openAIAPIKeyPlacement = target.apiKeyPlacement
        openAIAPIKeyHeaderName = target.apiKeyHeaderName
        activeOpenAIConnectionID = target.id
    }

    func renameActiveOpenAIConnection(_ name: String) {
        guard let index = openAIConnections.firstIndex(where: { $0.id == activeOpenAIConnectionID }) else { return }
        openAIConnections[index].name = name
    }

    /// Delete the selected connection and its API key, then select the one
    /// before it. The last connection cannot be deleted.
    func deleteActiveOpenAIConnection() {
        guard openAIConnections.count > 1,
              let index = openAIConnections.firstIndex(where: { $0.id == activeOpenAIConnectionID }) else { return }
        let removed = openAIConnections[index]
        selectOpenAIConnection(openAIConnections[index == 0 ? 1 : index - 1].id)
        openAIConnections.removeAll { $0.id == removed.id }
        storedKey(openAIKeyAccount(for: removed)).save("")
    }

    /// Bring the selected connection's entry up to date with the live settings.
    internal func storeLiveValuesInActiveConnection() {
        guard let index = openAIConnections.firstIndex(where: { $0.id == activeOpenAIConnectionID }) else { return }
        let stored = openAIConnections[index]
        var updated = liveConnectionValues(id: stored.id)
        updated.name = stored.name
        updated.usesOriginalKeychainItem = stored.usesOriginalKeychainItem
        if updated != stored { openAIConnections[index] = updated }
    }

    private func liveConnectionValues(id: UUID) -> OpenAIConnection {
        OpenAIConnection(
            id: id, name: "", endpoint: openAIEndpoint, model: openAIModel,
            temperature: openAITemperature, topP: openAITopP,
            apiKeyPlacement: openAIAPIKeyPlacement, apiKeyHeaderName: openAIAPIKeyHeaderName,
        )
    }

    /// "Connection N", numbered past the names already taken.
    func nextOpenAIConnectionName() -> String {
        let names = Set(openAIConnections.map(\.displayName))
        var number = openAIConnections.count + 1
        while names.contains("Connection \(number)") {
            number += 1
        }
        return "Connection \(number)"
    }
}
