import Foundation
import Testing
@testable import MolewayCore

private struct RecordedCommand: Equatable {
    let executable: String
    let arguments: [String]
}

private final class RecordingLoopbackExecutor: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [RecordedCommand] = []
    private let handler: @Sendable (String, [String]) -> LoopbackCommandResult

    init(handler: @escaping @Sendable (String, [String]) -> LoopbackCommandResult) {
        self.handler = handler
    }

    var calls: [RecordedCommand] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func executor(_ executable: String, _ arguments: [String]) -> LoopbackCommandResult {
        lock.lock()
        _calls.append(RecordedCommand(executable: executable, arguments: arguments))
        lock.unlock()
        return handler(executable, arguments)
    }
}

private let m5StubInterfaces: [InterfaceAddress] = [
    InterfaceAddress(interfaceName: "lo0", address: "127.0.0.1", family: .ipv4, netmask: "255.0.0.0"),
    InterfaceAddress(interfaceName: "en0", address: "192.168.1.10", family: .ipv4, netmask: "255.255.255.0"),
    InterfaceAddress(interfaceName: "utun4", address: "172.16.0.2", family: .ipv4, netmask: "255.255.255.255")
]

@Suite("M5 LoopbackRouteHelper 检测与修复")
struct M5LoopbackRouteHelperTests {
    @Test func strictIPv4ValidationAndEligibility() {
        #expect(LoopbackRouteHelper.normalizedIPv4("10.20.0.5") == "10.20.0.5")
        #expect(LoopbackRouteHelper.normalizedIPv4("192.168.1.255") == "192.168.1.255")
        #expect(LoopbackRouteHelper.isValidIPv4("0.0.0.0"))

        let invalid = [
            "",
            "10.20.0",
            "10.20.0.5.1",
            "10.20.0.256",
            "10.20.0.-1",
            "10.20.0.01",
            " 10.20.0.5",
            "10.20.0.5 ",
            "10.20.0.5\n",
            "10.20.0.5; rm -rf /",
            "10.20.0.5&&echo",
            "10.20.0.5\"",
            "10.20.0.5'",
            "::1",
            "fe80::1",
            "localhost"
        ]
        for ip in invalid {
            #expect(!LoopbackRouteHelper.isValidIPv4(ip), "应拒绝非法 IPv4: \(ip)")
            #expect(!LoopbackRouteHelper.isEligibleIPv4(ip), "应排除非法 IPv4: \(ip)")
        }

        #expect(!LoopbackRouteHelper.isEligibleIPv4("127.0.0.1"))
        #expect(!LoopbackRouteHelper.isEligibleIPv4("127.0.0.2"))
        #expect(!LoopbackRouteHelper.isEligibleIPv4("0.0.0.0"))
        #expect(LoopbackRouteHelper.isEligibleIPv4("10.20.0.5"))
    }

    @Test func detectsHijackedByTunAndSkipsIneligibleWithoutCommands() {
        let recorder = RecordingLoopbackExecutor { executable, arguments in
            #expect(executable == "/sbin/route")
            #expect(arguments == ["-n", "get", "10.20.0.5"])
            return LoopbackCommandResult(
                exitCode: 0,
                stdout: """
                route to: 10.20.0.5
                destination: 10.20.0.5
                    gateway: 192.168.1.1
                  interface: utun4
                """,
                stderr: ""
            )
        }
        let helper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: recorder.executor
        )

        let status = helper.status(for: "10.20.0.5")
        #expect(status == .hijackedByTUN(interface: "utun4", gateway: "192.168.1.1"))
        #expect(status.needsRepair)
        #expect(recorder.calls.count == 1)

        // 回环 / 通配 / IPv6 / 注入字符串不执行命令。
        #expect(helper.status(for: "127.0.0.1") == .ok)
        #expect(helper.status(for: "0.0.0.0") == .ok)
        #expect(helper.status(for: "::1") == .ok)
        #expect(helper.status(for: "10.20.0.5; touch /tmp/pwn") == .ok)
        #expect(recorder.calls.count == 1)
    }

    @Test func detectsMissingAliasAndOkayPhysicalRoutes() {
        let noRouteHelper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: { _, _ in
                LoopbackCommandResult(
                    exitCode: 1,
                    stdout: "route: writing to routing socket: not in table",
                    stderr: ""
                )
            }
        )
        #expect(noRouteHelper.status(for: "10.20.0.5") == .missingAlias)

        let physicalRouteHelper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: { _, _ in
                LoopbackCommandResult(
                    exitCode: 0,
                    stdout: """
                    destination: 10.20.0.5
                    gateway: 192.168.1.1
                    interface: en0
                    """,
                    stderr: ""
                )
            }
        )
        #expect(physicalRouteHelper.status(for: "10.20.0.5") == .missingAlias)

        // 物理网卡网段内地址视为正常。
        let subnetHelper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: { _, _ in
                LoopbackCommandResult(exitCode: 0, stdout: "interface: en0\ngateway: 192.168.1.1")
            }
        )
        #expect(subnetHelper.status(for: "192.168.1.25") == .ok)
        #expect(subnetHelper.status(for: "192.168.1.10") == .ok)

        // lo0 别名已存在时视为正常。
        let aliasHelper = LoopbackRouteHelper(
            localInterfaces: {
                m5StubInterfaces + [
                    InterfaceAddress(interfaceName: "lo0", address: "10.20.0.5", family: .ipv4, netmask: "255.255.255.255")
                ]
            },
            commandExecutor: { _, _ in
                LoopbackCommandResult(exitCode: 0, stdout: "interface: lo0\ngateway: 127.0.0.1")
            }
        )
        #expect(aliasHelper.status(for: "10.20.0.5") == .ok)

        // lo0 路由但未配置别名 -> missingAlias。
        let lo0WithoutAlias = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: { _, _ in
                LoopbackCommandResult(exitCode: 0, stdout: "interface: lo0\ngateway: 127.0.0.1")
            }
        )
        #expect(lo0WithoutAlias.status(for: "10.20.0.5") == .missingAlias)

        // 纯函数解析：无 gateway 字段。
        let info = LoopbackRouteHelper.parseRouteOutput("destination: 1.2.3.4\ninterface: utun9\n")
        #expect(info == RouteLookupInfo(interface: "utun9", gateway: nil))
        #expect(
            LoopbackRouteHelper.evaluate(
                ip: "10.20.0.5",
                routeOutput: "interface: utun9\n",
                interfaces: m5StubInterfaces
            ) == .hijackedByTUN(interface: "utun9", gateway: nil)
        )
    }

    @Test func repairUsesPasswordlessSudoWhenAvailable() {
        let recorder = RecordingLoopbackExecutor { _, _ in
            LoopbackCommandResult(exitCode: 0)
        }
        let helper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: recorder.executor
        )
        let ok = helper.repair(ip: "10.20.0.5")
        #expect(ok)
        #expect(recorder.calls == [
            RecordedCommand(
                executable: "/usr/bin/sudo",
                arguments: ["-n", "/sbin/ifconfig", "lo0", "alias", "10.20.0.5", "netmask", "255.255.255.255"]
            ),
            RecordedCommand(
                executable: "/usr/bin/sudo",
                arguments: ["-n", "/sbin/route", "-n", "add", "-host", "10.20.0.5", "127.0.0.1"]
            )
        ])
    }

    @Test func repairTriesRouteChangeWhenRouteAddFails() {
        let recorder = RecordingLoopbackExecutor { _, arguments in
            if arguments.contains("add") {
                return LoopbackCommandResult(exitCode: 1, stderr: "add failed")
            }
            return LoopbackCommandResult(exitCode: 0)
        }
        let helper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: recorder.executor
        )
        #expect(helper.repair(ip: "10.20.0.5"))
        #expect(recorder.calls.count == 3)
        #expect(recorder.calls[2].arguments == ["-n", "/sbin/route", "-n", "change", "-host", "10.20.0.5", "127.0.0.1"])
    }

    @Test func repairFallsBackToOsascriptAdministratorPrompt() {
        let recorder = RecordingLoopbackExecutor { executable, arguments in
            if executable == "/usr/bin/osascript" {
                #expect(arguments.count == 2)
                #expect(arguments.first == "-e")
                let script = arguments[1]
                #expect(script.contains("do shell script"))
                #expect(script.contains("with administrator privileges"))
                #expect(script.contains("/sbin/ifconfig lo0 alias 10.20.0.5 netmask 255.255.255.255"))
                #expect(script.contains("/sbin/route -n add -host 10.20.0.5 127.0.0.1"))
                #expect(script.contains("/sbin/route -n change -host 10.20.0.5 127.0.0.1"))
                return LoopbackCommandResult(exitCode: 0)
            }
            return LoopbackCommandResult(exitCode: 1, stderr: "a password is required")
        }
        let helper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: recorder.executor
        )
        #expect(helper.repair(ip: "10.20.0.5"))
        #expect(recorder.calls.count == 2)
        #expect(recorder.calls[0].executable == "/usr/bin/sudo")
        #expect(recorder.calls[1].executable == "/usr/bin/osascript")
    }

    @Test func repairFallsBackToOsascriptWhenRouteChangeFailsAndReportsFailure() {
        let failingRecorder = RecordingLoopbackExecutor { executable, arguments in
            if executable == "/usr/bin/osascript" {
                #expect(arguments.first == "-e")
                let script = arguments[1]
                #expect(!script.contains("; rm"))
                return LoopbackCommandResult(exitCode: 1, stderr: "user canceled")
            }
            if arguments.contains("alias") {
                return LoopbackCommandResult(exitCode: 0)
            }
            return LoopbackCommandResult(exitCode: 1, stderr: "route failed")
        }
        let helper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: failingRecorder.executor
        )
        #expect(!helper.repair(ip: "10.20.0.5"))
        #expect(failingRecorder.calls.map(\.executable) == [
            "/usr/bin/sudo",
            "/usr/bin/sudo",
            "/usr/bin/sudo",
            "/usr/bin/osascript"
        ])
    }

    @Test func repairRejectsInvalidAddressesWithoutRunningAnyCommand() {
        let recorder = RecordingLoopbackExecutor { _, _ in
            LoopbackCommandResult(exitCode: 0)
        }
        let helper = LoopbackRouteHelper(
            localInterfaces: { m5StubInterfaces },
            commandExecutor: recorder.executor
        )
        let rejected = [
            "10.20.0.5; touch /tmp/pwn",
            "10.20.0.5 && echo hi",
            "10.20.0.5\n",
            "10.20.0.01",
            "127.0.0.1",
            "0.0.0.0",
            "::1",
            ""
        ]
        for ip in rejected {
            #expect(!helper.repair(ip: ip), "应拒绝: \(ip)")
        }
        #expect(recorder.calls.isEmpty)
    }
}
