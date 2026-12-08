import Foundation
#if canImport(Security)
import Security
#endif

/// Shared App Group and Keychain Access Group identifiers used between the main
/// app and its extensions. Management keys never use the shared Keychain group.
public enum CPAQuotaSharedStorage {
    public static let appGroupIdentifier = "group.icu.nahida.cpaquota"
    public static let keychainAccessGroupSuffix = "icu.nahida.cpaquota.shared"
    public static let mainAppBundleIdentifier = "icu.nahida.cpaquota"
    public static let sharedClientKeyAccountPrefix = "client-api-key|"
    public static let appIdentifierPrefixInfoKey = "CPAQuotaAppIdentifierPrefix"

    /// Resolved keychain targets for one account. `primaryGroup` is the only
    /// group used for new writes; `legacyMigrationGroup` is read and cleaned up
    /// only for accounts eligible for the shared group.
    public struct KeychainAccessGroupPlan: Equatable, Sendable {
        public let primaryGroup: String?
        public let legacyMigrationGroup: String?

        public init(primaryGroup: String?, legacyMigrationGroup: String?) {
            self.primaryGroup = primaryGroup
            self.legacyMigrationGroup = legacyMigrationGroup
        }
    }

    /// Returns a validated App Identifier Prefix (`TeamID.`), or `nil` for
    /// unsigned/test bundles and unresolved build variables.
    public static func resolvedAppIdentifierPrefix(rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let prefix = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !prefix.contains("$("), prefix.hasSuffix(".") else {
            return nil
        }
        return prefix
    }

    /// Extracts a validated App Identifier Prefix (`TeamID.`) from a Keychain
    /// access group such as `TEAM12345.icu.nahida.cpaquota.shared`. App Group
    /// identifiers (`group.…`) carry no Team ID and are rejected.
    public static func extractAppIdentifierPrefix(fromAccessGroup accessGroup: String?) -> String? {
        guard let accessGroup else { return nil }
        let group = accessGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !group.isEmpty, !group.contains("$(") else { return nil }

        let lowercaseGroup = group.lowercased()
        guard lowercaseGroup != "apple",
              lowercaseGroup != "com.apple.token",
              !lowercaseGroup.hasPrefix("com.apple.token.") else {
            return nil
        }
        guard let separator = group.firstIndex(of: ".") else { return nil }
        let teamPrefix = group[..<separator]
        let suffixStart = group.index(after: separator)
        let suffix = group[suffixStart...]
        guard !teamPrefix.isEmpty, !suffix.isEmpty else { return nil }
        guard teamPrefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        let lowercaseTeamPrefix = teamPrefix.lowercased()
        guard lowercaseTeamPrefix != "apple", lowercaseTeamPrefix != "group" else { return nil }
        return String(teamPrefix) + "."
    }

    /// Outcome of one runtime Keychain probe for the App Identifier Prefix.
    enum RuntimeKeychainProbeResult: Equatable, Sendable {
        /// The probe item was added; carries the access group the system assigned.
        case added(accessGroup: String?)
        /// The Keychain is temporarily inaccessible (for example before first unlock).
        case transientFailure
        /// The process definitively cannot use the Keychain (for example a missing entitlement).
        case unavailable
    }

    /// Lock-protected cache for the runtime App Identifier Prefix probe.
    /// Transient failures stay unresolved so a later call can retry; only a
    /// resolved prefix or a definitive failure is cached.
    final class RuntimeAppIdentifierPrefixCache: @unchecked Sendable {
        enum State: Equatable, Sendable {
            case unresolved
            case resolved(String)
            case unavailable
        }

        private let lock = NSLock()
        private let probe: @Sendable () -> RuntimeKeychainProbeResult
        private var cachedState: State = .unresolved

        init(probe: @escaping @Sendable () -> RuntimeKeychainProbeResult) {
            self.probe = probe
        }

        var state: State {
            lock.lock()
            defer { lock.unlock() }
            return cachedState
        }

        /// Returns the cached prefix; while unresolved, probes under the lock so
        /// concurrent callers in one process never run overlapping probes.
        func resolve() -> String? {
            lock.lock()
            defer { lock.unlock() }
            switch cachedState {
            case .resolved(let prefix):
                return prefix
            case .unavailable:
                return nil
            case .unresolved:
                break
            }
            switch probe() {
            case .added(let accessGroup):
                guard let prefix = CPAQuotaSharedStorage.extractAppIdentifierPrefix(fromAccessGroup: accessGroup) else {
                    cachedState = .unavailable
                    return nil
                }
                cachedState = .resolved(prefix)
                return prefix
            case .transientFailure:
                return nil
            case .unavailable:
                cachedState = .unavailable
                return nil
            }
        }

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            cachedState = .unresolved
        }
    }

#if os(iOS) && canImport(Security)
    // Probing is limited to iOS so `swift test` on macOS never writes to the
    // developer's or CI runner's login keychain.
    private static let runtimePrefixCache = RuntimeAppIdentifierPrefixCache {
        CPAQuotaSharedStorage.probeRuntimeKeychainAccessGroup()
    }
    private static let runtimeProbeService = "CPAQuotaKit.KeychainPrefixProbe"
    private static let runtimeProbeAccountPrefix = "prefix-probe"

    /// Adds a uniquely named probe item to the bundle's default Keychain access
    /// group and reads the assigned group from the returned attributes. Only the
    /// item created by this call is deleted, so probes running concurrently in
    /// the main app and its extensions never remove each other's items.
    private static func probeRuntimeKeychainAccessGroup() -> RuntimeKeychainProbeResult {
        let account = "\(runtimeProbeAccountPrefix)-\(UUID().uuidString)"
        let addAttributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: runtimeProbeService,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data([0x01]),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecReturnAttributes as String: true
        ]
        var item: CFTypeRef?
        let status = SecItemAdd(addAttributes as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            let accessGroup = (item as? [String: Any])?[kSecAttrAccessGroup as String] as? String
            defer {
                var deleteQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: runtimeProbeService,
                    kSecAttrAccount as String: account
                ]
                if let accessGroup {
                    deleteQuery[kSecAttrAccessGroup as String] = accessGroup
                }
                _ = SecItemDelete(deleteQuery as CFDictionary)
            }
            return .added(accessGroup: accessGroup)
        case errSecMissingEntitlement:
            return .unavailable
        default:
            // errSecInteractionNotAllowed and similar states can clear after unlock.
            return .transientFailure
        }
    }
#endif

    /// Runtime fallback for unsigned-build-then-resigned IPAs whose Info.plist
    /// still contains the unexpanded `$(AppIdentifierPrefix)` variable.
    private static func runtimeFallbackAppIdentifierPrefix(bundle: Bundle) -> String? {
#if os(iOS) && canImport(Security)
        guard bundle == .main else { return nil }
        return runtimePrefixCache.resolve()
#else
        return nil
#endif
    }

    /// Resolves the App Identifier Prefix from Info.plist, falling back to the
    /// cached runtime probe for the main bundle on iOS.
    public static func resolvedAppIdentifierPrefix(bundle: Bundle = .main) -> String? {
        resolvedAppIdentifierPrefix(
            rawValue: bundle.object(forInfoDictionaryKey: appIdentifierPrefixInfoKey) as? String
        ) ?? runtimeFallbackAppIdentifierPrefix(bundle: bundle)
    }

    /// Resolves `<TeamID>.icu.nahida.cpaquota.shared` when the bundle was signed
    /// with an App Identifier Prefix. Returns `nil` in unsigned CI/test builds.
    public static func resolvedKeychainAccessGroup(bundle: Bundle = .main) -> String? {
        resolvedKeychainAccessGroup(rawPrefix: resolvedAppIdentifierPrefix(bundle: bundle))
    }

    /// Whether this process can resolve the shared client-key Keychain group.
    public static func hasResolvedSharedKeychainGroup(bundle: Bundle = .main) -> Bool {
        resolvedKeychainAccessGroup(bundle: bundle) != nil
    }

    /// Testable overload for shared group resolution.
    public static func resolvedKeychainAccessGroup(rawPrefix: String?) -> String? {
        guard let prefix = resolvedAppIdentifierPrefix(rawValue: rawPrefix) else {
            return nil
        }
        return prefix + keychainAccessGroupSuffix
    }

    /// Resolves the main app's private default Keychain access group. Extension
    /// bundles deliberately receive `nil` so they cannot target private items.
    public static func resolvedPrivateKeychainAccessGroup(bundle: Bundle = .main) -> String? {
        resolvedPrivateKeychainAccessGroup(
            rawPrefix: resolvedAppIdentifierPrefix(bundle: bundle),
            bundleIdentifier: bundle.bundleIdentifier
        )
    }

    /// Testable overload for private group resolution.
    public static func resolvedPrivateKeychainAccessGroup(rawPrefix: String?, bundleIdentifier: String?) -> String? {
        guard bundleIdentifier == mainAppBundleIdentifier,
              let prefix = resolvedAppIdentifierPrefix(rawValue: rawPrefix) else {
            return nil
        }
        return prefix + mainAppBundleIdentifier
    }

    /// Routes only client API key accounts to the shared group. Other accounts
    /// (notably search provider keys) stay in the main app's private group.
    public static func keychainAccessGroupPlan(
        for account: String,
        accessGroup: String?,
        legacyAccessGroup: String?,
        sharedAccountPrefix: String?
    ) -> KeychainAccessGroupPlan {
        if let sharedAccountPrefix, !account.hasPrefix(sharedAccountPrefix) {
            return KeychainAccessGroupPlan(primaryGroup: legacyAccessGroup, legacyMigrationGroup: nil)
        }
        let migrationGroup: String?
        if let legacyAccessGroup, legacyAccessGroup != accessGroup {
            migrationGroup = legacyAccessGroup
        } else {
            migrationGroup = nil
        }
        return KeychainAccessGroupPlan(primaryGroup: accessGroup, legacyMigrationGroup: migrationGroup)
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
    private let legacyAccessGroup: String?
    private let sharedAccountPrefix: String?

    public init(
        service: String = "CPAQuotaKit.ChatCredentials",
        accessGroup: String? = nil,
        legacyAccessGroup: String? = nil,
        sharedAccountPrefix: String? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.legacyAccessGroup = legacyAccessGroup
        self.sharedAccountPrefix = sharedAccountPrefix
    }

    /// Shares only client API keys with extensions. Search provider keys remain
    /// targeted at the main app's private group, with unsigned/default Keychain
    /// access as the compatibility fallback.
    public static var sharedDefault: KeychainSecretStore {
        // Resolve the prefix once so both groups come from the same probe result.
        let prefix = CPAQuotaSharedStorage.resolvedAppIdentifierPrefix(bundle: .main)
        return KeychainSecretStore(
            accessGroup: CPAQuotaSharedStorage.resolvedKeychainAccessGroup(rawPrefix: prefix),
            legacyAccessGroup: CPAQuotaSharedStorage.resolvedPrivateKeychainAccessGroup(
                rawPrefix: prefix,
                bundleIdentifier: Bundle.main.bundleIdentifier
            ),
            sharedAccountPrefix: CPAQuotaSharedStorage.sharedClientKeyAccountPrefix
        )
    }

    public func loadSecret(account: String) async throws -> String? {
        let plan = accessGroupPlan(for: account)
        if let primaryGroup = plan.primaryGroup {
            switch try loadSingle(account: account, accessGroup: primaryGroup) {
            case .found(let value):
                return value
            case .notFound:
                if let legacyGroup = plan.legacyMigrationGroup {
                    switch try loadSingle(account: account, accessGroup: legacyGroup) {
                    case .found(let legacyValue):
                        if (try? saveSingle(legacyValue, account: account, accessGroup: primaryGroup)) == true {
                            _ = try? deleteSingle(account: account, accessGroup: legacyGroup)
                        }
                        return legacyValue
                    case .notFound, .missingEntitlement:
                        return nil
                    }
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
        let plan = accessGroupPlan(for: account)
        if let primaryGroup = plan.primaryGroup {
            if try saveSingle(value, account: account, accessGroup: primaryGroup) {
                if let legacyGroup = plan.legacyMigrationGroup {
                    _ = try? deleteSingle(account: account, accessGroup: legacyGroup)
                }
                return
            }
        }
        guard try saveSingle(value, account: account, accessGroup: nil) else {
            throw CPAError(.secureStorageUnavailable)
        }
    }

    public func removeSecret(account: String) async throws {
        let plan = accessGroupPlan(for: account)
        var deletedAnyGroup = false
        if let primaryGroup = plan.primaryGroup {
            if try deleteSingle(account: account, accessGroup: primaryGroup) {
                deletedAnyGroup = true
            }
        }
        if let legacyGroup = plan.legacyMigrationGroup {
            if try deleteSingle(account: account, accessGroup: legacyGroup) {
                deletedAnyGroup = true
            }
        }
        if !deletedAnyGroup {
            guard try deleteSingle(account: account, accessGroup: nil) else {
                throw CPAError(.secureStorageUnavailable)
            }
        }
    }

    private func accessGroupPlan(for account: String) -> CPAQuotaSharedStorage.KeychainAccessGroupPlan {
        CPAQuotaSharedStorage.keychainAccessGroupPlan(
            for: account,
            accessGroup: accessGroup,
            legacyAccessGroup: legacyAccessGroup,
            sharedAccountPrefix: sharedAccountPrefix
        )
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
    private let legacyAccessGroup: String?
    private let sharedAccountPrefix: String?

    public init(
        service: String = "CPAQuotaKit.ChatCredentials",
        accessGroup: String? = nil,
        legacyAccessGroup: String? = nil,
        sharedAccountPrefix: String? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.legacyAccessGroup = legacyAccessGroup
        self.sharedAccountPrefix = sharedAccountPrefix
    }

    public static var sharedDefault: KeychainSecretStore {
        // Resolve the prefix once so both groups come from the same probe result.
        let prefix = CPAQuotaSharedStorage.resolvedAppIdentifierPrefix(bundle: .main)
        return KeychainSecretStore(
            accessGroup: CPAQuotaSharedStorage.resolvedKeychainAccessGroup(rawPrefix: prefix),
            legacyAccessGroup: CPAQuotaSharedStorage.resolvedPrivateKeychainAccessGroup(
                rawPrefix: prefix,
                bundleIdentifier: Bundle.main.bundleIdentifier
            ),
            sharedAccountPrefix: CPAQuotaSharedStorage.sharedClientKeyAccountPrefix
        )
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
