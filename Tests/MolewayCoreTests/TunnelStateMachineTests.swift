import Foundation
import Testing
@testable import MolewayCore

private final class StateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TunnelState] = []

    func append(_ state: TunnelState) {
        lock.lock()
        storage.append(state)
        lock.unlock()
    }

    var states: [TunnelState] {
        lock.lock()
        let copy = storage
        lock.unlock()
        return copy
    }
}

private func isPortBusyError(_ error: SSHError?) -> Bool {
    if case .portBusy = error { return true }
    return false
}

private func isAuthError(_ error: SSHError?) -> Bool {
    if case .authFailed = error { return true }
    return false
}

private func isTimeoutError(_ error: SSHError?) -> Bool {
    if case .timeout = error { return true }
    return false
}

@Suite("TunnelRunner 错误分类")
struct TunnelRunnerTests {
    @Test func classifyStderr() {
        #expect(isPortBusyError(SSHError.classify(stderr: "bind: Address already in use")))
        #expect(isPortBusyError(SSHError.classify(stderr: "channel_setup_fwd_listener_tcpip: cannot listen to port: 3306")))
        #expect(isAuthError(SSHError.classify(stderr: "Permission denied (publickey).")))
        #expect(isAuthError(SSHError.classify(stderr: "Authentication failed.")))
        #expect(isTimeoutError(SSHError.classify(stderr: "ssh: connect to host example.com port 22: Connection timed out")))
        #expect(SSHError.classify(stderr: "") == nil)
        #expect(SSHError.parse(stderr: "  \n  ") == nil)

        if case .hostKeyFailed? = SSHError.classify(stderr: "REMOTE HOST IDENTIFICATION HAS CHANGED!") {
            // 预期分类
        } else {
            Issue.record("期望 hostKeyFailed")
        }
    }
}

@Suite("TunnelManager 状态机")
struct TunnelStateMachineTests {
    @Test func retryDelayIsExponentialAndCapped() {
        #expect(TunnelManager.retryDelay(attempt: 1) == 2)
        #expect(TunnelManager.retryDelay(attempt: 2) == 4)
        #expect(TunnelManager.retryDelay(attempt: 3) == 8)
        #expect(TunnelManager.retryDelay(attempt: 4) == 16)
        #expect(TunnelManager.retryDelay(attempt: 5) == 32)
        #expect(TunnelManager.retryDelay(attempt: 6) == 60)
        #expect(TunnelManager.retryDelay(attempt: 7) == 60)
    }

    @Test func successLifecycleStartsAndStopsCleanly() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let port = try findFreePort()
        let script = try makeFakeSSHScript(directory: dir, mode: .success)
        let recorder = StateRecorder()

        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: false),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 3,
            pollInterval: 0.05,
            onStateChange: { recorder.append($0) }
        )
        defer {
            manager.stop()
            _ = waitUntil { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) { isRunningState(manager.state) }, "state=\(manager.state)")
        #expect(PortChecker().isListening(address: "127.0.0.1", port: port))

        let observed = recorder.states
        #expect(observed.contains(.checking))
        #expect(observed.contains(.connecting))
        #expect(observed.contains(.running))

        manager.stop()
        #expect(waitUntil(timeout: 3) { isStoppedState(manager.state) }, "state=\(manager.state)")
        #expect(waitUntil(timeout: 3) { !PortChecker().isListening(address: "127.0.0.1", port: port) })
        #expect(waitUntil(timeout: 3) { PortChecker().lookupOccupant(port: port) == nil })
        #expect(recorder.states.last == .stopped)
    }

    @Test func immediateExitFailsWhenAutoReconnectDisabled() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let port = try findFreePort()
        let script = try makeFakeSSHScript(directory: dir, mode: .immediateExit)

        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: false),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 2,
            pollInterval: 0.05
        )
        defer {
            manager.stop()
            _ = waitUntil { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) { isFailedState(manager.state) }, "state=\(manager.state)")
        if case let .failed(reason) = manager.state {
            #expect(!reason.isEmpty)
        }
        usleep(200_000)
        #expect(isFailedState(manager.state), "state=\(manager.state)")
    }

    @Test func immediateExitReconnectsWithBackoffUntilLimit() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let port = try findFreePort()
        let script = try makeFakeSSHScript(directory: dir, mode: .immediateExit)
        let recorder = StateRecorder()

        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: true),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 2,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1,
            maxReconnectAttempts: 2,
            onStateChange: { recorder.append($0) }
        )
        defer {
            manager.stop()
            _ = waitUntil { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) { isFailedState(manager.state) }, "state=\(manager.state)")
        if case let .failed(reason) = manager.state {
            #expect(reason.contains("重连 2 次失败"))
        }

        let attempts = recorder.states.compactMap { reconnectAttempt(of: $0) }
        #expect(attempts == [1, 2])
    }

    @Test func sshAddressAlreadyInUseBecomesPortBusyWithoutReconnect() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let port = try findFreePort()
        let script = try makeFakeSSHScript(directory: dir, mode: .addressInUse)
        let recorder = StateRecorder()

        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: true),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 2,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1,
            onStateChange: { recorder.append($0) }
        )
        defer {
            manager.stop()
            _ = waitUntil { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) { isPortBusyState(manager.state) }, "state=\(manager.state)")
        usleep(300_000)
        #expect(isPortBusyState(manager.state), "state=\(manager.state)")
        #expect(recorder.states.compactMap { reconnectAttempt(of: $0) }.isEmpty)
    }

    @Test func authFailureDoesNotReconnect() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let port = try findFreePort()
        let script = try makeFakeSSHScript(directory: dir, mode: .authFailed)
        let recorder = StateRecorder()

        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: true),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 2,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1,
            onStateChange: { recorder.append($0) }
        )
        defer {
            manager.stop()
            _ = waitUntil { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) { isAuthFailedState(manager.state) }, "state=\(manager.state)")
        if case let .authFailed(detail) = manager.state {
            #expect(detail.lowercased().contains("permission denied"))
        }
        usleep(300_000)
        #expect(isAuthFailedState(manager.state), "state=\(manager.state)")
        #expect(recorder.states.compactMap { reconnectAttempt(of: $0) }.isEmpty)
    }

    @Test func precheckPortBusyDoesNotLaunchSSHProcess() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let listener = try occupyListeningPort()
        defer { closeSocket(listener.fd) }

        let markerURL = dir.appendingPathComponent("ssh-was-launched.marker")
        let script = try makeFakeSSHScript(
            directory: dir,
            mode: .successWithMarker(markerURL.path)
        )
        let recorder = StateRecorder()

        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: listener.port, autoReconnect: true),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 2,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1,
            onStateChange: { recorder.append($0) }
        )
        defer {
            manager.stop()
            _ = waitUntil { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) { isPortBusyState(manager.state) }, "state=\(manager.state)")
        if case let .portBusy(pid, name) = manager.state {
            #expect(pid == getpid())
            #expect(name != nil)
        }
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
        usleep(300_000)
        #expect(isPortBusyState(manager.state), "state=\(manager.state)")
        #expect(!recorder.states.contains(.connecting))
        #expect(recorder.states.compactMap { reconnectAttempt(of: $0) }.isEmpty)
    }

    @Test func asyncStreamPublishesRunningState() async throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let port = try findFreePort()
        let script = try makeFakeSSHScript(directory: dir, mode: .success)

        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: false),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 3,
            pollInterval: 0.05
        )
        defer {
            manager.stop()
            _ = waitUntil { isStoppedState(manager.state) }
        }

        let stream = manager.states()

        manager.start()
        let result = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                var skippedInitial = false
                while let state = await iterator.next() {
                    if !skippedInitial {
                        skippedInitial = true
                        continue
                    }
                    if case .running = state { return true }
                    if case .stopped = state { return false }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return false
            }
            let value = await group.next() ?? false
            group.cancelAll()
            return value
        }
        manager.stop()

        #expect(result)
        _ = waitUntil(timeout: 3) { isStoppedState(manager.state) }
    }
}
