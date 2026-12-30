import Foundation
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

@MainActor
@Suite("托管回环地址编辑与配置")
struct ManagedRouteFormTests {
    private let ip = "172.16.0.42"

    @Test func missingAliasDefersOnlyTheBindCheck() async throws {
        let stub = StubPortChecker(results: [
            "\(ip):27018": .addressUnavailable,
            "\(ip):27019": .inUse(pid: 42, name: "ssh"),
            "\(ip):27020": .invalidAddress("socket error")
        ])
        let form = TunnelFormModel(
            servers: [makeAppServer()], existingTunnels: [makeAppTunnel(bindAddress: ip, localPort: 27021)],
            checker: stub, defaultBindAddress: ip
        )
        form.interfaces = []
        form.name = "MongoDB"
        form.localPortText = "27018"
        form.remotePortText = "27017"
        _ = await form.validateImmediately()
        #expect(!form.canSave)
        form.manageLoopbackRoute = true
        #expect(await form.validateImmediately() == .pendingAlias)
        #expect(form.canSave)
        let saved = try #require(form.makeTunnel())
        #expect(saved.manageLoopbackRoute)
        #expect(saved.bindAddress == ip && saved.remoteHost == "127.0.0.1")
        #expect(saved.localPort == 27018 && saved.remotePort == 27017)
        let restored = try JSONDecoder().decode(Tunnel.self, from: JSONEncoder().encode(saved))
        #expect(restored == saved)
        for port in ["27019", "27020", "27021"] {
            form.localPortText = port
            _ = await form.validateImmediately()
            #expect(!form.canSave)
        }
        form.bindAddress = "0.0.0.0"
        #expect(!form.manageLoopbackRoute)
        #expect(!form.canManageLoopbackRoute)
    }

    @Test func existingAliasIsSelectableAndLegacyConfigIsOptIn() throws {
        let aliases = BindAddressHelper.options(interfaces: [
            InterfaceAddress(interfaceName: "lo0", address: ip, family: .ipv4)
        ])
        #expect(aliases.contains { $0.address == ip })
        let data = Data("""
        {"id":"old","serverId":"server-1","name":"MongoDB","bindAddress":"\(ip)","localPort":27018,"remotePort":27017}
        """.utf8)
        let tunnel = try JSONDecoder().decode(Tunnel.self, from: data)
        #expect(!tunnel.manageLoopbackRoute)
    }

    @Test func externalJSONCannotEnableLocalRouteChanges() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = AppModel(configStore: ConfigStore(fileURL: dir.appendingPathComponent("config.json")),
                             keychain: InMemoryKeychain(), autoStartOnLaunch: false)
        var tunnel = makeAppTunnel(bindAddress: ip, localPort: 27018, remotePort: 27017)
        tunnel.manageLoopbackRoute = true
        let data = try JSONEncoder().encode(Config(servers: [makeAppServer()], tunnels: [tunnel]))
        try model.importConfigData(data, mode: .replace)
        #expect(model.tunnel(withID: tunnel.id)?.manageLoopbackRoute == false)
    }
}
