import Foundation
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

@MainActor
struct OverviewFilterTests {
    private func makeModel(in dir: URL, states: [TunnelState]) throws -> AppModel {
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        let tunnels = states.indices.map { makeAppTunnel(id: "t\($0)", localPort: 3000 + $0) }
        try store.save(Config(servers: [makeAppServer()], tunnels: tunnels))
        let model = AppModel(configStore: store, keychain: InMemoryKeychain(), autoStartOnLaunch: false)
        model.applyPreviewState(states: Dictionary(uniqueKeysWithValues: zip(tunnels.map(\.id), states)))
        return model
    }

    @Test func stoppedFilterTracksOnlyStoppedTunnels() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = try makeModel(in: dir, states: Array(repeating: .running, count: 7)
                                  + Array(repeating: .stopped, count: 5))
        func stoppedIDs() -> [String] {
            model.config.tunnels.map(\.id).filter { model.matchesOverviewFilter(.stopped, tunnelID: $0) }
        }
        #expect(stoppedIDs() == ["t7", "t8", "t9", "t10", "t11"])
        #expect(model.stoppedTunnelCount == 5)
        var states = model.tunnelStates
        states["t7"] = .connecting
        model.applyPreviewState(states: states)
        #expect(stoppedIDs() == ["t8", "t9", "t10", "t11"])
        #expect(model.stoppedTunnelCount == 4)
    }

    @Test func overviewFiltersDistinguishFailuresAndConnectionPhases() throws {
        let dir = try makeAppTempDirectory()
        defer { cleanupAppTempDirectory(dir) }
        let model = try makeModel(in: dir, states: [
            .stopped, .checking, .connecting, .running, .reconnecting(attempt: 2, nextRetryDelay: 4),
            .portBusy(pid: nil, name: nil), .authFailed("denied"), .failed("timeout")
        ])
        model.toggleFavorite(id: "t0")
        model.toggleFavorite(id: "t3")
        let expected: [OverviewFilter: [String]] = [
            .all: model.config.tunnels.map(\.id), .favorites: ["t0", "t3"], .running: ["t3"],
            .stopped: ["t0"], .failed: ["t5", "t6", "t7"], .reconnecting: ["t4"]
        ]
        for filter in OverviewFilter.allCases {
            let ids = model.config.tunnels.map(\.id).filter { model.matchesOverviewFilter(filter, tunnelID: $0) }
            #expect(ids == expected[filter])
            #expect(model.tunnelCount(matching: filter) == ids.count)
        }
    }
}
