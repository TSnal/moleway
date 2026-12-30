import Foundation
import Darwin
import Testing
@testable import MolewayCore

private let mongoIP = "172.16.0.42"

/// 模拟 macOS 网卡、路由和端口。测试不会调用系统授权、配置网卡或访问数据库。
private final class RouteSystem: PortChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var alias = false
    private var hostRoute = false
    private var history: [[String]] = []
    private let denied: Bool
    private let busy: Bool
    init(denied: Bool = false, busy: Bool = false) {
        self.denied = denied
        self.busy = busy
    }
    var calls: [[String]] { lock.withLock { history } }
    var ready: Bool { lock.withLock { alias && hostRoute } }
    func loseRoute(aliasToo: Bool = false) {
        lock.withLock {
            hostRoute = false
            if aliasToo { alias = false }
        }
    }
    var helper: LoopbackRouteHelper {
        LoopbackRouteHelper(localInterfaces: {
            self.lock.withLock {
                self.alias ? [InterfaceAddress(interfaceName: "lo0", address: mongoIP, family: .ipv4)] : []
            }
        }, commandExecutor: { executable, args in
            self.lock.withLock {
                self.history.append([executable] + args)
                if executable == "/sbin/route" {
                    let route = self.hostRoute ? "lo0" : "utun7"
                    return LoopbackCommandResult(exitCode: 0, stdout: "interface: \(route)\nflags: <UP,HOST,DONE>")
                }
                guard !self.denied && executable == "/usr/bin/sudo" else {
                    return LoopbackCommandResult(exitCode: 1)
                }
                if args == ["-n", "/sbin/ifconfig", "lo0", "alias", mongoIP, "netmask", "255.255.255.255"] {
                    self.alias = true
                } else if args == ["-n", "/sbin/route", "-n", "add", "-host", mongoIP, "127.0.0.1"] {
                    self.hostRoute = true
                }
                return LoopbackCommandResult(exitCode: 0)
            }
        })
    }
    func check(address: String, port: Int) -> PortCheckResult {
        lock.withLock {
            history.append(["check", address, String(port)])
            guard alias && hostRoute else { return .addressUnavailable }
            return busy ? .inUse(pid: 42, name: "ssh") : .available
        }
    }
    func lookupOccupant(port: Int) -> PortOccupant? { nil }
    func isListening(address: String, port: Int, timeout: TimeInterval) -> Bool { ready }
}

@Suite("托管 lo0 别名及路由")
struct ManagedRouteTests {
    private func mongo() -> Tunnel {
        Tunnel(serverId: "server-1", name: "MongoDB", bindAddress: mongoIP,
               localPort: 27018, remotePort: 27017, manageLoopbackRoute: true)
    }

    @Test func addressScopeAndArguments() throws {
        for address in ["127.0.0.1", "0.0.0.0", "::1", "172.15.1.1", "172.32.0.1", "8.8.8.8", "10.0.0.1 "] {
            #expect(!LoopbackRouteHelper.canManage(address))
        }
        for address in [mongoIP, "10.1.2.3", "192.168.0.2", "198.18.0.1", "198.19.0.1"] {
            #expect(LoopbackRouteHelper.canManage(address))
        }
        let args = try SSHArguments.build(tunnel: mongo(), server: makeServer())
        #expect(args.contains("\(mongoIP):27018:127.0.0.1:27017"))
        #expect(!args.contains("GatewayPorts=yes"))
    }

    @Test func protectsInterfaceAndRejectsNonHostRoute() {
        let physical = LoopbackRouteHelper(localInterfaces: {
            [InterfaceAddress(interfaceName: "en0", address: mongoIP, family: .ipv4)]
        }, commandExecutor: { _, _ in
            Issue.record("不可改写网卡已有地址")
            return LoopbackCommandResult(exitCode: 1)
        })
        #expect(physical.managedStatus(for: mongoIP) == .assignedElsewhere(interface: "en0"))
        #expect(!physical.repair(ip: mongoIP))
        let subnet = LoopbackRouteHelper(localInterfaces: {
            [InterfaceAddress(interfaceName: "lo0", address: mongoIP, family: .ipv4)]
        }, commandExecutor: { _, _ in
            LoopbackCommandResult(exitCode: 0, stdout: "interface: lo0\nflags: <UP,DONE>")
        })
        #expect(subnet.managedStatus(for: mongoIP) == .missingHostRoute)
    }

    @Test func denialDoesNotLaunchOrRepeatPrompt() {
        for manual in [true, false] {
            let system = RouteSystem(denied: true)
            let manager = TunnelManager(tunnel: mongo(), server: makeServer(), sshPath: "/missing",
                portChecker: system, routes: LoopbackRouteCoordinator(helper: system.helper))
            manager.start(allowRoutePrompt: manual)
            #expect(waitUntil { if case .failed = manager.state { return true }; return false })
            #expect(system.calls.filter { $0.first == "/usr/bin/osascript" }.count == (manual ? 1 : 0))
            #expect(!system.calls.contains { $0.first == "check" })
            #expect(!manager.reconnectNow())
        }
    }

    @Test func preservesPortConflictCheckAfterAliasSetup() {
        let system = RouteSystem(busy: true)
        let manager = TunnelManager(tunnel: mongo(), server: makeServer(), sshPath: "/missing",
            portChecker: system, routes: LoopbackRouteCoordinator(helper: system.helper))
        manager.start()
        #expect(waitUntil { manager.state == .portBusy(pid: 42, name: "ssh") })
        #expect(system.calls.last == ["check", mongoIP, "27018"])
        #expect(manager.currentProcessIdentifier == nil)
    }

    @Test func sharedAddressUsesOneCheckAndKeepsRemainingSubscriber() {
        let system = RouteSystem()
        let routes = LoopbackRouteCoordinator(helper: system.helper, interval: 60)
        let first = UUID(), second = UUID()
        let done = DispatchSemaphore(value: 0)
        routes.watch(mongoIP, token: first) { _ in done.signal() }
        routes.watch(mongoIP, token: second) { _ in done.signal() }
        routes.refresh()
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(system.calls.filter { $0.first == "/sbin/route" }.count == 1)
        routes.unwatch(mongoIP, token: first)
        system.loseRoute()
        routes.refresh()
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(system.ready)
        routes.unwatch(mongoIP, token: second)
    }

    @Test func commandSuccessWithoutAliasDoesNotStartSSH() {
        let helper = LoopbackRouteHelper(localInterfaces: { [] }, commandExecutor: { _, _ in
            LoopbackCommandResult(exitCode: 0)
        })
        let system = RouteSystem()
        let manager = TunnelManager(tunnel: mongo(), server: makeServer(), sshPath: "/missing",
            portChecker: system, routes: LoopbackRouteCoordinator(helper: helper))
        manager.start()
        #expect(waitUntil { if case .failed = manager.state { return true }; return false })
        #expect(system.calls.isEmpty)
    }

    @Test func stopWhileAuthorizingCannotLaunchLateConnection() {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let system = RouteSystem()
        let helper = LoopbackRouteHelper(localInterfaces: { [] }, commandExecutor: { executable, _ in
            if executable == "/usr/bin/osascript" {
                entered.signal()
                _ = release.wait(timeout: .now() + 3)
            }
            return LoopbackCommandResult(exitCode: 1)
        })
        let manager = TunnelManager(tunnel: mongo(), server: makeServer(), sshPath: "/missing",
            portChecker: system, routes: LoopbackRouteCoordinator(helper: helper))
        manager.start()
        #expect(entered.wait(timeout: .now() + 2) == .success)
        manager.stop()
        #expect(waitUntil(timeout: 1) { manager.state == .stopped })
        release.signal()
        usleep(100_000)
        #expect(manager.state == .stopped)
        #expect(system.calls.isEmpty)
    }

    @Test func runningRepairsAndReconnectsThenStopsWatching() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let script = dir.appendingPathComponent("ssh-test")
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let system = RouteSystem()
        let routes = LoopbackRouteCoordinator(helper: system.helper, interval: 0.08)
        let manager = TunnelManager(tunnel: mongo(), server: makeServer(), sshPath: script.path,
            portChecker: system, pollInterval: 0.02, reconnectBaseDelay: 0.4, routes: routes)
        defer { manager.stop() }
        manager.start()
        try #require(waitUntil { manager.state == .running })
        let pid = try #require(manager.currentProcessIdentifier)
        system.loseRoute()
        #expect(waitUntil { system.ready })
        #expect(system.calls.filter { $0.contains("alias") }.count == 1)
        #expect(manager.currentProcessIdentifier == pid)
        system.loseRoute(aliasToo: true)
        #expect(waitUntil { system.ready })
        #expect(system.calls.filter { $0.contains("alias") }.count == 2)
        kill(pid, SIGTERM)
        try #require(waitUntil { reconnectAttempt(of: manager.state) == 1 })
        system.loseRoute(aliasToo: true)
        try #require(waitUntil { manager.state == .running && manager.currentProcessIdentifier != pid })
        #expect(system.calls.filter { $0.first == "check" }.count == 2)
        #expect(!system.calls.contains { $0.first == "/usr/bin/osascript" })
        manager.stop()
        try #require(waitUntil { manager.state == .stopped })
        system.loseRoute(aliasToo: true)
        routes.refresh()
        usleep(240_000)
        #expect(!system.ready)
    }
}
