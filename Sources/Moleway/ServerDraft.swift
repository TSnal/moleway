import Foundation
import Darwin
import AppKit
import MolewayCore
import MolewayAppCore

/// 添加/编辑服务器的表单草稿（显式保存/取消，F-S7）。
struct ServerDraft: Equatable {
    var id: String?
    var name: String
    var group: String
    var host: String
    var portText: String
    var user: String
    var authType: AuthType
    var keyPath: String
    var password: String
    var showPassword: Bool
    var keyPassphrase: String
    var keychainRef: String?
    var jumpHostId: String?
    var aliveIntervalText: String
    var aliveCountText: String
    var compression: Bool
    var note: String

    init(
        server: Server? = nil,
        defaultGroup: String = "",
        defaultAuthType: AuthType = .agent,
        defaultKeepAliveInterval: Int = 30,
        defaultKeepAliveCountMax: Int = 3
    ) {
        if let server {
            self.id = server.id
            self.name = server.name
            self.group = server.group
            self.host = server.host
            self.portText = String(server.port)
            self.user = server.user
            self.authType = server.auth.type
            self.keyPath = server.auth.keyPath ?? "~/.ssh/id_ed25519"
            self.password = ""
            self.showPassword = false
            self.keyPassphrase = ""
            self.keychainRef = server.auth.keychainRef
            self.jumpHostId = server.jumpHostId
            self.aliveIntervalText = String(server.options.serverAliveInterval)
            self.aliveCountText = String(server.options.serverAliveCountMax)
            self.compression = server.options.compression
            self.note = server.note
        } else {
            self.id = nil
            self.name = ""
            self.group = defaultGroup
            self.host = ""
            self.portText = "22"
            self.user = ""
            self.authType = defaultAuthType
            self.keyPath = "~/.ssh/id_ed25519"
            self.password = ""
            self.showPassword = false
            self.keyPassphrase = ""
            self.keychainRef = nil
            self.jumpHostId = nil
            self.aliveIntervalText = String(defaultKeepAliveInterval)
            self.aliveCountText = String(defaultKeepAliveCountMax)
            self.compression = false
            self.note = ""
        }
    }

    var parsedPort: Int? {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value >= 1, value <= 65535 else { return nil }
        return value
    }

    var parsedAliveInterval: Int? {
        let trimmed = aliveIntervalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value >= 1, value <= 3600 else { return nil }
        return value
    }

    var parsedAliveCount: Int? {
        let trimmed = aliveCountText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value >= 1, value <= 100 else { return nil }
        return value
    }

    func makeServer(serverID: String? = nil) -> Server? {
        guard let port = parsedPort,
              let interval = parsedAliveInterval,
              let count = parsedAliveCount else {
            return nil
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedHost.isEmpty, !trimmedUser.isEmpty else { return nil }
        let resolvedID = serverID ?? id ?? UUID().uuidString
        let auth: AuthConfig
        switch authType {
        case .key:
            auth = AuthConfig(
                type: .key,
                keyPath: keyPath.trimmingCharacters(in: .whitespacesAndNewlines),
                keychainRef: keychainRef
            )
        case .agent:
            auth = AuthConfig(type: .agent)
        case .password:
            auth = AuthConfig(type: .password, keychainRef: keychainRef)
        case .keyboardInteractive:
            auth = AuthConfig(type: .keyboardInteractive, keychainRef: keychainRef)
        }
        return Server(
            id: resolvedID,
            name: trimmedName,
            group: group.trimmingCharacters(in: .whitespacesAndNewlines),
            host: trimmedHost,
            port: port,
            user: trimmedUser,
            auth: auth,
            jumpHostId: jumpHostId,
            options: ServerOptions(
                serverAliveInterval: interval,
                serverAliveCountMax: count,
                compression: compression
            ),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// 校验错误键（由 UI 本地化）。`existingServers` 用于跳板机循环引用检测。
    func validationErrorKeys(existingServers: [Server]) -> [String] {
        var errors: [String] = []
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("nameRequired")
        }
        if host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("hostRequired")
        }
        if user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("userRequired")
        }
        if parsedPort == nil {
            errors.append("portInvalid")
        }
        if parsedAliveInterval == nil {
            errors.append("aliveIntervalInvalid")
        }
        if parsedAliveCount == nil {
            errors.append("aliveCountInvalid")
        }
        if authType == .key && keyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("keyPathRequired")
        }
        if let jumpHostId, !jumpHostId.isEmpty {
            if jumpHostId == id {
                errors.append("jumpSelf")
            } else if let candidate = makeServer(serverID: id ?? "validation") {
                // 用临时配置检测跳板机循环引用。
                var servers = existingServers.filter { $0.id != candidate.id }
                servers.append(candidate)
                let config = Config(version: Config.currentVersion, servers: servers, tunnels: [])
                do {
                    _ = try SSHArguments.jumpHosts(for: candidate, in: config)
                } catch {
                    errors.append("jumpCycle")
                }
            }
        }
        return errors
    }
}

/// 服务器保存时的 Keychain 存取与模型写入。
@MainActor
enum ServerPersistence {
    @discardableResult
    static func persist(draft: inout ServerDraft, in model: AppModel, baseline: ServerDraft? = nil) -> Server? {
        let serverID = draft.id ?? UUID().uuidString
        guard var server = draft.makeServer(serverID: serverID) else { return nil }

        // 钥匙串可能暂时锁定或未获授权。编辑其他字段时，不能把未读取的口令当成用户清空。
        do {
            switch draft.authType {
            case .password, .keyboardInteractive:
                if !draft.password.isEmpty, draft.password != baseline?.password {
                    let reference = draft.keychainRef.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
                    try model.keychain.setPassword(draft.password, for: reference)
                    draft.keychainRef = reference
                    server.auth.keychainRef = reference
                }
            case .key:
                let reference = draft.keychainRef.flatMap { $0.isEmpty ? nil : $0 } ?? "keypassphrase-\(serverID)"
                if !draft.keyPassphrase.isEmpty, draft.keyPassphrase != baseline?.keyPassphrase {
                    try model.keychain.setPassword(draft.keyPassphrase, for: reference)
                    draft.keychainRef = reference
                    server.auth.keychainRef = reference
                } else if draft.keyPassphrase.isEmpty, baseline?.keyPassphrase.isEmpty == false {
                    try model.keychain.deletePassword(for: reference)
                    draft.keychainRef = nil
                    server.auth.keychainRef = nil
                }
            case .agent:
                break
            }
        } catch {
            model.presentAlert(AppAlert(
                kind: .configError(error.localizedDescription),
                actions: [AppAlertAction(actionID: "ok")]
            ))
            return nil
        }

        if draft.id == nil {
            model.addServer(server)
        } else {
            model.updateServer(server)
        }
        draft.id = serverID
        return server
    }
}

/// 读取当前 ssh-agent 中的密钥数量（ssh-add -l）。
enum AgentKeyProbe {
    static func count() async -> Int? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let path = "/usr/bin/ssh-add"
                guard FileManager.default.isExecutableFile(atPath: path) else {
                    continuation.resume(returning: nil)
                    return
                }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = ["-l"]
                process.standardInput = FileHandle.nullDevice
                let stdoutPipe = Pipe()
                _ = fcntl(stdoutPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
                _ = fcntl(stdoutPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
                let stderrPipe = Pipe()
                _ = fcntl(stderrPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
                _ = fcntl(stderrPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }
                let out = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                _ = ProcessWait.waitForExit(process, timeout: 3.0)
                let text = String(decoding: out, as: UTF8.self)
                let lines = text.split(whereSeparator: \.isNewline)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: lines.count)
                } else if process.terminationStatus == 2 {
                    continuation.resume(returning: 0)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
