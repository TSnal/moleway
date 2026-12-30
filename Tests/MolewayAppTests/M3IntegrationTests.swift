import Foundation
import Darwin
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

private func isRunningState(_ state: TunnelState) -> Bool {
    if case .running = state { return true }
    return false
}

private func isStoppedState(_ state: TunnelState) -> Bool {
    if case .stopped = state { return true }
    return false
}

private func isFailedState(_ state: TunnelState) -> Bool {
    if case .failed = state { return true }
    return false
}

private func askpassPathForTests() throws -> String {
    guard let path = AskpassServer.resolveAskpassExecutablePath() else {
        throw AppTestSupportError.socketSetupFailed(ENOENT)
    }
    return path
}

/// 生成会主动调用 `$SSH_ASKPASS` 并校验输出的假 ssh（绝不连接真实服务器）。
enum M3FakeSSHKind {
    case testConnection
    case tunnel
    case hostKeyChanged
}

@MainActor
private func makeAskpassFakeSSH(
    directory: URL,
    kind: M3FakeSSHKind,
    prompts: [String],
    expectedAnswers: [String],
    argsDump: URL,
    envDump: URL,
    name: String = "fake-ssh-askpass.sh"
) throws -> URL {
    let scriptURL = directory.appendingPathComponent(name)
    let escape: (String) -> String = { $0.replacingOccurrences(of: "'", with: "'\\''") }
    var lines: [String] = ["#!/bin/sh"]
    if kind == .hostKeyChanged {
        lines.append("echo \"REMOTE HOST IDENTIFICATION HAS CHANGED!\" >&2")
        lines.append("echo \"Host key verification failed.\" >&2")
        lines.append("exit 255")
    } else {
        lines.append("printf '%s\\n' \"$@\" > '\(escape(argsDump.path))'")
        lines.append("env > '\(escape(envDump.path))'")
        lines.append("spec=\"\"")
        lines.append("while [ $# -gt 0 ]; do")
        lines.append("  case \"$1\" in")
        lines.append("    -L) spec=\"$2\"; shift 2 ;;")
        lines.append("    *) shift ;;")
        lines.append("  esac")
        lines.append("done")
        for (index, prompt) in prompts.enumerated() {
            let expected = index < expectedAnswers.count ? expectedAnswers[index] : ""
            lines.append("ans=$(\"$SSH_ASKPASS\" '\(escape(prompt))')")
            lines.append("ask_rc=$?")
            lines.append("if [ $ask_rc -ne 0 ]; then echo 'fake ssh: askpass rejected' >&2; exit 41; fi")
            lines.append("if [ \"$ans\" != '\(escape(expected))' ]; then echo 'fake ssh: askpass answer mismatch' >&2; exit 43; fi")
        }
        if kind == .tunnel {
            lines.append("if [ -z \"$spec\" ]; then echo 'fake ssh: missing -L' >&2; exit 2; fi")
            lines.append("bind_part=\"${spec%%:*}\"")
            lines.append("rest=\"${spec#*:}\"")
            lines.append("local_port=\"${rest%%:*}\"")
            lines.append("bind_part=\"${bind_part#[}\"")
            lines.append("bind_part=\"${bind_part%]}\"")
            lines.append("echo \"Local forwarding listening on $bind_part port $local_port.\" >&2")
            lines.append("exec /usr/bin/nc -lk \"$bind_part\" \"$local_port\"")
        } else {
            lines.append("echo \"connection ok\" >&2")
            lines.append("exit 0")
        }
    }
    try lines.joined(separator: "\n").write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    return scriptURL
}

@MainActor
private func makeAskpassModel(
    directory: URL,
    sshPath: String,
    keychain: KeychainStoring,
    alerts: AlertRecorder? = nil
) throws -> AppModel {
    let store = ConfigStore(fileURL: directory.appendingPathComponent("config.json"))
    return AppModel(
        configStore: store,
        dataDirectory: directory,
        keychain: keychain,
        sshPath: sshPath,
        alertPresenter: alerts.map { recorder in { alert in recorder.alerts.append(alert) } },
        singleInstanceLockEnabled: true,
        autoStartOnLaunch: false,
        askpassPath: try askpassPathForTests(),
        askpassSocketDirectory: appPackageRootURL.appendingPathComponent(".test-tmp", isDirectory: true)
    )
}

@Suite("M3 认证与 SSH config 导入")
@MainActor
struct M3IntegrationTests {
    @Test func passwordTestConnectionAutoFillsFromKeychainWithoutPasswordLeak() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let secret = "test-autofill-secret-123"
        let keychain = InMemoryKeychain(initial: ["ref-auto": secret])
        let argsDump = dir.appendingPathComponent("args.txt")
        let envDump = dir.appendingPathComponent("env.txt")
        let script = try makeAskpassFakeSSH(
            directory: dir,
            kind: .testConnection,
            prompts: ["tester@192.0.2.10's password: "],
            expectedAnswers: [secret],
            argsDump: argsDump,
            envDump: envDump
        )
        let model = try makeAskpassModel(directory: dir, sshPath: script.path, keychain: keychain)
        model.addServer(makeAppServer(
            id: "s-pw",
            user: "tester",
            auth: AuthConfig(type: .password, keychainRef: "ref-auto")
        ))
        var promptCount = 0
        model.credentialPromptHandler = { _, completion in
            promptCount += 1
            completion(CredentialPromptResult(approved: true, response: "wrong"))
        }

        let result = await model.testServer(id: "s-pw")
        #expect(result?.success == true)
        #expect(promptCount == 0)
        #expect(model.testResults["s-pw"]?.success == true)

        let argsText = try String(contentsOf: argsDump, encoding: .utf8)
        let envText = try String(contentsOf: envDump, encoding: .utf8)
        #expect(!argsText.contains(secret))
        #expect(!envText.contains(secret))
        #expect(argsText.contains("StrictHostKeyChecking=ask"))
        let diagnostics = model.diagnosticsText(includeSSHVersion: false)
        #expect(!diagnostics.contains(secret))
        #expect(!model.events.map(\.detail).joined().contains(secret))
        let rawConfig = try String(contentsOf: dir.appendingPathComponent("config.json"), encoding: .utf8)
        #expect(!rawConfig.contains(secret))
        #expect(rawConfig.contains("ref-auto"))
    }

    @Test func passwordTestConnectionManualPromptStoresKeychainAndUpdatesServer() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let secret = "test-manual-secret-456"
        let keychain = InMemoryKeychain()
        let argsDump = dir.appendingPathComponent("manual-args.txt")
        let envDump = dir.appendingPathComponent("manual-env.txt")
        let script = try makeAskpassFakeSSH(
            directory: dir,
            kind: .testConnection,
            prompts: ["alice@192.0.2.30's password: "],
            expectedAnswers: [secret],
            argsDump: argsDump,
            envDump: envDump
        )
        let model = try makeAskpassModel(directory: dir, sshPath: script.path, keychain: keychain)
        model.addServer(makeAppServer(
            id: "s-manual",
            host: "192.0.2.30",
            user: "alice",
            auth: AuthConfig(type: .password, keychainRef: nil)
        ))
        var requests: [CredentialPromptRequest] = []
        model.credentialPromptHandler = { request, completion in
            requests.append(request)
            completion(CredentialPromptResult(approved: true, response: secret, storeInKeychain: true))
        }

        let result = await model.testServer(id: "s-manual")
        #expect(result?.success == true)
        #expect(requests.count == 1)
        #expect(requests.first?.authType == .password)
        #expect(requests.first?.allowsKeychainStorage == true)
        #expect(requests.first?.isRetry == false)
        let updatedServer = try #require(model.config.server(withID: "s-manual"))
        let ref = try #require(updatedServer.auth.keychainRef)
        #expect(!ref.isEmpty)
        #expect(try keychain.password(for: ref) == secret)
        #expect(!(try String(contentsOf: argsDump, encoding: .utf8)).contains(secret))
        #expect(!(try String(contentsOf: envDump, encoding: .utf8)).contains(secret))
        #expect(!(try String(contentsOf: dir.appendingPathComponent("config.json"), encoding: .utf8)).contains(secret))

        // 下一次测试连接直接使用刚保存的钥匙串凭据，不再弹窗。
        let second = await model.testServer(id: "s-manual")
        #expect(second?.success == true)
        #expect(requests.count == 1)
    }

    @Test func tunnelStartAutoFillsAndManualPromptStoresCredential() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }

        // 1) 钥匙串自动填充：隧道进入 running。
        let autoSecret = "tunnel-auto-secret-789"
        let autoKeychain = InMemoryKeychain(initial: ["ref-tunnel": autoSecret])
        let autoArgs = dir.appendingPathComponent("tunnel-args.txt")
        let autoEnv = dir.appendingPathComponent("tunnel-env.txt")
        let autoScript = try makeAskpassFakeSSH(
            directory: dir,
            kind: .tunnel,
            prompts: ["tester@192.0.2.10's password: "],
            expectedAnswers: [autoSecret],
            argsDump: autoArgs,
            envDump: autoEnv,
            name: "tunnel-ssh.sh"
        )
        let autoModel = try makeAskpassModel(directory: dir.appendingPathComponent("auto"), sshPath: autoScript.path, keychain: autoKeychain)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("auto"), withIntermediateDirectories: true)
        autoModel.addServer(makeAppServer(id: "s-auto", auth: AuthConfig(type: .password, keychainRef: "ref-tunnel")))
        let port = try findFreeAppPort()
        let autoTunnel = makeAppTunnel(id: "t-auto", serverId: "s-auto", localPort: port)
        autoModel.addTunnel(autoTunnel)
        autoModel.credentialPromptHandler = { _, completion in
            completion(CredentialPromptResult(approved: false))
        }
        autoModel.startTunnel(id: "t-auto")
        #expect(await waitUntilAsync(timeout: 5) { isRunningState(autoModel.state(for: "t-auto")) })
        #expect(!(try String(contentsOf: autoArgs, encoding: .utf8)).contains(autoSecret))
        #expect(!(try String(contentsOf: autoEnv, encoding: .utf8)).contains(autoSecret))
        #expect(!(autoModel.tunnelLogs["t-auto"] ?? "").contains(autoSecret))
        #expect(!autoModel.diagnosticsText(includeSSHVersion: false).contains(autoSecret))
        autoModel.stopAllAndWait(timeout: 2.5)
        #expect(await waitUntilAsync(timeout: 3) { isStoppedState(autoModel.state(for: "t-auto")) })
        let checker = PortChecker()
        #expect(await waitUntilAsync(timeout: 3) { !checker.isListening(address: "127.0.0.1", port: port) })

        // 2) 手动 D-4 输入并保存：隧道进入 running 且更新 server.auth.keychainRef。
        let manualSecret = "tunnel-manual-secret-321"
        let manualKeychain = InMemoryKeychain()
        let manualArgs = dir.appendingPathComponent("manual-tunnel-args.txt")
        let manualEnv = dir.appendingPathComponent("manual-tunnel-env.txt")
        let manualScript = try makeAskpassFakeSSH(
            directory: dir,
            kind: .tunnel,
            prompts: ["tester@192.0.2.31's password: "],
            expectedAnswers: [manualSecret],
            argsDump: manualArgs,
            envDump: manualEnv,
            name: "manual-tunnel-ssh.sh"
        )
        let manualDir = dir.appendingPathComponent("manual")
        try FileManager.default.createDirectory(at: manualDir, withIntermediateDirectories: true)
        let manualModel = try makeAskpassModel(directory: manualDir, sshPath: manualScript.path, keychain: manualKeychain)
        manualModel.addServer(makeAppServer(
            id: "s-manual-tunnel",
            host: "192.0.2.31",
            user: "tester",
            auth: AuthConfig(type: .password, keychainRef: nil)
        ))
        let manualPort = try findFreeAppPort()
        let manualTunnel = makeAppTunnel(id: "t-manual", serverId: "s-manual-tunnel", localPort: manualPort)
        manualModel.addTunnel(manualTunnel)
        var promptCount = 0
        manualModel.credentialPromptHandler = { request, completion in
            promptCount += 1
            #expect(request.isRetry == false)
            completion(CredentialPromptResult(approved: true, response: manualSecret, storeInKeychain: true))
        }
        manualModel.startTunnel(id: "t-manual")
        #expect(await waitUntilAsync(timeout: 5) { isRunningState(manualModel.state(for: "t-manual")) })
        #expect(promptCount == 1)
        #expect(await waitUntilAsync(timeout: 3) { manualModel.config.server(withID: "s-manual-tunnel")?.auth.keychainRef != nil })
        let newRef = try #require(manualModel.config.server(withID: "s-manual-tunnel")?.auth.keychainRef)
        #expect(try manualKeychain.password(for: newRef) == manualSecret)
        #expect(!(try String(contentsOf: manualArgs, encoding: .utf8)).contains(manualSecret))
        #expect(!(try String(contentsOf: manualEnv, encoding: .utf8)).contains(manualSecret))
        #expect(!(manualModel.tunnelLogs["t-manual"] ?? "").contains(manualSecret))
        manualModel.stopAllAndWait(timeout: 2.5)
    }

    @Test func hostKeyPromptTrustCancelAndChangedAlert() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let hostPrompt = "The authenticity of host '192.0.2.10 (192.0.2.10)' can't be established.\nED25519 key fingerprint is SHA256:hostkeyfingerprint.\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "
        let argsDump = dir.appendingPathComponent("host-args.txt")
        let envDump = dir.appendingPathComponent("host-env.txt")
        let trustScript = try makeAskpassFakeSSH(
            directory: dir,
            kind: .testConnection,
            prompts: [hostPrompt],
            expectedAnswers: ["yes"],
            argsDump: argsDump,
            envDump: envDump,
            name: "trust-ssh.sh"
        )

        // D-3 信任并继续：ssh 收到 yes 并成功。
        let trustDir = dir.appendingPathComponent("trust")
        try FileManager.default.createDirectory(at: trustDir, withIntermediateDirectories: true)
        let trustModel = try makeAskpassModel(directory: trustDir, sshPath: trustScript.path, keychain: InMemoryKeychain())
        trustModel.addServer(makeAppServer(id: "s-host"))
        var hostRequests: [HostKeyPromptRequest] = []
        trustModel.hostKeyPromptHandler = { request, completion in
            hostRequests.append(request)
            completion(true)
        }
        let trustResult = await trustModel.testServer(id: "s-host")
        #expect(trustResult?.success == true)
        #expect(hostRequests.count == 1)
        #expect(hostRequests.first?.host == "192.0.2.10")
        #expect(hostRequests.first?.fingerprint == "SHA256:hostkeyfingerprint")

        // D-3 取消：askpass 退出非 0，ssh 中止。
        let cancelDir = dir.appendingPathComponent("cancel")
        try FileManager.default.createDirectory(at: cancelDir, withIntermediateDirectories: true)
        let cancelModel = try makeAskpassModel(directory: cancelDir, sshPath: trustScript.path, keychain: InMemoryKeychain())
        cancelModel.addServer(makeAppServer(id: "s-host"))
        var cancelCalled = false
        cancelModel.hostKeyPromptHandler = { _, completion in
            cancelCalled = true
            completion(false)
        }
        let cancelResult = await cancelModel.testServer(id: "s-host")
        #expect(cancelResult?.success == false)
        #expect(cancelCalled)

        // hostKeyFailed：清晰提示指纹变更风险，不自动忽略。
        let changedDir = dir.appendingPathComponent("changed")
        try FileManager.default.createDirectory(at: changedDir, withIntermediateDirectories: true)
        let changedScript = try makeAskpassFakeSSH(
            directory: dir,
            kind: .hostKeyChanged,
            prompts: [],
            expectedAnswers: [],
            argsDump: dir.appendingPathComponent("changed-args.txt"),
            envDump: dir.appendingPathComponent("changed-env.txt"),
            name: "changed-ssh.sh"
        )
        let alerts = AlertRecorder()
        let changedModel = try makeAskpassModel(directory: changedDir, sshPath: changedScript.path, keychain: InMemoryKeychain(), alerts: alerts)
        changedModel.addServer(makeAppServer(id: "s-changed", host: "192.0.2.99"))
        let changedResult = await changedModel.testServer(id: "s-changed")
        #expect(changedResult?.success == false)
        #expect(changedResult?.failureKind == .hostKeyFailed)
        #expect(alerts.alerts.contains { alert in
            if case let .hostKeyChanged(serverName, host, detail) = alert.kind {
                return serverName == "测试服务器" && host == "192.0.2.99" && detail.contains("主机密钥校验失败")
            }
            return false
        })
        #expect(alerts.alerts.last?.actions.map(\.actionID) == ["ok"])

        // 隧道启动遇到主机密钥变更同样进入 failed 并弹窗，不触发自动重连。
        let tunnelDir = dir.appendingPathComponent("tunnel-changed")
        try FileManager.default.createDirectory(at: tunnelDir, withIntermediateDirectories: true)
        let tunnelAlerts = AlertRecorder()
        let tunnelModel = try makeAskpassModel(directory: tunnelDir, sshPath: changedScript.path, keychain: InMemoryKeychain(), alerts: tunnelAlerts)
        tunnelModel.addServer(makeAppServer(id: "s-changed", host: "192.0.2.99"))
        let port = try findFreeAppPort()
        let tunnel = makeAppTunnel(id: "t-changed", serverId: "s-changed", localPort: port)
        tunnelModel.addTunnel(tunnel)
        tunnelModel.startTunnel(id: "t-changed")
        #expect(await waitUntilAsync(timeout: 5) { isFailedState(tunnelModel.state(for: "t-changed")) })
        #expect(tunnelAlerts.alerts.contains { alert in
            if case .hostKeyChanged = alert.kind { return true }
            return false
        })
        tunnelModel.stopAllAndWait(timeout: 2.5)
    }

    @Test func sshConfigPreviewDuplicateAndImportLinksJumpHost() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let configURL = dir.appendingPathComponent("ssh_config")
        let content = """
        # sample
        Host bastion
            HostName bastion.example.com
            User ops

        Host prod
            HostName 10.0.0.5
            User deploy
            Port 2222
            IdentityFile ~/.ssh/id_ed25519
            ProxyJump bastion
            ServerAliveInterval 45
            Compression yes

        Host *
            User ignored
        """
        try content.write(to: configURL, atomically: true, encoding: .utf8)
        let modelDir = dir.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let model = try makeAskpassModel(directory: modelDir, sshPath: "/usr/bin/ssh", keychain: InMemoryKeychain())
        let items = try model.previewSSHConfig(path: configURL.path)
        #expect(items.map(\.host.alias) == ["bastion", "prod"])
        #expect(items.allSatisfy { !$0.isDuplicate })

        let imported = model.importSSHConfigHosts(items.map(\.host), group: "导入")
        #expect(imported.count == 2)
        let bastion = try #require(imported.first { $0.name == "bastion" })
        let prod = try #require(imported.first { $0.name == "prod" })
        #expect(prod.group == "导入")
        #expect(prod.host == "10.0.0.5")
        #expect(prod.port == 2222)
        #expect(prod.user == "deploy")
        #expect(prod.auth.type == .key)
        #expect(prod.auth.keyPath == (NSString(string: "~/.ssh/id_ed25519").expandingTildeInPath))
        #expect(prod.jumpHostId == bastion.id)
        #expect(prod.options.serverAliveInterval == 45)
        #expect(prod.options.compression == true)
        #expect(bastion.auth.type == .agent)
        #expect(model.config.servers.count == 2)

        // 再次预览提示重复。
        let secondPreview = try model.previewSSHConfig(path: configURL.path)
        #expect(secondPreview.allSatisfy { $0.isDuplicate })
        #expect(secondPreview.first { $0.host.alias == "prod" }?.duplicateServerName == "prod")
    }
}
