import Foundation
import Testing
@testable import CPAQuotaKit
import CPAQuotaChat
import CPAQuotaTranslation
@testable import CPAQuotaUI

@Suite("Shared translation configuration store")
struct TranslationSharedConfigTests {
    @Test func roundTripWriteReadAndClear() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationConfigTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SharedTranslationConfigurationStore(directoryURL: dir)
        #expect(store.read() == nil)

        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let config = try TranslationSharedConfiguration(
            server: server,
            modelID: "claude-sonnet-4",
            modelOwnedBy: "anthropic",
            defaultInstruction: "译为简明中文",
            themeMode: "dark",
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        try store.write(config)

        let loaded = try #require(store.read())
        #expect(loaded == config)

        try store.clear()
        #expect(store.read() == nil)
    }

    @Test func themeModeRoundTripsLegacyAndUnknownStrings() throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970

        for themeMode in ["dark", "light", "system", "future-unknown-theme"] {
            let config = try TranslationSharedConfiguration(
                server: server,
                modelID: "gpt-4.1-mini",
                themeMode: themeMode,
                updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
            )
            let decoded = try decoder.decode(
                TranslationSharedConfiguration.self,
                from: try encoder.encode(config)
            )
            #expect(decoded.themeMode == themeMode)
            #expect(decoded == config)
        }
    }

    @Test func legacyConfigurationWithoutThemeModeDefaultsToSystem() throws {
        let legacyJSON = #"{"version":1,"server":{"baseURL":"https://cpa.example.com"},"modelID":"gpt-4.1-mini","modelOwnedBy":"openai","defaultInstruction":"译为中文","updatedAt":1760000000000}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970

        let decoded = try decoder.decode(TranslationSharedConfiguration.self, from: Data(legacyJSON.utf8))

        #expect(decoded.themeMode == "system")
    }

    @Test func rejectsEmptyModelID() throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        #expect(throws: TranslationSharedConfigError.invalidConfiguration) {
            _ = try TranslationSharedConfiguration(server: server, modelID: "   ")
        }
    }

    @Test func sharedStoreRejectsOversizedConfigurationAndOversizedFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationConfigOversizedTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let store = SharedTranslationConfigurationStore(directoryURL: dir)
        let oversizedConfig = try TranslationSharedConfiguration(
            server: server,
            modelID: "gpt-4.1-mini",
            defaultInstruction: String(repeating: "译", count: TranslationSharedConfiguration.maximumEncodedBytes)
        )
        #expect(throws: TranslationSharedConfigError.invalidConfiguration) {
            try store.write(oversizedConfig)
        }

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(SharedTranslationConfigurationStore.filename, isDirectory: false)
        try Data(
            repeating: 0x20,
            count: TranslationSharedConfiguration.maximumEncodedBytes + 1
        ).write(to: fileURL, options: .atomic)
        #expect(store.read() == nil)
    }

    @Test func decodesStoredChatKeyEnvelopeAndRawKey() throws {
        let envelope = #"{"v":1,"key":"sk-cpa-secret-9999","manual":true}"#
        let decoded = try #require(TranslationClientKeyDecoder.decode(envelope))
        #expect(decoded.hint.hasSuffix("9999"))

        let rawDecoded = try #require(TranslationClientKeyDecoder.decode("sk-raw-1234"))
        #expect(rawDecoded.hint.hasSuffix("1234"))
    }

    @Test func validatesAppIdentifierPrefix() {
        #expect(CPAQuotaSharedStorage.resolvedAppIdentifierPrefix(rawValue: "  TEAM12345. \n") == "TEAM12345.")
        #expect(CPAQuotaSharedStorage.resolvedAppIdentifierPrefix(rawValue: "TEAM12345") == nil)
        #expect(CPAQuotaSharedStorage.resolvedAppIdentifierPrefix(rawValue: "$(AppIdentifierPrefix)") == nil)
        #expect(CPAQuotaSharedStorage.resolvedAppIdentifierPrefix(rawValue: "") == nil)
        #expect(CPAQuotaSharedStorage.resolvedAppIdentifierPrefix(rawValue: nil) == nil)
    }

    @Test func extractsAppIdentifierPrefixFromKeychainAccessGroup() {
        #expect(
            CPAQuotaSharedStorage.extractAppIdentifierPrefix(
                fromAccessGroup: "TEAM000001.icu.nahida.cpaquota"
            ) == "TEAM000001."
        )
        #expect(
            CPAQuotaSharedStorage.extractAppIdentifierPrefix(
                fromAccessGroup: "TEAM000001.icu.nahida.cpaquota.shared"
            ) == "TEAM000001."
        )

        for rejected in [
            "apple",
            "com.apple.token",
            "com.apple.token.foo",
            "$(AppIdentifierPrefix)icu.nahida.cpaquota",
            "nodot",
            ".leadingdot",
            "trailingdot.",
            "bad-char.icu.test"
        ] {
            #expect(CPAQuotaSharedStorage.extractAppIdentifierPrefix(fromAccessGroup: rejected) == nil)
        }
        #expect(CPAQuotaSharedStorage.extractAppIdentifierPrefix(fromAccessGroup: nil) == nil)
        #expect(CPAQuotaSharedStorage.extractAppIdentifierPrefix(fromAccessGroup: "") == nil)
    }

    @Test func resolvesSharedGroupAndPrivateGroupOnlyForMainAppBundle() {
        let prefix = "TEAM12345."
        let expectedShared = "TEAM12345.icu.nahida.cpaquota.shared"
        let expectedPrivate = "TEAM12345.icu.nahida.cpaquota"
        #expect(CPAQuotaSharedStorage.resolvedKeychainAccessGroup(rawPrefix: prefix) == expectedShared)
        #expect(CPAQuotaSharedStorage.resolvedKeychainAccessGroup(rawPrefix: nil) == nil)
        #expect(
            CPAQuotaSharedStorage.resolvedPrivateKeychainAccessGroup(
                rawPrefix: prefix,
                bundleIdentifier: CPAQuotaSharedStorage.mainAppBundleIdentifier
            ) == expectedPrivate
        )
        #expect(
            CPAQuotaSharedStorage.resolvedPrivateKeychainAccessGroup(
                rawPrefix: prefix,
                bundleIdentifier: "icu.nahida.cpaquota.translation"
            ) == nil
        )
        #expect(
            CPAQuotaSharedStorage.resolvedPrivateKeychainAccessGroup(
                rawPrefix: nil,
                bundleIdentifier: CPAQuotaSharedStorage.mainAppBundleIdentifier
            ) == nil
        )
    }

    @Test func routesClientAPIKeysToSharedGroupWithMainAppLegacyMigration() {
        let sharedGroup = "TEAM12345.icu.nahida.cpaquota.shared"
        let privateGroup = "TEAM12345.icu.nahida.cpaquota"
        let plan = CPAQuotaSharedStorage.keychainAccessGroupPlan(
            for: "client-api-key|server-1",
            accessGroup: sharedGroup,
            legacyAccessGroup: privateGroup,
            sharedAccountPrefix: CPAQuotaSharedStorage.sharedClientKeyAccountPrefix
        )
        #expect(plan.primaryGroup == sharedGroup)
        #expect(plan.legacyMigrationGroup == privateGroup)
    }

    @Test func routesExtensionClientAPIKeysWithoutPrivateLegacyGroup() {
        let sharedGroup = "TEAM12345.icu.nahida.cpaquota.shared"
        let plan = CPAQuotaSharedStorage.keychainAccessGroupPlan(
            for: "client-api-key|server-1",
            accessGroup: sharedGroup,
            legacyAccessGroup: nil,
            sharedAccountPrefix: CPAQuotaSharedStorage.sharedClientKeyAccountPrefix
        )
        #expect(plan.primaryGroup == sharedGroup)
        #expect(plan.legacyMigrationGroup == nil)
    }

    @Test func keepsSearchKeysOutOfSharedGroup() {
        let sharedGroup = "TEAM12345.icu.nahida.cpaquota.shared"
        let privateGroup = "TEAM12345.icu.nahida.cpaquota"
        let mainAppPlan = CPAQuotaSharedStorage.keychainAccessGroupPlan(
            for: "search-key|tavily",
            accessGroup: sharedGroup,
            legacyAccessGroup: privateGroup,
            sharedAccountPrefix: CPAQuotaSharedStorage.sharedClientKeyAccountPrefix
        )
        #expect(mainAppPlan.primaryGroup == privateGroup)
        #expect(mainAppPlan.legacyMigrationGroup == nil)

        let unsignedPlan = CPAQuotaSharedStorage.keychainAccessGroupPlan(
            for: "search-key|tavily",
            accessGroup: sharedGroup,
            legacyAccessGroup: nil,
            sharedAccountPrefix: CPAQuotaSharedStorage.sharedClientKeyAccountPrefix
        )
        #expect(unsignedPlan.primaryGroup == nil)
        #expect(unsignedPlan.legacyMigrationGroup == nil)
    }

    @Test func routesAllAccountsToSharedGroupWhenNoPrefixIsConfigured() {
        let sharedGroup = "TEAM12345.icu.nahida.cpaquota.shared"
        let privateGroup = "TEAM12345.icu.nahida.cpaquota"
        let plan = CPAQuotaSharedStorage.keychainAccessGroupPlan(
            for: "search-key|tavily",
            accessGroup: sharedGroup,
            legacyAccessGroup: privateGroup,
            sharedAccountPrefix: nil
        )
        #expect(plan.primaryGroup == sharedGroup)
        #expect(plan.legacyMigrationGroup == privateGroup)

        let sameGroupPlan = CPAQuotaSharedStorage.keychainAccessGroupPlan(
            for: "client-api-key|server-1",
            accessGroup: sharedGroup,
            legacyAccessGroup: sharedGroup,
            sharedAccountPrefix: CPAQuotaSharedStorage.sharedClientKeyAccountPrefix
        )
        #expect(sameGroupPlan.primaryGroup == sharedGroup)
        #expect(sameGroupPlan.legacyMigrationGroup == nil)
    }

    @Test func legacyV1ConfigurationWithoutAvailableModelsDecodesWithActiveModelOnly() throws {
        let legacyJSON = #"{"version":1,"server":{"baseURL":"https://cpa.example.com"},"modelID":"gpt-4.1-mini","modelOwnedBy":"openai","defaultInstruction":"译为中文","themeMode":"system","updatedAt":1760000000000}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970

        let decoded = try decoder.decode(TranslationSharedConfiguration.self, from: Data(legacyJSON.utf8))

        #expect(decoded.availableModels == [])
        #expect(decoded.selectableModels == [CPAModel(id: "gpt-4.1-mini", ownedBy: "openai")])
    }

    @Test func availableModelsRoundTripSanitizedAndSelectableOrdering() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationAvailableModelsTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let overlongID = String(repeating: "a", count: 257)
        let config = try TranslationSharedConfiguration(
            server: server,
            modelID: "base-model",
            modelOwnedBy: "base-owner",
            availableModels: [
                CPAModel(id: "  model-b\n", ownedBy: "owner-b"),
                CPAModel(id: "model-a", ownedBy: "owner-a"),
                CPAModel(id: "model-b", ownedBy: "duplicate-owner"),
                CPAModel(id: "   ", ownedBy: "empty-owner"),
                CPAModel(id: overlongID, ownedBy: "overlong-owner")
            ],
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )

        let sanitized = [
            CPAModel(id: "model-b", ownedBy: "owner-b"),
            CPAModel(id: "model-a", ownedBy: "owner-a")
        ]
        #expect(config.availableModels == sanitized)
        #expect(config.selectableModels == [CPAModel(id: "base-model", ownedBy: "base-owner")] + sanitized)

        let store = SharedTranslationConfigurationStore(directoryURL: dir)
        try store.write(config)
        #expect(store.read() == config)
    }

    @Test func selectableModelsPreserveCatalogPositionForActiveModel() throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let config = try TranslationSharedConfiguration(
            server: server,
            modelID: "base-model",
            modelOwnedBy: "base-owner",
            availableModels: [
                CPAModel(id: "catalog-first", ownedBy: "catalog-owner"),
                CPAModel(id: "base-model", ownedBy: "stale-owner"),
                CPAModel(id: "catalog-last", ownedBy: "catalog-owner")
            ]
        )

        #expect(config.selectableModels == [
            CPAModel(id: "catalog-first", ownedBy: "catalog-owner"),
            CPAModel(id: "base-model", ownedBy: "base-owner"),
            CPAModel(id: "catalog-last", ownedBy: "catalog-owner")
        ])
    }

    @Test func availableModelsCapPreservesActiveModelBeyondCap() throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let fillerModels = (0..<TranslationSharedConfiguration.maximumAvailableModels).map {
            CPAModel(id: "filler-\($0)")
        }
        let activeModel = CPAModel(id: "active-model", ownedBy: "active-owner")
        let config = try TranslationSharedConfiguration(
            server: server,
            modelID: activeModel.id,
            modelOwnedBy: activeModel.ownedBy,
            availableModels: fillerModels + [activeModel]
        )

        #expect(config.availableModels.count == TranslationSharedConfiguration.maximumAvailableModels)
        #expect(config.availableModels.last == activeModel)
        #expect(!config.availableModels.contains(CPAModel(id: "filler-199")))
        #expect(Set(config.availableModels.map(\.id)).count == config.availableModels.count)
        #expect(config.selectableModels.last == activeModel)
    }

    @Test func legacyV1PreferencesWithoutModelOverrideFieldsDecodeCleanly() throws {
        struct LegacyTranslationUserPreferences: Encodable {
            let version: Int
            let source: TranslationSourceSelection
            let target: TranslationTargetSelection
            let style: TranslationStyleMode
            let updatedAt: Date
        }

        let legacy = LegacyTranslationUserPreferences(
            version: TranslationUserPreferences.currentVersion,
            source: .auto,
            target: .smartZhEn,
            style: .standard,
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(legacy)
        let encodedText = try #require(String(data: data, encoding: .utf8))
        #expect(!encodedText.contains("selectedModelID"))
        #expect(!encodedText.contains("selectedModelServerID"))
        #expect(!encodedText.contains("baseConfigModelID"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let decoded = try decoder.decode(TranslationUserPreferences.self, from: data)
        #expect(decoded.source == .auto)
        #expect(decoded.target == .smartZhEn)
        #expect(decoded.style == .standard)
        #expect(decoded.selectedModelID == nil)
        #expect(decoded.selectedModelServerID == nil)
        #expect(decoded.baseConfigModelID == nil)
    }

    @Test func preferenceModelOverrideFieldsNormalizeWhitespaceOnlyValuesToNil() {
        let preferences = TranslationUserPreferences(
            selectedModelID: " \n",
            selectedModelServerID: "",
            baseConfigModelID: "\t"
        )

        #expect(preferences.selectedModelID == nil)
        #expect(preferences.selectedModelServerID == nil)
        #expect(preferences.baseConfigModelID == nil)
    }

    @Test func extractAppIdentifierPrefixRejectsAppGroupIdentifiers() {
        for rejected in [
            "group.icu.nahida.cpaquota",
            "GROUP.icu.nahida.cpaquota",
            " Group.icu.nahida.cpaquota.shared "
        ] {
            #expect(CPAQuotaSharedStorage.extractAppIdentifierPrefix(fromAccessGroup: rejected) == nil)
        }
        #expect(
            CPAQuotaSharedStorage.extractAppIdentifierPrefix(
                fromAccessGroup: "TEAM12345.icu.nahida.cpaquota.shared"
            ) == "TEAM12345."
        )
    }

    @Test func runtimePrefixCacheProbesOnceAfterSuccess() {
        let probe = ScriptedKeychainProbe([.added(accessGroup: "TEAM12345.icu.nahida.cpaquota")])
        let cache = CPAQuotaSharedStorage.RuntimeAppIdentifierPrefixCache { probe.next() }

        #expect(cache.state == .unresolved)
        #expect(cache.resolve() == "TEAM12345.")
        #expect(cache.resolve() == "TEAM12345.")
        #expect(cache.state == .resolved("TEAM12345."))
        #expect(probe.callCount == 1)
    }

    @Test func runtimePrefixCacheRetriesAfterTransientFailure() {
        let probe = ScriptedKeychainProbe([
            .transientFailure,
            .transientFailure,
            .added(accessGroup: "TEAM12345.icu.nahida.cpaquota.shared")
        ])
        let cache = CPAQuotaSharedStorage.RuntimeAppIdentifierPrefixCache { probe.next() }

        #expect(cache.resolve() == nil)
        #expect(cache.state == .unresolved)
        #expect(cache.resolve() == nil)
        #expect(cache.state == .unresolved)
        #expect(cache.resolve() == "TEAM12345.")
        #expect(cache.state == .resolved("TEAM12345."))
        #expect(cache.resolve() == "TEAM12345.")
        #expect(probe.callCount == 3)
    }

    @Test func runtimePrefixCacheCachesDefinitiveFailuresUntilReset() {
        let definitiveFailures: [CPAQuotaSharedStorage.RuntimeKeychainProbeResult] = [
            .unavailable,
            .added(accessGroup: "group.icu.nahida.cpaquota"),
            .added(accessGroup: nil)
        ]
        for failure in definitiveFailures {
            let probe = ScriptedKeychainProbe([failure, .added(accessGroup: "TEAM12345.icu.nahida.cpaquota")])
            let cache = CPAQuotaSharedStorage.RuntimeAppIdentifierPrefixCache { probe.next() }

            #expect(cache.resolve() == nil)
            #expect(cache.state == .unavailable)
            #expect(cache.resolve() == nil)
            #expect(probe.callCount == 1)

            cache.reset()
            #expect(cache.state == .unresolved)
            #expect(cache.resolve() == "TEAM12345.")
            #expect(probe.callCount == 2)
        }
    }

    @Test func sanitizesOwnedByAndStaysWithinEncodedCeiling() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationOwnedByTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let blankOwner = try TranslationSharedConfiguration(
            server: server,
            modelID: "gpt-4.1-mini",
            modelOwnedBy: "  \n",
            availableModels: [CPAModel(id: "model-a", ownedBy: " owner-a \t")]
        )
        #expect(blankOwner.modelOwnedBy == nil)
        #expect(blankOwner.availableModels == [CPAModel(id: "model-a", ownedBy: "owner-a")])

        let asciiOwner = try TranslationSharedConfiguration(
            server: server,
            modelID: "gpt-4.1-mini",
            modelOwnedBy: String(repeating: "o", count: 500)
        )
        #expect(asciiOwner.modelOwnedBy == String(repeating: "o", count: TranslationSharedConfiguration.maximumOwnedByBytes))

        // Three UTF-8 bytes per character: truncation must stop on a character boundary.
        let oversizedOwner = String(repeating: "译", count: TranslationSharedConfiguration.maximumEncodedBytes)
        let degraded = try TranslationSharedConfiguration(
            server: server,
            modelID: "gpt-4.1-mini",
            modelOwnedBy: oversizedOwner,
            availableModels: [CPAModel(id: "model-a", ownedBy: oversizedOwner)],
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        let owner = try #require(degraded.modelOwnedBy)
        #expect(owner.utf8.count <= TranslationSharedConfiguration.maximumOwnedByBytes)
        #expect(owner == String(repeating: "译", count: TranslationSharedConfiguration.maximumOwnedByBytes / 3))
        #expect(degraded.availableModels.first?.ownedBy == owner)

        let store = SharedTranslationConfigurationStore(directoryURL: dir)
        try store.write(degraded)
        #expect(store.read() == degraded)
    }

    @Test func translationFollowsDefaultIsScopedToOneServer() throws {
        var settings = ChatSettings()
        settings.setTranslationModelID("legacy-model", for: nil)
        settings.setTranslationModelID("model-a", for: "server-a")

        settings.setTranslationModelID(nil, for: "server-a")
        #expect(settings.configuredTranslationModelID(for: "server-a") == nil)
        #expect(settings.configuredTranslationModelID(for: "server-b") == "legacy-model")
        #expect(settings.translationModelID == "legacy-model")
        #expect(settings.translationModelIDsByServer == nil)
        #expect(settings.translationFollowsDefaultServers == ["server-a"])

        settings.setTranslationModelID("model-a2", for: "server-a")
        #expect(settings.configuredTranslationModelID(for: "server-a") == "model-a2")
        #expect(settings.translationFollowsDefaultServers == nil)

        var withoutLegacy = ChatSettings()
        withoutLegacy.setTranslationModelID("model-c", for: "server-c")
        withoutLegacy.setTranslationModelID(nil, for: "server-c")
        #expect(withoutLegacy.configuredTranslationModelID(for: "server-c") == nil)
        #expect(withoutLegacy.translationFollowsDefaultServers == nil)

        let decoded = try JSONDecoder().decode(ChatSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)
        let legacyJSON = #"{"globalInstructions":"","isMemoryEnabled":true,"notifiesOnBackgroundCompletion":true,"generatesTitles":true,"translationModelID":"legacy-model"}"#
        let legacy = try JSONDecoder().decode(ChatSettings.self, from: Data(legacyJSON.utf8))
        #expect(legacy.translationFollowsDefaultServers == nil)
        #expect(legacy.configuredTranslationModelID(for: "server-a") == "legacy-model")
    }

    @Test func translationCandidateModelsDropNonTextModelsButKeepSelection() {
        let models = [
            CPAModel(id: "gpt-4.1-mini"),
            CPAModel(id: "text-embedding-3-large"),
            CPAModel(id: "whisper-1"),
            CPAModel(id: "gpt-4o-mini-TTS"),
            CPAModel(id: "dall-e-3"),
            CPAModel(id: "omni-moderation-latest"),
            CPAModel(id: "bge-reranker-v2"),
            CPAModel(id: "gpt-4o-audio-preview"),
            CPAModel(id: "imagen-3.0-generate-002"),
            CPAModel(id: "sora-2"),
            CPAModel(id: "claude-sonnet-4")
        ]

        #expect(
            CPAQuotaSession.translationCandidateModels(models, keeping: "gpt-4.1-mini").map(\.id)
                == ["gpt-4.1-mini", "claude-sonnet-4"]
        )
        #expect(
            CPAQuotaSession.translationCandidateModels(models, keeping: "whisper-1").map(\.id)
                == ["gpt-4.1-mini", "whisper-1", "claude-sonnet-4"]
        )
    }
}

private final class ScriptedKeychainProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: [CPAQuotaSharedStorage.RuntimeKeychainProbeResult]
    private var calls = 0

    init(_ results: [CPAQuotaSharedStorage.RuntimeKeychainProbeResult]) {
        remaining = results
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    func next() -> CPAQuotaSharedStorage.RuntimeKeychainProbeResult {
        lock.withLock {
            calls += 1
            return remaining.isEmpty ? .unavailable : remaining.removeFirst()
        }
    }
}
