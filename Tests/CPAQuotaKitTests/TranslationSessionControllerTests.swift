import Foundation
import Testing
@testable import CPAQuotaKit
@testable import CPAQuotaChat
import CPAQuotaTranslation
import CPAQuotaUI

private actor StubTranslationEngine: ChatEngine {
    private(set) var recordedRequests: [ChatEngineRequest] = []
    private let responder: @Sendable (ChatEngineRequest, Int) -> [String]
    private var firstChunkYielded = false
    private var firstChunkWaiters: [CheckedContinuation<Void, Never>] = []

    init(responder: @escaping @Sendable (ChatEngineRequest, Int) -> [String]) {
        self.responder = responder
    }

    nonisolated func stream(_ request: ChatEngineRequest) -> AsyncThrowingStream<ChatEngineEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let index = await self.record(request)
                if index == 1 {
                    continuation.yield(.snapshot(text: "你", reasoning: nil))
                    await self.onFirstChunkYielded()
                    do {
                        try await Task.sleep(for: .seconds(10))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                    return
                }

                let chunks = self.responder(request, index)
                for chunk in chunks {
                    do {
                        try Task.checkCancellation()
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }
                    continuation.yield(.snapshot(text: chunk, reasoning: nil))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func complete(_ request: ChatEngineRequest) async throws -> String { "" }

    func waitForFirstChunk() async {
        if firstChunkYielded { return }
        await withCheckedContinuation { continuation in
            if firstChunkYielded {
                continuation.resume()
            } else {
                firstChunkWaiters.append(continuation)
            }
        }
    }

    private func record(_ request: ChatEngineRequest) -> Int {
        recordedRequests.append(request)
        return recordedRequests.count
    }

    private func onFirstChunkYielded() {
        firstChunkYielded = true
        let waiters = firstChunkWaiters
        firstChunkWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@Suite("Translation session controller")
struct TranslationSessionControllerTests {
    @MainActor
    @Test func autoTranslatesThenInterruptsAndResendsWithDirective() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationControllerTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SharedTranslationConfigurationStore(directoryURL: dir)
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let config = try TranslationSharedConfiguration(server: server, modelID: "gpt-4.1-mini")
        try store.write(config)

        let secrets = MemorySecretStore()
        try await secrets.saveSecret(
            #"{"v":1,"key":"sk-test-0001","manual":false}"#,
            account: config.apiKeyAccount
        )

        let engine = StubTranslationEngine { request, _ in
            if request.prompt.contains("翻译到日语") {
                return ["こんにち", "こんにちは"]
            }
            return ["fallback"]
        }

        let controller = TranslationSessionController(configStore: store, secrets: secrets, engine: engine)
        await controller.loadAndStart(initialText: "hello")
        await engine.waitForFirstChunk()
        let receivedFirstChunk = await waitUntil { controller.currentResultText == "你" }
        #expect(receivedFirstChunk)

        controller.beginEditing()
        #expect(controller.isEditingInput)
        #expect(!controller.isStreaming)
        #expect(controller.currentResultText == "你")

        controller.endEditing()
        #expect(!controller.isEditingInput)
        controller.draftInput = "hello //翻译到日语"
        controller.submitCurrentDraft()

        let completed = await waitUntil {
            if case .completed = controller.phase { return true }
            return false
        }
        #expect(completed)
        #expect(controller.phase == .completed(finalText: "こんにちは"))
        #expect(controller.activeDirective == "翻译到日语")
        #expect(controller.canCopyOrReplace)
        let requests = await engine.recordedRequests
        #expect(requests.count == 2)
        #expect(requests[1].prompt.contains("<custom_instruction>"))
        #expect(requests[1].prompt.contains("翻译到日语"))
    }

    @MainActor
    @Test func reportsMissingConfigurationWhenStoreEmpty() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationEmptyTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SharedTranslationConfigurationStore(directoryURL: dir)
        let engine = StubTranslationEngine { _, _ in [] }
        let controller = TranslationSessionController(configStore: store, secrets: MemorySecretStore(), engine: engine)

        await controller.loadAndStart(initialText: "hello")
        #expect(controller.phase == .unconfigured(.missingConfiguration))
    }
}

private final class RecordingTranslationConfigurationStore: TranslationSharedConfigurationStore, @unchecked Sendable {
    private let backing: SharedTranslationConfigurationStore
    private let lock = NSLock()
    private var recordedWrites: [TranslationSharedConfiguration] = []

    init(backing: SharedTranslationConfigurationStore) {
        self.backing = backing
    }

    var writes: [TranslationSharedConfiguration] {
        lock.withLock { recordedWrites }
    }

    func read() -> TranslationSharedConfiguration? {
        backing.read()
    }

    func write(_ configuration: TranslationSharedConfiguration) throws {
        try backing.write(configuration)
        lock.withLock { recordedWrites.append(configuration) }
    }

    func clear() throws {
        try backing.clear()
    }
}

private struct TranslationSyncFixture {
    let directory: URL
    let server: CPAServer
    let session: CPAQuotaSession
    let chat: ChatWorkspaceModel
    let configStore: RecordingTranslationConfigurationStore
}

@Suite("Translation configuration synchronization")
@MainActor
struct TranslationConfigurationSyncTests {
    private func makeConnectedFixture(
        settings: ChatSettings,
        rememberInKeychain: Bool,
        models: [CPAModel] = [CPAModel(id: "test-model")],
        seedPreexistingConfig: Bool = false
    ) async throws -> TranslationSyncFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationSyncTest-\(UUID().uuidString)", isDirectory: true)
        let sharedConfigStore = SharedTranslationConfigurationStore(directoryURL: dir)
        let configStore = RecordingTranslationConfigurationStore(backing: sharedConfigStore)
        let server = try CPAServer(baseURL: "https://translation-sync.example")
        if seedPreexistingConfig {
            let stale = try TranslationSharedConfiguration(server: server, modelID: "stale-model")
            try sharedConfigStore.write(stale)
        }

        let persistence = ChatMemoryPersistence()
        try await persistence.saveSettings(settings)
        let secrets = MemorySecretStore()
        try await secrets.saveSecret(
            #"{"v":1,"key":"test-client-key-0001","manual":true}"#,
            account: ChatSecrets.clientAPIKeyAccount(for: server)
        )
        let chat = ChatWorkspaceModel(
            persistence: persistence,
            secrets: secrets,
            modelCatalog: { _, _ in FakeModelCatalog(result: .success(models)) }
        )
        let transport = try ScenarioTransport(accounts: [FixtureAccount("a")])
        let session = CPAQuotaSession(
            credentialStore: MemoryCredentialStore(),
            preferences: MemoryPreferencesStore(),
            clientFactory: { server, key in
                CPAClient(server: server, managementKey: key, transport: transport)
            },
            chatWorkspace: chat,
            translationConfigStore: configStore
        )
        await session.connect(
            serverAddress: server.identifier,
            managementKeyInput: "fixture-key",
            rememberInKeychain: rememberInKeychain
        )
        return TranslationSyncFixture(
            directory: dir,
            server: server,
            session: session,
            chat: chat,
            configStore: configStore
        )
    }

    @Test func disabledPersistedSettingClearsAndDoesNotWriteSharedConfig() async throws {
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: false),
            rememberInKeychain: true,
            seedPreexistingConfig: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let cleared = await waitUntil {
            fixture.chat.isLoaded && fixture.configStore.read() == nil
        }
        #expect(cleared)
        #expect(fixture.session.currentServer == fixture.server)
        #expect(!fixture.chat.settings.isSystemTranslationEnabled)
        #expect(fixture.configStore.writes.isEmpty)
        #expect(fixture.configStore.read() == nil)
    }

    @Test func persistedCustomTranslationSettingsAreWrittenAfterColdLoad() async throws {
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(
                translationEnabled: true,
                translationModelID: "custom-model",
                translationDefaultInstruction: "译为日文"
            ),
            rememberInKeychain: true,
            models: [CPAModel(id: "custom-model", ownedBy: "custom-owner")]
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let synced = await waitUntil {
            fixture.configStore.read()?.modelID == "custom-model"
        }
        #expect(synced)
        #expect(fixture.session.currentServer == fixture.server)
        #expect(fixture.chat.isLoaded)
        let written = try #require(fixture.configStore.read())
        #expect(written.server == fixture.server)
        #expect(written.modelID == "custom-model")
        #expect(written.modelOwnedBy == "custom-owner")
        #expect(written.defaultInstruction == "译为日文")
        #expect(!fixture.configStore.writes.isEmpty)
        #expect(fixture.configStore.writes.allSatisfy {
            $0.server == fixture.server
                && $0.modelID == "custom-model"
                && $0.modelOwnedBy == "custom-owner"
                && $0.defaultInstruction == "译为日文"
        })
    }

    @Test func unrememberedConnectionClearsSharedConfig() async throws {
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: false,
            seedPreexistingConfig: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let bound = await waitUntil {
            fixture.chat.server == fixture.server && !fixture.chat.persistsKey
                && fixture.chat.credentialState != .loading
        }
        #expect(bound)
        #expect(await fixture.chat.useManualKey("test-client-key-0001"))

        let cleared = await waitUntil {
            guard !fixture.chat.persistsKey, fixture.chat.isLoaded,
                  case .ready = fixture.chat.credentialState else { return false }
            return fixture.configStore.read() == nil
        }
        #expect(cleared)
        #expect(fixture.session.currentServer == fixture.server)
        #expect(!fixture.chat.persistsKey)
        #expect(fixture.configStore.writes.isEmpty)
        #expect(fixture.configStore.read() == nil)
    }
}
