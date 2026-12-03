import Foundation
import Testing
import CPAQuotaKit
import CPAQuotaDesign
import CPAQuotaTranslation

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
            themeMode: .dark,
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        try store.write(config)

        let loaded = try #require(store.read())
        #expect(loaded == config)

        try store.clear()
        #expect(store.read() == nil)
    }

    @Test func rejectsEmptyModelID() throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        #expect(throws: TranslationSharedConfigError.invalidConfiguration) {
            _ = try TranslationSharedConfiguration(server: server, modelID: "   ")
        }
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
}
