import Foundation
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

@MainActor
struct WorkspaceTests {
    private func open(_ dir: URL, launch: Bool = false) throws -> AppModel {
        let ssh = try makeAppFakeSSHScript(directory: dir, mode: .success)
        return AppModel(
            configStore: ConfigStore(fileURL: dir.appendingPathComponent("config.json")),
            dataDirectory: dir, keychain: InMemoryKeychain(), sshPath: ssh.path,
            singleInstanceLockEnabled: false, autoStartOnLaunch: launch
        )
    }

    private func populate(_ model: AppModel) throws {
        model.addServer(makeAppServer(id: "a"))
        model.addServer(makeAppServer(id: "b"))
        for id in ["db", "web", "cache", "other"] {
            model.addTunnel(makeAppTunnel(id: id, serverId: id == "db" ? "a" : "b",
                                          localPort: try findFreeAppPort(), autoStart: id == "cache"))
        }
    }

    @Test func legacySelectionAndWorkspaceMembership() throws {
        let old = try JSONDecoder().decode(Config.self, from: Data(#"{"version":1,"tunnels":[]}"#.utf8))
        #expect(old.workspaces.isEmpty)
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = try open(dir)
        try populate(model)
        var daily = TunnelWorkspace(name: "  Daily ", tunnelIDs: ["db", "web", "stale"], autoStart: true)
        #expect(model.saveWorkspace(daily))
        #expect(!model.saveWorkspace(TunnelWorkspace(name: "daily", tunnelIDs: ["db"])))
        #expect(!model.saveWorkspace(TunnelWorkspace(name: "empty", tunnelIDs: ["stale"])))
        #expect(model.config.workspaces.first?.name == "Daily")
        #expect(model.config.workspaces.first?.tunnelIDs == ["db", "web"])
        #expect(model.startupSelection.tunnelIDs == ["cache"])
        #expect(model.startupSelection.resolvedTunnels(in: model.config).map(\.id) == ["db", "web", "cache"])
        daily.tunnelIDs = ["db"]
        model.saveWorkspace(daily)
        #expect(model.startupSelection.resolvedTunnels(in: model.config).map(\.id) == ["db", "cache"])
        model.deleteServer(id: "a")
        #expect(model.config.workspaces.first?.tunnelIDs.isEmpty == true)
        model.clearAllConfig()
        #expect(model.config.workspaces.isEmpty)
    }

    @Test func mixedStartupDeduplicatesAndHonorsMasterSwitch() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        do {
            let model = try open(dir)
            try populate(model)
            model.saveWorkspace(TunnelWorkspace(id: "one", name: "One", tunnelIDs: ["db", "web"]))
            model.saveWorkspace(TunnelWorkspace(id: "two", name: "Two", tunnelIDs: ["web"]))
            var selected = model.startupSelection
            selected.workspaceIDs = ["one", "two"]
            selected.tunnelIDs.insert("web")
            #expect(model.saveStartupSelection(selected))
            model.updateSettings { $0.autoStartTunnelsOnLaunch = false }
        }
        do {
            let model = try open(dir, launch: true)
            defer { model.stopAllAndWait() }
            #expect(model.startupSelection.resolvedTunnels(in: model.config).map(\.id) == ["db", "web", "cache"])
            #expect(model.startupSelection.workspaceIDs == ["one", "two"])
            #expect(!model.hasActiveTunnels)
            model.updateSettings { $0.autoStartTunnelsOnLaunch = true }
        }
        let model = try open(dir, launch: true)
        defer { model.stopAllAndWait() }
        try #require(await waitUntilAsync { model.runningTunnelCount == 3 })
        #expect(model.state(for: "other") == .stopped)
        let pid = try #require(model.processIdentifier(for: "web"))
        var selected = model.startupSelection
        selected.workspaceIDs = []
        #expect(model.saveStartupSelection(selected))
        #expect(model.startupSelection.resolvedTunnels(in: model.config).map(\.id) == ["web", "cache"])
        #expect(model.processIdentifier(for: "web") == pid)
        #expect(model.state(for: "db") == .running)
        var web = try #require(model.tunnel(withID: "web"))
        web.autoStart = false
        #expect(!model.updateTunnel(web))
        #expect(model.startupSelection.tunnelIDs == ["cache"])
        #expect(model.processIdentifier(for: "web") == pid)
    }

    @Test func groupActionsAffectMembersOnly() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = try open(dir)
        defer { model.stopAllAndWait() }
        try populate(model)
        let workspace = TunnelWorkspace(name: "Daily", tunnelIDs: ["db", "web"])
        model.saveWorkspace(workspace)
        model.startTunnel(id: "other")
        model.startWorkspace(id: workspace.id)
        try #require(await waitUntilAsync { model.runningTunnelCount == 3 })
        let pid = try #require(model.processIdentifier(for: "db"))
        let other = try #require(model.processIdentifier(for: "other"))
        model.startWorkspace(id: workspace.id)
        #expect(model.processIdentifier(for: "db") == pid)
        model.restartWorkspace(id: workspace.id)
        try #require(await waitUntilAsync {
            model.runningTunnelCount == 3 && model.processIdentifier(for: "db") != pid
                && model.processIdentifier(for: "db") != nil
        })
        model.stopWorkspace(id: workspace.id)
        try #require(await waitUntilAsync {
            model.state(for: "web") == .stopped && model.state(for: "db") == .stopped
        })
        #expect(model.processIdentifier(for: "other") == other)
        #expect(model.state(for: "cache") == .stopped)
        model.startWorkspace(id: workspace.id)
        try #require(await waitUntilAsync { model.runningTunnelCount == 3 })
        model.deleteWorkspace(id: workspace.id)
        #expect(model.runningTunnelCount == 3)
        #expect(model.config.tunnels.count == 4)
    }

    @Test func exportedWorkspaceDoesNotEnableNewStartupOnImport() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = try open(dir)
        try populate(model)
        model.saveWorkspace(TunnelWorkspace(name: "Daily", tunnelIDs: ["db", "web"], autoStart: true))
        let exported = try model.exportConfigData()
        model.clearAllConfig()
        try model.importConfigData(exported, mode: .replace)
        #expect(model.config.workspaces.first?.tunnelIDs == ["db", "web"])
        #expect(model.startupSelection.workspaceIDs.isEmpty)
        try model.importConfigData(exported, mode: .merge)
        #expect(model.config.workspaces.count == 1)
        model.deleteTunnel(id: "web")
        #expect(model.config.workspaces.first?.tunnelIDs == ["db"])
    }
}
