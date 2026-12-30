import Foundation
import Darwin
import MolewayCore

// MARK: - 参数与路径解析

struct CLIOptions {
    var configURL: URL
    var sshPath: String
    var remaining: [String]
}

func parseOptions() -> CLIOptions {
    let args = Array(CommandLine.arguments.dropFirst())
    var configPath: String?
    var sshPath: String?
    var remaining: [String] = []

    var index = 0
    while index < args.count {
        let arg = args[index]
        if arg == "--config", index + 1 < args.count {
            configPath = args[index + 1]
            index += 2
        } else if arg == "--ssh", index + 1 < args.count {
            sshPath = args[index + 1]
            index += 2
        } else {
            remaining.append(arg)
            index += 1
        }
    }

    let env = ProcessInfo.processInfo.environment
    let resolvedConfigPath = configPath
        ?? env["MOLEWAY_CONFIG_PATH"]
        ?? ConfigStore.defaultConfigURL.path
    let resolvedSSHPath = sshPath
        ?? env["MOLEWAY_SSH_PATH"]
        ?? "/usr/bin/ssh"

    return CLIOptions(
        configURL: URL(fileURLWithPath: (resolvedConfigPath as NSString).expandingTildeInPath),
        sshPath: resolvedSSHPath,
        remaining: remaining
    )
}

func printUsage() {
    let text = """
    moleway-cli — Moleway M1 命令行验证工具

    用法:
      moleway-cli [--config <path>] [--ssh <path>] <command> [args...]

    命令:
      check <addr> <port>      检测本地绑定地址+端口是否可用
      ifaces                   列出本机网卡 IP
      start <tunnelId>         启动隧道(前台运行,直到停止或收到 SIGINT/SIGTERM)
      stop <tunnelId>          停止由 start 启动的隧道
      status [tunnelId]        查看配置中的隧道状态

    可用环境变量:
      MOLEWAY_CONFIG_PATH      覆盖 config.json 路径
      MOLEWAY_SSH_PATH         覆盖 ssh 可执行文件路径
    """
    print(text)
}

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

// MARK: - 运行期 pid 文件

func runtimeDirectory(configURL: URL) -> URL {
    configURL.deletingLastPathComponent().appendingPathComponent("run", isDirectory: true)
}

func pidFileURL(configURL: URL, tunnelID: String) -> URL {
    runtimeDirectory(configURL: configURL).appendingPathComponent("\(tunnelID).pid")
}

func isProcessAlive(_ pid: Int32) -> Bool {
    if kill(pid, 0) != 0 {
        return errno == EPERM
    }
    // kill(pid, 0) 对僵尸进程也会成功，用 ps 排除僵尸态。
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-p", "\(pid)", "-o", "stat="]
    let pipe = Pipe()
    _ = fcntl(pipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
    _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return true }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    _ = ProcessWait.waitForExit(process, timeout: 2.0)
    let stat = String(decoding: data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if stat.isEmpty {
        return false
    }
    return !stat.hasPrefix("Z")
}

func readPID(from url: URL) -> Int32? {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
}

// MARK: - check / ifaces

func runCheck(address: String, portText: String) -> Never {
    guard let port = Int(portText) else {
        fail("无效端口: \(portText)", code: 64)
    }
    let checker = PortChecker()
    let result = checker.check(address: address, port: port)
    switch result {
    case .available:
        print("\(address):\(port) 可用")
        exit(0)
    case let .inUse(pid, name):
        let processText: String
        if let name, let pid {
            processText = "进程: \(name) (PID \(pid))"
        } else if let pid {
            processText = "PID \(pid)"
        } else if let name {
            processText = "进程: \(name)"
        } else {
            processText = "占用者未知"
        }
        print("\(address):\(port) 被占用 —— \(processText)")
        exit(2)
    case .privileged:
        print("\(address):\(port) 为特权端口(<1024),需要管理员权限")
        exit(3)
    case .addressUnavailable:
        fail("地址不在本机网卡上: \(address)", code: 3)
    case let .invalidAddress(message):
        print("\(address):\(port) 无效 —— \(message)")
        exit(3)
    }
}

func runIfaces() -> Never {
    let interfaces = PortChecker.enumerateInterfaces()
    if interfaces.isEmpty {
        print("未枚举到网卡地址")
    } else {
        for item in interfaces {
            let loopbackMark = item.isLoopback ? " (loopback)" : ""
            print("\(item.interfaceName)\t\(item.address)\t\(item.family.rawValue)\(loopbackMark)")
        }
    }
    exit(0)
}

// MARK: - start / stop / status

func loadConfigOrFail(_ configURL: URL) -> Config {
    let store = ConfigStore(fileURL: configURL)
    do {
        return try store.load()
    } catch {
        fail("读取配置失败(\(configURL.path)): \(error.localizedDescription)")
    }
}

func resolveTunnel(tunnelID: String, config: Config) -> (Tunnel, Server, [Server]) {
    guard let tunnel = config.tunnel(withID: tunnelID) else {
        fail("找不到隧道: \(tunnelID)")
    }
    guard let server = config.server(withID: tunnel.serverId) else {
        fail("找不到隧道所属服务器: \(tunnel.serverId)")
    }
    do {
        let jumpHosts = try SSHArguments.jumpHosts(for: server, in: config)
        return (tunnel, server, jumpHosts)
    } catch {
        fail("解析跳板机失败: \(error.localizedDescription)")
    }
}

func runStart(tunnelID: String, configURL: URL, sshPath: String) -> Never {
    let config = loadConfigOrFail(configURL)
    let (tunnel, server, jumpHosts) = resolveTunnel(tunnelID: tunnelID, config: config)

    let runDir = runtimeDirectory(configURL: configURL)
    do {
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
    } catch {
        fail("创建运行目录失败: \(error.localizedDescription)")
    }

    let pidURL = pidFileURL(configURL: configURL, tunnelID: tunnelID)
    if let existing = readPID(from: pidURL), isProcessAlive(existing) {
        fail("隧道 \(tunnelID) 已在运行(PID \(existing))")
    }
    try? FileManager.default.removeItem(at: pidURL)
    do {
        try "\(getpid())\n".write(to: pidURL, atomically: true, encoding: .utf8)
    } catch {
        fail("写入 pid 文件失败: \(error.localizedDescription)")
    }
    var cleanedPIDFile = false
    func cleanupPIDFile() {
        if !cleanedPIDFile {
            cleanedPIDFile = true
            try? FileManager.default.removeItem(at: pidURL)
        }
    }
    defer { cleanupPIDFile() }

    let lock = NSLock()
    var pendingStates: [TunnelState] = []
    var pendingStop = false
    let eventSemaphore = DispatchSemaphore(value: 0)

    let manager = TunnelManager(
        tunnel: tunnel,
        server: server,
        jumpHosts: jumpHosts,
        sshPath: sshPath,
        onStateChange: { state in
            lock.lock()
            pendingStates.append(state)
            lock.unlock()
            eventSemaphore.signal()
        }
    )

    // 信号处理：SIGINT/SIGTERM 走正常 stop 流程，避免遗留 ssh 子进程。
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let signalQueue = DispatchQueue(label: "com.moleway.cli.signal")
    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
    let onSignal: () -> Void = {
        lock.lock()
        pendingStop = true
        lock.unlock()
        eventSemaphore.signal()
    }
    intSource.setEventHandler(handler: onSignal)
    termSource.setEventHandler(handler: onSignal)
    intSource.resume()
    termSource.resume()

    print("启动隧道 \(tunnel.name) (\(tunnel.bindAddress):\(tunnel.localPort)) ...")
    manager.start()

    var announcedRunning = false
    var terminating = false
    var exitCode: Int32 = 0
    var finished = false

    while !finished {
        eventSemaphore.wait()

        var stopNow = false
        var states: [TunnelState] = []
        lock.lock()
        if pendingStop {
            pendingStop = false
            stopNow = true
        }
        states = pendingStates
        pendingStates.removeAll()
        lock.unlock()

        if stopNow && !terminating {
            terminating = true
            print("收到停止信号,正在停止...")
            manager.stop()
        }

        for state in states {
            switch state {
            case .checking:
                print("检测端口...")
            case .connecting:
                print("连接中...")
            case .running:
                if !announcedRunning {
                    announcedRunning = true
                    print("运行中: \(tunnel.bindAddress):\(tunnel.localPort) -> \(tunnel.remoteHost):\(tunnel.remotePort)")
                }
            case let .reconnecting(attempt, delay):
                let delayText = String(format: "%.1f", delay)
                print("重连中(第 \(attempt) 次,下次 \(delayText)s 后)")
            case let .portBusy(pid, name):
                let processText: String
                if let name, let pid {
                    processText = "\(name) (PID \(pid))"
                } else if let pid {
                    processText = "PID \(pid)"
                } else {
                    processText = "未知进程"
                }
                FileHandle.standardError.write(Data(
                    "端口被占用: \(tunnel.bindAddress):\(tunnel.localPort) 已被 \(processText) 占用,隧道「\(tunnel.name)」未启动\n".utf8
                ))
                exitCode = 2
                if !terminating {
                    terminating = true
                    manager.stop()
                }
            case let .authFailed(detail):
                FileHandle.standardError.write(Data("认证失败: \(detail)\n".utf8))
                exitCode = 1
                if !terminating {
                    terminating = true
                    manager.stop()
                }
            case let .failed(reason):
                FileHandle.standardError.write(Data("失败: \(reason)\n".utf8))
                exitCode = 1
                if !terminating {
                    terminating = true
                    manager.stop()
                }
            case .stopped:
                if terminating {
                    cleanupPIDFile()
                    finished = true
                }
            }
        }
    }

    intSource.cancel()
    termSource.cancel()
    exit(exitCode)
}

func runStop(tunnelID: String, configURL: URL) -> Never {
    let config = loadConfigOrFail(configURL)
    _ = resolveTunnel(tunnelID: tunnelID, config: config)

    let pidURL = pidFileURL(configURL: configURL, tunnelID: tunnelID)
    guard let pid = readPID(from: pidURL) else {
        print("隧道 \(tunnelID) 未在运行(无 pid 文件)")
        exit(0)
    }
    guard isProcessAlive(pid) else {
        try? FileManager.default.removeItem(at: pidURL)
        print("隧道 \(tunnelID) 未在运行(已清理过期 pid 文件)")
        exit(0)
    }

    kill(pid, SIGTERM)
    let deadline = Date().addingTimeInterval(5)
    while isProcessAlive(pid) && Date() < deadline {
        usleep(50_000)
    }
    if isProcessAlive(pid) {
        kill(pid, SIGKILL)
        usleep(100_000)
    }
    try? FileManager.default.removeItem(at: pidURL)
    print("已停止隧道 \(tunnelID) (PID \(pid))")
    exit(0)
}

func runStatus(tunnelIDFilter: String?, configURL: URL) -> Never {
    let config = loadConfigOrFail(configURL)
    let checker = PortChecker()
    let tunnels: [Tunnel]
    if let tunnelIDFilter {
        guard let tunnel = config.tunnel(withID: tunnelIDFilter) else {
            fail("找不到隧道: \(tunnelIDFilter)")
        }
        tunnels = [tunnel]
    } else {
        tunnels = config.tunnels
    }

    if tunnels.isEmpty {
        print("没有配置任何隧道")
        exit(0)
    }

    for tunnel in tunnels {
        let serverName = config.server(withID: tunnel.serverId)?.name ?? tunnel.serverId
        let pidURL = pidFileURL(configURL: configURL, tunnelID: tunnel.id)
        let stateText: String
        if let pid = readPID(from: pidURL), isProcessAlive(pid) {
            stateText = "running (pid \(pid))"
        } else {
            switch checker.check(address: tunnel.bindAddress, port: tunnel.localPort) {
            case .available:
                stateText = "stopped"
            case let .inUse(pid, name):
                let occupant = [name, pid.map { "PID \($0)" }]
                    .compactMap { $0 }
                    .joined(separator: " ")
                stateText = occupant.isEmpty ? "portBusy" : "portBusy (\(occupant))"
            case .privileged:
                stateText = "failed (特权端口)"
            case .addressUnavailable:
                stateText = "failed (地址不在本机网卡上)"
            case let .invalidAddress(message):
                stateText = "failed (\(message))"
            }
        }
        print("\(tunnel.id)\t\(tunnel.name)\t\(serverName)\t\(tunnel.bindAddress):\(tunnel.localPort)\t\(stateText)")
    }
    exit(0)
}

// MARK: - 入口

let options = parseOptions()
guard let command = options.remaining.first else {
    printUsage()
    exit(64)
}
let commandArgs = Array(options.remaining.dropFirst())

switch command {
case "check":
    guard commandArgs.count == 2 else {
        fail("用法: moleway-cli check <addr> <port>", code: 64)
    }
    runCheck(address: commandArgs[0], portText: commandArgs[1])
case "ifaces":
    runIfaces()
case "start":
    guard commandArgs.count == 1 else {
        fail("用法: moleway-cli start <tunnelId>", code: 64)
    }
    runStart(tunnelID: commandArgs[0], configURL: options.configURL, sshPath: options.sshPath)
case "stop":
    guard commandArgs.count == 1 else {
        fail("用法: moleway-cli stop <tunnelId>", code: 64)
    }
    runStop(tunnelID: commandArgs[0], configURL: options.configURL)
case "status":
    guard commandArgs.count <= 1 else {
        fail("用法: moleway-cli status [tunnelId]", code: 64)
    }
    runStatus(tunnelIDFilter: commandArgs.first, configURL: options.configURL)
case "--help", "-h", "help":
    printUsage()
    exit(0)
default:
    fail("未知命令: \(command)\n")
}
