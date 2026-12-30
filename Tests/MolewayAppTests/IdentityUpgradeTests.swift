import Foundation
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

/// 按服务名隔离模拟条目，测试不访问用户的系统钥匙串。
private struct TestItems: KeychainItems {
    let store: InMemoryKeychain
    var denied = false

    func password(for reference: String) throws -> String? {
        if denied { throw KeychainError.unexpectedStatus(-25293) }
        return try store.password(for: reference)
    }

    func update(_ password: String, for reference: String) throws -> Bool {
        guard try self.password(for: reference) != nil else { return false }
        try store.setPassword(password, for: reference)
        return true
    }

    func add(_ password: String, for reference: String) throws {
        try store.setPassword(password, for: reference)
    }

    func deletePassword(for reference: String) throws {
        if denied { throw KeychainError.unexpectedStatus(-25293) }
        try store.deletePassword(for: reference)
    }
}

struct IdentityUpgradeTests {
    private let current = TestItems(store: InMemoryKeychain())
    private let old = TestItems(store: InMemoryKeychain(initial: [
        "ref": "fixture-old", "keypassphrase-key": "fixture-phrase"
    ]))

    private var keychain: KeychainService {
        KeychainService { service in
            #expect(service == "io.github.tsnal.moleway" || service == "com.fushan.moleway")
            return service == "io.github.tsnal.moleway" ? current : old
        }
    }

    @Test @MainActor func opensExistingDataWithoutRewritingIt() throws {
        #expect(ConfigStore.defaultConfigURL.path.hasSuffix("/Library/Application Support/Moleway/config.json"))
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let config = """
        {"version":1,"servers":[
          {"id":"s","name":"DB","host":"192.0.2.1","user":"demo","auth":{"type":"password","keychainRef":"ref"}},
          {"id":"key","name":"Key","host":"192.0.2.2","user":"demo","auth":{"type":"key","keyPath":"~/.ssh/example"}}
        ],"tunnels":[{"id":"t","serverId":"s","name":"DB","localPort":3306,"remotePort":3306}],
        "workspaces":[{"id":"w","name":"Work","tunnelIDs":["t"],"autoStart":true}]}
        """
        let files = [
            "config.json": config,
            "settings.json": #"{"autoStartTunnelsOnLaunch":false,"hideDockIcon":true,"didCompleteOnboarding":true}"#,
            "favorites.json": #"["t"]"#
        ]
        for (name, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
        let model = AppModel(configStore: ConfigStore(fileURL: dir.appendingPathComponent("config.json")),
                             keychain: keychain, autoStartOnLaunch: false)
        #expect(model.settings.hideDockIcon && model.settings.didCompleteOnboarding)
        #expect(!model.settings.autoStartTunnelsOnLaunch)
        #expect(model.favoriteTunnelIDs == ["t"])
        #expect(model.startupSelection.resolvedTunnels(in: model.config).map(\.id) == ["t"])
        let ref = try #require(model.server(withID: "s")?.auth.keychainRef)
        #expect(try model.keychain.password(for: ref) == "fixture-old")
        #expect(try model.keychain.password(for: "keypassphrase-key") == "fixture-phrase")
        #expect(try current.password(for: ref) == nil)
        for (name, text) in files {
            #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == Data(text.utf8))
        }
        model.deleteServer(id: "key")
        #expect(try old.password(for: "keypassphrase-key") == nil)
    }

    @Test func newSecretsUseNewServiceAndExistingItemsStayInPlace() throws {
        #expect(KeychainService().service == "io.github.tsnal.moleway")
        try keychain.setPassword("fixture-new", for: "new")
        #expect(try current.password(for: "new") == "fixture-new")
        #expect(try old.password(for: "new") == nil)
        try keychain.setPassword("fixture-updated", for: "ref")
        #expect(try old.password(for: "ref") == "fixture-updated")
        #expect(try current.password(for: "ref") == nil)
    }

    @Test func currentWinsAndDeletionCannotRestoreOldValue() throws {
        try current.add("fixture-current", for: "ref")
        #expect(try keychain.password(for: "ref") == "fixture-current")
        try keychain.setPassword("fixture-updated", for: "ref")
        #expect(try current.password(for: "ref") == "fixture-updated")
        #expect(try old.password(for: "ref") == "fixture-old")
        try keychain.deletePassword(for: "ref")
        #expect(try keychain.password(for: "ref") == nil)
    }

    @Test func deniedAccessDoesNotReadOrOverwriteFallback() throws {
        let denied = KeychainService { service in
            service == MolewayIdentity.current ? TestItems(store: current.store, denied: true) : old
        }
        #expect(throws: KeychainError.self) { try denied.password(for: "ref") }
        #expect(throws: KeychainError.self) { try denied.setPassword("fixture-new", for: "ref") }
        #expect(try old.password(for: "ref") == "fixture-old")
    }

    @Test func customServiceIsIsolated() throws {
        let isolated = KeychainService(service: "example.custom") { name in
            #expect(name == "example.custom")
            return current
        }
        #expect(try isolated.password(for: "ref") == nil)
        try isolated.deletePassword(for: "ref")
        #expect(try old.password(for: "ref") == "fixture-old")
    }
}
