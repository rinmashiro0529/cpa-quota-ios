import Foundation
#if canImport(Security)
import Security
#endif

/// Shared App Group and Keychain Access Group identifiers used between the main
/// app and its extensions. Management keys never use the shared Keychain group.
public enum CPAQuotaSharedStorage {
    public static let appGroupIdentifier = "group.icu.nahida.cpaquota"
    public static let keychainAccessGroupSuffix = "icu.nahida.cpaquota.shared"
    public static let appIdentifierPrefixInfoKey = "CPAQuotaAppIdentifierPrefix"

    /// Resolves `<TeamID>.icu.nahida.cpaquota.shared` when the bundle was signed
    /// with an App Identifier Prefix. Returns `nil` in unsigned CI/test builds.
    public static func resolvedKeychainAccessGroup(bundle: Bundle = .main) -> String? {
        guard let rawPrefix = bundle.object(forInfoDictionaryKey: appIdentifierPrefixInfoKey) as? String else {
            return nil
        }
        let prefix = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !prefix.contains("$("), prefix.hasSuffix(".") else {
            return nil
        }
        return prefix + keychainAccessGroupSuffix
    }
}

/// Stores arbitrary chat credentials (client API keys, search provider keys)
/// under caller-chosen account names. Values are opaque secrets to the store.
public protocol ChatSecretStore: Sendable {
    func loadSecret(account: String) async throws -> String?
    func saveSecret(_ value: String, account: String) async throws
    func removeSecret(account: String) async throws
}

public actor MemorySecretStore: ChatSecretStore {
    private var secrets: [String: String] = [:]

    public init() {}

    public func loadSecret(account: String) async throws -> String? {
        secrets[account]
    }

    public func saveSecret(_ value: String, account: String) async throws {
        secrets[account] = value
    }

    public func removeSecret(account: String) async throws {
        secrets.removeValue(forKey: account)
    }
}

#if canImport(Security)
public actor KeychainSecretStore: ChatSecretStore {
    private let service: String
    private let accessGroup: String?

    public init(service: String = "CPAQuotaKit.ChatCredentials", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    /// Uses the shared Keychain access group when signed with an App Identifier
    /// Prefix, and falls back to the default app Keychain group otherwise.
    public static var sharedDefault: KeychainSecretStore {
        KeychainSecretStore(accessGroup: CPAQuotaSharedStorage.resolvedKeychainAccessGroup())
    }

    public func loadSecret(account: String) async throws -> String? {
        if let accessGroup {
            switch try loadSingle(account: account, accessGroup: accessGroup) {
            case .found(let value):
                return value
            case .notFound:
                // Transparently migrate keys saved before Keychain Sharing was enabled.
                if case .found(let legacyValue) = try loadSingle(account: account, accessGroup: nil) {
                    if let migrated = try? saveSingle(legacyValue, account: account, accessGroup: accessGroup), migrated {
                        _ = try? deleteSingle(account: account, accessGroup: nil)
                    }
                    return legacyValue
                }
                return nil
            case .missingEntitlement:
                break
            }
        }
        switch try loadSingle(account: account, accessGroup: nil) {
        case .found(let value):
            return value
        case .notFound:
            return nil
        case .missingEntitlement:
            throw CPAError(.secureStorageUnavailable)
        }
    }

    public func saveSecret(_ value: String, account: String) async throws {
        if let accessGroup {
            if try saveSingle(value, account: account, accessGroup: accessGroup) {
                // Clean up any legacy copy in the default group so removals stay consistent.
                _ = try? deleteSingle(account: account, accessGroup: nil)
                return
            }
        }
        guard try saveSingle(value, account: account, accessGroup: nil) else {
            throw CPAError(.secureStorageUnavailable)
        }
    }

    public func removeSecret(account: String) async throws {
        if let accessGroup {
            _ = try deleteSingle(account: account, accessGroup: accessGroup)
        }
        _ = try deleteSingle(account: account, accessGroup: nil)
    }

    private enum LoadOutcome {
        case found(String)
        case notFound
        case missingEntitlement
    }

    private func loadSingle(account: String, accessGroup: String?) throws -> LoadOutcome {
        var query = baseQuery(account: account, accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, data.count <= 16_384,
                  let text = String(data: data, encoding: .utf8) else {
                throw CPAError(.secureStorageFailure)
            }
            return .found(text)
        case errSecItemNotFound:
            return .notFound
        case errSecMissingEntitlement:
            return .missingEntitlement
        default:
            throw CPAError(.secureStorageFailure, statusCode: Int(status))
        }
    }

    private func saveSingle(_ value: String, account: String, accessGroup: String?) throws -> Bool {
        let data = Data(value.utf8)
        guard data.count <= 16_384 else { throw CPAError(.secureStorageFailure) }
        let query = baseQuery(account: account, accessGroup: accessGroup)

        let updateStatus = SecItemUpdate(query as CFDictionary,
                                         updateAttributes(for: data) as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            return true
        case errSecMissingEntitlement:
            return false
        case errSecItemNotFound:
            let addStatus = SecItemAdd(addAttributes(for: account, data: data, accessGroup: accessGroup) as CFDictionary, nil)
            switch addStatus {
            case errSecSuccess:
                return true
            case errSecMissingEntitlement:
                return false
            case errSecDuplicateItem:
                // Another store instance created the item after our lookup; retry the update once.
                let retryStatus = SecItemUpdate(query as CFDictionary,
                                                updateAttributes(for: data) as CFDictionary)
                guard retryStatus == errSecSuccess else {
                    throw CPAError(.secureStorageFailure, statusCode: Int(retryStatus))
                }
                return true
            default:
                throw CPAError(.secureStorageFailure, statusCode: Int(addStatus))
            }
        default:
            throw CPAError(.secureStorageFailure, statusCode: Int(updateStatus))
        }
    }

    private func deleteSingle(account: String, accessGroup: String?) throws -> Bool {
        let status = SecItemDelete(baseQuery(account: account, accessGroup: accessGroup) as CFDictionary)
        switch status {
        case errSecSuccess, errSecItemNotFound:
            return true
        case errSecMissingEntitlement:
            return false
        default:
            throw CPAError(.secureStorageFailure, statusCode: Int(status))
        }
    }

    private func baseQuery(account: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func updateAttributes(for data: Data) -> [String: Any] {
        [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
    }

    private func addAttributes(for account: String, data: Data, accessGroup: String?) -> [String: Any] {
        // Synchronizable defaults to false; omit it so it never combines with ThisDeviceOnly.
        var attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        if let accessGroup {
            attrs[kSecAttrAccessGroup as String] = accessGroup
        }
        return attrs
    }
}
#else
// No Security framework: refuse secure storage instead of falling back to plaintext.
public actor KeychainSecretStore: ChatSecretStore {
    private let service: String
    private let accessGroup: String?

    public init(service: String = "CPAQuotaKit.ChatCredentials", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public static var sharedDefault: KeychainSecretStore {
        KeychainSecretStore(accessGroup: nil)
    }

    public func loadSecret(account: String) async throws -> String? {
        throw CPAError(.secureStorageUnavailable)
    }

    public func saveSecret(_ value: String, account: String) async throws {
        throw CPAError(.secureStorageUnavailable)
    }

    public func removeSecret(account: String) async throws {
        throw CPAError(.secureStorageUnavailable)
    }
}
#endif
