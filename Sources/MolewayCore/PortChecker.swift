import Foundation
import Darwin

/// 端口占用者信息（由 lsof 解析得到，仅用于展示）。
public struct PortOccupant: Equatable, Sendable {
    public let pid: Int32?
    public let name: String?

    public init(pid: Int32?, name: String?) {
        self.pid = pid
        self.name = name
    }
}

/// 端口可用性检测结果。
public enum PortCheckResult: Equatable, Sendable {
    case available
    case inUse(pid: Int32?, name: String?)
    case privileged
    case addressUnavailable
    case invalidAddress(String)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// 「绑定地址 + 端口」二元组，用于冲突比较。
public struct PortBinding: Equatable, Sendable {
    public let bindAddress: String
    public let port: Int

    public init(bindAddress: String, port: Int) {
        self.bindAddress = bindAddress
        self.port = port
    }

    public init(tunnel: Tunnel) {
        self.bindAddress = tunnel.bindAddress
        self.port = tunnel.localPort
    }
}

/// IP 地址族。
public enum AddressFamily: String, Equatable, Sendable {
    case ipv4
    case ipv6
}

/// 本机网卡地址。
public struct InterfaceAddress: Equatable, Sendable {
    public let interfaceName: String
    public let address: String
    public let family: AddressFamily
    /// 网卡子网掩码（如 `255.255.255.0`）；注入测试样例时可为 nil，按 IPv4 /24 推断。
    public let netmask: String?

    public init(interfaceName: String, address: String, family: AddressFamily, netmask: String? = nil) {
        self.interfaceName = interfaceName
        self.address = address
        self.family = family
        self.netmask = netmask
    }

    public var isLoopback: Bool {
        address == "127.0.0.1" || address == "::1" || interfaceName == "lo0"
    }
}

/// 端口检测抽象，便于在表单与隧道生命周期测试中注入替身。
public protocol PortChecking: Sendable {
    func check(address: String, port: Int) -> PortCheckResult
    func lookupOccupant(port: Int) -> PortOccupant?
    func isListening(address: String, port: Int, timeout: TimeInterval) -> Bool
}

extension PortChecker: PortChecking {}

/// 端口检测器：用 socket + bind（SO_REUSEADDR）判断可用性，
/// 用 lsof 识别占用进程，用 getifaddrs 枚举本机网卡地址。
public struct PortChecker: Sendable {
    public let lsofPath: String

    public init(lsofPath: String = "/usr/sbin/lsof") {
        self.lsofPath = lsofPath
    }

    // MARK: - 可用性检测

    /// 检测指定绑定地址与端口是否可用。
    public func check(address: String, port: Int) -> PortCheckResult {
        guard port > 0 && port <= 65535 else {
            return .invalidAddress("端口超出范围(1-65535): \(port)")
        }
        guard let parsed = Self.parseAddress(address) else {
            return .invalidAddress("无法解析绑定地址: \(address)")
        }

        let family: Int32
        let storage: sockaddr_storage
        let sockaddrLength: socklen_t

        switch parsed {
        case let .ipv4(addr):
            family = AF_INET
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = in_port_t(UInt16(port)).bigEndian
            sin.sin_addr = addr
            storage = withUnsafeBytes(of: sin) { raw -> sockaddr_storage in
                var s = sockaddr_storage()
                withUnsafeMutableBytes(of: &s) { dest in
                    dest.copyBytes(from: raw)
                }
                return s
            }
            sockaddrLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        case let .ipv6(addr):
            family = AF_INET6
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = in_port_t(UInt16(port)).bigEndian
            sin6.sin6_addr = addr
            storage = withUnsafeBytes(of: sin6) { raw -> sockaddr_storage in
                var s = sockaddr_storage()
                withUnsafeMutableBytes(of: &s) { dest in
                    dest.copyBytes(from: raw)
                }
                return s
            }
            sockaddrLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
        }

        // 绑定可能因瞬时状态(如其它进程 fork 期间短暂继承了 socket)报 EADDRINUSE。
        // 若同时查不到任何监听者，则短暂重试几次，再判定为占用；真实占用者会持续存在。
        let maxAttempts = 4
        var lastCode: Int32 = 0
        for attempt in 0..<maxAttempts {
            let fd = socket(family, SOCK_STREAM, 0)
            guard fd >= 0 else {
                let code = errno
                return .invalidAddress("创建 socket 失败: \(String(cString: strerror(code)))")
            }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            let bindResult: Int32 = withUnsafeBytes(of: storage) { raw in
                let addrPtr = raw.baseAddress!.assumingMemoryBound(to: sockaddr.self)
                return bind(fd, addrPtr, sockaddrLength)
            }
            let bindErrno = errno
            close(fd)

            if bindResult == 0 {
                // macOS 上 SO_REUSEADDR 允许特定地址与通配监听（或反之）同时 bind，
                // 因此再用 lsof 监听地址按冲突规则复核一次，避免把 nc -l 18080（*:18080）误判为可用。
                if let conflicting = conflictingListener(address: address, port: port) {
                    return .inUse(pid: conflicting.pid, name: conflicting.name)
                }
                return .available
            }

            lastCode = bindErrno
            switch bindErrno {
            case EADDRINUSE:
                if let occupant = lookupOccupant(port: port) {
                    return .inUse(pid: occupant.pid, name: occupant.name)
                }
                if attempt < maxAttempts - 1 {
                    usleep(40_000)
                    continue
                }
                return .inUse(pid: nil, name: nil)
            case EACCES:
                return .privileged
            case EADDRNOTAVAIL:
                return .addressUnavailable
            case EINVAL:
                return .invalidAddress("无效地址或端口: \(address):\(port)")
            default:
                return .invalidAddress("\(address):\(port) \(String(cString: strerror(bindErrno)))")
            }
        }
        return .invalidAddress("\(address):\(port) \(String(cString: strerror(lastCode)))")
    }

    // MARK: - 占用者识别(lsof)

    /// 查询指定端口上的 LISTEN 进程。
    public func lookupOccupant(port: Int) -> PortOccupant? {
        guard let output = runLsof(port: port) else {
            return nil
        }
        return Self.parseLsofOutput(output)
    }

    /// 查找与目标绑定地址冲突的 LISTEN 进程（按 PortChecker 冲突规则判断）。
    public func conflictingListener(address: String, port: Int) -> PortOccupant? {
        guard let output = runLsof(port: port) else {
            return nil
        }
        let requested = PortBinding(bindAddress: address, port: port)
        for listener in Self.parseLsofListeners(output) {
            guard let rawAddress = listener.address,
                  let binding = Self.parseLsofAddress(rawAddress, defaultPort: port) else {
                // 地址字段缺失时保守视为占用，避免漏报。
                return PortOccupant(pid: listener.pid, name: listener.name)
            }
            if Self.conflicts(requested, binding) {
                return PortOccupant(pid: listener.pid, name: listener.name)
            }
        }
        return nil
    }

    private func runLsof(port: Int) -> String? {
        guard FileManager.default.isExecutableFile(atPath: lsofPath) else {
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsofPath)
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpcn"]
        let stdoutPipe = Pipe()
        _ = fcntl(stdoutPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(stdoutPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        let stderrPipe = Pipe()
        _ = fcntl(stderrPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(stderrPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        _ = ProcessWait.waitForExit(process, timeout: 3.0)
        return String(decoding: data, as: UTF8.self)
    }

    /// lsof 输出中的一条 LISTEN 记录（含监听地址）。
    private struct LsofListener {
        let pid: Int32?
        let name: String?
        let address: String?
    }

    private static func parseLsofListeners(_ output: String) -> [LsofListener] {
        var results: [LsofListener] = []
        var currentPid: Int32?
        var currentName: String?
        var currentAddresses: [String] = []
        var hasProcess = false

        func flushProcess() {
            guard hasProcess else { return }
            if currentAddresses.isEmpty {
                results.append(LsofListener(pid: currentPid, name: currentName, address: nil))
            } else {
                for address in currentAddresses {
                    results.append(LsofListener(pid: currentPid, name: currentName, address: address))
                }
            }
            currentPid = nil
            currentName = nil
            currentAddresses = []
            hasProcess = false
        }

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            switch field {
            case "p":
                flushProcess()
                currentPid = Int32(value)
                hasProcess = true
            case "c":
                currentName = value
            case "n":
                currentAddresses.append(value)
            default:
                break
            }
        }
        flushProcess()
        return results
    }

    /// 解析 lsof 的 `n` 字段（如 `*:18080`、`127.0.0.1:3306`、`[::1]:8080`）。
    private static func parseLsofAddress(_ raw: String, defaultPort: Int) -> PortBinding? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colonIndex = trimmed.lastIndex(of: ":") else { return nil }
        let hostPart = String(trimmed[..<colonIndex])
        let portPart = String(trimmed[trimmed.index(after: colonIndex)...])
        let port = Int(portPart) ?? defaultPort
        let host = hostPart.isEmpty ? "*" : hostPart
        return PortBinding(bindAddress: host, port: port)
    }

    /// 解析 `lsof -Fpcn` 输出，返回第一个 LISTEN 进程。
    public static func parseLsofOutput(_ output: String) -> PortOccupant? {
        var currentPid: Int32?
        var currentName: String?

        func finishCurrent() -> PortOccupant? {
            guard let pid = currentPid else { return nil }
            return PortOccupant(pid: pid, name: currentName)
        }

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            switch field {
            case "p":
                if let existing = finishCurrent() {
                    return existing
                }
                currentPid = Int32(value)
                currentName = nil
            case "c":
                currentName = value
            default:
                break
            }
        }
        return finishCurrent()
    }

    // MARK: - 运行中判定(LISTEN 探测)

    /// 尝试连接目标地址，确认该端口确实处于 LISTEN（仅用于连接后的运行确认）。
    public func isListening(address: String, port: Int, timeout: TimeInterval = 0.2) -> Bool {
        guard port > 0 && port <= 65535 else { return false }

        // 通配地址无法直接 connect，映射到对应回环地址。
        let targetAddress = Self.connectTarget(for: address)
        guard let parsed = Self.parseAddress(targetAddress) else { return false }

        let family: Int32
        let storage: sockaddr_storage
        let sockaddrLength: socklen_t

        switch parsed {
        case let .ipv4(addr):
            family = AF_INET
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = in_port_t(UInt16(port)).bigEndian
            sin.sin_addr = addr
            storage = withUnsafeBytes(of: sin) { raw -> sockaddr_storage in
                var s = sockaddr_storage()
                withUnsafeMutableBytes(of: &s) { dest in
                    dest.copyBytes(from: raw)
                }
                return s
            }
            sockaddrLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        case let .ipv6(addr):
            family = AF_INET6
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = in_port_t(UInt16(port)).bigEndian
            sin6.sin6_addr = addr
            storage = withUnsafeBytes(of: sin6) { raw -> sockaddr_storage in
                var s = sockaddr_storage()
                withUnsafeMutableBytes(of: &s) { dest in
                    dest.copyBytes(from: raw)
                }
                return s
            }
            sockaddrLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
        }

        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let connectResult: Int32 = withUnsafeBytes(of: storage) { raw in
            let addrPtr = raw.baseAddress!.assumingMemoryBound(to: sockaddr.self)
            return connect(fd, addrPtr, sockaddrLength)
        }
        if connectResult == 0 {
            return true
        }
        let connectErr = errno
        if connectErr != EINPROGRESS {
            return false
        }

        var writeSet = fd_set()
        // macOS 的 fd_set 是固定大小结构体，清零后设置目标 fd。
        _ = withUnsafeMutableBytes(of: &writeSet) { $0.initializeMemory(as: UInt8.self, repeating: 0) }
        let intSize = MemoryLayout<Int32>.size
        let wordBits = intSize * 8
        let fdIndex = Int(fd) / wordBits
        let fdOffset = Int(fd) % wordBits
        if fdIndex < MemoryLayout<fd_set>.size / intSize {
            // fdOffset=31 时 1<<31 超出 Int32 正数范围，使用 UInt32 位移后按位模式存储。
            let bit = Int32(bitPattern: UInt32(1) << UInt32(fdOffset))
            withUnsafeMutableBytes(of: &writeSet) { raw in
                raw.storeBytes(of: bit, toByteOffset: fdIndex * intSize, as: Int32.self)
            }
        }

        var tv = timeval(
            tv_sec: Int(max(0, Int(timeout))),
            tv_usec: Int32(max(0, timeout - floor(timeout)) * 1_000_000)
        )
        let selectResult = select(fd + 1, nil, &writeSet, nil, &tv)
        guard selectResult > 0 else { return false }

        var socketError: Int32 = 0
        var errorLength = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength)
        return socketError == 0
    }

    // MARK: - 网卡枚举

    /// 返回本机已启用网卡的地址列表（供回环路由检测使用）。
    public static func localInterfaceAddresses() -> [InterfaceAddress] {
        enumerateInterfaces()
    }

    /// 枚举本机已启用的 IPv4/IPv6 网卡地址（跳过 IPv6 link-local）。
    public static func enumerateInterfaces() -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else {
            return []
        }
        defer { freeifaddrs(head) }

        var results: [InterfaceAddress] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let ifa = current.pointee
            let flags = Int32(ifa.ifa_flags)
            if let sockaddrPtr = ifa.ifa_addr, (flags & IFF_UP) != 0 {
                let family = Int32(sockaddrPtr.pointee.sa_family)
                if family == AF_INET || family == AF_INET6 {
                    var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let addrLength = family == AF_INET
                        ? socklen_t(MemoryLayout<sockaddr_in>.size)
                        : socklen_t(MemoryLayout<sockaddr_in6>.size)
                    let rc = getnameinfo(
                        sockaddrPtr,
                        addrLength,
                        &hostBuffer,
                        socklen_t(hostBuffer.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if rc == 0 {
                        let address = String(cString: hostBuffer)
                        let lower = address.lowercased()
                        let isLinkLocalV6 = family == AF_INET6
                            && (lower.hasPrefix("fe80:") || lower.hasPrefix("fe80::"))
                        if !isLinkLocalV6 {
                            var netmask: String?
                            if let maskPtr = ifa.ifa_netmask,
                               Int32(maskPtr.pointee.sa_family) == family {
                                var maskBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                                let maskLength = family == AF_INET
                                    ? socklen_t(MemoryLayout<sockaddr_in>.size)
                                    : socklen_t(MemoryLayout<sockaddr_in6>.size)
                                if getnameinfo(
                                    maskPtr,
                                    maskLength,
                                    &maskBuffer,
                                    socklen_t(maskBuffer.count),
                                    nil,
                                    0,
                                    NI_NUMERICHOST
                                ) == 0 {
                                    netmask = String(cString: maskBuffer)
                                }
                            }
                            results.append(InterfaceAddress(
                                interfaceName: String(cString: ifa.ifa_name),
                                address: address,
                                family: family == AF_INET ? .ipv4 : .ipv6,
                                netmask: netmask
                            ))
                        }
                    }
                }
            }
            pointer = ifa.ifa_next
        }

        return results.sorted {
            if $0.interfaceName != $1.interfaceName {
                return $0.interfaceName < $1.interfaceName
            }
            return $0.address < $1.address
        }
    }

    // MARK: - 冲突校验

    /// 判断两个「绑定地址 + 端口」是否冲突。
    /// 规则：端口相同且地址相同冲突；`0.0.0.0` / `::` 通配地址与同端口任意地址冲突。
    public static func conflicts(_ lhs: PortBinding, _ rhs: PortBinding) -> Bool {
        guard lhs.port == rhs.port else { return false }
        let left = normalizeAddress(lhs.bindAddress)
        let right = normalizeAddress(rhs.bindAddress)
        if left == right { return true }
        return isWildcard(left) || isWildcard(right)
    }

    /// 返回与给定隧道存在「地址+端口」冲突的已有隧道。
    public static func conflictingTunnels(for tunnel: Tunnel, against tunnels: [Tunnel]) -> [Tunnel] {
        let binding = PortBinding(tunnel: tunnel)
        return tunnels.filter { other in
            guard other.id != tunnel.id else { return false }
            return conflicts(binding, PortBinding(tunnel: other))
        }
    }

    private static func normalizeAddress(_ address: String) -> String {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("[") && value.hasSuffix("]") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        switch value {
        case "localhost":
            return "127.0.0.1"
        case "*", "0.0.0.0", "0.0.0.0/0":
            return "0.0.0.0"
        case "::0", "[::]":
            return "::"
        default:
            return value
        }
    }

    private static func isWildcard(_ normalizedAddress: String) -> Bool {
        normalizedAddress == "0.0.0.0" || normalizedAddress == "::"
    }

    private static func connectTarget(for address: String) -> String {
        let normalized = normalizeAddress(address)
        if normalized == "0.0.0.0" { return "127.0.0.1" }
        if normalized == "::" { return "::1" }
        return normalized
    }

    // MARK: - 地址解析内部实现

    private enum ParsedAddress {
        case ipv4(in_addr)
        case ipv6(in6_addr)
    }

    private static func parseAddress(_ address: String) -> ParsedAddress? {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("[") && value.hasSuffix("]") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        switch value {
        case "localhost":
            value = "127.0.0.1"
        case "*":
            value = "0.0.0.0"
        case "::0":
            value = "::"
        default:
            break
        }

        var addr4 = in_addr()
        if inet_pton(AF_INET, value, &addr4) == 1 {
            return .ipv4(addr4)
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, value, &addr6) == 1 {
            return .ipv6(addr6)
        }
        return nil
    }
}
