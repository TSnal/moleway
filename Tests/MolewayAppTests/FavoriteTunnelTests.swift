import Foundation
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

@MainActor
struct FavoriteTunnelTests {
    private func makeModel(in directory: URL) throws -> AppModel {
        let ssh = try makeAppFakeSSHScript(directory: directory, mode: .success)
        return AppModel(
            configStore: ConfigStore(fileURL: directory.appendingPathComponent("config.json")),
            dataDirectory: directory,
            keychain: InMemoryKeychain(),
            sshPath: ssh.path,
            singleInstanceLockEnabled: false,
            autoStartOnLaunch: false
        )
    }

    @Test func persistsByIDAndPrunesDeletedTunnels() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        do {
            let model = try makeModel(in: dir)
            model.addServer(makeAppServer())
            model.addTunnel(makeAppTunnel(id: "one", localPort: try findFreeAppPort()))
            model.addTunnel(makeAppTunnel(id: "two", localPort: try findFreeAppPort()))
            model.toggleFavorite(id: "one")
            model.toggleFavorite(id: "two")
            model.toggleFavorite(id: "unknown")
            var tunnel = try #require(model.tunnel(withID: "one"))
            tunnel.name = "renamed"
            model.updateTunnel(tunnel)
        }

        let reopened = try makeModel(in: dir)
        #expect(reopened.favoriteTunnelIDs == ["one", "two"])
        #expect(reopened.favoriteTunnels.first?.name == "renamed")
        #expect(reopened.favoriteTunnels.allSatisfy { !$0.autoStart })
        reopened.deleteTunnel(id: "two")
        #expect(reopened.favoriteTunnelIDs == ["one"])
        reopened.deleteServer(id: "server-1")
        #expect(reopened.favoriteTunnelIDs.isEmpty)
        let saved = try Data(contentsOf: dir.appendingPathComponent("favorites.json"))
        #expect(try JSONDecoder().decode([String].self, from: saved).isEmpty)
    }

    @Test func startsOnlyMissingFavoritesAcrossServers() async throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = try makeModel(in: dir)
        defer { model.stopAllAndWait() }
        model.addServer(makeAppServer(id: "a"))
        model.addServer(makeAppServer(id: "b"))
        model.addTunnel(makeAppTunnel(id: "first", serverId: "a", localPort: try findFreeAppPort()))
        model.addTunnel(makeAppTunnel(id: "second", serverId: "b", localPort: try findFreeAppPort()))
        model.addTunnel(makeAppTunnel(id: "other", serverId: "b", localPort: try findFreeAppPort()))

        model.startTunnel(id: "first")
        try #require(await waitUntilAsync { model.state(for: "first") == .running })
        let originalPID = try #require(model.processIdentifier(for: "first"))
        model.addRunningToFavorites()
        #expect(model.favoriteTunnelIDs == ["first"])
        #expect(!model.canStartFavorites)
        model.toggleFavorite(id: "first")
        #expect(model.favoriteTunnelIDs.isEmpty)
        model.toggleFavorite(id: "first")
        model.toggleFavorite(id: "second")
        #expect(model.canStartFavorites)
        model.startFavorites()
        model.startFavorites()
        try #require(await waitUntilAsync { model.state(for: "second") == .running })
        #expect(model.processIdentifier(for: "first") == originalPID)
        #expect(model.state(for: "other") == .stopped)
        #expect(!model.canStartFavorites)
    }

    @Test func skipsPendingConnectionsAndAllowsRetryAfterFailure() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = try makeModel(in: dir)
        model.addServer(makeAppServer())
        model.addTunnel(makeAppTunnel(id: "one", localPort: try findFreeAppPort()))
        model.toggleFavorite(id: "one")
        for state in [TunnelState.checking, .connecting, .reconnecting(attempt: 1, nextRetryDelay: 2)] {
            model.applyPreviewState(states: ["one": state])
            #expect(!model.canStartFavorites)
        }
        model.applyPreviewState(states: ["one": .failed("timeout")])
        #expect(model.canStartFavorites)
        model.clearAllConfig()
        #expect(model.favoriteTunnelIDs.isEmpty)
    }
}
