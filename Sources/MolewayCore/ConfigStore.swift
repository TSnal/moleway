import Foundation
import Darwin

/// ConfigStore 可能抛出的错误。
public enum ConfigStoreError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedVersion(found: Int, supported: Int)
    case atomicWriteFailed(path: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedVersion(found, supported):
            return "配置版本 \(found) 高于当前支持的版本 \(supported)"
        case let .atomicWriteFailed(path, code):
            return "原子写入配置失败: \(path) (errno \(code))"
        }
    }
}

/// 读写 `~/Library/Application Support/Moleway/config.json`。
/// 路径可注入，写入使用同目录临时文件 + rename 保证原子性。
public struct ConfigStore: Sendable {
    public let fileURL: URL

    /// 默认配置路径。
    public static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Moleway", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
    }

    public init(fileURL: URL = ConfigStore.defaultConfigURL) {
        self.fileURL = fileURL
    }

    /// 配置文件是否存在。
    public var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// 读取配置；文件不存在时返回默认的空配置（version=1）。
    public func load() throws -> Config {
        guard exists else {
            return Config()
        }
        let data = try Data(contentsOf: fileURL)
        let config = try JSONDecoder().decode(Config.self, from: data)
        if config.version > Config.currentVersion {
            throw ConfigStoreError.unsupportedVersion(found: config.version, supported: Config.currentVersion)
        }
        return config
    }

    /// 原子写入配置：先写到同目录临时文件，再 rename 替换目标文件。
    public func save(_ config: Config) throws {
        if config.version > Config.currentVersion {
            throw ConfigStoreError.unsupportedVersion(found: config.version, supported: Config.currentVersion)
        }

        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(config)
        data.append(0x0A) // 文件末尾保留单个换行

        let tempURL = directory.appendingPathComponent(
            ".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)"
        )

        do {
            try data.write(to: tempURL, options: [])
            // rename 在同一文件系统内是原子替换，不会出现被截断的 config.json。
            if rename(tempURL.path, fileURL.path) != 0 {
                let code = errno
                try? FileManager.default.removeItem(at: tempURL)
                throw ConfigStoreError.atomicWriteFailed(path: fileURL.path, code: code)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
