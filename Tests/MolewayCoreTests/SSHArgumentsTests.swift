import Foundation
import Testing
@testable import MolewayCore

private func hasOptionPair(_ args: [String], _ option: String, _ value: String) -> Bool {
    guard args.count >= 2 else { return false }
    for index in 0..<(args.count - 1) where args[index] == option && args[index + 1] == value {
        return true
    }
    return false
}

@Suite("SSHArguments")
struct SSHArgumentsTests {
    @Test func localForwardWithKeyAuthAndOptions() throws {
        let server = makeServer(
            id: "s1",
            host: "1.2.3.4",
            port: 2222,
            user: "root",
            auth: AuthConfig(type: .key, keyPath: "/tmp/id_ed25519"),
            options: ServerOptions(serverAliveInterval: 45, serverAliveCountMax: 5, compression: true)
        )
        let tunnel = makeTunnel(
            id: "t1",
            serverId: "s1",
            bindAddress: "127.0.0.1",
            localPort: 3306,
            remoteHost: "10.0.0.5",
            remotePort: 3306
        )

        let args = try SSHArguments.build(tunnel: tunnel, server: server)

        #expect(args.contains("-N"))
        #expect(args.contains("-T"))
        #expect(hasOptionPair(args, "-o", "ExitOnForwardFailure=yes"))
        #expect(hasOptionPair(args, "-o", "ServerAliveInterval=45"))
        #expect(hasOptionPair(args, "-o", "ServerAliveCountMax=5"))
        #expect(hasOptionPair(args, "-o", "StrictHostKeyChecking=ask"))
        #expect(hasOptionPair(args, "-o", "Compression=yes"))
        #expect(hasOptionPair(args, "-i", "/tmp/id_ed25519"))
        #expect(hasOptionPair(args, "-o", "IdentitiesOnly=yes"))
        #expect(hasOptionPair(args, "-L", "127.0.0.1:3306:10.0.0.5:3306"))
        #expect(hasOptionPair(args, "-p", "2222"))
        #expect(args.last == "root@1.2.3.4")
        #expect(!args.contains("GatewayPorts=yes"))
        #expect(!args.contains { $0.contains(" ") && $0.contains("-o ") })
    }

    @Test func nonLocalBindAddsGatewayPorts() throws {
        let server = makeServer(auth: AuthConfig(type: .agent))
        for address in ["0.0.0.0", "192.168.1.10"] {
            let tunnel = makeTunnel(bindAddress: address, localPort: 8080, remoteHost: "127.0.0.1", remotePort: 80)
            let args = try SSHArguments.build(tunnel: tunnel, server: server)
            #expect(hasOptionPair(args, "-o", "GatewayPorts=yes"))
            #expect(hasOptionPair(args, "-L", "\(address):8080:127.0.0.1:80"))
            #expect(!args.contains("-i"))
        }
    }

    @Test func loopbackVariantsDoNotAddGatewayPorts() throws {
        let server = makeServer(auth: AuthConfig(type: .agent))
        for address in ["127.0.0.1", "localhost", "::1", "127.0.0.2"] {
            let tunnel = makeTunnel(bindAddress: address, localPort: 8080, remoteHost: "127.0.0.1", remotePort: 80)
            let args = try SSHArguments.build(tunnel: tunnel, server: server)
            #expect(!args.contains("GatewayPorts=yes"))
        }
    }

    @Test func ipv6BindAddressIsBracketed() throws {
        let server = makeServer(auth: AuthConfig(type: .agent))
        let tunnel = makeTunnel(bindAddress: "::1", localPort: 8080, remoteHost: "127.0.0.1", remotePort: 80)
        let args = try SSHArguments.build(tunnel: tunnel, server: server)
        #expect(hasOptionPair(args, "-L", "[::1]:8080:127.0.0.1:80"))
    }

    @Test func jumpHostChainAndCycleDetection() throws {
        let serverC = makeServer(id: "c", host: "host-c", port: 22, user: "userC")
        let serverB = makeServer(id: "b", host: "host-b", port: 2222, user: "userB", jumpHostId: "c")
        let serverA = makeServer(id: "a", host: "host-a", port: 22, user: "userA", jumpHostId: "b")
        let tunnel = makeTunnel(id: "t", serverId: "a", localPort: 15432, remoteHost: "127.0.0.1", remotePort: 5432)
        let config = Config(servers: [serverA, serverB, serverC], tunnels: [tunnel])

        let chain = try SSHArguments.jumpHosts(for: serverA, in: config)
        #expect(chain.map(\.id) == ["c", "b"])

        let args = try SSHArguments.build(tunnelID: "t", config: config)
        #expect(hasOptionPair(args, "-J", "userC@host-c:22,userB@host-b:2222"))

        // 循环引用
        let cyclicB = makeServer(id: "b", host: "host-b", user: "userB", jumpHostId: "a")
        let cyclicConfig = Config(servers: [serverA, cyclicB], tunnels: [tunnel])
        #expect(throws: SSHArgumentsError.self) {
            _ = try SSHArguments.jumpHosts(for: serverA, in: cyclicConfig)
        }

        // 跳板机缺失
        let missingConfig = Config(servers: [serverA], tunnels: [tunnel])
        #expect(throws: SSHArgumentsError.self) {
            _ = try SSHArguments.jumpHosts(for: serverA, in: missingConfig)
        }

        // 自引用
        let selfJump = makeServer(id: "self", host: "h", user: "u", jumpHostId: "self")
        #expect(throws: SSHArgumentsError.self) {
            _ = try SSHArguments.jumpHosts(for: selfJump, in: Config(servers: [selfJump]))
        }
    }

    @Test func unsupportedTunnelTypeRejected() {
        let server = makeServer()
        var tunnel = makeTunnel(localPort: 8080)
        tunnel.type = .remote
        #expect(throws: SSHArgumentsError.self) {
            _ = try SSHArguments.build(tunnel: tunnel, server: server)
        }
    }

    @Test func serverMismatchRejected() {
        let server = makeServer(id: "server-1")
        let tunnel = makeTunnel(serverId: "other-server", localPort: 8080)
        #expect(throws: SSHArgumentsError.self) {
            _ = try SSHArguments.build(tunnel: tunnel, server: server)
        }
    }
}
