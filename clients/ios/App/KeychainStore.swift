import AppUI
import Foundation
import Security

/// Errors raised when interacting with the iOS Keychain.
enum KeychainStoreError: LocalizedError, Sendable, Equatable {
    case unexpectedStatus(OSStatus)
    case unexpectedData

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error: \(message) (\(status))."
            }
            return "Keychain error (OSStatus \(status))."
        case .unexpectedData:
            return "Keychain returned unexpected credential data."
        }
    }
}

/// Device-local iOS Keychain credential store backed by `kSecClassGenericPassword`.
///
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so credentials remain available to
/// background download sessions without requiring iCloud Keychain sync or paid entitlements.
struct KeychainStore: CredentialProvider, Sendable {
    static let defaultService = "dev.taiyaku.credentials"

    let service: String

    init(service: String = KeychainStore.defaultService) {
        self.service = service
    }

    func credentials(for authRef: String) throws -> SourceCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: authRef,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
        guard let data = item as? Data else {
            throw KeychainStoreError.unexpectedData
        }
        return try JSONDecoder().decode(SourceCredentials.self, from: data)
    }

    func saveCredentials(_ credentials: SourceCredentials, for authRef: String) throws {
        let data = try JSONEncoder().encode(credentials)
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: authRef,
        ]
        let attributesToUpdate: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainStoreError.unexpectedStatus(updateStatus)
        }

        var addQuery = matchQuery
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecValueData as String] = data

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(addStatus)
        }
    }

    func deleteCredentials(for authRef: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: authRef,
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
    }
}
