import Foundation
import Darwin
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

private func isM4Running(_ state: TunnelState) -> Bool {
    if case .running = state { return true }
    return false
}

private func isM4Stopped(_ state: TunnelState) -> Bool {
    if case .stopped = state { return true }
    return false
}

private func isM4PortBusy(_ state: TunnelState) -> Bool {
    if case .portBusy = state { return true }
    return false
}

private func isM4AuthFailed(_ state: TunnelState) -> Bool {
    if case .authFailed = state { return true }
    return false
}

private final class TestReconnectMonitor: ReconnectTriggerMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (ReconnectTriggerReason) -> Void)?

    func start(onTrigger: @escaping @Sendable (ReconnectTriggerReason) -> Void) {
        lock.lock()
        callback = onTrigger
        lock.unlock()
    }

    func stop() {
        lock.lock()
        callback = nil
        lock.unlock()
    }

    func fire(_ reason: ReconnectTriggerReason) {
        lock.lock()
        let current = callback
        lock.unlock()
        current?(reason)
    }
}

private struct M4BlockingChild {
    let process: Process
    let script: URL
    let pid: Int32
    let pipe: Pipe
}

private func launchM4BlockingScript(
    directory: URL,
    arguments: [String],
    name: String = "fake-orphan-app.sh"
) throws -> M4BlockingChild {
    let scriptURL = directory.appendingPathComponent(name)
    let content = """
    #!/bin/sh
    read _
    exit 0
    """
    try content.write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    let process = Process()
    process.executableURL = scriptURL
    process.arguments = arguments
    let pipe = Pipe()
    process.standardInput = pipe
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    let pid = process.processIdentifier
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if (OrphanProcessReaper.commandLine(for: pid) ?? "").contains("-L") {
            break
        }
        usleep(20_000)
    }
    return M4BlockingChild(process: process, script: scriptURL, pid: pid, pipe: pipe)
}

private func cleanupM4Child(_ process: Process, pipe: Pipe? = nil) {
    let pid = process.processIdentifier
    if let pipe {
        try? pipe.fileHandleForWriting.close()
    }
    if OrphanProcessReaper.isProcessAlive(pid) {
        process.terminate()
        let deadline = Date().addingTimeInterval(1.0)
        while OrphanProcessReaper.isProcessAlive(pid) && Date() < deadline {
            usleep(10_000)
        }
        if OrphanProcessReaper.isProcessAlive(pid) {
            kill(pid, SIGKILL)
        }
    }
    process.waitUntilExit()
}

@MainActor
private func makeM4Model(
    directory: URL,
    sshPath: String,
    reconnectBaseDelay: TimeInterval = 2,
    reconnectTriggerMonitor: ReconnectTriggerMonitoring? = nil
) -> AppModel {
    let store = ConfigStore(fileURL: directory.appendingPathComponent("config.json"))
    return AppModel(
        configStore: store,
        dataDirectory: directory,
        keychain: InMemoryKeychain(),
        sshPath: sshPath,
        singleInstanceLockEnabled: true,
        autoStartOnLaunch: false,
        reconnectBaseDelay: reconnectBaseDelay,
        reconnectTriggerMonitor: reconnectTriggerMonitor
    )
}

private func writeM4ExecutableScript(directory: URL, name: String, content: String) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try content.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

/// 前 failCount 次连接失败，之后成功监听本地端口。
private func makeM4FailCountSSH(
    directory: URL,
    failCount: Int,
    name: String = "fail-count-app-ssh.sh"
) throws -> URL {
    let counterPath = directory.appendingPathComponent("\(name).count")
    let escape: (String) -> String = { $0.replacingOccurrences(of: "'", with: "'\\''") }
    let content = """
    #!/bin/sh
    counter='\(escape(counterPath.path))'
    count=0
    if [ -f "$counter" ]; then count=$(cat "$counter"); fi
    count=$((count + 1))
    echo "$count" > "$counter"
    spec=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -L) spec="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ "$count" -le \(failCount) ]; then
      echo "ssh: connect to host 192.0.2.10 port 22: Connection refused" >&2
      exit 255
    fi
    if [ -z "$spec" ]; then echo 'fake ssh: missing -L' >&2; exit 2; fi
    bind_part="${spec%%:*}"
    rest="${spec#*:}"
    local_port="${rest%%:*}"
    bind_part="${bind_part#[}"
    bind_part="${bind_part%]}"
    echo "Local forwarding listening on $bind_part port $local_port." >&2
    exec /usr/bin/nc -lk "$bind_part" "$local_port"
    """
    return try writeM4ExecutableScript(directory: directory, name: name, content: content)
}

// MARK: - Orphan reaper through AppModel initialization

@Suite("M4 应用启动孤儿进程回收")
@MainActor
struct M4OrphanReaperAppTests {
    @Test func appModelInitReapsMatchingOrphanAndRemovesRecord() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let runDir = dir.appendingPathComponent("run", isDirectory: true)
        let tunnelPort = 18081
        let child = try launchM4BlockingScript(
            directory: dir,
            arguments: ["-N", "-T", "-L", "127.0.0.1:\(tunnelPort):127.0.0.1:3306"]
        )
        defer { cleanupM4Child(child.process, pipe: child.pipe) }

        let record = OrphanProcessRecord(
            pid: child.pid,
            executablePath: child.script.path,
            bindAddress: "127.0.0.1",
            localPort: tunnelPort
        )
        try OrphanProcessReaper.writeRecord(record, runDirectory: runDir, tunnelID: "orphan-app-1")
        let recordURL = OrphanProcessReaper.recordURL(runDirectory: runDir, tunnelID: "orphan-app-1")
        #expect(FileManager.default.fileExists(atPath: recordURL.path))

        let model = makeM4Model(directory: dir, sshPath: "/usr/bin/ssh")
        #expect(!FileManager.default.fileExists(atPath: recordURL.path))
        #expect(!OrphanProcessReaper.isProcessAlive(child.pid))
        #expect(model.events.contains { event in
            event.kind == .orphanReaped && event.detail == "1,0,0"
        })
    }

    @Test func appModelInitOnlyRemovesRecordForMismatchedLiveProcess() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let runDir = dir.appendingPathComponent("run", isDirectory: true)

        let sleepProcess = Process()
        sleepProcess.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleepProcess.arguments = ["30"]
        sleepProcess.standardInput = FileHandle.nullDevice
        sleepProcess.standardOutput = FileHandle.nullDevice
        sleepProcess.standardError = FileHandle.nullDevice
        try sleepProcess.run()
        let pid = sleepProcess.processIdentifier
        defer { cleanupM4Child(sleepProcess) }
        #expect(await waitUntilAsync(timeout: 2) { OrphanProcessReaper.isProcessAlive(pid) })

        let record = OrphanProcessRecord(
            pid: pid,
            executablePath: "/usr/bin/ssh",
            bindAddress: "127.0.0.1",
            localPort: 18082
        )
        try OrphanProcessReaper.writeRecord(record, runDirectory: runDir, tunnelID: "stale-app-1")
        let recordURL = OrphanProcessReaper.recordURL(runDirectory: runDir, tunnelID: "stale-app-1")
        #expect(FileManager.default.fileExists(atPath: recordURL.path))

        let model = makeM4Model(directory: dir, sshPath: "/usr/bin/ssh")
        #expect(!FileManager.default.fileExists(atPath: recordURL.path))
        #expect(OrphanProcessReaper.isProcessAlive(pid))
        #expect(sleepProcess.isRunning)
        #expect(model.events.contains { event in
            event.kind == .orphanReaped && event.detail == "0,0,1"
        })
    }
}

// MARK: - Reconnect trigger integration

@Suite("M4 网络恢复与唤醒立即重连")
@MainActor
struct M4ReconnectIntegrationTests {
    @Test func networkRecoveryImmediatelyReconnectsDuringLongBackoff() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let script = try makeM4FailCountSSH(directory: dir, failCount: 1)
        let monitor = TestReconnectMonitor()
        let model = makeM4Model(
            directory: dir,
            sshPath: script.path,
            reconnectBaseDelay: 30,
            reconnectTriggerMonitor: monitor
        )
        model.addServer(makeAppServer())
        let port = try findFreeAppPort()
        let tunnel = makeAppTunnel(id: "t-net", localPort: port, autoReconnect: true)
        model.addTunnel(tunnel)

        model.startTunnel(id: tunnel.id)
        let enteredBackoff = await waitUntilAsync(timeout: 5) {
            if case let .reconnecting(attempt, delay) = model.state(for: tunnel.id) {
                return attempt == 1 && abs(delay - 30) < 0.001
            }
            return false
        }
        #expect(enteredBackoff, "state=\(model.state(for: tunnel.id))")

        let reconnectStarted = Date()
        monitor.fire(.networkRecovery)
        #expect(await waitUntilAsync(timeout: 5) { isM4Running(model.state(for: tunnel.id)) })
        #expect(Date().timeIntervalSince(reconnectStarted) < 5)
        #expect(model.events.contains { event in
            event.kind == .networkReconnect && event.detail == "1|networkRecovery"
        })

        model.stopAllAndWait(timeout: 2.5)
        #expect(await waitUntilAsync(timeout: 3) { isM4Stopped(model.state(for: tunnel.id)) })
    }

    @Test func wakeImmediatelyRetriesRecoverableFailedState() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let script = try makeM4FailCountSSH(directory: dir, failCount: 2, name: "fail-twice-app-ssh.sh")
        let monitor = TestReconnectMonitor()
        let model = makeM4Model(
            directory: dir,
            sshPath: script.path,
            reconnectBaseDelay: 0.05,
            reconnectTriggerMonitor: monitor
        )
        model.updateSettings { settings in
            settings.reconnectMaxDelay = 0.1
            settings.maxReconnectAttempts = 1
        }
        model.addServer(makeAppServer())
        let port = try findFreeAppPort()
        let tunnel = makeAppTunnel(id: "t-wake", localPort: port, autoReconnect: true)
        model.addTunnel(tunnel)

        model.startTunnel(id: tunnel.id)
        let enteredFailed = await waitUntilAsync(timeout: 5) {
            if case let .failed(reason) = model.state(for: tunnel.id) {
                return reason.contains("重连 1 次失败")
            }
            return false
        }
        #expect(enteredFailed, "state=\(model.state(for: tunnel.id))")

        monitor.fire(.wake)
        #expect(await waitUntilAsync(timeout: 5) { isM4Running(model.state(for: tunnel.id)) })
        #expect(model.events.contains { event in
            event.kind == .networkReconnect && event.detail == "1|wake"
        })

        model.stopAllAndWait(timeout: 2.5)
        #expect(await waitUntilAsync(timeout: 3) { isM4Stopped(model.state(for: tunnel.id)) })
    }

    @Test func wakeDoesNotTriggerPortBusyAuthFailedOrHostKeyFailed() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }

        // 1) portBusy
        let busyDir = dir.appendingPathComponent("busy")
        try FileManager.default.createDirectory(at: busyDir, withIntermediateDirectories: true)
        let listener = try occupyAppListeningPort()
        defer { closeAppSocket(listener.fd) }
        let marker = busyDir.appendingPathComponent("busy-ssh-launched.marker")
        let busyScript = try makeAppFakeSSHScript(
            directory: busyDir,
            mode: .successWithMarker(marker.path),
            name: "busy-ssh.sh"
        )
        let busyModel = makeM4Model(directory: busyDir, sshPath: busyScript.path)
        busyModel.addServer(makeAppServer())
        let busyTunnel = makeAppTunnel(id: "t-busy", localPort: listener.port, autoReconnect: true)
        busyModel.addTunnel(busyTunnel)
        busyModel.startTunnel(id: busyTunnel.id)
        #expect(await waitUntilAsync(timeout: 5) { isM4PortBusy(busyModel.state(for: busyTunnel.id)) })
        busyModel.handleReconnectTrigger(.wake)
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(isM4PortBusy(busyModel.state(for: busyTunnel.id)))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(busyModel.events.contains { $0.kind == .networkReconnect && $0.detail == "0|wake" })
        busyModel.stopAllAndWait(timeout: 2.0)

        // 2) authFailed
        let authDir = dir.appendingPathComponent("auth")
        try FileManager.default.createDirectory(at: authDir, withIntermediateDirectories: true)
        let authScript = try makeAppFakeSSHScript(directory: authDir, mode: .authFailed, name: "auth-ssh.sh")
        let authModel = makeM4Model(directory: authDir, sshPath: authScript.path)
        authModel.addServer(makeAppServer())
        let authTunnel = makeAppTunnel(id: "t-auth", localPort: try findFreeAppPort(), autoReconnect: true)
        authModel.addTunnel(authTunnel)
        authModel.startTunnel(id: authTunnel.id)
        #expect(await waitUntilAsync(timeout: 5) { isM4AuthFailed(authModel.state(for: authTunnel.id)) })
        authModel.handleReconnectTrigger(.wake)
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(isM4AuthFailed(authModel.state(for: authTunnel.id)))
        #expect(authModel.events.filter { $0.kind == .reconnecting }.isEmpty)
        authModel.stopAllAndWait(timeout: 2.0)

        // 3) hostKeyFailed
        let hostKeyDir = dir.appendingPathComponent("hostkey")
        try FileManager.default.createDirectory(at: hostKeyDir, withIntermediateDirectories: true)
        let hostKeyScript = try writeM4ExecutableScript(
            directory: hostKeyDir,
            name: "hostkey-ssh.sh",
            content: """
            #!/bin/sh
            echo "REMOTE HOST IDENTIFICATION HAS CHANGED!" >&2
            echo "Host key verification failed." >&2
            exit 255
            """
        )
        let hostKeyModel = makeM4Model(directory: hostKeyDir, sshPath: hostKeyScript.path)
        hostKeyModel.addServer(makeAppServer())
        let hostKeyTunnel = makeAppTunnel(id: "t-hostkey", localPort: try findFreeAppPort(), autoReconnect: true)
        hostKeyModel.addTunnel(hostKeyTunnel)
        hostKeyModel.startTunnel(id: hostKeyTunnel.id)
        #expect(await waitUntilAsync(timeout: 5) {
            if case let .failed(reason) = hostKeyModel.state(for: hostKeyTunnel.id) {
                return reason.contains("主机密钥校验失败")
            }
            return false
        })
        hostKeyModel.handleReconnectTrigger(.wake)
        try? await Task.sleep(nanoseconds: 300_000_000)
        if case let .failed(reason) = hostKeyModel.state(for: hostKeyTunnel.id) {
            #expect(reason.contains("主机密钥校验失败"))
        } else {
            Issue.record("期望 hostKeyFailed 保持 failed")
        }
        #expect(hostKeyModel.events.filter { $0.kind == .reconnecting }.isEmpty)
        hostKeyModel.stopAllAndWait(timeout: 2.0)
    }

    @Test func disabledSettingIgnoresNetworkRecoveryTrigger() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let script = try makeM4FailCountSSH(directory: dir, failCount: 1, name: "disabled-setting-ssh.sh")
        let monitor = TestReconnectMonitor()
        let model = makeM4Model(
            directory: dir,
            sshPath: script.path,
            reconnectBaseDelay: 30,
            reconnectTriggerMonitor: monitor
        )
        model.updateSettings { $0.reconnectOnNetworkChange = false }
        model.addServer(makeAppServer())
        let tunnel = makeAppTunnel(id: "t-disabled", localPort: try findFreeAppPort(), autoReconnect: true)
        model.addTunnel(tunnel)
        model.startTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 5) {
            if case let .reconnecting(attempt, delay) = model.state(for: tunnel.id) {
                return attempt == 1 && abs(delay - 30) < 0.001
            }
            return false
        })
        monitor.fire(.networkRecovery)
        try? await Task.sleep(nanoseconds: 300_000_000)
        if case let .reconnecting(attempt, delay) = model.state(for: tunnel.id) {
            #expect(attempt == 1)
            #expect(abs(delay - 30) < 0.001)
        } else {
            Issue.record("设置关闭时不应触发立即重连")
        }
        #expect(!model.events.contains { $0.kind == .networkReconnect })
        model.stopAllAndWait(timeout: 2.5)
    }

    @Test func reconnectOnNetworkChangeDefaultsTrueForLegacySettings() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let store = SettingsStore(directory: dir)
        try #"{"appearance":"light"}"#.data(using: .utf8)!.write(to: store.fileURL)
        let loaded = store.load()
        #expect(loaded.appearance == .light)
        #expect(loaded.reconnectOnNetworkChange)
        var changed = loaded
        changed.reconnectOnNetworkChange = false
        try store.save(changed)
        #expect(store.load().reconnectOnNetworkChange == false)
    }
}

// MARK: - Legacy migration through AppModel

@Suite("M4 旧版 TunnelMenuBar 迁移合并")
@MainActor
struct M4LegacyMigrationIntegrationTests {
    @Test func legacyMigrationPreviewSkipsDuplicatesAndMergeOnlyAdds() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = makeM4Model(directory: dir, sshPath: "/usr/bin/ssh")

        let existingServer = makeAppServer(
            id: "existing-a",
            name: "已有A",
            group: "已有",
            host: "192.0.2.1",
            port: 22,
            user: "alice"
        )
        model.addServer(existingServer)
        let existingTunnel = makeAppTunnel(
            id: "existing-t",
            serverId: "existing-a",
            name: "已有MYSQL",
            bindAddress: "127.0.0.1",
            localPort: 3306,
            remoteHost: "127.0.0.1",
            remotePort: 3306
        )
        model.addTunnel(existingTunnel)

        let scriptText = """
        # fictional fixture for tests only
        SERVER_A="alice@192.0.2.1"
        SERVER_B="bob@198.51.100.2:2222"
        MYSQL_FORWARD="127.0.0.1:3306:127.0.0.1:3306"
        LIST_A=(
          "$MYSQL_FORWARD"
          "127.0.0.1:5432"
        )
        LIST_B=("127.0.0.1:8080:127.0.0.1:80")
        """
        let scriptURL = dir.appendingPathComponent("tunnel_alias.sh")
        try scriptText.write(to: scriptURL, atomically: true, encoding: .utf8)

        let preview = try model.previewLegacyMigration(path: scriptURL.path)
        #expect(preview.parsedServerCount == 2)
        #expect(preview.parsedTunnelCount == 3)
        #expect(preview.serverAdditions.map(\.name) == ["B"])
        #expect(preview.serverAdditions.first?.group == "迁移")
        #expect(preview.serverAdditions.first?.host == "198.51.100.2")
        #expect(preview.serverAdditions.first?.port == 2222)
        #expect(preview.skippedServers.count == 1)
        #expect(preview.skippedServers[0].contains("A"))
        #expect(preview.tunnelAdditions.count == 2)
        #expect(preview.skippedTunnels.count == 1)
        #expect(preview.warnings.isEmpty)

        let bServerID = try #require(preview.serverAdditions.first?.id)
        let tunnel5432 = try #require(preview.tunnelAdditions.first { $0.localPort == 5432 })
        #expect(tunnel5432.serverId == "existing-a")
        #expect(tunnel5432.remoteHost == "127.0.0.1")
        #expect(tunnel5432.remotePort == 5432)
        let tunnel8080 = try #require(preview.tunnelAdditions.first { $0.localPort == 8080 })
        #expect(tunnel8080.serverId == bServerID)
        #expect(tunnel8080.remoteHost == "127.0.0.1")
        #expect(tunnel8080.remotePort == 80)

        let applied = model.importLegacyMigration(preview)
        #expect(applied)
        #expect(model.config.servers.count == 2)
        #expect(model.config.servers.contains { $0.id == "existing-a" })
        #expect(model.config.tunnels.count == 3)
        #expect(model.config.tunnel(withID: existingTunnel.id)?.name == "已有MYSQL")
        #expect(model.manager(forTunnelID: tunnel5432.id) != nil)
        #expect(model.manager(forTunnelID: tunnel8080.id) != nil)
        #expect(model.state(for: tunnel5432.id) == .stopped)
        #expect(model.events.contains { $0.kind == .legacyMigrated && $0.detail == "1,2" })

        // 再次预览全部去重，不会重复添加。
        let second = try model.previewLegacyMigration(path: scriptURL.path)
        #expect(second.totalNewCount == 0)
        #expect(second.skippedServers.count == 2)
        #expect(second.skippedTunnels.count == 3)
        #expect(!model.importLegacyMigration(second))

        let reloaded = try ConfigStore(fileURL: dir.appendingPathComponent("config.json")).load()
        #expect(reloaded.servers.count == 2)
        #expect(reloaded.tunnels.count == 3)
    }
}
