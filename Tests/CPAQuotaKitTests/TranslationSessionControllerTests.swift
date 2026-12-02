import Foundation
import Testing
import CPAQuotaKit
import CPAQuotaChat
import CPAQuotaTranslation

private actor StubTranslationEngine: ChatEngine {
    private(set) var recordedRequests: [ChatEngineRequest] = []
    private let responder: @Sendable (ChatEngineRequest, Int) -> [String]
    private let delay: Duration

    init(delay: Duration = .zero, responder: @escaping @Sendable (ChatEngineRequest, Int) -> [String]) {
        self.delay = delay
        self.responder = responder
    }

    nonisolated func stream(_ request: ChatEngineRequest) -> AsyncThrowingStream<ChatEngineEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let index = await self.record(request)
                let chunks = self.responder(request, index)
                for chunk in chunks {
                    if self.delay > .zero {
                        try await Task.sleep(for: self.delay)
                    }
                    try Task.checkCancellation()
                    continuation.yield(.snapshot(text: chunk, reasoning: nil))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func complete(_ request: ChatEngineRequest) async throws -> String { "" }

    private func record(_ request: ChatEngineRequest) -> Int {
        recordedRequests.append(request)
        return recordedRequests.count
    }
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

        let engine = StubTranslationEngine(delay: .milliseconds(30)) { request, attempt in
            if attempt == 1 {
                return ["你", "你好"]
            }
            if request.prompt.contains("翻译到日语") {
                return ["こんにち", "こんにちは"]
            }
            return ["fallback"]
        }

        let controller = TranslationSessionController(configStore: store, secrets: secrets, engine: engine)
        await controller.loadAndStart(initialText: "hello")

        // Interrupt mid-stream by entering edit mode.
        try await Task.sleep(for: .milliseconds(10))
        controller.beginEditing()
        #expect(controller.isEditingInput)
        #expect(!controller.isStreaming)

        // Append inline // directive and resend.
        controller.draftInput = "hello //翻译到日语"
        controller.submitCurrentDraft()

        let deadline = ContinuousClock.now + .seconds(3)
        while controller.isStreaming && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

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
