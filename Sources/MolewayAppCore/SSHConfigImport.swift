import Foundation
import MolewayCore

/// SSH config 导入预览项（供 UI 勾选与重复提示）。
public struct SSHConfigImportItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let host: SSHConfigHost
    /// 若与现有服务器同名或连接参数相同，记录已有服务器名称用于重复提示。
    public let duplicateServerName: String?

    public var isDuplicate: Bool { duplicateServerName != nil }

    public init(id: String, host: SSHConfigHost, duplicateServerName: String? = nil) {
        self.id = id
        self.host = host
        self.duplicateServerName = duplicateServerName
    }
}
