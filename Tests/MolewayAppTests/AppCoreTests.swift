import Foundation
import Darwin
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

@MainActor
final class AlertRecorder {
    var alerts: [AppAlert] = []
}

@MainActor
final class NotificationRecorder {
    var notifications: [AppNotification] = []
}

private func isPortBusy(_ state: TunnelState) -> Bool {
    if case .portBusy = state { return true }
    return false
}

private func isRunning(_ state: TunnelState) -> Bool {
    if case .running = state { return true }
    return false
}

private func isStopped(_ state: TunnelState) -> Bool {
    if case .stopped = state { return true }
    return false
}

private func isFailed(_ state: TunnelState) -> Bool {
    if case .failed = state { return true }
    return false
}

@Suite("AppModel 生命周期与配置")
@MainActor
struct AppModelTests {
    private func makeModel(
        directory: URL,
        sshPath: String? = nil,
        keychain: KeychainStoring = InMemoryKeychain(),
        alerts: AlertRecorder? = nil,
        notifications: NotificationRecorder? = nil,
        lockEnabled: Bool = true,
        autoStartOnLaunch: Bool = false
    ) -> AppModel {
        let store = ConfigStore(fileURL: directory.appendingPathComponent("config.json"))
        return AppModel(
            configStore: store,
            dataDirectory: directory,
            keychain: keychain,
            sshPath: sshPath,
            alertPresenter: alerts.map { recorder in { alert in recorder.alerts.append(alert) } },
            notificationHandler: notifications.map { recorder in { note in recorder.notifications.append(note) } },
            singleInstanceLockEnabled: lockEnabled,
            autoStartOnLaunch: autoStartOnLaunch
        )
    }

    @Test func configCRUDPersistsAndCascades() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let keychain = InMemoryKeychain()
        let configURL = dir.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: configURL)
        let model = makeModel(directory: dir, keychain: keychain)
        #expect(model.didAcquireSingleInstanceLock)

        let server = makeAppServer(auth: AuthConfig(type: .password, keychainRef: "ref-1"))
        try keychain.setPassword("secret-pass", for: "ref-1")
        model.addServer(server)
        #expect(model.addTunnel(makeAppTunnel(localPort: 18080)))

        let loaded = try store.load()
        #expect(loaded.servers.map(\.id) == ["server-1"])
        #expect(loaded.tunnels.map(\.id) == ["tunnel-1"])

        // 密码不落盘。
        let raw = try String(contentsOf: configURL, encoding: .utf8)
        #expect(!raw.contains("secret-pass"))
        #expect(raw.contains("ref-1"))

        var updatedServer = server
        updatedServer.name = "新服务器"
        updatedServer.group = "生产"
        model.updateServer(updatedServer)
        #expect(try store.load().servers.first?.name == "新服务器")

        var updatedTunnel = makeAppTunnel(localPort: 18080)
        updatedTunnel.name = "新隧道"
        updatedTunnel.remotePort = 3307
        updatedTunnel.note = "备注"
        #expect(model.updateTunnel(updatedTunnel) == false)
        let reloadedTunnel = try store.load().tunnels.first
        #expect(reloadedTunnel?.name == "新隧道")
        #expect(reloadedTunnel?.remotePort == 3307)
        #expect(reloadedTunnel?.note == "备注")

        // 删除服务器级联删除隧道与 Keychain 条目。
        model.deleteServer(id: "server-1")
        let afterDelete = try store.load()
        #expect(afterDelete.servers.isEmpty)
        #expect(afterDelete.tunnels.isEmpty)
        #expect(try keychain.password(for: "ref-1") == nil)
        #expect(model.tunnelStates.isEmpty)
    }

    @Test func singleInstanceLockRejectsSecondInstance() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let lockPath = dir.appendingPathComponent("moleway.lock").path
        let lock1 = SingleInstanceLock(path: lockPath)
        #expect(lock1 != nil)
        #expect(SingleInstanceLock(path: lockPath) == nil)
        lock1?.release()
        let lock2 = SingleInstanceLock(path: lockPath)
        #expect(lock2 != nil)
        lock2?.release()

        let model1 = makeModel(directory: dir, lockEnabled: true)
        let model2 = makeModel(directory: dir, lockEnabled: true)
        #expect(model1.didAcquireSingleInstanceLock)
        #expect(!model2.didAcquireSingleInstanceLock)
        #expect(model2.singleInstanceFailure == .inUse(pid: ProcessInfo.processInfo.processIdentifier))
    }

    @Test func lockFileErrorsAreNotDuplicateLaunches() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let lock = dir.appendingPathComponent("moleway.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        let model = makeModel(directory: dir, lockEnabled: true)
        #expect(!model.didAcquireSingleInstanceLock)
        guard case .unavailable(let reason) = model.singleInstanceFailure else {
            Issue.record("An unreadable lock path should report a file error")
            return
        }
        #expect(!reason.isEmpty)
    }

    @Test func freshInstallAndStalePIDKeepAppDiscoverable() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let lock = dir.appendingPathComponent("moleway.lock")
        try Data("12345\n".utf8).write(to: lock)
        let model = makeModel(directory: dir, lockEnabled: true)
        #expect(model.didAcquireSingleInstanceLock)
        #expect(model.showOnboarding)
        #expect(!model.settings.hideDockIcon)
        #expect(try String(contentsOf: lock, encoding: .utf8) == "\(ProcessInfo.processInfo.processIdentifier)\n")
        model.updateSettings { $0.hideDockIcon = true }
        #expect(SettingsStore(directory: dir).load().hideDockIcon)
    }

    @Test func portBusyEmitsSingleNativeAlertAndDoesNotLaunchSSH() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let listener = try occupyAppListeningPort()
        defer { closeAppSocket(listener.fd) }
        let marker = dir.appendingPathComponent("ssh-launched.marker")
        let script = try makeAppFakeSSHScript(directory: dir, mode: .successWithMarker(marker.path))
        let alerts = AlertRecorder()
        let notifications = NotificationRecorder()
        let model = makeModel(directory: dir, sshPath: script.path, alerts: alerts, notifications: notifications)
        model.addServer(makeAppServer())
        let tunnel = makeAppTunnel(localPort: listener.port, autoReconnect: true)
        model.addTunnel(tunnel)

        model.startTunnel(id: tunnel.id)
        let busy = await waitUntilAsync(timeout: 5) { isPortBusy(model.state(for: tunnel.id)) }
        #expect(busy)

        #expect(alerts.alerts.count == 1)
        if case let .portBusy(tunnelID, tunnelName, address, port, pid, processName) = alerts.alerts.first?.kind {
            #expect(tunnelID == tunnel.id)
            #expect(tunnelName == tunnel.name)
            #expect(address == "127.0.0.1")
            #expect(port == listener.port)
            #expect(pid == getpid())
            #expect(processName != nil && !(processName ?? "").isEmpty)
        } else {
            Issue.record("期望 portBusy 弹窗")
        }
        #expect(alerts.alerts.first?.actions.map(\.actionID) == ["ok"])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(notifications.notifications.contains { $0.kind == .portBusy })
        #expect(model.events.contains { $0.kind == .portBusy && $0.tunnelID == tunnel.id })

        // 状态未变化时不重复弹窗，自动重连场景也只弹一次。
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(alerts.alerts.count == 1)
        #expect(isPortBusy(model.state(for: tunnel.id)))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func portBusyStillAlertsWhenNotificationsDisabled() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let listener = try occupyAppListeningPort()
        defer { closeAppSocket(listener.fd) }
        let script = try makeAppFakeSSHScript(directory: dir, mode: .immediateExit)
        let alerts = AlertRecorder()
        let notifications = NotificationRecorder()
        let model = makeModel(directory: dir, sshPath: script.path, alerts: alerts, notifications: notifications)
        model.updateSettings { $0.notifyPortBusy = false }
        model.addServer(makeAppServer())
        let tunnel = makeAppTunnel(localPort: listener.port)
        model.addTunnel(tunnel)
        model.startTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 5) { isPortBusy(model.state(for: tunnel.id)) })
        #expect(alerts.alerts.count == 1)
        #expect(notifications.notifications.isEmpty)
    }

    @Test func bindAddressMissingEmitsD2AlertWithoutLaunchingSSH() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let marker = dir.appendingPathComponent("ssh-launched.marker")
        let script = try makeAppFakeSSHScript(directory: dir, mode: .markerOnly(marker.path))
        let alerts = AlertRecorder()
        let model = makeModel(directory: dir, sshPath: script.path, alerts: alerts)
        model.addServer(makeAppServer())
        let port = try findFreeAppPort()
        let tunnel = makeAppTunnel(bindAddress: "203.0.113.77", localPort: port)
        model.addTunnel(tunnel)
        model.startTunnel(id: tunnel.id)
        let failed = await waitUntilAsync(timeout: 5) { isFailed(model.state(for: tunnel.id)) }
        #expect(failed)
        if case let .failed(reason) = model.state(for: tunnel.id) {
            #expect(reason.contains("不在本机网卡上"))
        }
        #expect(alerts.alerts.count == 1)
        if case let .bindAddressMissing(tunnelID, _, address) = alerts.alerts.first?.kind {
            #expect(tunnelID == tunnel.id)
            #expect(address == "203.0.113.77")
        } else {
            Issue.record("期望 bindAddressMissing 弹窗")
        }
        #expect(alerts.alerts.first?.actions.map(\.actionID) == ["ok"])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func startStopSuccessAndStopAllWait() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let script = try makeAppFakeSSHScript(directory: dir, mode: .success)
        let model = makeModel(directory: dir, sshPath: script.path)
        model.addServer(makeAppServer())
        let port1 = try findFreeAppPort()
        let port2 = try findFreeAppPort()
        let t1 = makeAppTunnel(id: "t1", name: "一", localPort: port1)
        let t2 = makeAppTunnel(id: "t2", name: "二", localPort: port2)
        model.addTunnel(t1)
        model.addTunnel(t2)

        model.startTunnel(id: "t1")
        #expect(await waitUntilAsync(timeout: 5) { isRunning(model.state(for: "t1")) })
        #expect(model.runningTunnelCount == 1)
        #expect(model.runtimeDuration(for: "t1") != nil)
        #expect(model.events.contains { $0.kind == .running && $0.tunnelID == "t1" })

        model.startTunnel(id: "t2")
        #expect(await waitUntilAsync(timeout: 5) { isRunning(model.state(for: "t2")) })
        #expect(model.runningTunnelCount == 2)

        model.stopAllAndWait(timeout: 2.5)
        #expect(model.tunnelStates.values.allSatisfy { isStopped($0) })
        #expect(!(model.runtimeDuration(for: "t1") != nil))
        let checker = PortChecker()
        #expect(await waitUntilAsync(timeout: 3) { !checker.isListening(address: "127.0.0.1", port: port1) })
        #expect(await waitUntilAsync(timeout: 3) { !checker.isListening(address: "127.0.0.1", port: port2) })
    }

    @Test func updateRunningTunnelSignalsRestartAndAppliesConfig() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let script = try makeAppFakeSSHScript(directory: dir, mode: .success)
        let model = makeModel(directory: dir, sshPath: script.path)
        model.addServer(makeAppServer())
        let port = try findFreeAppPort()
        let tunnel = makeAppTunnel(localPort: port)
        model.addTunnel(tunnel)
        model.startTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 5) { isRunning(model.state(for: tunnel.id)) })

        var updated = tunnel
        updated.name = "改名"
        updated.remotePort = 3307
        let needsRestart = model.updateTunnel(updated, restartIfRunning: false)
        #expect(needsRestart)
        #expect(model.state(for: tunnel.id) == .stopped)
        #expect(model.config.tunnel(withID: tunnel.id)?.name == "改名")
        #expect(model.config.tunnel(withID: tunnel.id)?.remotePort == 3307)
        let checker = PortChecker()
        #expect(await waitUntilAsync(timeout: 3) { !checker.isListening(address: "127.0.0.1", port: port) })

        // 重启（重新启动）后新配置生效并能运行。
        model.startTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 5) { isRunning(model.state(for: tunnel.id)) })
        model.stopTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 3) { isStopped(model.state(for: tunnel.id)) })
    }

    @Test func settingsChangesApplyToNextStart() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let script = try makeAppFakeSSHScript(directory: dir, mode: .success)
        let model = makeModel(directory: dir, sshPath: nil)
        model.addServer(makeAppServer())
        let port = try findFreeAppPort()
        let tunnel = makeAppTunnel(localPort: port)
        model.addTunnel(tunnel)
        // 修改 ssh 路径与自动重连总开关，下一次启动应使用新 manager。
        model.updateSettings {
            $0.sshPath = script.path
            $0.autoReconnectEnabled = false
            $0.reconnectMaxDelay = 12
        }
        #expect(model.resolvedSSHPath == script.path)
        model.startTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 5) { isRunning(model.state(for: tunnel.id)) })
        #expect(model.manager(forTunnelID: tunnel.id)?.tunnel.autoReconnect == false)
        model.stopTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 3) { isStopped(model.state(for: tunnel.id)) })
    }

    @Test func testConnectionSuccessFailureDeferredAndJumpCycle() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }

        let okScript = try makeAppFakeSSHScript(directory: dir, mode: .testSuccess, name: "ok.sh")
        let model = makeModel(directory: dir, sshPath: okScript.path)
        model.addServer(makeAppServer(id: "s1"))
        let success = await model.testServer(id: "s1")
        #expect(success?.success == true)
        #expect((success?.latency ?? -1) >= 0)
        #expect(model.testResults["s1"]?.success == true)
        #expect(model.events.contains { $0.kind == .testSucceeded })

        let failScript = try makeAppFakeSSHScript(directory: dir, mode: .testConnectionRefused, name: "fail.sh")
        let failModel = makeModel(directory: dir.appendingPathComponent("fail"), sshPath: failScript.path)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("fail"), withIntermediateDirectories: true)
        failModel.addServer(makeAppServer(id: "s1"))
        let failure = await failModel.testServer(id: "s1")
        #expect(failure?.success == false)
        #expect(failure?.failureKind == .sshFailure)
        #expect(failure?.detail.contains("Connection refused") == true || failure?.detail.contains("连接失败") == true)
        #expect(failModel.events.contains { $0.kind == .testFailed })

        let marker = dir.appendingPathComponent("password-should-run.marker")
        let markerScript = try makeAppFakeSSHScript(directory: dir, mode: .markerOnly(marker.path), name: "marker.sh")
        let passwordModel = makeModel(directory: dir.appendingPathComponent("password"), sshPath: markerScript.path)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("password"), withIntermediateDirectories: true)
        passwordModel.addServer(makeAppServer(id: "p1", auth: AuthConfig(type: .password, keychainRef: "ref")))
        let passwordResult = await passwordModel.testServer(id: "p1")
        #expect(passwordResult?.success == false)
        #expect(passwordResult?.failureKind == .sshFailure)
        #expect(FileManager.default.fileExists(atPath: marker.path))

        let jumpModel = makeModel(directory: dir.appendingPathComponent("jump"), sshPath: okScript.path)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("jump"), withIntermediateDirectories: true)
        jumpModel.addServer(makeAppServer(id: "j1", jumpHostId: "j1"))
        let jump = await jumpModel.testServer(id: "j1")
        #expect(jump?.success == false)
        #expect(jump?.failureKind == .jumpHostError)
        #expect(jump?.detail.contains("循环") == true)
    }

    @Test func exportImportMergeReplaceAndValidation() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = makeModel(directory: dir)
        let passwordServer = makeAppServer(
            id: "s1",
            auth: AuthConfig(type: .password, keychainRef: "kc-ref-1")
        )
        model.addServer(passwordServer)
        model.addTunnel(makeAppTunnel(id: "t1", serverId: "s1", localPort: 18080))

        let defaultExport = try model.exportConfigData(includePasswords: false)
        let decodedDefault = try JSONDecoder().decode(Config.self, from: defaultExport)
        #expect(decodedDefault.servers.first?.auth.keychainRef == nil)
        #expect(!String(decoding: defaultExport, as: UTF8.self).contains("kc-ref-1"))

        let withRefs = try model.exportConfigData(includePasswords: true)
        let decodedRefs = try JSONDecoder().decode(Config.self, from: withRefs)
        #expect(decodedRefs.servers.first?.auth.keychainRef == "kc-ref-1")

        let importedConfig = Config(
            version: 1,
            servers: [makeAppServer(id: "s2", name: "导入服务器")],
            tunnels: [makeAppTunnel(id: "t2", serverId: "s2", name: "导入隧道", localPort: 18081)]
        )
        let data = try JSONEncoder().encode(importedConfig)
        let mergePreview = try model.previewImport(data: data, mode: .merge)
        #expect(mergePreview.addedServers == 1)
        #expect(mergePreview.addedTunnels == 1)
        #expect(mergePreview.replacedServers == 0)

        let summary = try model.importConfigData(data, mode: .merge)
        #expect(summary == mergePreview)
        #expect(model.config.servers.map(\.id) == ["s1", "s2"])
        #expect(model.config.tunnels.map(\.id) == ["t1", "t2"])
        #expect(model.manager(forTunnelID: "t2") != nil)
        #expect(model.state(for: "t2") == .stopped)

        let replacePreview = try model.previewImport(data: data, mode: .replace)
        #expect(replacePreview.addedServers == 1)
        #expect(replacePreview.addedTunnels == 1)
        _ = try model.importConfigData(data, mode: .replace)
        #expect(model.config.servers.map(\.id) == ["s2"])
        #expect(model.config.tunnels.map(\.id) == ["t2"])
        #expect(model.manager(forTunnelID: "t1") == nil)
        #expect(model.manager(forTunnelID: "t2") != nil)

        let future = """
        {"version": 99, "servers": [], "tunnels": []}
        """.data(using: .utf8)!
        #expect(throws: ConfigStoreError.self) {
            _ = try model.importConfigData(future, mode: .replace)
        }
    }

    @Test func clearAllConfigStopsTunnelsAndClearsActivity() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let script = try makeAppFakeSSHScript(directory: dir, mode: .success)
        let model = makeModel(directory: dir, sshPath: script.path)
        model.addServer(makeAppServer())
        let port = try findFreeAppPort()
        let tunnel = makeAppTunnel(localPort: port)
        model.addTunnel(tunnel)
        model.startTunnel(id: tunnel.id)
        #expect(await waitUntilAsync(timeout: 5) { isRunning(model.state(for: tunnel.id)) })

        model.clearAllConfig()
        #expect(model.config.servers.isEmpty)
        #expect(model.config.tunnels.isEmpty)
        #expect(model.tunnelStates.isEmpty)
        #expect(model.events.isEmpty)
        #expect(model.tunnelLogs.isEmpty)
        #expect(model.manager(forTunnelID: tunnel.id) == nil)
        #expect(try ConfigStore(fileURL: dir.appendingPathComponent("config.json")).load().tunnels.isEmpty)
        let checker = PortChecker()
        #expect(await waitUntilAsync(timeout: 3) { !checker.isListening(address: "127.0.0.1", port: port) })
    }

    @Test func alertRequestsConfirmAndCancelActions() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let alerts = AlertRecorder()
        let model = makeModel(directory: dir, alerts: alerts)

        // D-5 非本机绑定首次确认。
        model.requestNonLocalBindConfirmation(address: "192.168.1.10") {}
        #expect(alerts.alerts.count == 1)
        #expect(alerts.alerts.last?.kind == .nonLocalBind(address: "192.168.1.10"))
        let nonLocalActions = alerts.alerts.last?.actions ?? []
        #expect(nonLocalActions.map(\.actionID) == ["confirm", "cancel"])
        nonLocalActions[1].handler?()
        #expect(!model.settings.hasConfirmedNonLocalBind)
        nonLocalActions[0].handler?()
        #expect(model.settings.hasConfirmedNonLocalBind)
        model.requestNonLocalBindConfirmation(address: "192.168.1.10") {}
        #expect(alerts.alerts.count == 1)

        // 删除隧道：取消不删除，确认后删除。
        model.addServer(makeAppServer())
        let tunnel = makeAppTunnel(id: "t1", localPort: 18080)
        model.addTunnel(tunnel)
        model.requestDeleteTunnel(tunnelID: "t1")
        #expect(alerts.alerts.last?.kind == .deleteTunnel(tunnelID: "t1", tunnelName: tunnel.name))
        #expect(alerts.alerts.last?.actions.map(\.actionID) == ["delete", "cancel"])
        alerts.alerts.last?.actions[1].handler?()
        #expect(model.config.tunnel(withID: "t1") != nil)
        model.requestDeleteTunnel(tunnelID: "t1")
        alerts.alerts.last?.actions[0].handler?()
        #expect(model.config.tunnel(withID: "t1") == nil)

        // 删除服务器：确认弹窗列出级联删除的隧道。
        model.addTunnel(tunnel)
        model.requestDeleteServer(serverID: "server-1")
        if case let .deleteServer(_, serverName, tunnelNames) = alerts.alerts.last?.kind {
            #expect(serverName == "测试服务器")
            #expect(tunnelNames == [tunnel.name])
        } else {
            Issue.record("期望 deleteServer 弹窗")
        }
        #expect(alerts.alerts.last?.actions.map(\.actionID) == ["delete", "cancel"])
        alerts.alerts.last?.actions[0].handler?()
        #expect(model.config.servers.isEmpty)
        #expect(model.config.tunnels.isEmpty)

        // 编辑运行中隧道后提示重启（仅检查弹窗动作）。
        model.addServer(makeAppServer())
        let t2 = makeAppTunnel(id: "t2", localPort: 18082)
        model.addTunnel(t2)
        model.requestTunnelRestart(tunnelID: "t2")
        #expect(alerts.alerts.last?.kind == .tunnelRestart(tunnelID: "t2", tunnelName: t2.name))
        #expect(alerts.alerts.last?.actions.map(\.actionID) == ["restartNow", "later"])

        // 清除配置二次确认：取消不清空，确认清空。
        model.requestClearConfig()
        #expect(alerts.alerts.last?.kind == .clearConfigConfirm)
        #expect(alerts.alerts.last?.actions.map(\.actionID) == ["clear", "cancel"])
        alerts.alerts.last?.actions[1].handler?()
        #expect(!model.config.servers.isEmpty)
        model.requestClearConfig()
        alerts.alerts.last?.actions[0].handler?()
        #expect(model.config.servers.isEmpty)
    }

    @Test func moveServerReordersAndChangesGroup() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = makeModel(directory: dir)
        model.addServer(makeAppServer(id: "s1", name: "A", group: "生产"))
        model.addServer(makeAppServer(id: "s2", name: "B", group: "生产"))
        model.addServer(makeAppServer(id: "s3", name: "C", group: "测试"))

        // 在同组内拖到 s1 之前。
        model.moveServer(id: "s2", toGroup: "生产", before: "s1")
        #expect(model.config.servers.map(\.id) == ["s2", "s1", "s3"])

        // 拖到另一组（测试）末尾。
        model.moveServer(id: "s2", toGroup: "测试", before: nil)
        #expect(model.config.servers.map(\.id) == ["s1", "s3", "s2"])
        #expect(model.config.server(withID: "s2")?.group == "测试")
        #expect(try ConfigStore(fileURL: dir.appendingPathComponent("config.json")).load().servers.first?.id == "s1")
    }

    @Test func diagnosticsOmitsSecrets() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let keychain = InMemoryKeychain(initial: ["ref-1": "super-secret-password"])
        let model = makeModel(directory: dir, keychain: keychain)
        model.addServer(makeAppServer(auth: AuthConfig(type: .password, keychainRef: "ref-1")))
        model.addTunnel(makeAppTunnel(localPort: 18080))
        let text = model.diagnosticsText(includeSSHVersion: false)
        #expect(text.contains("servers: 1, tunnels: 1"))
        #expect(!text.contains("super-secret-password"))
        #expect(!text.contains("ref-1"))
        #expect(text.contains("auth=password"))
    }
}

@Suite("设置、日志与活动存储")
struct SettingsAndLogTests {
    @Test func settingsStoreRoundTripDefaultsAndCorruptFallback() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let store = SettingsStore(directory: dir, defaultSettings: AppSettings(hideDockIcon: true))
        var defaults = store.load()
        #expect(defaults.hideDockIcon)
        #expect(defaults.sshPath == "/usr/bin/ssh")
        #expect(defaults.reconnectMaxDelay == 60)
        #expect(defaults.maxReconnectAttempts == nil)
        #expect(!defaults.didCompleteOnboarding)
        #expect(defaults.customGroups.isEmpty)

        defaults.appearance = .dark
        defaults.autoReconnectEnabled = false
        defaults.maxReconnectAttempts = 3
        defaults.sshPath = "/opt/ssh"
        defaults.customGroups = ["生产"]
        defaults.didCompleteOnboarding = true
        try store.save(defaults)
        let loaded = store.load()
        #expect(loaded == defaults)

        // 损坏的 JSON 回退默认设置。
        try "{not json".write(to: store.fileURL, atomically: true, encoding: .utf8)
        #expect(store.load() == store.defaultSettings)

        // 缺省字段使用默认值。
        let minimal = #"{"appearance":"light"}"#.data(using: .utf8)!
        try minimal.write(to: store.fileURL)
        let partial = store.load()
        #expect(partial.appearance == .light)
        #expect(partial.sshPath == "/usr/bin/ssh")
        #expect(partial.customGroups.isEmpty)
    }

    @Test func logSanitizerRedactsAndTrims() {
        let redacted = LogSanitizer.redact("password=secret123 token: abc456 normal line")
        #expect(!redacted.contains("secret123"))
        #expect(!redacted.contains("abc456"))
        #expect(redacted.contains("password=***"))
        #expect(redacted.contains("token: ***"))
        #expect(redacted.contains("normal line"))

        let appended = LogSanitizer.appendChunk("line1\nline2\nline3\n", to: "line0\n", maxLines: 3)
        let lines = appended.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count <= 4)
        #expect(appended.contains("line3"))
        #expect(!appended.contains("line0"))

        #expect(LogSanitizer.redact("") == "")
    }

    @Test func eventBufferTrimsByAgeAndCount() {
        let now = Date()
        let events = [
            AppEvent(timestamp: now.addingTimeInterval(-10 * 86_400), level: .info, kind: .appStarted),
            AppEvent(timestamp: now.addingTimeInterval(-3 * 86_400), level: .info, kind: .started),
            AppEvent(timestamp: now.addingTimeInterval(-2 * 86_400), level: .info, kind: .running),
            AppEvent(timestamp: now.addingTimeInterval(-1 * 86_400), level: .info, kind: .stopped)
        ]
        let trimmedByAge = EventBuffer.trim(events: events, maxEvents: 100, retentionDays: 5, now: now)
        #expect(trimmedByAge.count == 3)
        let trimmedByCount = EventBuffer.trim(events: events, maxEvents: 2, retentionDays: 5, now: now)
        #expect(trimmedByCount.count == 2)
        #expect(trimmedByCount.last?.kind == .stopped)
    }

    @Test func activityFileStoreRoundTrip() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let store = ActivityFileStore(directory: dir)
        let snapshot = ActivitySnapshot(
            events: [AppEvent(timestamp: Date(), tunnelID: "t1", tunnelName: "MySQL", level: .error, kind: .portBusy, detail: "node")],
            logs: ["t1": "Local forwarding listening\n"]
        )
        try store.save(snapshot)
        let loaded = store.load()
        #expect(loaded.events.count == 1)
        #expect(loaded.events.first?.kind == .portBusy)
        #expect(loaded.events.first?.tunnelID == "t1")
        #expect(loaded.logs["t1"] == "Local forwarding listening\n")

        // 缺失文件返回空快照。
        let empty = ActivityFileStore(directory: dir.appendingPathComponent("missing")).load()
        #expect(empty.events.isEmpty)
        #expect(empty.logs.isEmpty)
    }
}
