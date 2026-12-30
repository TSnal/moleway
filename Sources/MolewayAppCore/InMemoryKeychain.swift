import Foundation
import MolewayCore

/// 内存钥匙串实现：用于单元测试与截图渲染，绝不触碰真实用户 Keychain。
public final class InMemoryKeychain: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init(initial: [String: String] = [:]) {
        self.storage = initial
    }

    public func setPassword(_ password: String, for reference: String) throws {
        lock.lock()
        storage[reference] = password
        lock.unlock()
    }

    public func password(for reference: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[reference]
    }

    public func deletePassword(for reference: String) throws {
        lock.lock()
        storage.removeValue(forKey: reference)
        lock.unlock()
    }
}
