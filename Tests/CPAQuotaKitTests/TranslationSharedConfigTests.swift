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
}
