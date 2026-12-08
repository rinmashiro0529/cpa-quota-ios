import Foundation
import CPAQuotaKit

public enum TranslationSharedConfigError: Error, Equatable, Sendable {
    case sharedContainerUnavailable
    case invalidConfiguration
}

/// Non-secret configuration mirrored from the main app to the translation
/// extension via the shared App Group container. The client API key itself
/// stays in the shared Keychain access group.
public struct TranslationSharedConfiguration: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maximumEncodedBytes = 65_536
    public static let maximumAvailableModels = 200
    public static let maximumOwnedByBytes = 128

    public let version: Int
    public let server: CPAServer
    public let modelID: String
    public let modelOwnedBy: String?
    public let availableModels: [CPAModel]
    public let defaultInstruction: String
    /// Raw v1 preference; the presentation layer decides how to display unknown values.
    public let themeMode: String
    public let updatedAt: Date

    public init(
        server: CPAServer,
        modelID: String,
        modelOwnedBy: String? = nil,
        availableModels: [CPAModel] = [],
        defaultInstruction: String = TranslationPromptBuilder.defaultBaseInstruction,
        themeMode: String = "system",
        updatedAt: Date = Date()
    ) throws {
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty, trimmedModel.utf8.count <= 256,
              updatedAt.timeIntervalSince1970.isFinite else {
            throw TranslationSharedConfigError.invalidConfiguration
        }
        self.version = Self.currentVersion
        self.server = server
        self.modelID = trimmedModel
        self.modelOwnedBy = Self.sanitizedOwnedBy(modelOwnedBy)
        self.availableModels = Self.sanitizedAvailableModels(availableModels, activeModelID: trimmedModel)
        let trimmedInstruction = defaultInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        self.defaultInstruction = trimmedInstruction.isEmpty
            ? TranslationPromptBuilder.defaultBaseInstruction
            : trimmedInstruction
        self.themeMode = themeMode
        self.updatedAt = updatedAt
    }

    public var selectableModels: [CPAModel] {
        let activeModel = CPAModel(id: modelID, ownedBy: modelOwnedBy)
        var seen = Set<String>()
        var models: [CPAModel] = []
        if !availableModels.contains(where: { $0.id == modelID }) {
            _ = seen.insert(modelID)
            models.append(activeModel)
        }
        for availableModel in availableModels {
            guard seen.insert(availableModel.id).inserted else { continue }
            models.append(availableModel.id == modelID ? activeModel : availableModel)
        }
        return models
    }

    private static func sanitizedAvailableModels(
        _ models: [CPAModel],
        activeModelID: String
    ) -> [CPAModel] {
        var seen = Set<String>()
        var sanitized: [CPAModel] = []
        for model in models {
            let trimmedID = model.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty,
                  trimmedID.utf8.count <= 256,
                  seen.insert(trimmedID).inserted else { continue }
            sanitized.append(CPAModel(id: trimmedID, ownedBy: Self.sanitizedOwnedBy(model.ownedBy)))
        }

        guard sanitized.count > Self.maximumAvailableModels else { return sanitized }
        var capped = Array(sanitized.prefix(Self.maximumAvailableModels))
        if let activeIndex = sanitized.firstIndex(where: { $0.id == activeModelID }),
           activeIndex >= Self.maximumAvailableModels {
            capped[Self.maximumAvailableModels - 1] = sanitized[activeIndex]
        }
        return capped
    }

    /// Trims `ownedBy`, maps empty values to `nil`, and truncates on a character
    /// boundary to at most `maximumOwnedByBytes` UTF-8 bytes so an oversized
    /// catalog value can never push the active-model-only fallback past the
    /// encoded size ceiling.
    private static func sanitizedOwnedBy(_ ownedBy: String?) -> String? {
        guard let trimmed = ownedBy?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count > Self.maximumOwnedByBytes else { return trimmed }
        var truncated = ""
        var byteCount = 0
        for character in trimmed {
            let characterBytes = character.utf8.count
            guard byteCount + characterBytes <= Self.maximumOwnedByBytes else { break }
            truncated.append(character)
            byteCount += characterBytes
        }
        let result = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    public var inferenceBaseURL: URL {
        server.baseURL.appendingPathComponent("v1")
    }

    public var apiKeyAccount: String {
        CPAQuotaSharedStorage.sharedClientKeyAccountPrefix + server.identifier
    }

    private enum CodingKeys: String, CodingKey {
        case version, server, modelID, modelOwnedBy, availableModels, defaultInstruction, themeMode, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) == Self.currentVersion else {
            throw TranslationSharedConfigError.invalidConfiguration
        }
        try self.init(
            server: container.decode(CPAServer.self, forKey: .server),
            modelID: container.decode(String.self, forKey: .modelID),
            modelOwnedBy: container.decodeIfPresent(String.self, forKey: .modelOwnedBy),
            availableModels: container.decodeIfPresent([CPAModel].self, forKey: .availableModels) ?? [],
            defaultInstruction: container.decodeIfPresent(String.self, forKey: .defaultInstruction)
                ?? TranslationPromptBuilder.defaultBaseInstruction,
            themeMode: container.decodeIfPresent(String.self, forKey: .themeMode) ?? "system",
            updatedAt: container.decode(Date.self, forKey: .updatedAt)
        )
    }
}

public protocol TranslationSharedConfigurationStore: Sendable {
    func read() -> TranslationSharedConfiguration?
    func write(_ configuration: TranslationSharedConfiguration) throws
    func clear() throws
}

/// Fail-closed App Group storage for system translation configuration.
public struct SharedTranslationConfigurationStore: TranslationSharedConfigurationStore {
    public static let filename = "translation-config-v1.json"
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

    public func read() -> TranslationSharedConfiguration? {
        guard let url = fileURL,
              let metadata = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              metadata.isRegularFile == true,
              let size = metadata.fileSize, size <= TranslationSharedConfiguration.maximumEncodedBytes,
              let data = try? Data(contentsOf: url),
              data.count <= TranslationSharedConfiguration.maximumEncodedBytes else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(TranslationSharedConfiguration.self, from: data)
    }

    public func write(_ configuration: TranslationSharedConfiguration) throws {
        guard let directoryURL, let url = fileURL else {
            throw TranslationSharedConfigError.sharedContainerUnavailable
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(configuration)
        guard data.count <= TranslationSharedConfiguration.maximumEncodedBytes else {
            throw TranslationSharedConfigError.invalidConfiguration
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
            throw TranslationSharedConfigError.sharedContainerUnavailable
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private var fileURL: URL? {
        directoryURL?.appendingPathComponent(Self.filename, isDirectory: false)
    }
}

/// Decodes the JSON envelope written by `ChatWorkspaceModel` into `ChatSecretStore`.
public enum TranslationClientKeyDecoder {
    private struct StoredKeyEnvelope: Decodable {
        let v: Int
        let key: String
    }

    public static func decode(_ storedText: String) -> CPAClientAPIKey? {
        if let data = storedText.data(using: .utf8),
           let envelope = try? JSONDecoder().decode(StoredKeyEnvelope.self, from: data),
           envelope.v == 1,
           let key = CPAClientAPIKey(envelope.key) {
            return key
        }
        return CPAClientAPIKey(storedText)
    }
}
