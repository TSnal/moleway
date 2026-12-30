// swift-tools-version: 5.9
import Foundation
import PackageDescription

// 本机 CLT 只带 Swift Testing 的 Testing.framework 与宏插件，SwiftPM 在增量编译时偶发
// 未把 TestingMacros 插件加入加载列表；显式补充 toolchain 中的插件目录以稳定测试编译。
let testingPluginCandidates = [
    "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing",
    "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
]
let testingPluginPath = testingPluginCandidates.first {
    FileManager.default.fileExists(atPath: $0)
}
let testSwiftSettings: [SwiftSetting] = testingPluginPath.map {
    [.unsafeFlags(["-plugin-path", $0])]
} ?? []

let package = Package(
    name: "Moleway",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "MolewayCore", targets: ["MolewayCore"]),
        .library(name: "MolewayAppCore", targets: ["MolewayAppCore"]),
        .executable(name: "moleway-cli", targets: ["moleway-cli"]),
        .executable(name: "moleway-askpass", targets: ["moleway-askpass"]),
        .executable(name: "Moleway", targets: ["Moleway"])
    ],
    targets: [
        .target(
            name: "MolewayCore",
            path: "Sources/MolewayCore"
        ),
        .target(
            name: "MolewayAppCore",
            dependencies: ["MolewayCore"],
            path: "Sources/MolewayAppCore"
        ),
        .executableTarget(
            name: "moleway-cli",
            dependencies: ["MolewayCore"],
            path: "Sources/moleway-cli"
        ),
        .executableTarget(
            name: "moleway-askpass",
            path: "Sources/moleway-askpass"
        ),
        .executableTarget(
            name: "Moleway",
            dependencies: ["MolewayCore", "MolewayAppCore"],
            path: "Sources/Moleway",
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "MolewayCoreTests",
            dependencies: ["MolewayCore"],
            path: "Tests/MolewayCoreTests",
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "MolewayAppTests",
            dependencies: ["MolewayCore", "MolewayAppCore"],
            path: "Tests/MolewayAppTests",
            swiftSettings: testSwiftSettings
        )
    ]
)
