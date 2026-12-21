import Foundation
import SecondHandProtocol
import SecondHandProviders
import Testing
@testable import SecondHandRuntime

// The server address belongs to the setup, the old key's server is recorded once at the
// settings migration, and the stderr value rules keep the useful word.

private func binding(_ s: String) -> ServerBinding { ServerBinding(URL(string: s)!)! }
private let gatewayURL = "https://gateway.example.com/v1"
private let oldKey = "test-old-key-5e7a"

/// The test catalog, a local preset with no address of its own and a gateway preset with one.
private func catalog() -> ModelCatalog {
    let local = ModelChoice(provider: .openAICompatible, modelID: "holo")
    let gw = ModelChoice(provider: .openAICompatible, modelID: "gw/fast")
    return TestCatalog.catalog.merging(ModelCatalog(models: [
        CatalogModel(provider: .openAICompatible, modelID: "holo", displayName: "Holo", vision: true, firstTokenMs: 600, grounding: .B),
        CatalogModel(provider: .openAICompatible, modelID: "gw/fast", displayName: "Gateway Fast", vision: true, firstTokenMs: 600, grounding: .B),
    ], presets: [
        CatalogPreset(id: "local-a", name: "Local A", summary: "s", setup: ModelSetup(actor: local)),
        CatalogPreset(id: "local-b", name: "Local B", summary: "s", setup: ModelSetup(actor: local, watcher: local)),
        CatalogPreset(id: "gw", name: "My Gateway", summary: "s", setup: ModelSetup(actor: gw), baseURL: gatewayURL),
    ]))
}

/// Settings as the earlier version saved them: one global address, no version field.
private func legacy(presetID: String, address: String?) throws -> AppSettings {
    var json: [String: Any] = ["presetID": presetID]
    if let address { json["compatibleBaseURL"] = address }
    return try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: json))
}

// MARK: - The address belongs to the setup

@Test func twoSetupsKeepTheirOwnAddresses() throws {
    let cat = catalog()
    var s = AppSettings(presetID: "local-a")
    s.setSavedAddress("http://192.168.1.20:11434/v1", for: "local-a")
    s.setSavedAddress("https://lab.example.com/v1", for: "local-b")
    #expect(try s.compatibleServer(catalog: cat).get().url.absoluteString == "http://192.168.1.20:11434/v1")
    s.selectPreset("local-b")
    #expect(try s.compatibleServer(catalog: cat).get().url.absoluteString == "https://lab.example.com/v1")
    // The saved address wins over the catalog's, which wins over the default.
    s.selectPreset("gw")
    #expect(try s.compatibleServer(catalog: cat).get().source == .setup)
    s.setSavedAddress("https://other.example.com/v1", for: "gw")
    #expect(try s.compatibleServer(catalog: cat).get().source == .settings)
    s.setSavedAddress(nil, for: "gw") // "Reset to the default address"
    #expect(try s.compatibleServer(catalog: cat).get().url.absoluteString == gatewayURL)
    // Encoded and decoded, the map stays.
    let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
    #expect(back.savedAddress(for: "local-a") == "http://192.168.1.20:11434/v1" && back.savedAddress(for: "gw") == nil)
}

@Test func aLocalSetupNeverShowsAnotherSetupsAddress() throws {
    let cat = catalog()
    var s = AppSettings(presetID: "gw")
    s.setSavedAddress("https://other.example.com/v1", for: "gw")
    s.selectPreset("local-a")
    let server = try s.compatibleServer(catalog: cat).get()
    #expect(server.source == .localDefault && server.url == RuntimeCatalog.localBaseURL)
    #expect(SetupSnapshot(settings: s, catalog: cat).keyServer?.binding == ServerBinding(RuntimeCatalog.localBaseURL))
}

@Test func theOldGlobalAddressMigratesToTheSelectedSetupOnly() throws {
    let cat = catalog()
    // Set by the person, the selected setup is local: it becomes that setup's address.
    var a = try legacy(presetID: "local-a", address: "https://lab.example.com/v1")
    let migratedA = a.migrateLegacyAddress(catalog: cat)
    #expect(migratedA)
    #expect(a.savedAddress(for: "local-a") == "https://lab.example.com/v1" && a.savedAddress(for: "local-b") == nil)
    #expect(a.recordedOldKeyServer == binding("https://lab.example.com/v1"))
    let again = a.migrateLegacyAddress(catalog: cat)
    #expect(!again, "once")
    // The selected setup has its own catalog address: no setup inherits it, the server is still recorded.
    var b = try legacy(presetID: "gw", address: "https://lab.example.com/v1")
    let migratedB = b.migrateLegacyAddress(catalog: cat)
    #expect(migratedB)
    #expect(b.serverAddresses.isEmpty && b.recordedOldKeyServer == binding("https://lab.example.com/v1"))
    // The built-in default, or none: nothing saved, nothing recorded.
    for address in [RuntimeCatalog.localBaseURL.absoluteString, nil] {
        var c = try legacy(presetID: "local-a", address: address)
        let migratedC = c.migrateLegacyAddress(catalog: cat)
        #expect(migratedC)
        #expect(c.serverAddresses.isEmpty && c.recordedOldKeyServer == nil)
    }
    // A new install has nothing to migrate.
    var fresh = AppSettings()
    let freshChanged = fresh.migrateLegacyAddress(catalog: cat)
    #expect(!freshChanged)
}

// MARK: - A. The old key goes only to the recorded server

@Test func theOldKeyGoesOnlyToTheServerRecordedAtTheMigration() throws {
    let cat = catalog()
    let recorded = binding("https://lab.example.com/v1")
    // The address was changed after the upgrade: the key does not move, is not sent, is not "saved" there.
    let store = MemorySecretStore([CompatibleKeyMigration.oldAccount: oldKey])
    var s = try legacy(presetID: "local-a", address: "https://lab.example.com/v1")
    _ = s.migrateLegacyAddress(catalog: cat)
    s.setSavedAddress("https://another-provider.example.com/v1", for: "local-a")
    let now = try #require(s.compatibleServer(catalog: cat).get().binding)
    let reader = SavedKeyReader(store: store, index: SavedKeyIndex.load(store), recordedServer: s.recordedOldKeyServer)
    #expect(try reader.apiKey(for: now.keyReference) == nil)
    #expect(store.all == [CompatibleKeyMigration.oldAccount: oldKey], "not moved")
    #expect(!SavedKeyIndex.load(store).servers(oldKeyServer: s.recordedOldKeyServer).contains(now), "not shown as saved for the new server")
    // The recorded address unchanged: the key moves once.
    #expect(try reader.apiKey(for: recorded.keyReference) == oldKey)
    #expect(store.all == [recorded.keychainAccount: oldKey])
    // Nothing recorded (the default address): the key waits for the person's pick.
    let waiting = MemorySecretStore([CompatibleKeyMigration.oldAccount: oldKey])
    let none = SavedKeyReader(store: waiting, index: SavedKeyIndex.load(waiting), recordedServer: nil)
    #expect(try none.apiKey(for: ServerBinding(RuntimeCatalog.localBaseURL)!.keyReference) == nil)
    #expect(CompatibleKeyMigration.run(store: waiting, recordedServer: nil) == .needsServer)
    #expect(waiting.all == [CompatibleKeyMigration.oldAccount: oldKey])
}

// MARK: - B. Nothing to move is said so

@Test func pickingAServerWhenTheKeyHasMovedSaysNothingMoved() {
    let store = MemorySecretStore([CompatibleKeyMigration.oldAccount: oldKey])
    #expect(CompatibleKeyMigration.move(store: store, to: gatewayURL) == .success(.moved(binding(gatewayURL))))
    #expect(CompatibleKeyMigration.move(store: store, to: gatewayURL) == .success(.nothingToMove))
    #expect(!SavedKeyIndex.load(store).hasOldCompatibleKey, "the row goes once the old key is gone")
}

// MARK: - C. The value rules keep the useful word

@Test func theValueRulesKeepTheUsefulWord() {
    for readable in ["token: expired", "API key: missing", "fatal:unauthorized_client", "2026-12-21T18:30:45Z",
                     "password=letmein", "token=plainword"] {
        #expect(SecretRedaction.hide(readable) == readable, "\(readable)")
    }
    for (text, secret) in [("token: Xy7kLm9pQr", "Xy7kLm9pQr"), ("login user:hunter2secretpw failed", "hunter2secretpw"),
                           ("id deadbeefcafebabe", "deadbeefcafebabe"), ("key=Abc12345", "Abc12345")] {
        let shown = SecretRedaction.hide(text)
        #expect(!shown.contains(secret) && shown.contains("[hidden]"), "\(text) -> \(shown)")
    }
    #expect(SecretRedaction.hide("printed expired", printed: "expired") == "printed [hidden]", "a copy of stdout is always hidden")
}
