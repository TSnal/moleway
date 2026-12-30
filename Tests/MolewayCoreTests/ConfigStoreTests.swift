import Foundation
import Testing
@testable import MolewayCore

@Suite("ConfigStore")
struct ConfigStoreTests {
    @Test func roundTripAndAtomicOverwrite() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let url = dir.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: url)

        let jumpServer = makeServer(
            id: "jump",
            host: "jump.example.com",
            port: 2200,
            user: "jumper",
            auth: AuthConfig(type: .key, keyPath: "~/.ssh/id_ed25519", keychainRef: nil)
        )
        let server = makeServer(
            id: "server-1",
            host: "1.2.3.4",
            port: 22,
            user: "root",
            auth: AuthConfig(type: .key, keyPath: "~/.ssh/id_ed25519", keychainRef: "kc-123"),
            jumpHostId: "jump",
            options: ServerOptions(serverAliveInterval: 30, serverAliveCountMax: 3, compression: true)
        )
        let tunnel = Tunnel(
            id: "tunnel-1",
            serverId: "server-1",
            name: "MySQL",
            type: .local,
            bindAddress: "0.0.0.0",
            localPort: 3306,
            remoteHost: "127.0.0.1",
            remotePort: 3306,
            autoStart: true,
            autoReconnect: true,
            openAction: OpenAction(kind: .url, value: "http://localhost:3306")
        )
        let config = Config(version: 1, servers: [jumpServer, server], tunnels: [tunnel])

        try store.save(config)
        #expect(store.exists)
        #expect(try store.load() == config)

        // 检查落盘 JSON 字段包含规范要求的 bindAddress、jumpHostId、version。
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["version"] as? Int == 1)
        let servers = object?["servers"] as? [[String: Any]]
        #expect(servers?.first?["jumpHostId"] == nil)
        #expect(servers?.last?["jumpHostId"] as? String == "jump")
        let tunnels = object?["tunnels"] as? [[String: Any]]
        #expect(tunnels?.first?["bindAddress"] as? String == "0.0.0.0")
        #expect(tunnels?.first?["localPort"] as? Int == 3306)

        // 覆盖保存后无临时文件残留。
        var updated = config
        updated.tunnels[0].name = "MySQL-新"
        updated.tunnels[0].localPort = 3307
        try store.save(updated)
        #expect(try store.load() == updated)

        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(contents == ["config.json"])
    }

    @Test func missingFileReturnsEmptyConfig() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let store = ConfigStore(fileURL: dir.appendingPathComponent("nested/config.json"))
        let config = try store.load()
        #expect(config == Config())
        #expect(config.version == Config.currentVersion)
        #expect(config.servers.isEmpty)
        #expect(config.tunnels.isEmpty)
    }

    @Test func unsupportedFutureVersionRejected() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let url = dir.appendingPathComponent("config.json")
        let future = """
        {"version": 99, "servers": [], "tunnels": []}
        """
        try future.write(to: url, atomically: true, encoding: .utf8)
        let store = ConfigStore(fileURL: url)

        #expect(throws: ConfigStoreError.self) {
            _ = try store.load()
        }
        #expect(throws: ConfigStoreError.self) {
            try store.save(Config(version: 99))
        }
    }

    @Test func decodingDefaultsForOptionalFields() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let url = dir.appendingPathComponent("config.json")
        let minimal = """
        {
          "version": 1,
          "servers": [{
            "id": "s1", "name": "s", "host": "1.2.3.4", "user": "root",
            "auth": { "type": "agent" }
          }],
          "tunnels": [{
            "id": "t1", "serverId": "s1", "name": "t",
            "localPort": 8080, "remotePort": 80
          }]
        }
        """
        try minimal.write(to: url, atomically: true, encoding: .utf8)
        let config = try ConfigStore(fileURL: url).load()
        #expect(config.servers[0].port == 22)
        #expect(config.servers[0].options.serverAliveInterval == 30)
        #expect(config.servers[0].jumpHostId == nil)
        #expect(config.tunnels[0].type == .local)
        #expect(config.tunnels[0].bindAddress == "127.0.0.1")
        #expect(config.tunnels[0].remoteHost == "127.0.0.1")
        #expect(config.tunnels[0].autoReconnect == true)
        #expect(config.tunnels[0].openAction.kind == .none)
    }
}
