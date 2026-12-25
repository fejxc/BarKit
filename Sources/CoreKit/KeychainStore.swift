import Foundation
import OSLog
import Security

/// 通用 Keychain 凭据存储（kSecClassGenericPassword，按 service + account 隔离）。
/// 采用 upsert（先 SecItemUpdate，仅不存在时 SecItemAdd），避免「先删后加」在
/// 钥匙串异常时永久丢失已保存密码。
public final class KeychainStore: @unchecked Sendable {
    private let service: String
    private let logger = Logger(subsystem: BarKitPaths.bundleID, category: "keychain")

    public init(service: String = BarKitPaths.bundleID) {
        self.service = service
    }

    private func baseQuery(for account: String, service: String? = nil) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service ?? self.service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    public func save(_ value: String, for account: String) -> Bool {
        let data = Data(value.utf8)
        let query = baseQuery(for: account)
        let attributes = [kSecValueData as String: data] as CFDictionary
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else {
            logger.error("钥匙串更新失败（status \(updateStatus)）")
            return false
        }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            logger.error("钥匙串写入失败（status \(status)）")
        }
        return status == errSecSuccess
    }

    /// 读取；`legacyServices` 用于迁移期兼容旧服务名（按给定顺序回退查找）。
    public func load(for account: String, legacyServices: [String] = []) -> String? {
        for candidate in [service] + legacyServices {
            var query = baseQuery(for: account, service: candidate)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data, let text = String(data: data, encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    public func exists(for account: String, legacyServices: [String] = []) -> Bool {
        for candidate in [service] + legacyServices {
            var query = baseQuery(for: account, service: candidate)
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecReturnAttributes as String] = true
            if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess { return true }
        }
        return false
    }

    public func delete(for account: String, service: String? = nil) {
        SecItemDelete(baseQuery(for: account, service: service) as CFDictionary)
    }
}
