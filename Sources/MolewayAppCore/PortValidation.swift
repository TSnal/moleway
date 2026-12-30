import Foundation
import MolewayCore

/// 绑定地址选项分类。
public enum BindAddressKind: Equatable, Sendable {
    case loopback
    case interface(name: String)
    case wildcard
    case custom
}

/// 绑定地址下拉选项。
public struct BindAddressOption: Identifiable, Equatable, Sendable {
    public var id: String { address.isEmpty ? "custom" : address }
    public let address: String
    public let kind: BindAddressKind

    public init(address: String, kind: BindAddressKind) {
        self.address = address
        self.kind = kind
    }
}

/// 新增/编辑隧道表单的本地端口实时检测状态。
public enum PortFieldStatus: Equatable, Sendable {
    case idle
    case checking
    case available
    case inUse(pid: Int32?, name: String?)
    /// 被当前隧道自己的运行中 ssh 进程占用：允许直接保存（保存后重启）。
    case ownRunning(pid: Int32)
    case pendingAlias
    case privileged
    case conflict(tunnelName: String)
    case invalid(String)

    /// 是否允许保存；`forceSave` 为「仍然保存」勾选状态。
    public func allowsSaving(forceSave: Bool) -> Bool {
        switch self {
        case .available, .pendingAlias, .ownRunning:
            return true
        case .inUse, .privileged:
            return forceSave
        case .idle, .checking, .conflict, .invalid:
            return false
        }
    }

    /// 是否属于可以勾选「仍然保存」覆盖的警告类状态。
    public var isOverridable: Bool {
        switch self {
        case .inUse, .privileged:
            return true
        case .idle, .checking, .available, .pendingAlias, .ownRunning, .conflict, .invalid:
            return false
        }
    }

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// 绑定地址与本机网卡相关工具。
public enum BindAddressHelper {
    /// 默认绑定地址选项：127.0.0.1、各网卡 IP、0.0.0.0。
    public static func options(interfaces: [InterfaceAddress] = PortChecker.enumerateInterfaces()) -> [BindAddressOption] {
        var result: [BindAddressOption] = [
            BindAddressOption(address: "127.0.0.1", kind: .loopback)
        ]
        var seen: Set<String> = ["127.0.0.1", "::1"]
        let sorted = interfaces.filter {
            !$0.isLoopback || ($0.interfaceName == "lo0" && LoopbackRouteHelper.canManage($0.address))
        }.sorted {
            if $0.family != $1.family { return $0.family == .ipv4 }
            if $0.interfaceName != $1.interfaceName { return $0.interfaceName < $1.interfaceName }
            return $0.address < $1.address
        }
        for item in sorted where !seen.contains(item.address) {
            // 跳过 IPv6 link-local（带 % 作用域)与未配置地址。
            if item.address.contains("%") { continue }
            seen.insert(item.address)
            result.append(BindAddressOption(address: item.address, kind: .interface(name: item.interfaceName)))
        }
        result.append(BindAddressOption(address: "0.0.0.0", kind: .wildcard))
        return result
    }

    /// 是否为回环地址（127.0.0.0/8、localhost、::1）。
    public static func isLoopback(_ address: String) -> Bool {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("[") && value.hasSuffix("]") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        if value == "localhost" || value == "::1" { return true }
        return value.hasPrefix("127.")
    }

    /// 是否为通配地址（0.0.0.0、::、*）。
    public static func isWildcard(_ address: String) -> Bool {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("[") && value.hasSuffix("]") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        return value == "0.0.0.0" || value == "::" || value == "*"
    }

    /// 非本机回环地址（会暴露给同网段设备）需要黄色警告。
    public static func isNonLocal(_ address: String) -> Bool {
        !isLoopback(address)
    }

    /// 判断绑定地址是否属于本机（回环、通配或任一网卡地址）。
    public static func isOnLocalMachine(_ address: String, interfaces: [InterfaceAddress] = PortChecker.enumerateInterfaces()) -> Bool {
        if isLoopback(address) || isWildcard(address) { return true }
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return interfaces.contains { $0.address == trimmed }
    }
}

/// 隧道表单字段校验与端口检测的纯逻辑。
public enum TunnelFormValidator {
    /// 解析端口文本，仅接受 1...65535 的十进制整数。
    public static func parsePort(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isNumber }), let port = Int(trimmed) else {
            return nil
        }
        guard port >= 1 && port <= 65535 else { return nil }
        return port
    }

    /// 与已有隧道（按「绑定地址 + 端口」规则）冲突的第一条隧道。
    public static func conflictingTunnel(
        address: String,
        port: Int,
        existingTunnels: [Tunnel],
        excludingID: String?
    ) -> Tunnel? {
        let candidate = Tunnel(
            id: "candidate",
            serverId: "candidate",
            name: "candidate",
            bindAddress: address,
            localPort: port,
            remotePort: 1
        )
        return existingTunnels.first { other in
            guard other.id != excludingID else { return false }
            return PortChecker.conflicts(PortBinding(tunnel: candidate), PortBinding(tunnel: other))
        }
    }

    /// 综合检测：已有隧道冲突优先，其次调用 PortChecker。
    public static func checkPort(
        address: String,
        port: Int?,
        existingTunnels: [Tunnel],
        excludingID: String?,
        checker: PortChecking,
        ownRunningPID: Int32? = nil,
        manageLoopbackRoute: Bool = false
    ) -> PortFieldStatus {
        guard let port else {
            return .invalid("端口需为 1-65535 的整数")
        }
        if let conflict = conflictingTunnel(
            address: address,
            port: port,
            existingTunnels: existingTunnels,
            excludingID: excludingID
        ) {
            return .conflict(tunnelName: conflict.name)
        }
        switch checker.check(address: address, port: port) {
        case .available:
            return .available
        case let .inUse(pid, name):
            if let pid, let ownRunningPID, pid == ownRunningPID {
                return .ownRunning(pid: pid)
            }
            return .inUse(pid: pid, name: name)
        case .privileged:
            return .privileged
        case .addressUnavailable:
            if manageLoopbackRoute && LoopbackRouteHelper.canManage(address) { return .pendingAlias }
            return .invalid("地址不在本机网卡上: \(address)")
        case let .invalidAddress(message):
            return .invalid(message)
        }
    }

    /// 从当前端口附近寻找一个可用且不与已有隧道冲突的端口。
    public static func suggestAvailablePort(
        near currentPort: Int?,
        address: String,
        existingTunnels: [Tunnel],
        excludingID: String?,
        checker: PortChecking
    ) -> Int? {
        let lowerBound = 1024
        let upperBound = 65000
        let start = max(lowerBound, (currentPort ?? 8079) + 1)
        if start <= upperBound {
            for candidate in start...upperBound {
                if validateCandidate(candidate, address: address, existingTunnels: existingTunnels, excludingID: excludingID, checker: checker) {
                    return candidate
                }
            }
        }
        // 当前端口已接近上限时，从常用端口段重新查找。
        for candidate in 8000...18000 {
            if validateCandidate(candidate, address: address, existingTunnels: existingTunnels, excludingID: excludingID, checker: checker) {
                return candidate
            }
        }
        return nil
    }

    private static func validateCandidate(
        _ port: Int,
        address: String,
        existingTunnels: [Tunnel],
        excludingID: String?,
        checker: PortChecking
    ) -> Bool {
        if conflictingTunnel(address: address, port: port, existingTunnels: existingTunnels, excludingID: excludingID) != nil {
            return false
        }
        return checker.check(address: address, port: port) == .available
    }

    /// 基础字段文本校验（名称、服务器、远程主机/端口）。
    public static func baseValidationErrors(
        name: String,
        serverId: String,
        availableServers: [Server],
        remoteHost: String,
        remotePortText: String
    ) -> [String] {
        var errors: [String] = []
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("nameRequired")
        }
        if !availableServers.contains(where: { $0.id == serverId }) {
            errors.append("serverRequired")
        }
        if remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("remoteHostRequired")
        }
        if parsePort(remotePortText) == nil {
            errors.append("remotePortInvalid")
        }
        return errors
    }
}
