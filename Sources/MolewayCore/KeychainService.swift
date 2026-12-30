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

    public init(service: String = "com.fushan.moleway") {
        self.service = service
    }

    private func baseQuery(reference: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: reference
        ]
    }

    public func setPassword(_ password: String, for reference: String) throws {
        guard let data = password.data(using: .utf8) else {
            throw KeychainError.dataEncodingFailed
        }

        let query = baseQuery(reference: reference)
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = data
            let addStatus = SecItemAdd(attributes as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
            return
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }

        let updateAttributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        guard updateStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    public func password(for reference: String) throws -> String? {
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

    public func deletePassword(for reference: String) throws {
        let status = SecItemDelete(baseQuery(reference: reference) as CFDictionary)
        if status == errSecItemNotFound || status == errSecSuccess {
            return
        }
        throw KeychainError.unexpectedStatus(status)
    }
}
