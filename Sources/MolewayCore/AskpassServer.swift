import Foundation
import Darwin
import Security

/// askpass 辅助程序与本地服务端之间的 JSON 请求。
public struct AskpassRequest: Codable, Equatable, Sendable {
    public let token: String
    public let prompt: String

    public init(token: String, prompt: String) {
        self.token = token
        self.prompt = prompt
    }
}

/// askpass 本地服务端返回给辅助程序的 JSON 响应。
public struct AskpassResponse: Codable, Equatable, Sendable {
    public let approved: Bool
    public let response: String

    public init(approved: Bool, response: String) {
        self.approved = approved
        self.response = response
    }
}

/// D-3 主机指纹确认请求（由 askpass 服务端从 ssh 提示中提取）。
public struct HostKeyPromptRequest: Equatable, Sendable {
    public let serverID: String
    public let serverName: String
    public let host: String
    public let user: String
    public let prompt: String
    public let fingerprint: String

    public init(
        serverID: String,
        serverName: String,
        host: String,
        user: String,
        prompt: String,
        fingerprint: String
    ) {
        self.serverID = serverID
        self.serverName = serverName
        self.host = host
        self.user = user
        self.prompt = prompt
        self.fingerprint = fingerprint
    }
}

/// D-4 凭据输入请求（密码 / 私钥口令 / 键盘交互验证码）。
public struct CredentialPromptRequest: Equatable, Sendable {
    public let serverID: String
    public let serverName: String
    public let host: String
    public let user: String
    public let prompt: String
    public let authType: AuthType
    /// 密码/口令场景允许把输入写入钥匙串；键盘交互验证码不显示该选项。
    public let allowsKeychainStorage: Bool
    /// 同一连接中第二次及以后请求密码时为 true，提示已保存凭据可能错误。
    public let isRetry: Bool

    public init(
        serverID: String,
        serverName: String,
        host: String,
        user: String,
        prompt: String,
        authType: AuthType,
        allowsKeychainStorage: Bool,
        isRetry: Bool
    ) {
        self.serverID = serverID
        self.serverName = serverName
        self.host = host
        self.user = user
        self.prompt = prompt
        self.authType = authType
        self.allowsKeychainStorage = allowsKeychainStorage
        self.isRetry = isRetry
    }
}

/// D-4 用户输入结果。
public struct CredentialPromptResult: Equatable, Sendable {
    public let approved: Bool
    public let response: String
    public let storeInKeychain: Bool

    public init(approved: Bool, response: String = "", storeInKeychain: Bool = false) {
        self.approved = approved
        self.response = response
        self.storeInKeychain = storeInKeychain
    }

    public static let rejected = CredentialPromptResult(approved: false)
}

/// askpass 回调与钥匙串配置。
public struct AskpassConfiguration: Sendable {
    public var keychain: KeychainStoring
    /// 显式指定 askpass 可执行文件；nil 时按 App bundle / 可执行文件同目录解析。
    public var askpassPath: String?
    /// Unix Socket 所在目录；nil 时使用系统临时目录。
    public var socketDirectory: URL?
    public var credentialPrompt: (@Sendable (CredentialPromptRequest, @escaping @Sendable (CredentialPromptResult) -> Void) -> Void)?
    public var hostKeyPrompt: (@Sendable (HostKeyPromptRequest, @escaping @Sendable (Bool) -> Void) -> Void)?
    /// 凭据写入钥匙串并更新 `auth.keychainRef` 后通知上层持久化。
    public var onAuthUpdated: (@Sendable (String, AuthConfig) -> Void)?
    /// 非敏感诊断事件回调（绝不包含密码）。
    public var onEvent: (@Sendable (String) -> Void)?

    public init(
        keychain: KeychainStoring,
        askpassPath: String? = nil,
        socketDirectory: URL? = nil,
        credentialPrompt: (@Sendable (CredentialPromptRequest, @escaping @Sendable (CredentialPromptResult) -> Void) -> Void)? = nil,
        hostKeyPrompt: (@Sendable (HostKeyPromptRequest, @escaping @Sendable (Bool) -> Void) -> Void)? = nil,
        onAuthUpdated: (@Sendable (String, AuthConfig) -> Void)? = nil,
        onEvent: (@Sendable (String) -> Void)? = nil
    ) {
        self.keychain = keychain
        self.askpassPath = askpassPath
        self.socketDirectory = socketDirectory
        self.credentialPrompt = credentialPrompt
        self.hostKeyPrompt = hostKeyPrompt
        self.onAuthUpdated = onAuthUpdated
        self.onEvent = onEvent
    }
}

/// Askpass 服务端错误。
public enum AskpassServerError: Error, LocalizedError, Equatable, Sendable {
    case askpassExecutableNotFound
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .askpassExecutableNotFound:
            return "找不到 moleway-askpass 可执行文件"
        case let .socketPathTooLong(path):
            return "askpass Unix Socket 路径过长: \(path)"
        case let .socketCreationFailed(code):
            return "创建 askpass Socket 失败(\(code))"
        case let .bindFailed(code):
            return "绑定 askpass Socket 失败(\(code))"
        case let .listenFailed(code):
            return "监听 askpass Socket 失败(\(code))"
        }
    }
}

/// 一个连接的 askpass 本地服务端：临时 Unix Domain Socket(0600) + 一次性 token。
/// 密码只经 Socket 从服务端传给 askpass 辅助程序，不进入命令行/环境变量/日志。
public final class AskpassServer: @unchecked Sendable {
    public let socketPath: String
    public let token: String
    public let askpassPath: String
    public let serverID: String

    private let configuration: AskpassConfiguration
    private let listenFD: Int32
    private let stateLock = NSLock()
    private var server: Server
    private var credentialRequestCount = 0
    private var running = true

    /// 传给 ssh 子进程的环境变量（不包含密码）。
    public var environment: [String: String] {
        [
            "SSH_ASKPASS": askpassPath,
            "SSH_ASKPASS_REQUIRE": "force",
            "DISPLAY": "moleway:0",
            "MOLEWAY_ASKPASS_SOCKET": socketPath,
            "MOLEWAY_ASKPASS_TOKEN": token
        ]
    }

    /// 创建并开始监听 Unix Domain Socket。
    /// - Parameters:
    ///   - server: 当前连接的服务器配置。
    ///   - configuration: 钥匙串、回调与 askpass 路径配置。
    ///   - socketPath: 显式 Socket 路径（测试用）；nil 时自动生成。
    ///   - token: 显式一次性 token（测试用）；nil 时随机生成。
    public init(
        server: Server,
        configuration: AskpassConfiguration,
        socketPath: String? = nil,
        token: String? = nil
    ) throws {
        let resolvedAskpass = configuration.askpassPath.flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.resolveAskpassExecutablePath()
        guard let resolvedAskpass, FileManager.default.isExecutableFile(atPath: resolvedAskpass) else {
            throw AskpassServerError.askpassExecutableNotFound
        }

        let resolvedPath: String
        if let socketPath {
            resolvedPath = socketPath
        } else {
            let directory = configuration.socketDirectory ?? FileManager.default.temporaryDirectory
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let suffix = String(UUID().uuidString.prefix(8)).lowercased()
            var candidate = directory.appendingPathComponent("mw-\(getpid())-\(suffix).sock").path
            if candidate.utf8.count >= MemoryLayout.size(ofValue: sockaddr_un().sun_path) {
                candidate = "/tmp/mw-\(getpid())-\(suffix).sock"
            }
            resolvedPath = candidate
        }
        guard resolvedPath.utf8CString.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw AskpassServerError.socketPathTooLong(resolvedPath)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AskpassServerError.socketCreationFailed(errno)
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(resolvedPath.utf8CString)
        let maxPathLength = MemoryLayout.size(ofValue: address.sun_path)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: maxPathLength) { destination in
                for (index, byte) in pathBytes.enumerated() {
                    destination[index] = byte
                }
            }
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddress in
                bind(fd, sockAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            throw AskpassServerError.bindFailed(code)
        }
        chmod(resolvedPath, 0o600)

        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(resolvedPath)
            throw AskpassServerError.listenFailed(code)
        }

        self.socketPath = resolvedPath
        self.token = token ?? Self.makeRandomToken()
        self.askpassPath = resolvedAskpass
        self.serverID = server.id
        self.configuration = configuration
        self.listenFD = fd
        self.server = server

        startAcceptLoop(fd: fd)
    }

    deinit {
        stop()
    }

    /// 停止监听并清理 Socket 文件（幂等）。
    public func stop() {
        stateLock.lock()
        if !running {
            stateLock.unlock()
            return
        }
        running = false
        stateLock.unlock()
        unlink(socketPath)
    }

    /// 当前是否仍在监听。
    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    // MARK: - 路径解析

    /// 解析 askpass 可执行文件路径：优先 App bundle 内 `Contents/MacOS/moleway-askpass`，
    /// 开发期回退到当前可执行文件/构建目录同目录的 `moleway-askpass`。
    public static func resolveAskpassExecutablePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main,
        executablePath: String = CommandLine.arguments.first ?? ""
    ) -> String? {
        var candidates: [String] = []
        if let explicit = environment["MOLEWAY_ASKPASS_PATH"], !explicit.isEmpty {
            candidates.append(explicit)
        }
        let bundleURL = bundle.bundleURL
        if bundleURL.pathExtension == "app" {
            candidates.append(bundleURL.appendingPathComponent("Contents/MacOS/moleway-askpass").path)
        }
        if let executableURL = bundle.executableURL?.resolvingSymlinksInPath() {
            var directory = executableURL.deletingLastPathComponent()
            for _ in 0..<5 {
                candidates.append(directory.appendingPathComponent("moleway-askpass").path)
                directory = directory.deletingLastPathComponent()
            }
        }
        if !executablePath.isEmpty {
            let resolved = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
            var directory = resolved.deletingLastPathComponent()
            for _ in 0..<5 {
                candidates.append(directory.appendingPathComponent("moleway-askpass").path)
                directory = directory.deletingLastPathComponent()
            }
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent(".build/debug/moleway-askpass").path)
        candidates.append(cwd.appendingPathComponent(".build/release/moleway-askpass").path)
        candidates.append(cwd.appendingPathComponent(".build/arm64-apple-macosx/debug/moleway-askpass").path)
        candidates.append(cwd.appendingPathComponent(".build/arm64-apple-macosx/release/moleway-askpass").path)

        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate).inserted {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func makeRandomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            return UUID().uuidString + UUID().uuidString
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Socket 监听

    private func startAcceptLoop(fd: Int32) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while true {
                guard let self else {
                    close(fd)
                    return
                }
                if !self.isRunning { break }
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let pollResult = poll(&descriptor, 1, 50)
                if pollResult < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if pollResult == 0 { continue }
                if (descriptor.revents & Int16(POLLIN)) == 0 {
                    if (descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { break }
                    continue
                }
                var clientAddress = sockaddr_un()
                var clientLength = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddress) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddress in
                        accept(fd, sockAddress, &clientLength)
                    }
                }
                if clientFD >= 0 {
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.handleClient(clientFD)
                    }
                }
            }
            close(fd)
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }
        let requestLine = readRequestLine(from: fd)
        guard let requestLine,
              let request = try? JSONDecoder().decode(AskpassRequest.self, from: requestLine),
              request.token == token else {
            sendResponse(AskpassResponse(approved: false, response: ""), to: fd)
            return
        }
        let response = handlePrompt(request.prompt)
        sendResponse(response, to: fd)
    }

    private func readRequestLine(from fd: Int32) -> Data? {
        var data = Data()
        let maxBytes = 65_536
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < maxBytes {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                recv(fd, raw.baseAddress, raw.count, 0)
            }
            if count > 0 {
                if let newlineIndex = buffer[0..<count].firstIndex(of: 0x0A) {
                    data.append(buffer, count: newlineIndex)
                    return data
                }
                data.append(buffer, count: count)
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return data.isEmpty ? nil : data
    }

    private func sendResponse(_ response: AskpassResponse, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = write(fd, base + offset, raw.count - offset)
                if count > 0 {
                    offset += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    // MARK: - 提示分类与处理

    private func handlePrompt(_ prompt: String) -> AskpassResponse {
        if Self.isHostKeyPrompt(prompt) {
            let request = makeHostKeyRequest(prompt: prompt)
            let approved = invokeHostKeyPrompt(request)
            return AskpassResponse(approved: approved, response: approved ? "yes" : "")
        }

        let request = makeCredentialRequest(prompt: prompt)
        if let stored = autoFillCredentialIfAvailable() {
            return AskpassResponse(approved: true, response: stored)
        }
        let result = invokeCredentialPrompt(request)
        if result.approved {
            if result.storeInKeychain && !result.response.isEmpty && request.allowsKeychainStorage {
                storeCredential(result.response)
            }
            return AskpassResponse(approved: true, response: result.response)
        }
        return AskpassResponse(approved: false, response: "")
    }

    /// 主机指纹确认提示（ssh 首次连接主机时的 yes/no 询问）。
    public static func isHostKeyPrompt(_ prompt: String) -> Bool {
        let lower = prompt.lowercased()
        return lower.contains("continue connecting")
            || lower.contains("fingerprint")
            || lower.contains("(yes/no")
            || lower.contains("yes/no/")
    }

    /// 从 ssh 提示中提取主机指纹。
    public static func extractFingerprint(from prompt: String) -> String {
        let pattern = "(?:SHA256|MD5|SHA1):[A-Za-z0-9+/=_-]+"
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: prompt, range: NSRange(prompt.startIndex..., in: prompt)),
           let range = Range(match.range, in: prompt) {
            return String(prompt[range])
        }
        let lower = prompt.lowercased()
        if let range = lower.range(of: "fingerprint is ") {
            let start = lower.index(range.upperBound, offsetBy: 0)
            let remainder = prompt[start...]
            let line = remainder.split(whereSeparator: \.isNewline).first.map(String.init) ?? String(remainder)
            return line.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    /// 从 ssh 提示中提取主机名/地址。
    public static func extractHost(from prompt: String, fallback: String) -> String {
        guard let start = prompt.firstIndex(of: "'") else { return fallback }
        let afterStart = prompt.index(after: start)
        guard let end = prompt[afterStart...].firstIndex(of: "'") else { return fallback }
        let quoted = String(prompt[afterStart..<end])
        let hostPart = quoted.split(separator: " ", maxSplits: 1).first.map(String.init) ?? quoted
        return hostPart.isEmpty ? fallback : hostPart
    }

    private func makeHostKeyRequest(prompt: String) -> HostKeyPromptRequest {
        stateLock.lock()
        let current = server
        stateLock.unlock()
        return HostKeyPromptRequest(
            serverID: current.id,
            serverName: current.name,
            host: Self.extractHost(from: prompt, fallback: current.host),
            user: current.user,
            prompt: prompt,
            fingerprint: Self.extractFingerprint(from: prompt)
        )
    }

    private func makeCredentialRequest(prompt: String) -> CredentialPromptRequest {
        stateLock.lock()
        let current = server
        let attempt = credentialRequestCount
        credentialRequestCount += 1
        stateLock.unlock()
        return CredentialPromptRequest(
            serverID: current.id,
            serverName: current.name,
            host: current.host,
            user: current.user,
            prompt: prompt,
            authType: current.auth.type,
            allowsKeychainStorage: current.auth.type == .password || current.auth.type == .key,
            isRetry: attempt > 0
        )
    }

    /// 首次提示且钥匙串里有可用凭据时直接返回；第二次提示即使有也改弹 D-4，避免死循环。
    private func autoFillCredentialIfAvailable() -> String? {
        stateLock.lock()
        let current = server
        let attempt = credentialRequestCount - 1
        stateLock.unlock()
        guard attempt == 0 else { return nil }
        guard current.auth.type == .password || current.auth.type == .key else { return nil }
        guard let reference = effectiveKeychainReference(for: current) else { return nil }
        guard let stored = try? configuration.keychain.password(for: reference),
              !stored.isEmpty else {
            return nil
        }
        return stored
    }

    private func effectiveKeychainReference(for current: Server) -> String? {
        if let reference = current.auth.keychainRef, !reference.isEmpty {
            return reference
        }
        if current.auth.type == .key {
            return "keypassphrase-\(current.id)"
        }
        return nil
    }

    private func storeCredential(_ secret: String) {
        stateLock.lock()
        let current = server
        stateLock.unlock()
        let reference: String
        if let existing = current.auth.keychainRef, !existing.isEmpty {
            reference = existing
        } else if current.auth.type == .key {
            reference = "keypassphrase-\(current.id)"
        } else {
            reference = UUID().uuidString
        }
        do {
            try configuration.keychain.setPassword(secret, for: reference)
            var updated = current
            updated.auth.keychainRef = reference
            stateLock.lock()
            server.auth.keychainRef = reference
            stateLock.unlock()
            configuration.onAuthUpdated?(current.id, updated.auth)
        } catch {
            configuration.onEvent?("keychainStoreFailed:\(current.id):\(error.localizedDescription)")
        }
    }

    private func invokeHostKeyPrompt(_ request: HostKeyPromptRequest) -> Bool {
        guard let handler = configuration.hostKeyPrompt else { return false }
        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var value = false
        }
        let box = Box()
        handler(request) { approved in
            box.value = approved
            semaphore.signal()
        }
        let waitResult = semaphore.wait(timeout: .now() + 300)
        if waitResult == .timedOut { return false }
        return box.value
    }

    private func invokeCredentialPrompt(_ request: CredentialPromptRequest) -> CredentialPromptResult {
        guard let handler = configuration.credentialPrompt else { return .rejected }
        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var value = CredentialPromptResult.rejected
        }
        let box = Box()
        handler(request) { result in
            box.value = result
            semaphore.signal()
        }
        let waitResult = semaphore.wait(timeout: .now() + 300)
        if waitResult == .timedOut { return .rejected }
        return box.value
    }
}
