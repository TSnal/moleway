import Foundation
import Darwin
import Testing
@testable import MolewayCore

enum TestSupportError: Error {
    case socketSetupFailed(Int32)
}

/// 测试临时目录固定放在项目目录内，避免触碰项目外文件系统。
let packageRootURL: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

func makeTempDirectory() throws -> URL {
    let base = packageRootURL.appendingPathComponent(".test-tmp", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let dir = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func cleanupTempDirectory(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
}

/// 在指定地址上绑定并监听端口 0，返回已监听 fd 与实际端口。
func occupyListeningPort(address: String = "127.0.0.1") throws -> (fd: Int32, port: Int) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TestSupportError.socketSetupFailed(errno) }

    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr(address))

    let bindResult: Int32 = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0 else {
        let code = errno
        close(fd)
        throw TestSupportError.socketSetupFailed(code)
    }
    guard listen(fd, 8) == 0 else {
        let code = errno
        close(fd)
        throw TestSupportError.socketSetupFailed(code)
    }

    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult: Int32 = withUnsafeMutablePointer(to: &bound) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            getsockname(fd, sockPtr, &length)
        }
    }
    guard nameResult == 0 else {
        let code = errno
        close(fd)
        throw TestSupportError.socketSetupFailed(code)
    }
    let port = Int(UInt16(bigEndian: bound.sin_port))
    return (fd, port)
}

func closeSocket(_ fd: Int32) {
    if fd >= 0 {
        close(fd)
    }
}

/// 找一个当前空闲的本地端口。
/// 进程内唯一的端口分配器：从系统临时端口范围(49152+)之外的区段顺序分配，
/// 避免并行测试里 occupyListeningPort(系统分配临时端口)与此处撞车。
private let portAllocatorLock = NSLock()
nonisolated(unsafe) private var nextTestPort = 20000 + Int.random(in: 0..<10000)

func findFreePort() throws -> Int {
    for _ in 0..<2000 {
        portAllocatorLock.lock()
        let candidate = nextTestPort
        nextTestPort += 1
        if nextTestPort >= 40000 { nextTestPort = 20000 }
        portAllocatorLock.unlock()
        if canBindLoopback(port: candidate) { return candidate }
    }
    throw TestSupportError.socketSetupFailed(EADDRINUSE)
}

private func canBindLoopback(port: Int) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let r: Int32 = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return r == 0
}

func waitUntil(
    timeout: TimeInterval = 5,
    interval: TimeInterval = 0.02,
    _ condition: () -> Bool
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(useconds_t(interval * 1_000_000))
    }
    return condition()
}

func isRunningState(_ state: TunnelState) -> Bool {
    if case .running = state { return true }
    return false
}

func isStoppedState(_ state: TunnelState) -> Bool {
    if case .stopped = state { return true }
    return false
}

func isPortBusyState(_ state: TunnelState) -> Bool {
    if case .portBusy = state { return true }
    return false
}

func isAuthFailedState(_ state: TunnelState) -> Bool {
    if case .authFailed = state { return true }
    return false
}

func isFailedState(_ state: TunnelState) -> Bool {
    if case .failed = state { return true }
    return false
}

func reconnectAttempt(of state: TunnelState) -> Int? {
    if case let .reconnecting(attempt, _) = state {
        return attempt
    }
    return nil
}

func makeServer(
    id: String = "server-1",
    host: String = "192.0.2.10",
    port: Int = 22,
    user: String = "tester",
    auth: AuthConfig = AuthConfig(type: .agent),
    jumpHostId: String? = nil,
    options: ServerOptions = ServerOptions()
) -> Server {
    Server(
        id: id,
        name: "测试服务器",
        group: "测试",
        host: host,
        port: port,
        user: user,
        auth: auth,
        jumpHostId: jumpHostId,
        options: options
    )
}

func makeTunnel(
    id: String = "tunnel-1",
    serverId: String = "server-1",
    name: String = "测试隧道",
    bindAddress: String = "127.0.0.1",
    localPort: Int,
    remoteHost: String = "127.0.0.1",
    remotePort: Int = 3306,
    autoReconnect: Bool = true
) -> Tunnel {
    Tunnel(
        id: id,
        serverId: serverId,
        name: name,
        bindAddress: bindAddress,
        localPort: localPort,
        remoteHost: remoteHost,
        remotePort: remotePort,
        autoStart: false,
        autoReconnect: autoReconnect
    )
}

enum FakeSSHMode {
    case success
    case successWithMarker(String)
    case immediateExit
    case addressInUse
    case authFailed
}

/// 生成可执行的假 ssh 脚本，不依赖真实 ssh 或网络。
func makeFakeSSHScript(directory: URL, mode: FakeSSHMode, name: String = "fake-ssh.sh") throws -> URL {
    let scriptURL = directory.appendingPathComponent(name)
    let escape: (String) -> String = { value in
        value.replacingOccurrences(of: "'", with: "'\\''")
    }

    let content: String
    switch mode {
    case .success:
        content = """
        #!/bin/sh
        # 假 ssh：解析 -L，使用 nc -lk 在本地端口 LISTEN，保持运行直到被终止。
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
    }

    try content.write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    return scriptURL
}
