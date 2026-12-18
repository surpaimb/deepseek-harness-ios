import Foundation
import Security

public struct DSHKeychainError: Error, LocalizedError, Sendable {
    public let status: OSStatus

    public var errorDescription: String? {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)."
    }
}

/// Uses the host's default Keychain access group.
public struct DSHCredentials: Sendable {
    public let service: String

    public init(hostBundleID: String) {
        self.init(service: hostBundleID + ".dsh-models")
    }

    init(service: String) {
        self.service = service
    }

    public func get(account: String) throws -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw DSHKeychainError(status: status) }
        guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw DSHKeychainError(status: errSecDecode)
        }
        return key
    }

    public func set(_ key: String, account: String) throws {
        let identity = query(account)
        let attributes = [kSecValueData as String: Data(key.utf8)]
        var item = identity
        item[kSecValueData as String] = attributes[kSecValueData as String]
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        }
        guard status == errSecSuccess else { throw DSHKeychainError(status: status) }
    }

    public func remove(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DSHKeychainError(status: status)
        }
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
