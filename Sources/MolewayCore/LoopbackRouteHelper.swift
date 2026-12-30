import Foundation
import Darwin

/// 本机回环别名 / `/32` 路由状态（用于检测被代理 TUN 劫持的绑定地址）。
public enum LoopbackRouteStatus: Equatable, Sendable {
    /// 地址无需处理，或已正确落在本机网卡 / 回环路由上。
    case ok
    /// 路由被 `utun*` 接口接管。
    case hijackedByTUN(interface: String, gateway: String?)
    /// 地址既不在本机网卡上，也不属于物理网卡网段（缺少 `lo0` 别名与 `/32` 路由）。
    case missingAlias
    case missingHostRoute
    case assignedElsewhere(interface: String)

    /// 是否需要展示修复提示并提供一键修复。
    public var needsRepair: Bool {
        switch self {
        case .ok:
            return false
        case .hijackedByTUN, .missingAlias, .missingHostRoute, .assignedElsewhere:
            return true
        }
    }
}

/// 外部命令执行结果。
public struct LoopbackCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// 可注入的命令执行器（测试中绝不调用真实 `sudo` / `osascript`）。
public typealias LoopbackCommandExecutor = @Sendable (_ executable: String, _ arguments: [String]) -> LoopbackCommandResult

/// `/sbin/route -n get <ip>` 输出中的关键字段。
public struct RouteLookupInfo: Equatable, Sendable {
    public let interface: String?
    public let gateway: String?

    public init(interface: String?, gateway: String?) {
        self.interface = interface
        self.gateway = gateway
    }
}

/// 回环路由劫持检测与一键修复：
/// - 仅处理非回环、非通配的严格 IPv4 地址；
/// - 检测 `/sbin/route -n get <ip>` 是否指向 `utun*` 或缺少本机别名/路由；
/// - 先免密 `sudo -n`，失败后通过 `osascript` 请求管理员授权。
public struct LoopbackRouteHelper: Sendable {
    public let routePath: String
    public let ifconfigPath: String
    public let sudoPath: String
    public let osascriptPath: String
    private let localInterfaces: @Sendable () -> [InterfaceAddress]
    private let commandExecutor: LoopbackCommandExecutor

    /// 创建回环路由助手。
    /// - Parameters:
    ///   - routePath: `/sbin/route` 路径。
    ///   - ifconfigPath: `/sbin/ifconfig` 路径。
    ///   - sudoPath: `/usr/bin/sudo` 路径。
    ///   - osascriptPath: `/usr/bin/osascript` 路径。
    ///   - localInterfaces: 本机网卡地址提供者，默认读取 `PortChecker.localInterfaceAddresses()`。
    ///   - commandExecutor: 命令执行器，默认使用 `Process` 参数数组直接执行（不拼 shell）。
    public init(
        routePath: String = "/sbin/route",
        ifconfigPath: String = "/sbin/ifconfig",
        sudoPath: String = "/usr/bin/sudo",
        osascriptPath: String = "/usr/bin/osascript",
        localInterfaces: @escaping @Sendable () -> [InterfaceAddress] = { PortChecker.localInterfaceAddresses() },
        commandExecutor: @escaping LoopbackCommandExecutor = { executable, arguments in
            LoopbackRouteHelper.executeCommand(executable, arguments)
        }
    ) {
        self.routePath = routePath
        self.ifconfigPath = ifconfigPath
        self.sudoPath = sudoPath
        self.osascriptPath = osascriptPath
        self.localInterfaces = localInterfaces
        self.commandExecutor = commandExecutor
    }

    // MARK: - 地址校验

    /// 严格校验纯 IPv4 数字格式（四段十进制、无前导零、1-3 位、0-255）并通过 `inet_pton`。
    /// 任何包含空白、分号、引号或 IPv6 的输入都返回 nil。
    public static func normalizedIPv4(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let utf8 = Array(raw.utf8)
        guard utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || $0 == 46 }) else { return nil }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return nil }
            if part.count > 1, part.first == "0" { return nil }
            guard let value = Int(part), value >= 0, value <= 255 else { return nil }
        }
        var address = in_addr()
        guard inet_pton(AF_INET, raw, &address) == 1 else { return nil }
        return raw
    }

    /// 是否为严格合法的纯 IPv4 地址。
    public static func isValidIPv4(_ raw: String) -> Bool {
        normalizedIPv4(raw) != nil
    }

    /// 是否适用回环路由检测：非回环（127.0.0.0/8）、非通配（0.0.0.0）、严格 IPv4。
    public static func isEligibleIPv4(_ raw: String) -> Bool {
        guard let normalized = normalizedIPv4(raw), let value = ipv4Value(normalized) else { return false }
        if value == 0 { return false }
        if (value >> 24) & 0xFF == 127 { return false }
        return true
    }

    /// 自动接管仅支持私有 IPv4 和旧版使用的 198.18.0.0/15。
    public static func canManage(_ ip: String) -> Bool {
        guard let value = ipv4Value(ip) else { return false }
        let first = value >> 24
        let second = (value >> 16) & 255
        switch (first, second) {
        case (10, _), (172, 16...31), (192, 168), (198, 18...19): return true
        default: return false
        }
    }

    /// 已启用自动维护的地址必须同时具有 lo0 别名和指向 lo0 的主机路由。
    public func managedStatus(for ip: String) -> LoopbackRouteStatus {
        guard Self.canManage(ip) else { return .missingAlias }
        let interfaces = localInterfaces()
        if let other = interfaces.first(where: { $0.address == ip && $0.interfaceName != "lo0" }) {
            return .assignedElsewhere(interface: other.interfaceName)
        }
        guard interfaces.contains(where: { $0.address == ip && $0.interfaceName == "lo0" }) else {
            return .missingAlias
        }
        let lookup = commandExecutor(routePath, ["-n", "get", ip])
        let info = Self.parseRouteOutput(lookup.stdout)
        if let name = info.interface, Self.isTunInterface(name) {
            return .hijackedByTUN(interface: name, gateway: info.gateway)
        }
        let lines = lookup.stdout.split(whereSeparator: \.isNewline)
        let host = lines.contains { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.first == "flags:" && line.split { "<,>".contains($0) }.contains("HOST")
        }
        guard lookup.exitCode == 0, info.interface == "lo0", host else { return .missingHostRoute }
        return .ok
    }

    // MARK: - 检测

    /// 解析 `/sbin/route -n get <ip>` 输出中的 `interface:` 与 `gateway:`。
    public static func parseRouteOutput(_ output: String) -> RouteLookupInfo {
        var interfaceName: String?
        var gateway: String?
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = line.lowercased()
            if lower.hasPrefix("interface:") {
                let value = line.dropFirst("interface:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { interfaceName = value }
            } else if lower.hasPrefix("gateway:") {
                let value = line.dropFirst("gateway:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { gateway = value }
            }
        }
        return RouteLookupInfo(interface: interfaceName, gateway: gateway)
    }

    /// 根据路由输出与网卡列表判定状态（纯函数，便于单测注入命令输出）。
    public static func evaluate(
        ip: String,
        routeOutput: String,
        interfaces: [InterfaceAddress]
    ) -> LoopbackRouteStatus {
        guard let normalized = normalizedIPv4(ip), isEligibleIPv4(normalized) else {
            return .ok
        }
        let info = parseRouteOutput(routeOutput)
        if let interfaceName = info.interface {
            let lower = interfaceName.lowercased()
            if lower.hasPrefix("utun") {
                return .hijackedByTUN(interface: interfaceName, gateway: info.gateway)
            }
        }

        let ipv4Interfaces = interfaces.filter { $0.family == .ipv4 }
        // 已配置在 lo0 别名或真实物理网卡上。
        if ipv4Interfaces.contains(where: { item in
            item.address == normalized && !isTunInterface(item.interfaceName)
        }) {
            return .ok
        }
        // 属于物理网卡所在网段（无需 /32 路由也能直达）。
        if ipv4Interfaces.contains(where: { item in
            isPhysicalInterface(item.interfaceName) && subnetContains(interface: item, ip: normalized)
        }) {
            return .ok
        }
        return .missingAlias
    }

    /// 运行 `/sbin/route -n get <ip>` 并结合本机网卡判定状态。
    public func status(for ip: String) -> LoopbackRouteStatus {
        guard let normalized = Self.normalizedIPv4(ip), Self.isEligibleIPv4(normalized) else {
            return .ok
        }
        let output = routeLookupOutput(ip: normalized)
        let interfaces = localInterfaces()
        return Self.evaluate(ip: normalized, routeOutput: output, interfaces: interfaces)
    }

    /// `status(for:)` 的别名。
    public func detect(ip: String) -> LoopbackRouteStatus {
        status(for: ip)
    }

    /// `status(for:)` 的别名。
    public func check(ip: String) -> LoopbackRouteStatus {
        status(for: ip)
    }

    private func routeLookupOutput(ip: String) -> String {
        let result = commandExecutor(routePath, ["-n", "get", ip])
        if result.stderr.isEmpty {
            return result.stdout
        }
        return result.stdout + "\n" + result.stderr
    }

    // MARK: - 修复

    /// 一键修复 `lo0` 别名与 `/32` 路由。
    /// 先尝试免密 `sudo -n`，返回非 0 时通过 `osascript` 请求管理员授权。
    /// - Parameter ip: 待修复地址；严格校验失败、回环或通配地址直接返回 false，不执行任何命令。
    /// - Returns: 是否修复成功。
    @discardableResult
    public func repair(ip: String, allowPrompt: Bool = true) -> Bool {
        guard let validIP = Self.normalizedIPv4(ip), Self.isEligibleIPv4(validIP) else {
            return false
        }

        let interfaces = localInterfaces()
        guard !interfaces.contains(where: { $0.address == validIP && $0.interfaceName != "lo0" }) else {
            return false
        }
        var needsAlias = !interfaces.contains { $0.address == validIP && $0.interfaceName == "lo0" }
        let alias = [ifconfigPath, "lo0", "alias", validIP, "netmask", "255.255.255.255"]
        let add = [routePath, "-n", "add", "-host", validIP, "127.0.0.1"]
        let change = [routePath, "-n", "change", "-host", validIP, "127.0.0.1"]
        func run(_ command: [String]) -> Bool {
            commandExecutor(sudoPath, ["-n"] + command).exitCode == 0
        }
        if needsAlias && run(alias) { needsAlias = false }
        if !needsAlias && (run(add) || run(change)) { return true }
        // 运行中或重连时只做非交互修复，不循环弹出系统授权框。
        guard allowPrompt else { return false }
        let prefix = needsAlias ? alias.joined(separator: " ") + " && " : ""
        let shellCommand = prefix + "(" + add.joined(separator: " ") + " || " +
            change.joined(separator: " ") + ")"
        let escapedShellCommand = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escapedShellCommand)\" with administrator privileges"
        let adminResult = commandExecutor(osascriptPath, ["-e", appleScript])
        return adminResult.exitCode == 0
    }

    /// 批量修复多个 IP 的 `lo0` 别名与 `/32` 路由（优先免密 `sudo -n`，需要密码时只弹一次管理员授权框）。
    @discardableResult
    public func repairAll(ips: [String], allowPrompt: Bool = true) -> [String: Bool] {
        var uniqueIPs: [String] = []
        var seen: Set<String> = []
        for raw in ips {
            if let validIP = Self.normalizedIPv4(raw), Self.isEligibleIPv4(validIP), seen.insert(validIP).inserted {
                uniqueIPs.append(validIP)
            }
        }
        guard !uniqueIPs.isEmpty else { return [:] }

        let interfaces = localInterfaces()
        var results: [String: Bool] = [:]
        var promptCommands: [String] = []
        var pendingPromptIPs: [String] = []

        func run(_ command: [String]) -> Bool {
            commandExecutor(sudoPath, ["-n"] + command).exitCode == 0
        }

        for validIP in uniqueIPs {
            if interfaces.contains(where: { $0.address == validIP && $0.interfaceName != "lo0" }) {
                results[validIP] = false
                continue
            }
            var needsAlias = !interfaces.contains { $0.address == validIP && $0.interfaceName == "lo0" }
            let alias = [ifconfigPath, "lo0", "alias", validIP, "netmask", "255.255.255.255"]
            let add = [routePath, "-n", "add", "-host", validIP, "127.0.0.1"]
            let change = [routePath, "-n", "change", "-host", validIP, "127.0.0.1"]

            if needsAlias && run(alias) { needsAlias = false }
            if !needsAlias && (run(add) || run(change)) {
                results[validIP] = true
                continue
            }
            if !allowPrompt {
                results[validIP] = false
                continue
            }
            let prefix = needsAlias ? alias.joined(separator: " ") + " && " : ""
            let cmd = prefix + "(" + add.joined(separator: " ") + " || " + change.joined(separator: " ") + ")"
            promptCommands.append(cmd)
            pendingPromptIPs.append(validIP)
        }

        if !promptCommands.isEmpty {
            let combinedShell = promptCommands.joined(separator: " && ")
            let escaped = combinedShell
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
            let ok = commandExecutor(osascriptPath, ["-e", appleScript]).exitCode == 0
            for ip in pendingPromptIPs {
                results[ip] = ok
            }
        }
        return results
    }

    // MARK: - 网段辅助

    private static func ipv4Value(_ raw: String) -> UInt32? {
        guard let normalized = normalizedIPv4(raw) else { return nil }
        var value: UInt32 = 0
        for part in normalized.split(separator: ".") {
            guard let octet = UInt32(part) else { return nil }
            value = (value << 8) | octet
        }
        return value
    }

    private static func isTunInterface(_ name: String) -> Bool {
        name.lowercased().hasPrefix("utun")
    }

    private static func isPhysicalInterface(_ name: String) -> Bool {
        let lower = name.lowercased()
        return !lower.hasPrefix("utun") && lower != "lo0"
    }

    private static func subnetContains(interface item: InterfaceAddress, ip: String) -> Bool {
        guard let ipValue = ipv4Value(ip), let interfaceValue = ipv4Value(item.address) else {
            return false
        }
        let mask: UInt32
        if let netmask = item.netmask, let maskValue = ipv4Value(netmask) {
            mask = maskValue
        } else {
            // 注入测试样例未提供 netmask 时按 /24 处理。
            mask = 0xFFFF_FF00
        }
        return (ipValue & mask) == (interfaceValue & mask)
    }

    // MARK: - 默认执行器

    /// 使用 `Process` 参数数组直接执行命令（不经过 shell）。
    public static func executeCommand(_ executable: String, _ arguments: [String]) -> LoopbackCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        _ = fcntl(stdoutPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(stdoutPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(stderrPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(stderrPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return LoopbackCommandResult(exitCode: 127, stdout: "", stderr: error.localizedDescription)
        }

        // sudo -n / route / ifconfig 输出很小；先等待退出再读取管道即可避免阻塞。
        process.waitUntilExit()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        return LoopbackCommandResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }
}
