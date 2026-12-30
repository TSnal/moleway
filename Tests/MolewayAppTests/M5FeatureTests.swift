import Foundation
import Darwin
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

private func isM5Running(_ state: TunnelState) -> Bool {
    if case .running = state { return true }
    return false
}

private func isM5Stopped(_ state: TunnelState) -> Bool {
    if case .stopped = state { return true }
    return false
}

private final class M5RouteStubState: @unchecked Sendable {
    private let lock = NSLock()
    private var repaired = false
    private var calls: [(String, [String])] = []
    private let fail: Bool

    init(fail: Bool = false) {
        self.fail = fail
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.count
    }

    var executables: [String] {
        lock.lock()
        defer { lock.unlock() }
        return calls.map(\.0)
    }

    var isRepaired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return repaired
    }

    func handle(_ executable: String, _ arguments: [String]) -> LoopbackCommandResult {
        lock.lock()
        calls.append((executable, arguments))
        let isRepaired = repaired
        lock.unlock()

        if executable == "/sbin/route" {
            if isRepaired, !fail {
                return LoopbackCommandResult(exitCode: 0, stdout: "interface: lo0\ngateway: 127.0.0.1")
            }
            return LoopbackCommandResult(exitCode: 0, stdout: "interface: utun4\ngateway: 192.168.1.1")
        }
        if executable == "/usr/bin/sudo" {
            if fail { return LoopbackCommandResult(exitCode: 1, stderr: "password required") }
            lock.lock()
            repaired = true
            lock.unlock()
            return LoopbackCommandResult(exitCode: 0)
        }
        if executable == "/usr/bin/osascript" {
            return LoopbackCommandResult(exitCode: fail ? 1 : 0)
        }
        return LoopbackCommandResult(exitCode: 1)
    }
}

@Suite("M5 编辑运行中隧道自占用放行")
@MainActor
struct M5OwnRunningPortTests {
    private func makeForm(
        stub: StubPortChecker,
        existingTunnel: Tunnel,
        ownRunningPID: Int32?
    ) -> TunnelFormModel {
        let form = TunnelFormModel(
            tunnel: existingTunnel,
            servers: [makeAppServer()],
            existingTunnels: [existingTunnel],
            checker: stub,
            debounceNanoseconds: 10_000_000,
            ownRunningPID: ownRunningPID
        )
        return form
    }

    @Test func ownRunningProcessMapsToOwnRunningAndAllowsSaving() async {
        let tunnel = makeAppTunnel(id: "self-1", name: "MySQL", localPort: 18090)
        let stub = StubPortChecker(results: [
            "127.0.0.1:18090": .inUse(pid: 4242, name: "ssh")
        ])
        let form = makeForm(stub: stub, existingTunnel: tunnel, ownRunningPID: 4242)
        let status = await form.validateImmediately()
        #expect(status == .ownRunning(pid: 4242))
        #expect(form.portStatus == .ownRunning(pid: 4242))
        #expect(form.canSave)
        #expect(!form.showForceSaveOption)
        #expect(PortFieldStatus.ownRunning(pid: 4242).allowsSaving(forceSave: false))
        #expect(!PortFieldStatus.ownRunning(pid: 4242).isOverridable)

        // 底层校验器直接调用同样映射。
        let validatorStatus = TunnelFormValidator.checkPort(
            address: "127.0.0.1",
            port: 18090,
            existingTunnels: [tunnel],
            excludingID: tunnel.id,
            checker: stub,
            ownRunningPID: 4242
        )
        #expect(validatorStatus == .ownRunning(pid: 4242))
    }

    @Test func otherProcessStillBlocksSaveUnlessForceSaveChecked() async {
        let tunnel = makeAppTunnel(id: "self-2", name: "MySQL", localPort: 18091)
        let stub = StubPortChecker(results: [
            "127.0.0.1:18091": .inUse(pid: 9999, name: "foreign")
        ])
        let form = makeForm(stub: stub, existingTunnel: tunnel, ownRunningPID: 4242)
        let status = await form.validateImmediately()
        #expect(status == .inUse(pid: 9999, name: "foreign"))
        #expect(!form.canSave)
        #expect(form.showForceSaveOption)
        form.forceSaveWhileBusy = true
        #expect(form.canSave)
    }

    @Test func missingOwnRunningPIDKeepsInUseBehavior() async {
        let tunnel = makeAppTunnel(id: "self-3", name: "MySQL", localPort: 18092)
        let stub = StubPortChecker(results: [
            "127.0.0.1:18092": .inUse(pid: 4242, name: "ssh")
        ])
        let form = makeForm(stub: stub, existingTunnel: tunnel, ownRunningPID: nil)
        let status = await form.validateImmediately()
        #expect(status == .inUse(pid: 4242, name: "ssh"))
        #expect(!form.canSave)
        #expect(form.showForceSaveOption)
    }
}

@Suite("M5 进程 PID 与回环路由集成")
@MainActor
struct M5RouteIntegrationTests {
    private func makeModel(
        directory: URL,
        sshPath: String? = nil,
        routeState: M5RouteStubState
    ) -> AppModel {
        let helper = LoopbackRouteHelper(
            localInterfaces: {
                var interfaces: [InterfaceAddress] = [
                    InterfaceAddress(interfaceName: "lo0", address: "127.0.0.1", family: .ipv4, netmask: "255.0.0.0"),
                    InterfaceAddress(interfaceName: "en0", address: "192.168.1.10", family: .ipv4, netmask: "255.255.255.0")
                ]
                if routeState.isRepaired {
                    interfaces.append(InterfaceAddress(
                        interfaceName: "lo0",
                        address: "10.20.0.5",
                        family: .ipv4,
                        netmask: "255.255.255.255"
                    ))
                    interfaces.append(InterfaceAddress(
                        interfaceName: "lo0",
                        address: "10.20.0.6",
                        family: .ipv4,
                        netmask: "255.255.255.255"
                    ))
                }
                return interfaces
            },
            commandExecutor: { executable, arguments in
                routeState.handle(executable, arguments)
            }
        )
        let store = ConfigStore(fileURL: directory.appendingPathComponent("config.json"))
        return AppModel(
            configStore: store,
            dataDirectory: directory,
            keychain: InMemoryKeychain(),
            sshPath: sshPath,
            singleInstanceLockEnabled: true,
            autoStartOnLaunch: false,
            loopbackRouteHelper: helper
        )
    }

    @Test func tunnelManagerExposesRunningProcessIdentifierAndClearsOnStop() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let script = try makeAppFakeSSHScript(directory: dir, mode: .success)
        let routeState = M5RouteStubState()
        let model = makeModel(directory: dir, sshPath: script.path, routeState: routeState)
        model.addServer(makeAppServer())
        let port = try findFreeAppPort()
        let tunnel = makeAppTunnel(localPort: port)
        model.addTunnel(tunnel)
        #expect(model.processIdentifier(for: tunnel.id) == nil)

        model.startTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 5) { isM5Running(model.state(for: tunnel.id)) })
        let pid = model.processIdentifier(for: tunnel.id)
        #expect(pid != nil)
        #expect(pid == model.manager(forTunnelID: tunnel.id)?.currentProcessIdentifier)

        model.stopTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 3) { isM5Stopped(model.state(for: tunnel.id)) })
        #expect(model.processIdentifier(for: tunnel.id) == nil)
        #expect(model.manager(forTunnelID: tunnel.id)?.currentProcessIdentifier == nil)
    }

    @Test func routeStatusAndRepairRouteUpdateCacheAndRecordEvent() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let routeState = M5RouteStubState()
        let model = makeModel(directory: dir, routeState: routeState)
        model.addServer(makeAppServer())
        let tunnel = makeAppTunnel(id: "route-1", bindAddress: "10.20.0.5", localPort: 18093)
        model.addTunnel(tunnel)

        #expect(model.routeStatus(for: tunnel) == .hijackedByTUN(interface: "utun4", gateway: "192.168.1.1"))
        #expect(model.routeStatus(forAddress: "10.20.0.5") == .hijackedByTUN(interface: "utun4", gateway: "192.168.1.1"))
        #expect(model.routeStatus(forAddress: "127.0.0.1") == .ok)

        let repaired = await model.repairRoute(for: tunnel.id)
        #expect(repaired)
        #expect(model.routeStatus(for: tunnel) == .ok)
        #expect(model.events.contains {
            $0.kind == .routeRepaired && $0.tunnelID == tunnel.id && $0.detail == "10.20.0.5"
        })
        #expect(routeState.executables.contains("/usr/bin/sudo"))

        // 不存在的 tunnel 不执行任何命令也不记录事件。
        let before = routeState.callCount
        let missing = await model.repairRoute(for: "missing-tunnel")
        #expect(!missing)
        #expect(routeState.callCount == before)
    }

    @Test func repairRouteFailureRecordsFailureEvent() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let routeState = M5RouteStubState(fail: true)
        let model = makeModel(directory: dir, routeState: routeState)
        model.addServer(makeAppServer())
        let tunnel = makeAppTunnel(id: "route-fail", bindAddress: "10.20.0.6", localPort: 18094)
        model.addTunnel(tunnel)

        let repaired = await model.repairRoute(for: tunnel.id)
        #expect(!repaired)
        #expect(model.routeStatus(for: tunnel) == .hijackedByTUN(interface: "utun4", gateway: "192.168.1.1"))
        #expect(model.events.contains {
            $0.kind == .routeRepairFailed && $0.tunnelID == tunnel.id && $0.detail == "10.20.0.6"
        })
        #expect(routeState.executables.contains("/usr/bin/osascript"))
    }
}
