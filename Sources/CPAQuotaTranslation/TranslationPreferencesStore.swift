import Foundation
import CPAQuotaKit

public enum TranslationPreferencesStoreError: Error, Equatable, Sendable {
    case sharedContainerUnavailable
    case invalidPreferences
}

/// User-selected translation direction and style mirrored inside the shared
/// App Group container. This is non-secret UI state; inference credentials stay
/// in the shared Keychain access group.
public struct TranslationUserPreferences: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var source: TranslationSourceSelection
    public var target: TranslationTargetSelection
    public var style: TranslationStyleMode
    public var selectedModelID: String?
    public var selectedModelServerID: String?
    public var baseConfigModelID: String?
    public var updatedAt: Date

    public init(
        source: TranslationSourceSelection = .auto,
        target: TranslationTargetSelection = .smartZhEn,
        style: TranslationStyleMode = .standard,
        selectedModelID: String? = nil,
        selectedModelServerID: String? = nil,
        baseConfigModelID: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.version = Self.currentVersion
        self.source = source
        self.target = target
        self.style = style
        self.selectedModelID = Self.normalizedOptionalString(selectedModelID)
        self.selectedModelServerID = Self.normalizedOptionalString(selectedModelServerID)
        self.baseConfigModelID = Self.normalizedOptionalString(baseConfigModelID)
        self.updatedAt = updatedAt
    }

    public static let `default` = TranslationUserPreferences()

    private static func normalizedOptionalString(_ value: String?) -> String? {
        guard let value else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }

    private enum CodingKeys: String, CodingKey {
        case version, source, target, style, selectedModelID, selectedModelServerID, baseConfigModelID, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw TranslationPreferencesStoreError.invalidPreferences
        }
        self.init(
            source: try container.decode(TranslationSourceSelection.self, forKey: .source),
            target: try container.decode(TranslationTargetSelection.self, forKey: .target),
            style: try container.decode(TranslationStyleMode.self, forKey: .style),
            selectedModelID: try container.decodeIfPresent(String.self, forKey: .selectedModelID),
            selectedModelServerID: try container.decodeIfPresent(String.self, forKey: .selectedModelServerID),
            baseConfigModelID: try container.decodeIfPresent(String.self, forKey: .baseConfigModelID),
            updatedAt: try container.decode(Date.self, forKey: .updatedAt)
        )
    }
}

public protocol TranslationPreferencesStore: Sendable {
    func read() -> TranslationUserPreferences?
    func write(_ preferences: TranslationUserPreferences) throws
    func clear() throws
}

/// Fail-closed App Group storage for non-secret translation preferences.
public struct SharedTranslationPreferencesStore: TranslationPreferencesStore {
    public static let filename = "translation-preferences-v1.json"
    public static let maximumEncodedBytes = 16_384

    private let directoryURL: URL?

    public init(appGroupIdentifier: String = CPAQuotaSharedStorage.appGroupIdentifier) {
        #if os(iOS) || os(macOS)
        directoryURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
        #else
        directoryURL = nil
        #endif
    }

    /// Isolated filesystem initializer for unit tests.
    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    public func read() -> TranslationUserPreferences? {
        guard let url = fileURL,
              let metadata = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              metadata.isRegularFile == true,
              let size = metadata.fileSize, size <= Self.maximumEncodedBytes,
              let data = try? Data(contentsOf: url),
              data.count <= Self.maximumEncodedBytes else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(TranslationUserPreferences.self, from: data)
    }

    public func write(_ preferences: TranslationUserPreferences) throws {
        guard preferences.version == TranslationUserPreferences.currentVersion else {
            throw TranslationPreferencesStoreError.invalidPreferences
        }
        guard let directoryURL, let url = fileURL else {
            throw TranslationPreferencesStoreError.sharedContainerUnavailable
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(preferences)
        guard data.count <= Self.maximumEncodedBytes else {
            throw TranslationPreferencesStoreError.invalidPreferences
        }
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    public func clear() throws {
        guard let url = fileURL else {
            throw TranslationPreferencesStoreError.sharedContainerUnavailable
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private var fileURL: URL? {
        directoryURL?.appendingPathComponent(Self.filename, isDirectory: false)
    }
}

/// In-memory store used by unit tests and in-app previews.
public final class MemoryTranslationPreferencesStore: TranslationPreferencesStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedPreferences: TranslationUserPreferences?

    public init(initialPreferences: TranslationUserPreferences? = nil) {
        self.storedPreferences = initialPreferences
    }

    public func read() -> TranslationUserPreferences? {
        lock.lock()
        defer { lock.unlock() }
        return storedPreferences
    }

    public func write(_ preferences: TranslationUserPreferences) throws {
        lock.lock()
        storedPreferences = preferences
        lock.unlock()
    }

    public func clear() throws {
        lock.lock()
        storedPreferences = nil
        lock.unlock()
    }
}
