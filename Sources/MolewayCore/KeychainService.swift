import Foundation
import Security

/// Keychain 存取错误。
public enum KeychainError: Error, LocalizedError, Equatable, Sendable {
    case unexpectedStatus(OSStatus)
    case dataEncodingFailed
    case dataDecodingFailed

    public var errorDescription: String? {
        switch self {
        case let .unexpectedStatus(status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "未知错误"
            return "钥匙串操作失败(\(status)): \(message)"
        case .dataEncodingFailed:
            return "无法编码密码数据"
        case .dataDecodingFailed:
            return "无法解码钥匙串中的密码数据"
        }
    }
}

/// 密码存储抽象，便于测试时注入内存实现。
public protocol KeychainStoring: Sendable {
    /// 写入或更新指定引用的密码。
    func setPassword(_ password: String, for reference: String) throws
    /// 读取指定引用的密码；不存在时返回 nil。
    func password(for reference: String) throws -> String?
    /// 删除指定引用的密码。
    func deletePassword(for reference: String) throws
}

/// 基于 macOS Keychain(Generic Password) 的密码存储。
/// 密码不写入 config.json，只通过 `keychainRef` 引用。
public struct KeychainService: KeychainStoring, Sendable {
    public let service: String

    private let current: KeychainItems
    private let legacy: KeychainItems?

    public init(service: String = MolewayIdentity.current) {
        self.init(service: service, makeStore: SystemKeychainItems.init(service:))
    }

    init(service: String = MolewayIdentity.current, makeStore: (String) -> KeychainItems) {
        self.service = service
        current = makeStore(service)
        // 指定自定义服务的调用者不能读取或修改 Moleway 的旧条目。
        legacy = service == MolewayIdentity.current ? makeStore(MolewayIdentity.legacy) : nil
    }

    public func password(for reference: String) throws -> String? {
        // 只有条目不存在时才回退。拒绝访问、钥匙串锁定等错误应原样传递。
        if let value = try current.password(for: reference) { return value }
        return try legacy?.password(for: reference)
    }

    public func setPassword(_ password: String, for reference: String) throws {
        // 已有凭据原地更新，保留旧版访问能力。新凭据只创建在当前服务下。
        if try current.update(password, for: reference) { return }
        if try legacy?.update(password, for: reference) == true { return }
        try current.add(password, for: reference)
    }

    public func deletePassword(for reference: String) throws {
        // 先清理回退项，防止删除当前项后意外重新启用旧密码。
        try legacy?.deletePassword(for: reference)
        try current.deletePassword(for: reference)
    }
}

protocol KeychainItems: Sendable {
    func password(for reference: String) throws -> String?
    /// 仅在条目不存在时返回 false。
    func update(_ password: String, for reference: String) throws -> Bool
    func add(_ password: String, for reference: String) throws
    func deletePassword(for reference: String) throws
}

private struct SystemKeychainItems: KeychainItems {
    let service: String

    private func baseQuery(reference: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: reference
        ]
    }

    func update(_ password: String, for reference: String) throws -> Bool {
        let attributes = [kSecValueData as String: Data(password.utf8)]
        let status = SecItemUpdate(baseQuery(reference: reference) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        return true
    }

    func add(_ password: String, for reference: String) throws {
        var attributes = baseQuery(reference: reference)
        attributes[kSecValueData as String] = Data(password.utf8)
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    func password(for reference: String) throws -> String? {
        var query = baseQuery(reference: reference)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data else {
            throw KeychainError.dataDecodingFailed
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw KeychainError.dataDecodingFailed
        }
        return text
    }

    func deletePassword(for reference: String) throws {
        let status = SecItemDelete(baseQuery(reference: reference) as CFDictionary)
        if status == errSecItemNotFound || status == errSecSuccess {
            return
        }
        throw KeychainError.unexpectedStatus(status)
    }
}
