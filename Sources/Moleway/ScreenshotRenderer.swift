import SwiftUI
import AppKit
import Darwin
import MolewayCore
import MolewayAppCore

/// 离屏截图渲染器：用 NSHostingView 把界面渲染为 PNG（不依赖屏幕录制权限）。
@MainActor
enum ScreenshotRenderer {
    static func runAsync(outputDirectory: URL, options: RuntimeOptions) async {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        // 所有渲染数据都写入注入的临时目录。
        try? FileManager.default.createDirectory(at: options.dataDirectory, withIntermediateDirectories: true)
        let configStore = ConfigStore(fileURL: options.configURL)
        let sample = makeSampleConfig()
        try? configStore.save(sample)

        let settingsStore = SettingsStore(directory: options.dataDirectory)
        var settings = AppSettings(hideDockIcon: false)
        settings.didCompleteOnboarding = true
        settings.hasConfirmedNonLocalBind = true
        try? settingsStore.save(settings)

        let model = AppModel(
            configStore: configStore,
            dataDirectory: options.dataDirectory,
            keychain: InMemoryKeychain(),
            portChecker: PortChecker(),
            sshPath: options.sshPathOverride ?? "/usr/bin/ssh",
            settingsDefaultHideDockIcon: false,
            alertPresenter: nil,
            notificationHandler: nil,
            singleInstanceLockEnabled: false,
            autoStartOnLaunch: false
        )
        model.showOnboarding = false

        let now = Date()
        let states: [String: TunnelState] = [
            "t1": .running,
            "t2": .running,
            "t3": .portBusy(pid: 4812, name: "node"),
            "t4": .stopped,
            "t5": .authFailed("Permission denied (publickey)."),
            "t6": .reconnecting(attempt: 2, nextRetryDelay: 4)
        ]
        let startedAt: [String: Date] = [
            "t1": now.addingTimeInterval(-754),
            "t2": now.addingTimeInterval(-48)
        ]
        let events: [AppEvent] = [
            AppEvent(timestamp: now.addingTimeInterval(-780), tunnelID: "t1", tunnelName: "MySQL", level: .info, kind: .started, detail: "127.0.0.1:3306"),
            AppEvent(timestamp: now.addingTimeInterval(-760), tunnelID: "t1", tunnelName: "MySQL", level: .success, kind: .running, detail: "127.0.0.1:3306"),
            AppEvent(timestamp: now.addingTimeInterval(-420), tunnelID: "t5", tunnelName: "分析库", level: .error, kind: .authFailed, detail: "Permission denied (publickey)."),
            AppEvent(timestamp: now.addingTimeInterval(-180), tunnelID: "t3", tunnelName: "Web", level: .error, kind: .portBusy, detail: "node (PID 4812)"),
            AppEvent(timestamp: now.addingTimeInterval(-90), tunnelID: "t6", tunnelName: "PostgreSQL", level: .warning, kind: .reconnecting, detail: "2|4"),
            AppEvent(timestamp: now.addingTimeInterval(-40), tunnelID: "t2", tunnelName: "Redis", level: .success, kind: .running, detail: "127.0.0.1:6379")
        ]
        let logs: [String: String] = [
            "t1": """
            Local forwarding listening on 127.0.0.1 port 3306.
            channel 0: new [client-session]
            Authenticated to 1.2.3.4 ([1.2.3.4]:22) using "publickey".
            Entering interactive session.
            """,
            "t3": """
            bind: Address already in use
            channel_setup_fwd_listener_tcpip: cannot listen to port: 8080
            Could not request local forwarding.
            """,
            "t5": """
            Permission denied (publickey).
            """
        ]
        model.applyPreviewState(
            states: states, favorites: ["t1", "t2", "t4"],
            startedAt: startedAt, events: events, logs: logs
        )
        model.selectedLogTunnelID = "t1"

        // 1) 菜单栏下拉
        await renderRoot(
            MenuBarDropdownView(),
            model: model,
            fitHeight: true,
            size: CGSize(width: 340, height: 600),
            path: outputDirectory.appendingPathComponent("menubar-dropdown.png")
        )

        // 2) 隧道总览
        model.selectedSection = .overview
        await renderRoot(
            MainWindowView(),
            model: model,
            size: CGSize(width: 1120, height: 780),
            path: outputDirectory.appendingPathComponent("tunnel-overview.png")
        )
        await renderRoot(
            TunnelOverviewView(now: now, filter: .favorites)
                .background(Theme.pageBackground),
            model: model,
            size: CGSize(width: 780, height: 446),
            path: outputDirectory.appendingPathComponent("tunnel-favorites.png")
        )

        model.selectedSection = .workspaces
        await renderRoot(
            MainWindowView(), model: model,
            size: CGSize(width: 1080, height: 720),
            path: outputDirectory.appendingPathComponent("workspaces.png")
        )
        await renderRoot(
            StartupItemsSheet(selection: model.startupSelection), model: model,
            size: CGSize(width: 560, height: 580),
            path: outputDirectory.appendingPathComponent("startup-items.png")
        )

        // 3) 服务器页
        model.selectedSection = .servers
        await renderRoot(
            MainWindowView(),
            model: model,
            size: CGSize(width: 1120, height: 1180),
            path: outputDirectory.appendingPathComponent("servers.png")
        )

        // 4) 新建隧道弹窗（端口占用徽标）
        let listener = occupyPort(address: "127.0.0.1", preferredPort: 18090)
        let occupiedPort = listener.port
        let editorView = TunnelEditorContent(
            request: TunnelEditorRequest(tunnelID: nil, serverID: "s1"),
            model: model,
            initialPort: String(occupiedPort),
            initialName: "MySQL 本地"
        )
        await renderRoot(
            editorView,
            model: model,
            wait: 1.5,
            size: CGSize(width: 620, height: 730),
            path: outputDirectory.appendingPathComponent("new-tunnel-port-busy.png")
        )
        close(listener.fd)

        // 4b) 新建隧道弹窗（可用端口，附加展示）
        let freePort = findFreePortForScreenshot()
        let availableView = TunnelEditorContent(
            request: TunnelEditorRequest(tunnelID: nil, serverID: "s1"),
            model: model,
            initialPort: String(freePort),
            initialName: "MySQL 本地"
        )
        await renderRoot(
            availableView,
            model: model,
            wait: 1.2,
            size: CGSize(width: 620, height: 730),
            path: outputDirectory.appendingPathComponent("new-tunnel-available.png")
        )

        // 5) 通用设置
        model.selectedSection = .general
        await renderRoot(
            MainWindowView(),
            model: model,
            size: CGSize(width: 1120, height: 1720),
            path: outputDirectory.appendingPathComponent("general-settings.png")
        )

        // 附加：通知与日志页、关于页
        model.selectedSection = .logs
        await renderRoot(
            MainWindowView(),
            model: model,
            size: CGSize(width: 1120, height: 820),
            path: outputDirectory.appendingPathComponent("logs.png")
        )
        model.selectedSection = .about
        await renderRoot(
            MainWindowView(),
            model: model,
            size: CGSize(width: 1120, height: 860),
            path: outputDirectory.appendingPathComponent("about.png")
        )
    }

    // MARK: - 示例数据

    private static func makeSampleConfig() -> Config {
        let s1 = Server(
            id: "s1", name: "生产-杭州", group: "生产",
            host: "1.2.3.4", port: 22, user: "root",
            auth: AuthConfig(type: .key, keyPath: "~/.ssh/id_ed25519"),
            options: ServerOptions(serverAliveInterval: 30, serverAliveCountMax: 3, compression: false),
            note: "主要业务集群"
        )
        let s2 = Server(
            id: "s2", name: "测试服务器", group: "测试",
            host: "test.example.com", port: 2222, user: "deploy",
            auth: AuthConfig(type: .agent),
            options: ServerOptions(serverAliveInterval: 30, serverAliveCountMax: 3, compression: true)
        )
        let s3 = Server(
            id: "s3", name: "数据库", group: "生产",
            host: "10.0.0.8", port: 22, user: "dba",
            auth: AuthConfig(type: .password, keychainRef: "demo-ref")
        )
        let t1 = Tunnel(
            id: "t1", serverId: "s1", name: "MySQL",
            bindAddress: "127.0.0.1", localPort: 3306,
            remoteHost: "127.0.0.1", remotePort: 3306,
            autoStart: true, autoReconnect: true,
            openAction: OpenAction(kind: .url, value: "http://localhost:3306"),
            note: "主库"
        )
        let t2 = Tunnel(
            id: "t2", serverId: "s1", name: "Redis",
            bindAddress: "127.0.0.1", localPort: 6379,
            remoteHost: "127.0.0.1", remotePort: 6379,
            autoStart: false, autoReconnect: true,
            openAction: OpenAction(kind: .terminal, value: "redis-cli -p 6379")
        )
        let t3 = Tunnel(
            id: "t3", serverId: "s2", name: "Web",
            bindAddress: "127.0.0.1", localPort: 8080,
            remoteHost: "127.0.0.1", remotePort: 80,
            autoStart: false, autoReconnect: true,
            openAction: OpenAction(kind: .url, value: "http://localhost:8080")
        )
        let t4 = Tunnel(
            id: "t4", serverId: "s2", name: "Adminer",
            bindAddress: "0.0.0.0", localPort: 8081,
            remoteHost: "127.0.0.1", remotePort: 8081,
            autoStart: false, autoReconnect: true,
            openAction: OpenAction(kind: .url, value: "http://localhost:8081")
        )
        let t5 = Tunnel(
            id: "t5", serverId: "s3", name: "分析库",
            bindAddress: "127.0.0.1", localPort: 15432,
            remoteHost: "127.0.0.1", remotePort: 5432,
            autoStart: false, autoReconnect: true
        )
        let t6 = Tunnel(
            id: "t6", serverId: "s2", name: "PostgreSQL",
            bindAddress: "127.0.0.1", localPort: 5432,
            remoteHost: "127.0.0.1", remotePort: 5432,
            autoStart: false, autoReconnect: true
        )
        return Config(version: 1, servers: [s1, s2, s3], tunnels: [t1, t2, t3, t4, t5, t6], workspaces: [
            TunnelWorkspace(name: "日常开发", tunnelIDs: ["t2", "t4"], autoStart: true),
            TunnelWorkspace(name: "数据库", tunnelIDs: ["t1", "t2", "t5"]),
            TunnelWorkspace(name: "测试环境", tunnelIDs: ["t3", "t4", "t6"])
        ])
    }

    // MARK: - 渲染

    private static func renderRoot<V: View>(
        _ view: V,
        model: AppModel,
        wait: TimeInterval = 0.45,
        fitHeight: Bool = false,
        size: CGSize,
        path: URL
    ) async {
        let measured = fitHeight ? CGSize(width: size.width, height: 0) : size
        let root = view
            .environmentObject(model)
            .environment(\.colorScheme, .light)
            .frame(width: size.width, height: fitHeight ? nil : size.height, alignment: .top)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: measured.width, height: max(1, measured.height))
        hosting.layoutSubtreeIfNeeded()

        var finalSize = size
        if fitHeight {
            let fitting = hosting.fittingSize
            if fitting.height > 10 {
                finalSize = CGSize(width: size.width, height: fitting.height)
            }
            hosting.frame = NSRect(origin: .zero, size: finalSize)
        }

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: finalSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.backgroundColor = .windowBackgroundColor
        window.orderOut(nil)
        hosting.layoutSubtreeIfNeeded()

        // 通过异步等待让 MainActor 上的防抖检测与 onAppear 任务完成，同时保持视图更新。
        let steps = max(1, Int((wait / 0.05).rounded(.up)))
        for _ in 0..<steps {
            try? await Task.sleep(nanoseconds: 50_000_000)
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
        }
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: path)
        }
        window.close()
    }

    // MARK: - 截图用端口占用

    private static func occupyPort(address: String, preferredPort: Int) -> (fd: Int32, port: Int) {
        if let fd = bindListener(address: address, port: preferredPort) {
            return (fd, preferredPort)
        }
        if let fd = bindListener(address: address, port: 0) {
            return (fd, boundPort(of: fd))
        }
        return (-1, preferredPort)
    }

    private static func bindListener(address: String, port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr(address))
        let result: Int32 = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0, listen(fd, 8) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private static func boundPort(of fd: Int32) -> Int {
        var addr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result: Int32 = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard result == 0 else { return 0 }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private static func findFreePortForScreenshot() -> Int {
        for candidate in 18091...18150 {
            if let fd = bindListener(address: "127.0.0.1", port: candidate) {
                close(fd)
                return candidate
            }
        }
        return 18091
    }
}
