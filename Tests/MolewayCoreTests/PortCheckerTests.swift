import Foundation
import Darwin
import Testing
@testable import MolewayCore

@Suite("PortChecker", .serialized)
struct PortCheckerTests {
    @Test func occupiedPortDetected() throws {
        let listener = try occupyListeningPort()
        defer { closeSocket(listener.fd) }

        let checker = PortChecker()
        let result = checker.check(address: "127.0.0.1", port: listener.port)
        switch result {
        case let .inUse(pid, name):
            #expect(pid == getpid())
            #expect(name != nil && !(name ?? "").isEmpty)
        default:
            Issue.record("期望 inUse，实际为 \(result)")
        }
    }

    @Test func freePortIsAvailable() throws {
        let port = try findFreePort()
        let result = PortChecker().check(address: "127.0.0.1", port: port)
                #expect(result == .available, "port=\(port) result=\(result)")
    }

    @Test func wildcardListenerAndWildcardBindingConflict() throws {
        let wildcardListener = try occupyListeningPort(address: "0.0.0.0")
        defer { closeSocket(wildcardListener.fd) }
        let checker = PortChecker()

        // 监听在 0.0.0.0 时，绑定 127.0.0.1 也必须判为占用。
        let result = checker.check(address: "127.0.0.1", port: wildcardListener.port)
        if case let .inUse(pid, _) = result {
            #expect(pid == getpid())
        } else {
            Issue.record("期望 inUse，实际为 \(result)")
        }

        // 监听在 127.0.0.1 时，绑定 0.0.0.0 也必须按冲突规则判为占用。
        let loopbackListener = try occupyListeningPort()
        defer { closeSocket(loopbackListener.fd) }
        let wildcardCheck = checker.check(address: "0.0.0.0", port: loopbackListener.port)
        if case .inUse = wildcardCheck {
            // 预期占用
        } else {
            Issue.record("期望 inUse，实际为 \(wildcardCheck)")
        }
    }

    @Test func invalidAddressRejected() {
        let result = PortChecker().check(address: "not-an-ip-address", port: 8080)
        if case let .invalidAddress(message) = result {
            #expect(!message.isEmpty)
        } else {
            Issue.record("期望 invalidAddress，实际为 \(result)")
        }
    }

    @Test func wildcardConflictRules() {
        let zero = PortBinding(bindAddress: "0.0.0.0", port: 8080)
        let loopback = PortBinding(bindAddress: "127.0.0.1", port: 8080)
        let lan = PortBinding(bindAddress: "192.168.1.10", port: 8080)
        let otherPort = PortBinding(bindAddress: "127.0.0.1", port: 8081)
        let otherLoopback = PortBinding(bindAddress: "127.0.0.1", port: 8080)
        let ipv6Wildcard = PortBinding(bindAddress: "::", port: 8080)

        #expect(PortChecker.conflicts(zero, loopback))
        #expect(PortChecker.conflicts(loopback, zero))
        #expect(PortChecker.conflicts(zero, lan))
        #expect(PortChecker.conflicts(ipv6Wildcard, loopback))
        #expect(PortChecker.conflicts(loopback, otherLoopback))
        #expect(!PortChecker.conflicts(zero, otherPort))
        #expect(!PortChecker.conflicts(loopback, PortBinding(bindAddress: "192.168.1.10", port: 8080)))
    }

    @Test func conflictingTunnelsDetection() {
        let existing = makeTunnel(id: "t1", bindAddress: "0.0.0.0", localPort: 3306)
        let candidate = makeTunnel(id: "t2", bindAddress: "127.0.0.1", localPort: 3306)
        let unrelated = makeTunnel(id: "t3", bindAddress: "127.0.0.1", localPort: 3307)
        let conflicts = PortChecker.conflictingTunnels(for: candidate, against: [existing, unrelated])
        #expect(conflicts.map(\.id) == ["t1"])
    }

    @Test func listenProbeDetectsListener() throws {
        let listener = try occupyListeningPort()
        let checker = PortChecker()
        #expect(checker.isListening(address: "127.0.0.1", port: listener.port, timeout: 0.5))
        closeSocket(listener.fd)
        #expect(waitUntil(timeout: 2) {
            !checker.isListening(address: "127.0.0.1", port: listener.port, timeout: 0.2)
        })

        let freePort = try findFreePort()
        #expect(!checker.isListening(address: "127.0.0.1", port: freePort, timeout: 0.2))
    }

    @Test func parseLsofOutput() {
        let output = """
        p123
        cmysqld
        f3
        n127.0.0.1:3306
        p456
        cnginx
        f4
        n*:3306
        """
        let occupant = PortChecker.parseLsofOutput(output)
        #expect(occupant == PortOccupant(pid: 123, name: "mysqld"))
        #expect(PortChecker.parseLsofOutput("") == nil)
    }

    @Test func enumerateInterfacesContainsLoopback() {
        let interfaces = PortChecker.enumerateInterfaces()
        #expect(!interfaces.isEmpty)
        #expect(interfaces.contains { $0.address == "127.0.0.1" && $0.family == .ipv4 })
    }

    @Test func privilegedPortReturnsPrivilegedWhenNonRoot() {
        guard geteuid() != 0 else { return }
        let result = PortChecker().check(address: "127.0.0.1", port: 80)
        switch result {
        case .privileged:
            break
        case .inUse:
            // 极少数环境下 80 已被监听，仍然说明检测完成；不把环境差异当失败。
            break
        default:
            Issue.record("期望 privileged 或 inUse，实际为 \(result)")
        }
    }
}
