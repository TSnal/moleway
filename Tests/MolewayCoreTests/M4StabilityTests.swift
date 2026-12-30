import Foundation
import Darwin
import Testing
@testable import MolewayCore

// MARK: - Test helpers

private final class TriggerRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ReconnectTriggerReason] = []

    func append(_ reason: ReconnectTriggerReason) {
        lock.lock()
        storage.append(reason)
        lock.unlock()
    }

    var reasons: [ReconnectTriggerReason] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private struct BlockingFakeChild {
    let process: Process
    let script: URL
    let pid: Int32
    let pipe: Pipe
}

/// 启动一个阻塞的假 ssh 脚本（命令行包含 -L 参数，shell 自身阻塞在 read，不产生子进程）。
private func launchBlockingFakeScript(
    directory: URL,
    arguments: [String],
    name: String = "fake-orphan.sh"
) throws -> BlockingFakeChild {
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
    _ = waitUntil(timeout: 3) {
        (OrphanProcessReaper.commandLine(for: pid) ?? "").contains("-L")
    }
    return BlockingFakeChild(process: process, script: scriptURL, pid: pid, pipe: pipe)
}

private func cleanupChild(_ process: Process, pipe: Pipe? = nil) {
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

private func writeTestScript(directory: URL, name: String, content: String) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try content.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

/// 前 failCount 次连接失败（Connection refused），之后成功监听本地端口。
private func makeFailCountSSH(
    directory: URL,
    failCount: Int,
    name: String = "fail-count-ssh.sh"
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
    return try writeTestScript(directory: directory, name: name, content: content)
}

// MARK: - OrphanProcessReaper

@Suite("M4 孤儿进程安全回收")
struct OrphanProcessReaperTests {
    @Test func reaperTerminatesMatchingOrphanAndRemovesRecord() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let runDir = dir.appendingPathComponent("run", isDirectory: true)
        let reportedPort = 18080
        let child = try launchBlockingFakeScript(
            directory: dir,
            arguments: ["-N", "-T", "-L", "127.0.0.1:\(reportedPort):127.0.0.1:3306"]
        )
        defer { cleanupChild(child.process, pipe: child.pipe) }

        let record = OrphanProcessRecord(
            pid: child.pid,
            executablePath: child.script.path,
            bindAddress: "127.0.0.1",
            localPort: reportedPort
        )
        try OrphanProcessReaper.writeRecord(record, runDirectory: runDir, tunnelID: "orphan-1")
        let recordURL = OrphanProcessReaper.recordURL(runDirectory: runDir, tunnelID: "orphan-1")
        #expect(FileManager.default.fileExists(atPath: recordURL.path))
        let raw = try String(contentsOf: recordURL, encoding: .utf8)
        #expect(raw.contains("\"pid\""))
        #expect(raw.contains("\"bindAddress\""))
        #expect(raw.contains("\"localPort\""))
        #expect(raw.contains("\"commandSubstring\""))

        let results = OrphanProcessReaper(runDirectory: runDir).scanAndReap()
        #expect(results.count == 1)
        #expect(results.first?.outcome == .terminated)
        #expect(!FileManager.default.fileExists(atPath: recordURL.path))
        #expect(!OrphanProcessReaper.isProcessAlive(child.pid))
    }

    @Test func reaperOnlyRemovesRecordForMismatchedLiveProcess() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let runDir = dir.appendingPathComponent("run", isDirectory: true)

        let sleepProcess = Process()
        sleepProcess.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleepProcess.arguments = ["30"]
        sleepProcess.standardInput = FileHandle.nullDevice
        sleepProcess.standardOutput = FileHandle.nullDevice
        sleepProcess.standardError = FileHandle.nullDevice
        try sleepProcess.run()
        let pid = sleepProcess.processIdentifier
        defer { cleanupChild(sleepProcess) }
        #expect(waitUntil(timeout: 2) { OrphanProcessReaper.isProcessAlive(pid) })

        let record = OrphanProcessRecord(
            pid: pid,
            executablePath: "/usr/bin/ssh",
            bindAddress: "127.0.0.1",
            localPort: 18999
        )
        try OrphanProcessReaper.writeRecord(record, runDirectory: runDir, tunnelID: "stale-1")
        let recordURL = OrphanProcessReaper.recordURL(runDirectory: runDir, tunnelID: "stale-1")
        #expect(FileManager.default.fileExists(atPath: recordURL.path))

        let results = OrphanProcessReaper(runDirectory: runDir).scanAndReap()
        #expect(results.count == 1)
        #expect(results.first?.outcome == .staleRecordRemoved)
        #expect(results.first?.reason == "command-mismatch")
        #expect(!FileManager.default.fileExists(atPath: recordURL.path))
        // 绝不误杀不匹配的存活进程。
        #expect(OrphanProcessReaper.isProcessAlive(pid))
        #expect(sleepProcess.isRunning)
    }

    @Test func reaperRemovesRecordWhenPidDoesNotExist() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let runDir = dir.appendingPathComponent("run", isDirectory: true)
        let record = OrphanProcessRecord(
            pid: 1_999_999,
            executablePath: "/usr/bin/ssh",
            bindAddress: "127.0.0.1",
            localPort: 19001
        )
        try OrphanProcessReaper.writeRecord(record, runDirectory: runDir, tunnelID: "missing-1")
        let recordURL = OrphanProcessReaper.recordURL(runDirectory: runDir, tunnelID: "missing-1")
        let results = OrphanProcessReaper(runDirectory: runDir).scanAndReap()
        #expect(results.count == 1)
        #expect(results.first?.outcome == .staleRecordRemoved)
        #expect(results.first?.reason == "process-not-running")
        #expect(!FileManager.default.fileExists(atPath: recordURL.path))
    }

    @Test func matchesRequiresExecutableAndForwardingFeatureIncludingIPv6() {
        let v4 = OrphanProcessRecord(
            pid: 123,
            executablePath: "/usr/bin/ssh",
            bindAddress: "127.0.0.1",
            localPort: 8080
        )
        #expect(OrphanProcessReaper.matches(
            record: v4,
            command: "/usr/bin/ssh -N -T -L 127.0.0.1:8080:127.0.0.1:80 tester@192.0.2.1"
        ))
        #expect(!OrphanProcessReaper.matches(
            record: v4,
            command: "/usr/bin/ssh -N -T -L 127.0.0.1:8081:127.0.0.1:80 tester@192.0.2.1"
        ))
        #expect(!OrphanProcessReaper.matches(record: v4, command: "/bin/sleep 30"))

        let scriptRecord = OrphanProcessRecord(
            pid: 123,
            executablePath: "/tmp/fake-ssh.sh",
            bindAddress: "127.0.0.1",
            localPort: 8080
        )
        #expect(OrphanProcessReaper.matches(
            record: scriptRecord,
            command: "/bin/sh /tmp/fake-ssh.sh -N -T -L 127.0.0.1:8080:127.0.0.1:80 tester@192.0.2.1"
        ))

        let v6 = OrphanProcessRecord(
            pid: 123,
            executablePath: "/usr/bin/ssh",
            bindAddress: "::1",
            localPort: 8080
        )
        #expect(OrphanProcessReaper.matches(
            record: v6,
            command: "/usr/bin/ssh -N -L [::1]:8080:127.0.0.1:80 tester@192.0.2.1"
        ))
        #expect(!OrphanProcessReaper.matches(
            record: v6,
            command: "/usr/bin/ssh -N -L ::1:8080:127.0.0.1:80 tester@192.0.2.1"
        ))
    }
}

// MARK: - TunnelManager record + reconnectNow

@Suite("M4 TunnelManager 记录与立即重连")
struct M4TunnelManagerTests {
    @Test func tunnelManagerWritesAndRemovesProcessRecord() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let runDir = dir.appendingPathComponent("run", isDirectory: true)
        let port = try findFreePort()
        let script = try makeFakeSSHScript(directory: dir, mode: .success)
        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: false),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 3,
            pollInterval: 0.05,
            runDirectory: runDir
        )
        defer {
            manager.stop()
            _ = waitUntil(timeout: 3) { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) { isRunningState(manager.state) }, "state=\(manager.state)")
        let recordURL = OrphanProcessReaper.recordURL(runDirectory: runDir, tunnelID: manager.tunnel.id)
        #expect(FileManager.default.fileExists(atPath: recordURL.path))
        let data = try Data(contentsOf: recordURL)
        let record = try JSONDecoder().decode(OrphanProcessRecord.self, from: data)
        #expect(record.pid > 1)
        #expect(record.executablePath == script.path)
        #expect(record.bindAddress == "127.0.0.1")
        #expect(record.localPort == port)
        #expect(record.commandSubstring == "-L 127.0.0.1:\(port):")
        #expect(record.tunnelID == manager.tunnel.id)

        manager.stop()
        #expect(waitUntil(timeout: 3) { isStoppedState(manager.state) })
        #expect(waitUntil(timeout: 2) { !FileManager.default.fileExists(atPath: recordURL.path) })
    }

    @Test func reconnectNowBypassesLongBackoffAndReconnects() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let port = try findFreePort()
        let script = try makeFailCountSSH(directory: dir, failCount: 1)
        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: true),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 3,
            pollInterval: 0.05,
            reconnectBaseDelay: 30,
            reconnectMaxDelay: 30
        )
        defer {
            manager.stop()
            _ = waitUntil(timeout: 3) { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) {
            if case let .reconnecting(attempt, delay) = manager.state {
                return attempt == 1 && abs(delay - 30) < 0.001
            }
            return false
        }, "state=\(manager.state)")

        let started = Date()
        #expect(manager.reconnectNow())
        #expect(waitUntil(timeout: 5) { isRunningState(manager.state) }, "state=\(manager.state)")
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func reconnectNowRetriesRecoverableFailedState() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let port = try findFreePort()
        let script = try makeFailCountSSH(directory: dir, failCount: 2, name: "fail-twice-ssh.sh")
        let manager = TunnelManager(
            tunnel: makeTunnel(localPort: port, autoReconnect: true),
            server: makeServer(),
            sshPath: script.path,
            startupTimeout: 3,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1,
            maxReconnectAttempts: 1
        )
        defer {
            manager.stop()
            _ = waitUntil(timeout: 3) { isStoppedState(manager.state) }
        }

        manager.start()
        #expect(waitUntil(timeout: 5) {
            if case let .failed(reason) = manager.state {
                return reason.contains("重连 1 次失败")
            }
            return false
        }, "state=\(manager.state)")

        #expect(manager.reconnectNow())
        #expect(waitUntil(timeout: 5) { isRunningState(manager.state) }, "state=\(manager.state)")
    }

    @Test func reconnectNowIgnoresPortBusyAuthFailedHostKeyAndExecutableMissing() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        // authFailed
        let authPort = try findFreePort()
        let authScript = try makeFakeSSHScript(directory: dir, mode: .authFailed, name: "auth-ssh.sh")
        let authManager = TunnelManager(
            tunnel: makeTunnel(localPort: authPort, autoReconnect: true),
            server: makeServer(),
            sshPath: authScript.path,
            startupTimeout: 2,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1
        )
        defer {
            authManager.stop()
            _ = waitUntil(timeout: 2) { isStoppedState(authManager.state) }
        }
        authManager.start()
        #expect(waitUntil(timeout: 5) { isAuthFailedState(authManager.state) }, "state=\(authManager.state)")
        #expect(!authManager.reconnectNow())
        usleep(150_000)
        #expect(isAuthFailedState(authManager.state))

        // portBusy
        let listener = try occupyListeningPort()
        defer { closeSocket(listener.fd) }
        let busyScript = try makeFakeSSHScript(directory: dir, mode: .success, name: "busy-ssh.sh")
        let busyManager = TunnelManager(
            tunnel: makeTunnel(localPort: listener.port, autoReconnect: true),
            server: makeServer(),
            sshPath: busyScript.path,
            startupTimeout: 2,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1
        )
        defer {
            busyManager.stop()
            _ = waitUntil(timeout: 2) { isStoppedState(busyManager.state) }
        }
        busyManager.start()
        #expect(waitUntil(timeout: 5) { isPortBusyState(busyManager.state) }, "state=\(busyManager.state)")
        #expect(!busyManager.reconnectNow())
        usleep(150_000)
        #expect(isPortBusyState(busyManager.state))

        // hostKeyFailed
        let hostKeyScript = try writeTestScript(
            directory: dir,
            name: "hostkey-ssh.sh",
            content: """
            #!/bin/sh
            echo "REMOTE HOST IDENTIFICATION HAS CHANGED!" >&2
            exit 255
            """
        )
        let hostKeyManager = TunnelManager(
            tunnel: makeTunnel(localPort: try findFreePort(), autoReconnect: true),
            server: makeServer(),
            sshPath: hostKeyScript.path,
            startupTimeout: 2,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1
        )
        defer {
            hostKeyManager.stop()
            _ = waitUntil(timeout: 2) { isStoppedState(hostKeyManager.state) }
        }
        hostKeyManager.start()
        #expect(waitUntil(timeout: 5) {
            if case let .failed(reason) = hostKeyManager.state {
                return reason.contains("主机密钥校验失败")
            }
            return false
        }, "state=\(hostKeyManager.state)")
        #expect(!hostKeyManager.reconnectNow())
        usleep(150_000)
        if case let .failed(reason) = hostKeyManager.state {
            #expect(reason.contains("主机密钥校验失败"))
        } else {
            Issue.record("期望保持 hostKeyFailed")
        }

        // executableNotFound
        let missingManager = TunnelManager(
            tunnel: makeTunnel(localPort: try findFreePort(), autoReconnect: true),
            server: makeServer(),
            sshPath: dir.appendingPathComponent("no-such-ssh").path,
            startupTimeout: 2,
            pollInterval: 0.05,
            reconnectBaseDelay: 0.05,
            reconnectMaxDelay: 0.1
        )
        defer {
            missingManager.stop()
            _ = waitUntil(timeout: 2) { isStoppedState(missingManager.state) }
        }
        missingManager.start()
        #expect(waitUntil(timeout: 5) {
            if case let .failed(reason) = missingManager.state {
                return reason.contains("找不到可执行的 ssh")
            }
            return false
        }, "state=\(missingManager.state)")
        #expect(!missingManager.reconnectNow())
        usleep(150_000)
        if case let .failed(reason) = missingManager.state {
            #expect(reason.contains("找不到可执行的 ssh"))
        } else {
            Issue.record("期望保持 executableNotFound failed")
        }
    }
}

// MARK: - ReconnectTriggerMonitor

@Suite("M4 ReconnectTriggerMonitor")
struct ReconnectTriggerMonitorTests {
    @Test func triggersOnlyOnSatisfiedEdge() {
        let monitor = ReconnectTriggerMonitor()
        let recorder = TriggerRecorder()
        monitor.startWithoutPathMonitorForTesting { reason in
            recorder.append(reason)
        }
        defer { monitor.stop() }

        monitor.processPathUpdate(satisfied: true)
        monitor.processPathUpdate(satisfied: true)
        #expect(recorder.reasons.isEmpty)

        monitor.processPathUpdate(satisfied: false)
        monitor.processPathUpdate(satisfied: true)
        #expect(recorder.reasons == [.networkRecovery])

        monitor.processPathUpdate(satisfied: false)
        monitor.processPathUpdate(satisfied: true)
        #expect(recorder.reasons == [.networkRecovery, .networkRecovery])
    }
}

// MARK: - LegacyTunnelMigrator

@Suite("M4 旧版 TunnelMenuBar 迁移解析")
struct LegacyTunnelMigratorTests {
    private func sampleScript() -> String {
        """
        # fictional fixture for tests only
        SERVER_A="alice@192.0.2.1"
        SERVER_B='bob@198.51.100.2:2222'
        MYSQL_FORWARD="127.0.0.1:3306:127.0.0.1:3306"
        LIST_A=(
          "$MYSQL_FORWARD"
          "127.0.0.1:5432"
          "127.0.0.1:6379:10.0.0.9:6379"
        )
        LIST_B=("127.0.0.1:8080:127.0.0.1:80")
        SERVER_C="carol@203.0.113.5"
        C_FORWARD="127.0.0.1:9000:127.0.0.1:9000"
        """
    }

    @Test func parsesServersListsAndForwardVariableTwoAndFourSegments() {
        let parsed = LegacyTunnelMigrator.parse(scriptText: sampleScript())
        #expect(parsed.warnings.isEmpty)
        #expect(parsed.servers.map(\.name) == ["A", "B", "C"])
        #expect(parsed.servers.allSatisfy { $0.group == LegacyTunnelMigrator.defaultGroup })

        let serverA = parsed.servers.first { $0.name == "A" }
        #expect(serverA?.user == "alice")
        #expect(serverA?.host == "192.0.2.1")
        #expect(serverA?.port == 22)
        let serverB = parsed.servers.first { $0.name == "B" }
        #expect(serverB?.user == "bob")
        #expect(serverB?.host == "198.51.100.2")
        #expect(serverB?.port == 2222)
        let serverC = parsed.servers.first { $0.name == "C" }
        #expect(serverC?.user == "carol")
        #expect(serverC?.host == "203.0.113.5")
        #expect(serverC?.port == 22)

        #expect(parsed.tunnels.count == 5)
        let tunnelsA = parsed.tunnels.filter { $0.serverId == serverA?.id }
        #expect(tunnelsA.count == 3)
        let mysql = tunnelsA.first { $0.localPort == 3306 }
        #expect(mysql?.name == "MYSQL")
        #expect(mysql?.remoteHost == "127.0.0.1")
        #expect(mysql?.remotePort == 3306)
        let twoSegment = tunnelsA.first { $0.localPort == 5432 }
        #expect(twoSegment?.remoteHost == "127.0.0.1")
        #expect(twoSegment?.remotePort == 5432)
        let fourSegment = tunnelsA.first { $0.localPort == 6379 }
        #expect(fourSegment?.remoteHost == "10.0.0.9")
        #expect(fourSegment?.remotePort == 6379)

        let tunnelsB = parsed.tunnels.filter { $0.serverId == serverB?.id }
        #expect(tunnelsB.count == 1)
        #expect(tunnelsB.first?.localPort == 8080)
        #expect(tunnelsB.first?.remotePort == 80)

        let tunnelsC = parsed.tunnels.filter { $0.serverId == serverC?.id }
        #expect(tunnelsC.count == 1)
        #expect(tunnelsC.first?.localPort == 9000)
        #expect(tunnelsC.first?.remotePort == 9000)
    }

    @Test func previewSkipsExistingServersAndConflictingTunnels() {
        let parsed = LegacyTunnelMigrator.parse(scriptText: sampleScript())
        let serverA = parsed.servers.first { $0.name == "A" }
        let existingConfig = Config(
            servers: [
                Server(
                    id: "existing-a",
                    name: "已有A",
                    group: "已有",
                    host: "192.0.2.1",
                    port: 22,
                    user: "alice"
                )
            ],
            tunnels: [
                Tunnel(
                    id: "existing-t",
                    serverId: "existing-a",
                    name: "已有MYSQL",
                    bindAddress: "127.0.0.1",
                    localPort: 3306,
                    remoteHost: "127.0.0.1",
                    remotePort: 3306
                )
            ]
        )
        let preview = LegacyTunnelMigrator.preview(parsed: parsed, existing: existingConfig)
        #expect(preview.parsedServerCount == 3)
        #expect(preview.parsedTunnelCount == 5)
        #expect(preview.serverAdditions.map(\.name) == ["B", "C"])
        #expect(preview.skippedServers.count == 1)
        #expect(preview.skippedServers[0].contains("A"))
        #expect(preview.tunnelAdditions.count == 4)
        #expect(preview.skippedTunnels.count == 1)
        #expect(preview.tunnelAdditions.allSatisfy { $0.serverId != serverA?.id || $0.localPort != 3306 })
        #expect(preview.tunnelAdditions.contains { $0.serverId == "existing-a" && $0.localPort == 5432 })
    }

    @Test func detectsDefaultScriptFromCandidatePaths() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let scriptURL = dir.appendingPathComponent("tunnel_alias.sh")
        try "SERVER_A=\"alice@192.0.2.1\"\n".write(to: scriptURL, atomically: true, encoding: .utf8)
        let missing = dir.appendingPathComponent("missing/tunnel_alias.sh").path
        #expect(LegacyTunnelMigrator.detectDefaultScriptPath(candidates: [missing, scriptURL.path]) == scriptURL.path)
        #expect(LegacyTunnelMigrator.detectDefaultScriptPath(candidates: [missing]) == nil)
        #expect(!LegacyTunnelMigrator.defaultCandidatePaths().isEmpty)
    }
}
