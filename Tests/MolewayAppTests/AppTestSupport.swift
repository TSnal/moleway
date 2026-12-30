import Foundation
import Darwin
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

enum AppTestSupportError: Error {
    case socketSetupFailed(Int32)
}

let appPackageRootURL: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

func makeAppTempDirectory() throws -> URL {
    let base = appPackageRootURL.appendingPathComponent(".test-tmp", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let dir = base.appendingPathComponent("app-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func cleanupAppTempDirectory(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
}

func makeAppServer(
    id: String = "server-1",
    name: String = "测试服务器",
    group: String = "测试",
    host: String = "192.0.2.10",
    port: Int = 22,
    user: String = "tester",
    auth: AuthConfig = AuthConfig(type: .agent),
    jumpHostId: String? = nil,
    options: ServerOptions = ServerOptions()
) -> Server {
    Server(
        id: id,
        name: name,
        group: group,
        host: host,
        port: port,
        user: user,
        auth: auth,
        jumpHostId: jumpHostId,
        options: options
    )
}

func makeAppTunnel(
    id: String = "tunnel-1",
    serverId: String = "server-1",
    name: String = "测试隧道",
    bindAddress: String = "127.0.0.1",
    localPort: Int,
    remoteHost: String = "127.0.0.1",
    remotePort: Int = 3306,
    autoStart: Bool = false,
    autoReconnect: Bool = true,
    openAction: OpenAction = OpenAction(),
    note: String = ""
) -> Tunnel {
    Tunnel(
        id: id,
        serverId: serverId,
        name: name,
        bindAddress: bindAddress,
        localPort: localPort,
        remoteHost: remoteHost,
        remotePort: remotePort,
        autoStart: autoStart,
        autoReconnect: autoReconnect,
        openAction: openAction,
        note: note
    )
}

private let appPortLock = NSLock()
nonisolated(unsafe) private var nextAppTestPort = 41000 + Int.random(in: 0..<6000)

func findFreeAppPort() throws -> Int {
    for _ in 0..<3000 {
        appPortLock.lock()
        let candidate = nextAppTestPort
        nextAppTestPort += 1
        if nextAppTestPort >= 47000 { nextAppTestPort = 41000 }
        appPortLock.unlock()
        if canBindAppLoopback(port: candidate) { return candidate }
    }
    throw AppTestSupportError.socketSetupFailed(EADDRINUSE)
}

private func canBindAppLoopback(port: Int) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let result: Int32 = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return result == 0
}

func occupyAppListeningPort(address: String = "127.0.0.1") throws -> (fd: Int32, port: Int) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw AppTestSupportError.socketSetupFailed(errno) }
    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr(address))
    let bindResult: Int32 = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0, listen(fd, 8) == 0 else {
        let code = errno
        close(fd)
        throw AppTestSupportError.socketSetupFailed(code)
    }
    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult: Int32 = withUnsafeMutablePointer(to: &bound) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &length)
        }
    }
    guard nameResult == 0 else {
        let code = errno
        close(fd)
        throw AppTestSupportError.socketSetupFailed(code)
    }
    return (fd, Int(UInt16(bigEndian: bound.sin_port)))
}

func closeAppSocket(_ fd: Int32) {
    if fd >= 0 { close(fd) }
}

@MainActor
func waitUntilAsync(
    timeout: TimeInterval = 5,
    interval: TimeInterval = 0.02,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
    }
    return condition()
}

enum AppFakeSSHMode {
    case success
    case successWithMarker(String)
    case immediateExit
    case addressInUse
    case authFailed
    case testSuccess
    case testConnectionRefused
    case markerOnly(String)
}

/// 生成假 ssh 脚本（不连接真实服务器）。
func makeAppFakeSSHScript(directory: URL, mode: AppFakeSSHMode, name: String = "fake-ssh.sh") throws -> URL {
    let scriptURL = directory.appendingPathComponent(name)
    let escape: (String) -> String = { value in
        value.replacingOccurrences(of: "'", with: "'\\''")
    }
    let content: String
    switch mode {
    case .success:
        content = """
        #!/bin/sh
        spec=""
        while [ $# -gt 0 ]; do
          case "$1" in
            -L) spec="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -z "$spec" ]; then
          echo "fake ssh: missing -L" >&2
          exit 2
        fi
        bind_part="${spec%%:*}"
        rest="${spec#*:}"
        local_port="${rest%%:*}"
        bind_part="${bind_part#[}"
        bind_part="${bind_part%]}"
        echo "Local forwarding listening on $bind_part port $local_port." >&2
        exec /usr/bin/nc -lk "$bind_part" "$local_port"
        """
    case let .successWithMarker(markerPath):
        content = """
        #!/bin/sh
        echo started > '\(escape(markerPath))'
        spec=""
        while [ $# -gt 0 ]; do
          case "$1" in
            -L) spec="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        bind_part="${spec%%:*}"
        rest="${spec#*:}"
        local_port="${rest%%:*}"
        bind_part="${bind_part#[}"
        bind_part="${bind_part%]}"
        echo "Local forwarding listening on $bind_part port $local_port." >&2
        exec /usr/bin/nc -lk "$bind_part" "$local_port"
        """
    case .immediateExit:
        content = """
        #!/bin/sh
        echo "fake ssh exits immediately" >&2
        exit 1
        """
    case .addressInUse:
        content = """
        #!/bin/sh
        echo "bind: Address already in use" >&2
        echo "channel_setup_fwd_listener_tcpip: cannot listen to port" >&2
        exit 255
        """
    case .authFailed:
        content = """
        #!/bin/sh
        echo "Permission denied (publickey)." >&2
        exit 255
        """
    case .testSuccess:
        content = """
        #!/bin/sh
        echo "connection ok" >&2
        exit 0
        """
    case .testConnectionRefused:
        content = """
        #!/bin/sh
        echo "ssh: connect to host 192.0.2.10 port 22: Connection refused" >&2
        exit 255
        """
    case let .markerOnly(markerPath):
        content = """
        #!/bin/sh
        echo started > '\(escape(markerPath))'
        echo "fake ssh marker only" >&2
        exit 1
        """
    }
    try content.write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    return scriptURL
}

/// 测试用端口检测替身。
final class StubPortChecker: PortChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [String: PortCheckResult]
    private let defaultResult: PortCheckResult
    private var _checked: [String] = []

    init(results: [String: PortCheckResult] = [:], defaultResult: PortCheckResult = .available) {
        self.results = results
        self.defaultResult = defaultResult
    }

    var checkedKeys: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _checked
    }

    func check(address: String, port: Int) -> PortCheckResult {
        let key = "\(address):\(port)"
        lock.lock()
        _checked.append(key)
        let result = results[key] ?? defaultResult
        lock.unlock()
        return result
    }

    func lookupOccupant(port: Int) -> PortOccupant? {
        nil
    }

    func isListening(address: String, port: Int, timeout: TimeInterval) -> Bool {
        false
    }
}
