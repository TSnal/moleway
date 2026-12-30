import Foundation
import Darwin
import Testing
@testable import MolewayCore

private final class TestKeychain: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String]

    init(_ initial: [String: String] = [:]) {
        self.storage = initial
    }

    func setPassword(_ password: String, for reference: String) throws {
        lock.lock()
        storage[reference] = password
        lock.unlock()
    }

    func password(for reference: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[reference]
    }

    func deletePassword(for reference: String) throws {
        lock.lock()
        storage.removeValue(forKey: reference)
        lock.unlock()
    }

    func snapshot() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private func askpassExecutable() throws -> String {
    guard let path = AskpassServer.resolveAskpassExecutablePath(),
          FileManager.default.isExecutableFile(atPath: path) else {
        throw TestSupportError.socketSetupFailed(ENOENT)
    }
    return path
}

private func runProcess(
    executable: String,
    arguments: [String],
    environment: [String: String],
    timeout: TimeInterval = 5
) throws -> (status: Int32, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    var merged = ProcessInfo.processInfo.environment
    for (key, value) in environment { merged[key] = value }
    process.environment = merged
    process.standardInput = FileHandle.nullDevice
    let outPipe = Pipe()
    let errPipe = Pipe()
    _ = fcntl(outPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
    _ = fcntl(outPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
    _ = fcntl(errPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
    _ = fcntl(errPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
    process.standardOutput = outPipe
    process.standardError = errPipe
    try process.run()
    _ = ProcessWait.waitForExit(process, timeout: timeout)
    if process.isRunning {
        process.terminate()
        _ = ProcessWait.waitForExit(process, timeout: 1)
    }
    let out = outPipe.fileHandleForReading.readDataToEndOfFile()
    let err = errPipe.fileHandleForReading.readDataToEndOfFile()
    return (
        process.terminationStatus,
        String(decoding: out, as: UTF8.self),
        String(decoding: err, as: UTF8.self)
    )
}

/// 生成主动调用 `$SSH_ASKPASS` 的假 ssh 脚本；记录环境变量与参数用于检查密码不泄露。
private func makeAskpassFakeSSH(
    directory: URL,
    prompts: [String],
    outputFile: URL,
    envDump: URL,
    argsDump: URL,
    name: String = "fake-ssh.sh"
) throws -> URL {
    let scriptURL = directory.appendingPathComponent(name)
    let escape: (String) -> String = { $0.replacingOccurrences(of: "'", with: "'\\''") }
    var lines: [String] = ["#!/bin/sh", "set -u"]
    lines.append("printf '%s\\n' \"$@\" > '\(escape(argsDump.path))'")
    lines.append("env > '\(escape(envDump.path))'")
    lines.append(": > '\(escape(outputFile.path))'")
    for (index, prompt) in prompts.enumerated() {
        lines.append("ans=$(\"$SSH_ASKPASS\" '\(escape(prompt))')")
        lines.append("rc=$?")
        lines.append("printf '%s\\n---\\n' \"$ans\" >> '\(escape(outputFile.path))'")
        lines.append("if [ $rc -ne 0 ]; then exit 17; fi")
        lines.append("if [ \(index) -eq 0 ]; then last=\"$ans\"; fi")
    }
    lines.append("printf 'LAST=%s\\n' \"$last\" >> '\(escape(outputFile.path))'")
    lines.append("exit 0")
    try lines.joined(separator: "\n").write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    return scriptURL
}

@Suite("AskpassServer 与 moleway-askpass")
struct M3AskpassTests {
    @Test func hostKeyPromptTrustAndCancelThroughFakeSSH() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let keychain = TestKeychain()
        let approvedBox = LockedBox<Bool>(true)
        let requestBox = LockedBox<[HostKeyPromptRequest]>([])
        let server = makeServer(
            host: "192.0.2.10",
            user: "tester",
            auth: AuthConfig(type: .agent)
        )
        let config = AskpassConfiguration(
            keychain: keychain,
            askpassPath: try askpassExecutable(),
            socketDirectory: packageRootURL.appendingPathComponent(".test-tmp", isDirectory: true),
            hostKeyPrompt: { request, completion in
                _ = requestBox.withLock { $0.append(request) }
                completion(approvedBox.withLock { $0 })
            }
        )
        let askpass = try AskpassServer(server: server, configuration: config)
        defer { askpass.stop() }

        let out = dir.appendingPathComponent("out.txt")
        let envDump = dir.appendingPathComponent("env.txt")
        let argsDump = dir.appendingPathComponent("args.txt")
        let prompt = "The authenticity of host '192.0.2.10 (192.0.2.10)' can't be established.\nED25519 key fingerprint is SHA256:abcdef123456.\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "
        let script = try makeAskpassFakeSSH(directory: dir, prompts: [prompt], outputFile: out, envDump: envDump, argsDump: argsDump)

        let result = try runProcess(executable: script.path, arguments: ["-N"], environment: askpass.environment)
        #expect(result.status == 0)
        let output = try String(contentsOf: out, encoding: .utf8)
        #expect(output.contains("yes"))
        let request = requestBox.withLock { $0.first }
        #expect(request?.host == "192.0.2.10")
        #expect(request?.fingerprint == "SHA256:abcdef123456")
        #expect(request?.serverID == server.id)

        // 取消：askpass 退出非 0，假 ssh 中止。
        approvedBox.withLock { $0 = false }
        let cancelResult = try runProcess(executable: script.path, arguments: ["-N"], environment: askpass.environment)
        #expect(cancelResult.status == 17)
        #expect(requestBox.withLock { $0.count } == 2)
    }

    @Test func passwordAutoFillThenSecondPromptFallsBackToD4AndUpdatesKeychain() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let keychain = TestKeychain(["ref-1": "old-secret-pw"])
        let promptRequests = LockedBox<[CredentialPromptRequest]>([])
        let authUpdates = LockedBox<[AuthConfig]>([])
        let server = makeServer(
            host: "192.0.2.10",
            user: "tester",
            auth: AuthConfig(type: .password, keychainRef: "ref-1")
        )
        let config = AskpassConfiguration(
            keychain: keychain,
            askpassPath: try askpassExecutable(),
            socketDirectory: packageRootURL.appendingPathComponent(".test-tmp", isDirectory: true),
            credentialPrompt: { request, completion in
                _ = promptRequests.withLock { $0.append(request) }
                completion(CredentialPromptResult(
                    approved: true,
                    response: "new-secret-pw",
                    storeInKeychain: true
                ))
            },
            onAuthUpdated: { _, auth in
                _ = authUpdates.withLock { $0.append(auth) }
            }
        )
        let askpass = try AskpassServer(server: server, configuration: config)
        defer { askpass.stop() }

        let socketMode = try FileManager.default.attributesOfItem(atPath: askpass.socketPath)[.posixPermissions] as? Int
        #expect((socketMode ?? 0) & 0o777 == 0o600)
        #expect(askpass.environment["SSH_ASKPASS"] == askpass.askpassPath)
        #expect(askpass.environment["SSH_ASKPASS_REQUIRE"] == "force")
        #expect(askpass.environment["DISPLAY"] == "moleway:0")
        #expect(!askpass.environment.values.contains { $0.contains("old-secret-pw") || $0.contains("new-secret-pw") })

        let out = dir.appendingPathComponent("out.txt")
        let envDump = dir.appendingPathComponent("env.txt")
        let argsDump = dir.appendingPathComponent("args.txt")
        let script = try makeAskpassFakeSSH(
            directory: dir,
            prompts: ["tester@192.0.2.10's password: "],
            outputFile: out,
            envDump: envDump,
            argsDump: argsDump
        )

        // 第一次：钥匙串自动填充，不弹 D-4。
        let first = try runProcess(executable: script.path, arguments: ["-N"], environment: askpass.environment)
        #expect(first.status == 0)
        #expect(try String(contentsOf: out, encoding: .utf8).contains("old-secret-pw"))
        #expect(promptRequests.withLock { $0.isEmpty })

        // 第二次：同一连接再次要求密码，改弹 D-4 并更新钥匙串。
        let second = try runProcess(executable: script.path, arguments: ["-N"], environment: askpass.environment)
        #expect(second.status == 0)
        let secondOutput = try String(contentsOf: out, encoding: .utf8)
        #expect(secondOutput.contains("new-secret-pw"))
        let requests = promptRequests.withLock { $0 }
        #expect(requests.count == 1)
        #expect(requests.first?.isRetry == true)
        #expect(requests.first?.allowsKeychainStorage == true)
        #expect(requests.first?.authType == .password)
        #expect(keychain.snapshot()["ref-1"] == "new-secret-pw")
        #expect(authUpdates.withLock { $0.last?.keychainRef } == "ref-1")

        // 密码不出现在子进程环境/命令行参数中。
        let envText = try String(contentsOf: envDump, encoding: .utf8)
        let argsText = try String(contentsOf: argsDump, encoding: .utf8)
        #expect(!envText.contains("old-secret-pw"))
        #expect(!envText.contains("new-secret-pw"))
        #expect(!argsText.contains("old-secret-pw"))
        #expect(!argsText.contains("new-secret-pw"))

        askpass.stop()
        #expect(!FileManager.default.fileExists(atPath: askpass.socketPath))
    }

    @Test func manualCredentialCreatesKeychainRefAndKeyboardInteractiveIsNotStored() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let keychain = TestKeychain()
        let authUpdates = LockedBox<[AuthConfig]>([])
        let passwordServer = makeServer(
            id: "pw-server",
            host: "192.0.2.20",
            user: "alice",
            auth: AuthConfig(type: .password, keychainRef: nil)
        )
        let passwordConfig = AskpassConfiguration(
            keychain: keychain,
            askpassPath: try askpassExecutable(),
            socketDirectory: packageRootURL.appendingPathComponent(".test-tmp", isDirectory: true),
            credentialPrompt: { _, completion in
                completion(CredentialPromptResult(approved: true, response: "manual-secret", storeInKeychain: true))
            },
            onAuthUpdated: { _, auth in
                _ = authUpdates.withLock { $0.append(auth) }
            }
        )
        let passwordAskpass = try AskpassServer(server: passwordServer, configuration: passwordConfig)
        defer { passwordAskpass.stop() }

        let out = dir.appendingPathComponent("manual-out.txt")
        let envDump = dir.appendingPathComponent("manual-env.txt")
        let argsDump = dir.appendingPathComponent("manual-args.txt")
        let passwordScript = try makeAskpassFakeSSH(
            directory: dir,
            prompts: ["alice@192.0.2.20's password: "],
            outputFile: out,
            envDump: envDump,
            argsDump: argsDump,
            name: "manual-ssh.sh"
        )
        let manual = try runProcess(executable: passwordScript.path, arguments: [], environment: passwordAskpass.environment)
        #expect(manual.status == 0)
        #expect(try String(contentsOf: out, encoding: .utf8).contains("manual-secret"))
        let newRef = authUpdates.withLock { $0.last?.keychainRef }
        #expect(newRef != nil && !(newRef ?? "").isEmpty)
        #expect(keychain.snapshot()[newRef ?? ""] == "manual-secret")
        #expect(!(try String(contentsOf: envDump, encoding: .utf8)).contains("manual-secret"))
        #expect(!(try String(contentsOf: argsDump, encoding: .utf8)).contains("manual-secret"))

        // 键盘交互验证码：不显示存入钥匙串选项，也不写钥匙串。
        let otpKeychain = TestKeychain()
        let otpRequests = LockedBox<[CredentialPromptRequest]>([])
        let otpServer = makeServer(
            id: "otp-server",
            host: "192.0.2.21",
            user: "bob",
            auth: AuthConfig(type: .keyboardInteractive, keychainRef: nil)
        )
        let otpConfig = AskpassConfiguration(
            keychain: otpKeychain,
            askpassPath: try askpassExecutable(),
            socketDirectory: packageRootURL.appendingPathComponent(".test-tmp", isDirectory: true),
            credentialPrompt: { request, completion in
                _ = otpRequests.withLock { $0.append(request) }
                completion(CredentialPromptResult(approved: true, response: "123456", storeInKeychain: true))
            }
        )
        let otpAskpass = try AskpassServer(server: otpServer, configuration: otpConfig)
        defer { otpAskpass.stop() }
        let otpOut = dir.appendingPathComponent("otp-out.txt")
        let otpScript = try makeAskpassFakeSSH(
            directory: dir,
            prompts: ["Verification code: "],
            outputFile: otpOut,
            envDump: dir.appendingPathComponent("otp-env.txt"),
            argsDump: dir.appendingPathComponent("otp-args.txt"),
            name: "otp-ssh.sh"
        )
        let otpResult = try runProcess(executable: otpScript.path, arguments: [], environment: otpAskpass.environment)
        #expect(otpResult.status == 0)
        #expect(try String(contentsOf: otpOut, encoding: .utf8).contains("123456"))
        #expect(otpRequests.withLock { $0.first?.allowsKeychainStorage } == false)
        #expect(otpKeychain.snapshot().isEmpty)
    }

    @Test func invalidTokenRejected() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let keychain = TestKeychain()
        let called = LockedBox<Bool>(false)
        let server = makeServer(auth: AuthConfig(type: .password, keychainRef: nil))
        let config = AskpassConfiguration(
            keychain: keychain,
            askpassPath: try askpassExecutable(),
            socketDirectory: packageRootURL.appendingPathComponent(".test-tmp", isDirectory: true),
            credentialPrompt: { _, completion in
                called.withLock { $0 = true }
                completion(.init(approved: true, response: "should-not-return"))
            }
        )
        let askpass = try AskpassServer(server: server, configuration: config)
        defer { askpass.stop() }
        var badEnvironment = askpass.environment
        badEnvironment["MOLEWAY_ASKPASS_TOKEN"] = "wrong-token"
        let result = try runProcess(
            executable: askpass.askpassPath,
            arguments: ["Password: "],
            environment: badEnvironment
        )
        #expect(result.status != 0)
        #expect(!called.withLock { $0 })
    }

    @Test func tunnelRunnerInjectsEnvironmentOnlyWhenProvided() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let marker = dir.appendingPathComponent("env-value.txt")
        let script = dir.appendingPathComponent("env-ssh.sh")
        let content = """
        #!/bin/sh
        printf '%s' "$MOLEWAY_TEST_ENV" > '\(marker.path)'
        exit 0
        """
        try content.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let runner = TunnelRunner(sshPath: script.path)
        let exited = DispatchSemaphore(value: 0)
        _ = try runner.start(
            arguments: [],
            environment: ["MOLEWAY_TEST_ENV": "injected-value"]
        ) { _, _ in
            exited.signal()
        }
        #expect(exited.wait(timeout: .now() + 5) == .success)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "injected-value")
    }
}
