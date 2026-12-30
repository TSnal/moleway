import Foundation
import Testing
@testable import MolewayCore

@Suite("SSHConfigImporter")
struct SSHConfigImporterTests {
    @Test func parsesConcreteHostsAndSkipsWildcards() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let configURL = dir.appendingPathComponent("config")
        let content = """
        # 主配置注释
        Host prod prod-alias
            HostName 10.0.0.5
            User deploy
            Port 2222
            IdentityFile ~/.ssh/id_ed25519
            ProxyJump bastion
            ServerAliveInterval 45
            Compression yes

        Host bastion
            HostName bastion.example.com   # 行尾注释
            User ops

        Host *
            User nobody

        Host wild-*
            User bad

        Host q?x
            User bad

        Host=eqhost
            HostName 10.0.0.9
            Compression=no
        """
        try content.write(to: configURL, atomically: true, encoding: .utf8)
        let hosts = try SSHConfigImporter().load(path: configURL.path)
        #expect(hosts.map(\.alias) == ["prod", "prod-alias", "bastion", "eqhost"])

        let prod = try #require(hosts.first { $0.alias == "prod" })
        #expect(prod.hostName == "10.0.0.5")
        #expect(prod.user == "deploy")
        #expect(prod.port == 2222)
        #expect(prod.identityFile == (NSString(string: "~/.ssh/id_ed25519").expandingTildeInPath))
        #expect(prod.proxyJump == "bastion")
        #expect(prod.jumpHostAlias == "bastion")
        #expect(prod.serverAliveInterval == 45)
        #expect(prod.compression == true)

        let alias = try #require(hosts.first { $0.alias == "prod-alias" })
        #expect(alias.hostName == "10.0.0.5")
        #expect(alias.port == 2222)

        let bastion = try #require(hosts.first { $0.alias == "bastion" })
        #expect(bastion.hostName == "bastion.example.com")
        #expect(bastion.user == "ops")
        #expect(bastion.port == 22)
        #expect(bastion.identityFile == nil)
        #expect(bastion.jumpHostAlias == nil)

        let eq = try #require(hosts.first { $0.alias == "eqhost" })
        #expect(eq.hostName == "10.0.0.9")
        #expect(eq.compression == false)

        let resolved = SSHConfigImporter.resolvedJumpHostAliases(for: hosts)
        #expect(resolved["prod"] == "bastion")
        #expect(resolved["prod-alias"] == "bastion")
        #expect(resolved["bastion"] == nil)
    }

    @Test func proxyJumpParsingVariants() {
        #expect(SSHConfigImporter.parseJumpHostAlias("bastion") == "bastion")
        #expect(SSHConfigImporter.parseJumpHostAlias("user@bastion:2222") == "bastion")
        #expect(SSHConfigImporter.parseJumpHostAlias("jump-a,jump-b") == "jump-a")
        #expect(SSHConfigImporter.parseJumpHostAlias("ssh://user@bastion:22") == "bastion")
        #expect(SSHConfigImporter.parseJumpHostAlias("none") == nil)
        #expect(SSHConfigImporter.parseJumpHostAlias("") == nil)
    }

    @Test func missingFileThrowsFileNotFound() {
        let missing = "/tmp/moleway-definitely-missing-\(UUID().uuidString)/config"
        #expect(throws: SSHConfigImportError.self) {
            _ = try SSHConfigImporter().load(path: missing)
        }
    }
}
