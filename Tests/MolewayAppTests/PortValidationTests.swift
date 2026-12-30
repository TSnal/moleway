import Foundation
import Testing
@testable import MolewayCore
@testable import MolewayAppCore

@Suite("TunnelFormValidator 端口校验")
struct TunnelFormValidatorTests {
    @Test func parsePortAcceptsOnlyValidRange() {
        #expect(TunnelFormValidator.parsePort("8080") == 8080)
        #expect(TunnelFormValidator.parsePort(" 1 ") == 1)
        #expect(TunnelFormValidator.parsePort("65535") == 65535)
        #expect(TunnelFormValidator.parsePort("0") == nil)
        #expect(TunnelFormValidator.parsePort("65536") == nil)
        #expect(TunnelFormValidator.parsePort("-1") == nil)
        #expect(TunnelFormValidator.parsePort("abc") == nil)
        #expect(TunnelFormValidator.parsePort("") == nil)
        #expect(TunnelFormValidator.parsePort("80.5") == nil)
    }

    @Test func conflictRulesUseAddressAndWildcard() {
        let existing = [
            makeAppTunnel(id: "t1", name: "MySQL", bindAddress: "0.0.0.0", localPort: 3306),
            makeAppTunnel(id: "t2", name: "Redis", bindAddress: "127.0.0.1", localPort: 6379)
        ]
        let wildcardConflict = TunnelFormValidator.conflictingTunnel(
            address: "127.0.0.1",
            port: 3306,
            existingTunnels: existing,
            excludingID: nil
        )
        #expect(wildcardConflict?.id == "t1")

        let sameConflict = TunnelFormValidator.conflictingTunnel(
            address: "127.0.0.1",
            port: 6379,
            existingTunnels: existing,
            excludingID: nil
        )
        #expect(sameConflict?.id == "t2")

        // 不同地址且无通配冲突。
        #expect(TunnelFormValidator.conflictingTunnel(
            address: "192.168.1.10",
            port: 6379,
            existingTunnels: existing,
            excludingID: nil
        ) == nil)

        // 编辑自身不应与自己冲突。
        #expect(TunnelFormValidator.conflictingTunnel(
            address: "127.0.0.1",
            port: 6379,
            existingTunnels: existing,
            excludingID: "t2"
        ) == nil)
    }

    @Test func checkPortPrefersConflictAndReportsStatuses() {
        let existing = [makeAppTunnel(id: "t1", name: "MySQL", localPort: 3306)]
        let stub = StubPortChecker(results: [
            "127.0.0.1:8080": .inUse(pid: 42, name: "node"),
            "127.0.0.1:80": .privileged,
            "127.0.0.1:9999": .invalidAddress("地址不在本机网卡上: 127.0.0.1")
        ])

        let conflict = TunnelFormValidator.checkPort(
            address: "127.0.0.1",
            port: 3306,
            existingTunnels: existing,
            excludingID: nil,
            checker: stub
        )
        #expect(conflict == .conflict(tunnelName: "MySQL"))
        // 冲突优先于端口检测，不应再调用底层检测器。
        #expect(stub.checkedKeys.isEmpty)

        let inUse = TunnelFormValidator.checkPort(
            address: "127.0.0.1",
            port: 8080,
            existingTunnels: existing,
            excludingID: nil,
            checker: stub
        )
        #expect(inUse == .inUse(pid: 42, name: "node"))

        let privileged = TunnelFormValidator.checkPort(
            address: "127.0.0.1",
            port: 80,
            existingTunnels: existing,
            excludingID: nil,
            checker: stub
        )
        #expect(privileged == .privileged)

        let available = TunnelFormValidator.checkPort(
            address: "127.0.0.1",
            port: 18080,
            existingTunnels: existing,
            excludingID: nil,
            checker: stub
        )
        #expect(available == .available)

        let invalidPort = TunnelFormValidator.checkPort(
            address: "127.0.0.1",
            port: nil,
            existingTunnels: existing,
            excludingID: nil,
            checker: stub
        )
        if case .invalid = invalidPort {} else {
            Issue.record("期望 invalid，实际 \(invalidPort)")
        }
    }

    @Test func savePolicyAllowsOverrideOnlyForInUseAndPrivileged() {
        #expect(PortFieldStatus.available.allowsSaving(forceSave: false))
        #expect(!PortFieldStatus.inUse(pid: 1, name: "x").allowsSaving(forceSave: false))
        #expect(PortFieldStatus.inUse(pid: 1, name: "x").allowsSaving(forceSave: true))
        #expect(!PortFieldStatus.privileged.allowsSaving(forceSave: false))
        #expect(PortFieldStatus.privileged.allowsSaving(forceSave: true))
        #expect(!PortFieldStatus.conflict(tunnelName: "t").allowsSaving(forceSave: false))
        #expect(!PortFieldStatus.conflict(tunnelName: "t").allowsSaving(forceSave: true))
        #expect(!PortFieldStatus.invalid("bad").allowsSaving(forceSave: true))
        #expect(!PortFieldStatus.checking.allowsSaving(forceSave: true))
        #expect(!PortFieldStatus.idle.allowsSaving(forceSave: true))

        #expect(PortFieldStatus.inUse(pid: 1, name: "x").isOverridable)
        #expect(PortFieldStatus.privileged.isOverridable)
        #expect(!PortFieldStatus.conflict(tunnelName: "t").isOverridable)
    }

    @Test func suggestPortSkipsOccupiedAndConflictingPorts() {
        let existing = [makeAppTunnel(id: "t1", bindAddress: "127.0.0.1", localPort: 18092)]
        let stub = StubPortChecker(
            results: [
                "127.0.0.1:18091": .inUse(pid: 7, name: "nc")
            ],
            defaultResult: .available
        )
        let suggestion = TunnelFormValidator.suggestAvailablePort(
            near: 18090,
            address: "127.0.0.1",
            existingTunnels: existing,
            excludingID: nil,
            checker: stub
        )
        #expect(suggestion == 18093)
    }

    @Test func bindAddressHelpers() {
        #expect(BindAddressHelper.isLoopback("127.0.0.1"))
        #expect(BindAddressHelper.isLoopback("localhost"))
        #expect(BindAddressHelper.isLoopback("::1"))
        #expect(!BindAddressHelper.isLoopback("0.0.0.0"))
        #expect(BindAddressHelper.isNonLocal("0.0.0.0"))
        #expect(BindAddressHelper.isNonLocal("192.168.1.10"))
        #expect(!BindAddressHelper.isNonLocal("127.0.0.1"))
        #expect(BindAddressHelper.isWildcard("0.0.0.0"))
        #expect(BindAddressHelper.isWildcard("*"))

        let interfaces = [
            InterfaceAddress(interfaceName: "lo0", address: "127.0.0.1", family: .ipv4),
            InterfaceAddress(interfaceName: "en0", address: "192.168.1.10", family: .ipv4)
        ]
        #expect(BindAddressHelper.isOnLocalMachine("127.0.0.1", interfaces: interfaces))
        #expect(BindAddressHelper.isOnLocalMachine("192.168.1.10", interfaces: interfaces))
        #expect(BindAddressHelper.isOnLocalMachine("0.0.0.0", interfaces: interfaces))
        #expect(!BindAddressHelper.isOnLocalMachine("10.0.0.99", interfaces: interfaces))

        let options = BindAddressHelper.options(interfaces: interfaces)
        #expect(options.first?.address == "127.0.0.1")
        #expect(options.contains { $0.address == "192.168.1.10" })
        #expect(options.last?.address == "0.0.0.0")
    }

    @Test func baseValidationErrors() {
        let servers = [makeAppServer()]
        let errors = TunnelFormValidator.baseValidationErrors(
            name: " ",
            serverId: "missing",
            availableServers: servers,
            remoteHost: "",
            remotePortText: "70000"
        )
        #expect(Set(errors) == Set(["nameRequired", "serverRequired", "remoteHostRequired", "remotePortInvalid"]))
        #expect(TunnelFormValidator.baseValidationErrors(
            name: "MySQL",
            serverId: "server-1",
            availableServers: servers,
            remoteHost: "127.0.0.1",
            remotePortText: "3306"
        ).isEmpty)
    }
}

@Suite("TunnelFormModel 防抖与表单")
@MainActor
struct TunnelFormModelTests {
    private func makeForm(
        stub: StubPortChecker,
        existing: [Tunnel] = [],
        tunnel: Tunnel? = nil,
        debounce: UInt64 = 10_000_000
    ) -> TunnelFormModel {
        let form = TunnelFormModel(
            tunnel: tunnel,
            servers: [makeAppServer()],
            existingTunnels: existing,
            checker: stub,
            defaultServerId: "server-1",
            debounceNanoseconds: debounce
        )
        form.name = "MySQL"
        return form
    }

    @Test func debounceUsesOnlyLatestPortInput() async {
        let stub = StubPortChecker()
        let form = makeForm(stub: stub, debounce: 80_000_000)
        form.localPortText = "18090"
        #expect(form.portStatus == .checking)
        form.localPortText = "18091"
        #expect(form.portStatus == .checking)

        let done = await waitUntilAsync(timeout: 2) { form.portStatus == .available }
        #expect(done)
        #expect(stub.checkedKeys == ["127.0.0.1:18091"])
        #expect(form.canSave)
    }

    @Test func occupiedPortBlocksSaveUnlessOverride() async {
        let stub = StubPortChecker(results: ["127.0.0.1:18090": .inUse(pid: 42, name: "node")])
        let form = makeForm(stub: stub)
        form.localPortText = "18090"
        let status = await form.validateImmediately()
        #expect(status == .inUse(pid: 42, name: "node"))
        #expect(!form.canSave)
        #expect(form.showForceSaveOption)
        form.forceSaveWhileBusy = true
        #expect(form.canSave)

        let tunnel = form.makeTunnel()
        #expect(tunnel?.localPort == 18090)
        #expect(tunnel?.name == "MySQL")
        #expect(tunnel?.serverId == "server-1")
    }

    @Test func conflictBlocksSaveEvenWithOverride() async {
        let existing = [makeAppTunnel(id: "t1", name: "MySQL", localPort: 3306)]
        let stub = StubPortChecker()
        let form = makeForm(stub: stub, existing: existing)
        form.localPortText = "3306"
        let status = await form.validateImmediately()
        #expect(status == .conflict(tunnelName: "MySQL"))
        form.forceSaveWhileBusy = true
        #expect(!form.canSave)
    }

    @Test func suggestPortUpdatesFieldAndStatus() async {
        let stub = StubPortChecker(
            results: ["127.0.0.1:18091": .inUse(pid: 7, name: "nc")],
            defaultResult: .available
        )
        let form = makeForm(stub: stub)
        form.localPortText = "18090"
        await form.validateImmediately()
        let suggestion = await form.suggestAvailablePortAndCheck()
        #expect(suggestion == 18092)
        #expect(form.localPortText == "18092")
        #expect(form.portStatus == .available)
        #expect(form.canSave)
    }

    @Test func editingPreservesIdentifierAndFields() async {
        let original = makeAppTunnel(
            id: "keep-id",
            name: "Redis",
            localPort: 6379,
            remotePort: 6380,
            openAction: OpenAction(kind: .url, value: "http://localhost:6379"),
            note: "old note"
        )
        let stub = StubPortChecker()
        let form = ToolTunnelFormWrapper.makeForm(stub: stub, tunnel: original)
        form.name = "Redis 2"
        form.localPortText = "16379"
        form.note = "new note"
        await form.validateImmediately()
        #expect(form.canSave)
        let updated = form.makeTunnel()
        #expect(updated?.id == "keep-id")
        #expect(updated?.localPort == 16379)
        #expect(updated?.remotePort == 6380)
        #expect(updated?.openAction.kind == .url)
        #expect(updated?.note == "new note")
        #expect(form.isEditing)
        #expect(form.editingTunnelID == "keep-id")
    }
}

@MainActor
enum ToolTunnelFormWrapper {
    static func makeForm(stub: StubPortChecker, tunnel: Tunnel) -> TunnelFormModel {
        TunnelFormModel(
            tunnel: tunnel,
            servers: [makeAppServer()],
            existingTunnels: [tunnel],
            checker: stub,
            debounceNanoseconds: 10_000_000
        )
    }
}
