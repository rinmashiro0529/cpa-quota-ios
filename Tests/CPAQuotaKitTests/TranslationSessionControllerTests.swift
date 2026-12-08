import Foundation
import Testing
@testable import CPAQuotaKit
@testable import CPAQuotaChat
import CPAQuotaTranslation
import CPAQuotaUI

private enum TranslationStreamTerminal: Sendable {
    case finish
    case failNetwork
    case fail(TranslationFailure)
    case hold
}

private struct TranslationStreamPlan: Sendable {
    var events: [TranslationStreamEvent]
    var terminal: TranslationStreamTerminal
    var gateAfterEventCount: Int?
    var gate: TestGate?

    init(
        events: [TranslationStreamEvent],
        terminal: TranslationStreamTerminal = .finish,
        gateAfterEventCount: Int? = nil,
        gate: TestGate? = nil
    ) {
        self.events = events
        self.terminal = terminal
        self.gateAfterEventCount = gateAfterEventCount
        self.gate = gate
    }

    static func completing(_ texts: [String]) -> TranslationStreamPlan {
        TranslationStreamPlan(
            events: texts.map { TranslationStreamEvent.text($0) },
            terminal: .finish
        )
    }
}

private actor StubTranslationEngine: TranslationEngine {
    private(set) var recordedRequests: [TranslationRequest] = []
    private let responder: @Sendable (TranslationRequest, Int) -> TranslationStreamPlan
    private var firstChunkYielded = false
    private var emittedEventCount = 0

    init(responder: @escaping @Sendable (TranslationRequest, Int) -> TranslationStreamPlan) {
        self.responder = responder
    }

    nonisolated func stream(_ request: TranslationRequest) -> AsyncThrowingStream<TranslationStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let index = await self.record(request)
                let plan = await self.plan(for: request, index: index)
                var emittedEvents = 0
                for event in plan.events {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.yield(event)
                    emittedEvents += 1
                    await self.noteChunkYielded()
                    await self.noteEventEmitted()
                    if plan.gateAfterEventCount == emittedEvents, let gate = plan.gate {
                        await gate.enter()
                    }
                }

                switch plan.terminal {
                case .finish:
                    continuation.finish()
                case .failNetwork:
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                case .fail(let failure):
                    continuation.finish(throwing: failure)
                case .hold:
                    do {
                        try await Task.sleep(for: .seconds(30))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func waitForFirstChunk(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if firstChunkYielded { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return firstChunkYielded
    }

    func waitForRequestCount(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if recordedRequests.count >= count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return recordedRequests.count >= count
    }

    func waitForEventCount(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if emittedEventCount >= count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return emittedEventCount >= count
    }

    private func record(_ request: TranslationRequest) -> Int {
        recordedRequests.append(request)
        return recordedRequests.count
    }

    private func plan(for request: TranslationRequest, index: Int) -> TranslationStreamPlan {
        responder(request, index)
    }

    private func noteChunkYielded() {
        firstChunkYielded = true
    }

    private func noteEventEmitted() {
        emittedEventCount += 1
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

private struct TranslationControllerFixture {
    let directory: URL
    let configStore: SharedTranslationConfigurationStore
    let preferencesStore: MemoryTranslationPreferencesStore
    let secrets: MemorySecretStore
    let engine: StubTranslationEngine
    let controller: TranslationSessionController

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private func makeTranslationControllerFixture(
    modelOwnedBy: String? = nil,
    availableModels: [CPAModel] = [],
    responder: @escaping @Sendable (TranslationRequest, Int) -> TranslationStreamPlan
) async throws -> TranslationControllerFixture {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("TranslationControllerTest-\(UUID().uuidString)", isDirectory: true)
    let store = SharedTranslationConfigurationStore(directoryURL: dir)
    let server = try CPAServer(baseURL: "https://cpa.example.com")
    let config = try TranslationSharedConfiguration(
        server: server,
        modelID: "gpt-4.1-mini",
        modelOwnedBy: modelOwnedBy,
        availableModels: availableModels
    )
    try store.write(config)

    let secrets = MemorySecretStore()
    try await secrets.saveSecret(
        #"{"v":1,"key":"sk-test-0001","manual":false}"#,
        account: config.apiKeyAccount
    )
    let preferencesStore = MemoryTranslationPreferencesStore()
    let engine = StubTranslationEngine(responder: responder)
    let controller = TranslationSessionController(
        configStore: store,
        preferencesStore: preferencesStore,
        secrets: secrets,
        engine: engine
    )
    return TranslationControllerFixture(
        directory: dir,
        configStore: store,
        preferencesStore: preferencesStore,
        secrets: secrets,
        engine: engine,
        controller: controller
    )
}

private final class CountingTranslationConfigurationStore: TranslationSharedConfigurationStore, @unchecked Sendable {
    private let lock = NSLock()
    private let backing: (any TranslationSharedConfigurationStore)?
    private var configuration: TranslationSharedConfiguration?
    private var readCount = 0

    init(configuration: TranslationSharedConfiguration?) {
        self.backing = nil
        self.configuration = configuration
    }

    init(backing: any TranslationSharedConfigurationStore) {
        self.backing = backing
    }

    var reads: Int {
        lock.withLock { readCount }
    }

    func read() -> TranslationSharedConfiguration? {
        lock.withLock { readCount += 1 }
        if let backing { return backing.read() }
        return lock.withLock { configuration }
    }

    func write(_ configuration: TranslationSharedConfiguration) throws {
        if let backing {
            try backing.write(configuration)
        } else {
            lock.withLock { self.configuration = configuration }
        }
    }

    func clear() throws {
        if let backing {
            try backing.clear()
        } else {
            lock.withLock { configuration = nil }
        }
    }
}

private final class CountingTranslationPreferencesStore: TranslationPreferencesStore, @unchecked Sendable {
    private let lock = NSLock()
    private let backing: (any TranslationPreferencesStore)?
    private var preferences: TranslationUserPreferences?
    private var readCount = 0

    init(preferences: TranslationUserPreferences?) {
        self.backing = nil
        self.preferences = preferences
    }

    init(backing: any TranslationPreferencesStore) {
        self.backing = backing
    }

    var reads: Int {
        lock.withLock { readCount }
    }

    func read() -> TranslationUserPreferences? {
        lock.withLock { readCount += 1 }
        if let backing { return backing.read() }
        return lock.withLock { preferences }
    }

    func write(_ preferences: TranslationUserPreferences) throws {
        if let backing {
            try backing.write(preferences)
        } else {
            lock.withLock { self.preferences = preferences }
        }
    }

    func clear() throws {
        if let backing {
            try backing.clear()
        } else {
            lock.withLock { preferences = nil }
        }
    }
}

@Suite("Translation session controller")
@MainActor
struct TranslationSessionControllerTests {
    @Test func frameZeroInitHydratesPreferencesModelAndStreamingPhaseSynchronously() async throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let defaultModel = CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner")
        let overrideModel = CPAModel(id: "claude-sonnet-4", ownedBy: "anthropic")
        let config = try TranslationSharedConfiguration(
            server: server,
            modelID: defaultModel.id,
            modelOwnedBy: defaultModel.ownedBy,
            availableModels: [defaultModel, overrideModel]
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationFrameZeroTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let diskConfigStore = SharedTranslationConfigurationStore(directoryURL: directory)
        let diskPreferencesStore = SharedTranslationPreferencesStore(directoryURL: directory)
        try diskConfigStore.write(config)
        try diskPreferencesStore.write(
            TranslationUserPreferences(
                source: .language(.fr),
                target: .language(.ja),
                style: .formal,
                selectedModelID: overrideModel.id,
                selectedModelServerID: server.identifier,
                baseConfigModelID: config.modelID
            )
        )
        let configStore = CountingTranslationConfigurationStore(backing: diskConfigStore)
        let preferencesStore = CountingTranslationPreferencesStore(backing: diskPreferencesStore)
        let secrets = MemorySecretStore()
        try await secrets.saveSecret(
            #"{"v":1,"key":"sk-test-0001","manual":false}"#,
            account: config.apiKeyAccount
        )
        let engine = StubTranslationEngine { _, _ in .completing(["result"]) }

        let controller = TranslationSessionController(
            configStore: configStore,
            preferencesStore: preferencesStore,
            secrets: secrets,
            engine: engine,
            initialText: "Bonjour"
        )

        #expect(controller.sourceText == "Bonjour")
        #expect(controller.sourceLanguage == .language(.fr))
        #expect(controller.targetLanguage == .language(.ja))
        #expect(controller.styleMode == .formal)
        #expect(controller.activeModelID == overrideModel.id)
        #expect(controller.phase == .streaming(partialText: ""))
        #expect(configStore.reads == 1)
        #expect(preferencesStore.reads == 1)

        await controller.startHydratedTranslation()
        #expect(configStore.reads == 1)
        #expect(preferencesStore.reads == 1)

        #expect(await engine.waitForRequestCount(1))
        let requests = await engine.recordedRequests
        #expect(requests.first?.modelID == overrideModel.id)
        #expect(requests.first?.modelOwnedBy == overrideModel.ownedBy)
    }

    @Test func frameZeroInitHydratesMissingConfigurationAndEmptyInputSynchronously() throws {
        let engine = StubTranslationEngine { _, _ in .completing(["result"]) }
        let missingController = TranslationSessionController(
            configStore: CountingTranslationConfigurationStore(configuration: nil),
            preferencesStore: CountingTranslationPreferencesStore(preferences: nil),
            secrets: MemorySecretStore(),
            engine: engine,
            initialText: "hello"
        )
        #expect(missingController.sourceText == "hello")
        #expect(missingController.phase == .unconfigured(.missingConfiguration))

        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let config = try TranslationSharedConfiguration(server: server, modelID: "gpt-4.1-mini")
        let emptyController = TranslationSessionController(
            configStore: CountingTranslationConfigurationStore(configuration: config),
            preferencesStore: CountingTranslationPreferencesStore(preferences: nil),
            secrets: MemorySecretStore(),
            engine: engine,
            initialText: ""
        )
        #expect(emptyController.sourceText.isEmpty)
        #expect(emptyController.phase == .idle)
    }

    @Test func firstVisibleDeltaPublishesImmediatelyAndStopPreservesPublishedDeltas() async throws {
        let gate = TestGate()
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: [.text("你"), .text("好")],
                terminal: .hold,
                gateAfterEventCount: 1,
                gate: gate
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForEventCount(1))
        let publishedFirst = await waitUntil { fixture.controller.currentResultText == "你" }
        #expect(publishedFirst)
        #expect(fixture.controller.isStreaming)

        await gate.open()
        #expect(await fixture.engine.waitForEventCount(2))
        let publishedSecond = await waitUntil { fixture.controller.currentResultText == "你好" }
        #expect(publishedSecond)
        fixture.controller.stopStreaming()

        #expect(fixture.controller.phase == .stopped(partialText: "你好"))
        #expect(fixture.controller.canCopy)
        #expect(!fixture.controller.canReplace)
    }

    @Test func incrementalTextDeltasConcatenateIntoCompletedResult() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: [.text("你"), .text("好"), .text("，世界")],
                terminal: .finish
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }

        #expect(completed)
        #expect(fixture.controller.phase == .completed(finalText: "你好，世界"))
    }

    @Test func failureFlushesBufferedIncrementalDeltasWithoutLosingCharacters() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: [.text("你"), .text("好")],
                terminal: .failNetwork
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let failed = await waitUntil {
            if case .failed = fixture.controller.phase { return true }
            return false
        }

        #expect(failed)
        #expect(fixture.controller.phase == .failed(failure: .network, partialText: "你好"))
    }

    @Test func loadAndStartTreatsInlineCommentAsVerbatimSource() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "let x = 1 // counter")
        #expect(fixture.controller.hasSendableSource)
        #expect(fixture.controller.activeDirective == nil)

        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)
        #expect(fixture.controller.phase == .completed(finalText: "translated"))

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.prompt.contains("let x = 1 // counter"))
        #expect(!request.prompt.contains("<custom_instruction>"))
    }

    @Test func loadAndStartTranslatesLeadingDoubleSlashInsteadOfStayingIdle() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["// TODO translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "// TODO: fix later")
        #expect(fixture.controller.hasSendableSource)
        #expect(fixture.controller.sourceText == "// TODO: fix later")
        #expect(fixture.controller.activeDirective == nil)

        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)
        #expect(fixture.controller.phase == .completed(finalText: "// TODO translated"))

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.prompt.contains("// TODO: fix later"))
    }

    @Test func manualEditExtractsInlineDirectiveAndTranslatesCleanedSource() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["こんにちは"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "")
        #expect(!fixture.controller.usesManualDirectiveParsing)

        fixture.controller.beginEditing()
        fixture.controller.sourceText = "Hello! Let's verify CPA Quota translation. // 翻译成日文"
        fixture.controller.applyEditsAndTranslate()

        #expect(fixture.controller.usesManualDirectiveParsing)
        #expect(fixture.controller.activeDirective == "翻译成日文")
        #expect(fixture.controller.parsedInput.sourceText == "Hello! Let's verify CPA Quota translation.")
        #expect(fixture.controller.parsedInput.customDirective == "翻译成日文")

        #expect(await fixture.engine.waitForRequestCount(1))
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.prompt.contains("<custom_instruction>"))
        #expect(request.prompt.contains("翻译成日文"))
        #expect(request.prompt.contains("Hello! Let's verify CPA Quota translation."))
        #expect(!request.prompt.contains("// 翻译成日文"))
    }

    @Test func sandboxLoadAndStartParsesInlineDirectiveFromStart() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["こんにちは"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(
            initialText: "hello // 翻译成日文",
            allowsInlineDirectives: true
        )
        #expect(fixture.controller.usesManualDirectiveParsing)
        #expect(fixture.controller.activeDirective == "翻译成日文")
        #expect(fixture.controller.parsedInput.sourceText == "hello")

        #expect(await fixture.engine.waitForRequestCount(1))
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.prompt.contains("<custom_instruction>"))
        #expect(request.prompt.contains("翻译成日文"))
        #expect(request.prompt.contains("hello"))
        #expect(!request.prompt.contains("// 翻译成日文"))
    }

    @Test func retranslationAfterManualInlineDirectiveKeepsHonoringDirective() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["こんにちは"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "")
        fixture.controller.beginEditing()
        fixture.controller.sourceText = "hello // 翻译成日文"
        fixture.controller.applyEditsAndTranslate()

        #expect(await fixture.engine.waitForRequestCount(1))
        let firstCompleted = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(firstCompleted)

        fixture.controller.submitCurrentTranslation()
        #expect(await fixture.engine.waitForRequestCount(2))
        let secondCompleted = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(secondCompleted)
        #expect(fixture.controller.activeDirective == "翻译成日文")

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 2)
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(secondRequest.prompt.contains("<custom_instruction>"))
        #expect(secondRequest.prompt.contains("翻译成日文"))
        #expect(secondRequest.prompt.contains("hello"))
        #expect(!secondRequest.prompt.contains("// 翻译成日文"))
    }

    @Test func clearActiveDirectiveAndRetranslateStripsInlineDirectiveAndUsesCleanSource() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["こんにちは"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "")
        fixture.controller.beginEditing()
        fixture.controller.sourceText = "hello // 翻译成日文"
        fixture.controller.applyEditsAndTranslate()

        #expect(await fixture.engine.waitForRequestCount(1))
        let firstCompleted = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(firstCompleted)
        #expect(fixture.controller.activeDirective == "翻译成日文")

        fixture.controller.clearActiveDirectiveAndRetranslate()
        #expect(fixture.controller.customInstruction.isEmpty)
        #expect(fixture.controller.sourceText == "hello")
        #expect(fixture.controller.activeDirective == nil)

        #expect(await fixture.engine.waitForRequestCount(2))
        let secondCompleted = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(secondCompleted)

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 2)
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(secondRequest.prompt.contains("hello"))
        #expect(!secondRequest.prompt.contains("<custom_instruction>"))
        #expect(!secondRequest.prompt.contains("// 翻译成日文"))
    }

    @Test func submitManualDraftParsesInlineDirectiveAndDirectiveOnlyDraftIsNotSendable() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["こんにちは"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "")
        #expect(!fixture.controller.usesManualDirectiveParsing)

        fixture.controller.sourceText = "// 翻译成日文"
        #expect(!fixture.controller.hasSendableEditedDraft)
        #expect(fixture.controller.parsedEditedDraft.customDirective == "翻译成日文")

        fixture.controller.submitManualDraft()
        #expect(fixture.controller.usesManualDirectiveParsing)
        #expect(!fixture.controller.hasSendableSource)
        let requestsAfterDirectiveOnly = await fixture.engine.recordedRequests
        #expect(requestsAfterDirectiveOnly.isEmpty)

        fixture.controller.sourceText = "hello // 翻译成日文"
        #expect(fixture.controller.hasSendableEditedDraft)
        fixture.controller.submitManualDraft()
        #expect(fixture.controller.usesManualDirectiveParsing)
        #expect(!fixture.controller.isEditingInput)
        #expect(fixture.controller.activeDirective == "翻译成日文")

        #expect(await fixture.engine.waitForRequestCount(1))
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.prompt.contains("<custom_instruction>"))
        #expect(request.prompt.contains("翻译成日文"))
        #expect(request.prompt.contains("hello"))
        #expect(!request.prompt.contains("// 翻译成日文"))
    }

    @Test func cancelEditingRestoresSourceInstructionAndManualParsingMode() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "", allowsInlineDirectives: true)
        #expect(fixture.controller.usesManualDirectiveParsing)

        fixture.controller.beginEditing()
        fixture.controller.sourceText = "edited // 翻译成日文"
        fixture.controller.customInstruction = "保持简洁"
        fixture.controller.cancelEditing()
        #expect(fixture.controller.sourceText.isEmpty)
        #expect(fixture.controller.customInstruction.isEmpty)
        #expect(fixture.controller.usesManualDirectiveParsing)

        await fixture.controller.loadAndStart(initialText: "")
        #expect(!fixture.controller.usesManualDirectiveParsing)

        fixture.controller.beginEditing()
        fixture.controller.sourceText = "edited // 翻译成日文"
        fixture.controller.customInstruction = "保持简洁"
        fixture.controller.cancelEditing()
        #expect(fixture.controller.sourceText.isEmpty)
        #expect(fixture.controller.customInstruction.isEmpty)
        #expect(!fixture.controller.usesManualDirectiveParsing)
    }

    @Test func unchangedCodeCommentEditPreservesVerbatimSystemSelection() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "let x = 1 // counter")
        #expect(!fixture.controller.usesManualDirectiveParsing)
        #expect(await fixture.engine.waitForRequestCount(1))

        fixture.controller.beginEditing()
        fixture.controller.applyEditsAndTranslate()
        #expect(!fixture.controller.usesManualDirectiveParsing)
        #expect(fixture.controller.activeDirective == nil)
        #expect(fixture.controller.sourceText == "let x = 1 // counter")

        #expect(await fixture.engine.waitForRequestCount(2))
        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 2)
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(secondRequest.prompt.contains("let x = 1 // counter"))
        #expect(!secondRequest.prompt.contains("<custom_instruction>"))
    }

    @Test func editedCodeCommentDoesNotPromoteTrailingCommentToDirective() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "let x = 1 // counter")
        #expect(await fixture.engine.waitForRequestCount(1))

        fixture.controller.beginEditing()
        fixture.controller.sourceText = "let x = 2 // counter"
        #expect(fixture.controller.previewedEditedDirective == nil)
        #expect(fixture.controller.hasSendableEditedDraft)

        fixture.controller.applyEditsAndTranslate()
        #expect(!fixture.controller.usesManualDirectiveParsing)
        #expect(fixture.controller.activeDirective == nil)

        #expect(await fixture.engine.waitForRequestCount(2))
        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 2)
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(secondRequest.prompt.contains("let x = 2 // counter"))
        #expect(!secondRequest.prompt.contains("<custom_instruction>"))
    }

    @Test func unchangedLeadingCommentEditRemainsSendableVerbatimSource() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "// TODO")
        fixture.controller.beginEditing()

        #expect(fixture.controller.hasSendableEditedDraft)
        #expect(fixture.controller.previewedEditedDirective == nil)
        #expect(fixture.controller.parsedEditedDraft.sourceText == "// TODO")
    }

    @Test func addingTrailingDirectiveDuringSystemSelectionEditEnablesParsing() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["こんにちは"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))

        fixture.controller.beginEditing()
        fixture.controller.sourceText = "hello // 译为日语"
        #expect(fixture.controller.previewedEditedDirective == "译为日语")

        fixture.controller.applyEditsAndTranslate()
        #expect(fixture.controller.usesManualDirectiveParsing)
        #expect(fixture.controller.activeDirective == "译为日语")

        #expect(await fixture.engine.waitForRequestCount(2))
        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 2)
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(secondRequest.prompt.contains("<custom_instruction>"))
        #expect(secondRequest.prompt.contains("译为日语"))
        #expect(secondRequest.prompt.contains("hello"))
        #expect(!secondRequest.prompt.contains("// 译为日语"))
    }

    @Test func emptyOrWhitespaceOnlyCompletionFailsAsInvalidResponse() async throws {
        let eventSets: [[TranslationStreamEvent]] = [
            [],
            [.text("  \n\t")]
        ]

        for events in eventSets {
            let fixture = try await makeTranslationControllerFixture { _, _ in
                TranslationStreamPlan(events: events, terminal: .finish)
            }
            defer { fixture.cleanup() }
            await fixture.controller.loadAndStart(initialText: "hello")

            let failed = await waitUntil {
                if case .failed = fixture.controller.phase { return true }
                return false
            }
            #expect(failed)
            #expect(fixture.controller.phase == .failed(failure: .invalidResponse, partialText: ""))
            #expect(!fixture.controller.isThinkingOnly)
        }
    }

    @Test func reasoningOnlyDeltaSetsThinkingOnlyUntilActualTextArrives() async throws {
        let gate = TestGate()
        let events: [TranslationStreamEvent] = [
            .reasoning("thinking..."),
            .text("你好")
        ]
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(events: events, terminal: .finish, gateAfterEventCount: 1, gate: gate)
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let thinkingOnly = await waitUntil { fixture.controller.isThinkingOnly }
        #expect(thinkingOnly)
        #expect(fixture.controller.currentResultText.isEmpty)
        #expect(fixture.controller.isStreaming)

        await gate.open()
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)
        #expect(fixture.controller.phase == .completed(finalText: "你好"))
        #expect(!fixture.controller.isThinkingOnly)
    }

    @Test func reasoningOnlyStreamEndClearsThinkingOnlyAndFailsInvalidResponse() async throws {
        let events: [TranslationStreamEvent] = [
            .reasoning("thinking...")
        ]
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(events: events, terminal: .finish)
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let failed = await waitUntil {
            if case .failed = fixture.controller.phase { return true }
            return false
        }
        #expect(failed)
        #expect(fixture.controller.phase == .failed(failure: .invalidResponse, partialText: ""))
        #expect(!fixture.controller.isThinkingOnly)
    }

    @Test func editingSnapshotsWithoutCancellingAndAppliesExplicitCustomInstruction() async throws {
        let fixture = try await makeTranslationControllerFixture { _, index in
            if index == 1 {
                return TranslationStreamPlan(
                    events: [.text("你")],
                    terminal: .hold
                )
            }
            return .completing(["こんにちは"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForFirstChunk())
        let receivedFirstChunk = await waitUntil { fixture.controller.currentResultText == "你" }
        #expect(receivedFirstChunk)
        #expect(fixture.controller.isStreaming)

        fixture.controller.beginEditing()
        #expect(fixture.controller.isEditingInput)
        #expect(fixture.controller.isStreaming)
        #expect(fixture.controller.currentResultText == "你")

        fixture.controller.sourceText = "hello world"
        fixture.controller.customInstruction = "翻译到日语"
        fixture.controller.cancelEditing()
        #expect(fixture.controller.sourceText == "hello")
        #expect(fixture.controller.customInstruction.isEmpty)
        #expect(fixture.controller.activeDirective == nil)
        #expect(!fixture.controller.isEditingInput)
        #expect(fixture.controller.isStreaming)

        fixture.controller.beginEditing()
        fixture.controller.sourceText = "hello world"
        fixture.controller.customInstruction = "翻译到日语"
        fixture.controller.applyEditsAndTranslate()
        #expect(!fixture.controller.isEditingInput)
        #expect(fixture.controller.activeDirective == "翻译到日语")

        #expect(await fixture.engine.waitForRequestCount(2))
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)
        #expect(fixture.controller.phase == .completed(finalText: "こんにちは"))
        #expect(fixture.controller.canCopy)
        #expect(fixture.controller.canReplace)
        #expect(fixture.controller.canCopyOrReplace)

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 2)
        let firstRequest = try #require(requests.first)
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(!firstRequest.prompt.contains("<custom_instruction>"))
        #expect(secondRequest.prompt.contains("hello world"))
        #expect(secondRequest.prompt.contains("<custom_instruction>"))
        #expect(secondRequest.prompt.contains("翻译到日语"))
    }

    @Test func completedResultAllowsCopyAndReplace() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["你好"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)
        #expect(fixture.controller.phase == .completed(finalText: "你好"))
        #expect(fixture.controller.canCopy)
        #expect(fixture.controller.canReplace)
        #expect(fixture.controller.canCopyOrReplace)
    }

    @Test func stoppedPartialAllowsCopyButBlocksBlindReplacement() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: [.text("你")],
                terminal: .hold
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForFirstChunk())
        let received = await waitUntil { fixture.controller.currentResultText == "你" }
        #expect(received)

        fixture.controller.stopStreaming()
        #expect(fixture.controller.phase == .stopped(partialText: "你"))
        #expect(fixture.controller.canCopy)
        #expect(!fixture.controller.canReplace)
        #expect(!fixture.controller.canCopyOrReplace)
    }

    @Test func failedPartialAllowsCopyButBlocksBlindReplacement() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: [.text("你")],
                terminal: .failNetwork
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let failed = await waitUntil {
            if case .failed = fixture.controller.phase { return true }
            return false
        }
        #expect(failed)
        #expect(fixture.controller.phase == .failed(failure: .network, partialText: "你"))
        #expect(fixture.controller.canCopy)
        #expect(!fixture.controller.canReplace)
        #expect(!fixture.controller.canCopyOrReplace)
    }

    @Test func truncatedFailureAllowsCopyButBlocksBlindReplacement() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: [.text("半截译文")],
                terminal: .fail(TranslationFailure.truncated)
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let failed = await waitUntil {
            if case .failed = fixture.controller.phase { return true }
            return false
        }

        #expect(failed)
        #expect(fixture.controller.phase == .failed(failure: .truncated, partialText: "半截译文"))
        #expect(fixture.controller.canCopy)
        #expect(!fixture.controller.canReplace)
        #expect(!fixture.controller.canCopyOrReplace)
    }

    @Test func streamingPartialBlocksReplacement() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: [.text("你")],
                terminal: .hold
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForFirstChunk())
        let received = await waitUntil { fixture.controller.currentResultText == "你" }
        #expect(received)
        #expect(fixture.controller.isStreaming)
        #expect(fixture.controller.canCopy)
        #expect(!fixture.controller.canReplace)
        #expect(!fixture.controller.canCopyOrReplace)
    }

    @Test func languagePresetAndStyleSelectionsPersistAndRestoreInNewController() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["result"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))

        let zhEnPreset = try #require(
            TranslationQuickPreset.builtInPresets.first { $0.id == "zh-en" }
        )
        fixture.controller.applyPreset(zhEnPreset)
        #expect(await fixture.engine.waitForRequestCount(2))
        #expect(fixture.controller.activeQuickPresetID == "zh-en")

        fixture.controller.selectSourceLanguage(.language(.ja))
        #expect(await fixture.engine.waitForRequestCount(3))
        fixture.controller.selectTargetLanguage(.language(.fr))
        #expect(await fixture.engine.waitForRequestCount(4))
        fixture.controller.swapLanguages()
        #expect(await fixture.engine.waitForRequestCount(5))
        fixture.controller.selectStyleMode(.polish)
        #expect(await fixture.engine.waitForRequestCount(6))

        let stored = try #require(fixture.preferencesStore.read())
        #expect(stored.source == .language(.fr))
        #expect(stored.target == .language(.ja))
        #expect(stored.style == .polish)

        let restoredController = TranslationSessionController(
            configStore: fixture.configStore,
            preferencesStore: fixture.preferencesStore,
            secrets: fixture.secrets,
            engine: fixture.engine
        )
        await restoredController.loadAndStart(initialText: "Bonjour")
        #expect(restoredController.sourceLanguage == .language(.fr))
        #expect(restoredController.targetLanguage == .language(.ja))
        #expect(restoredController.styleMode == .polish)

        #expect(await fixture.engine.waitForRequestCount(7))
        let requests = await fixture.engine.recordedRequests
        let restoredRequest = try #require(requests.last)
        #expect(restoredRequest.instructions.contains("源语言：French（法语）"))
        #expect(restoredRequest.instructions.contains("目标语言/任务：将最终结果翻译或表达为 Japanese（日语）"))
        #expect(restoredRequest.instructions.contains("风格模式：\(TranslationStyleMode.polish.promptRule)"))
    }

    @Test func selectModelImmediatelyRetranslatesWithSelectedModelAndPersistsOverride() async throws {
        let catalog = [
            CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner"),
            CPAModel(id: "claude-sonnet-4", ownedBy: "anthropic")
        ]
        let fixture = try await makeTranslationControllerFixture(
            modelOwnedBy: "base-owner",
            availableModels: catalog
        ) { _, _ in
            .completing(["result"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        #expect(fixture.controller.selectedModelID == nil)
        #expect(fixture.controller.activeModelID == "gpt-4.1-mini")
        #expect(fixture.controller.availableModels == catalog)

        fixture.controller.selectModel(catalog[1])
        #expect(fixture.controller.selectedModelID == "claude-sonnet-4")
        #expect(fixture.controller.activeModel == catalog[1])
        #expect(await fixture.engine.waitForRequestCount(2))

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 2)
        #expect(requests[0].modelID == "gpt-4.1-mini")
        #expect(requests[0].modelOwnedBy == "base-owner")
        #expect(requests[1].modelID == "claude-sonnet-4")
        #expect(requests[1].modelOwnedBy == "anthropic")

        let config = try #require(fixture.configStore.read())
        let stored = try #require(fixture.preferencesStore.read())
        #expect(stored.selectedModelID == "claude-sonnet-4")
        #expect(stored.selectedModelServerID == config.server.identifier)
        #expect(stored.baseConfigModelID == config.modelID)
    }

    @Test func reloadWithSameServerAndBaseModelRestoresInlineModelOverride() async throws {
        let catalog = [
            CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner"),
            CPAModel(id: "claude-sonnet-4", ownedBy: "anthropic")
        ]
        let fixture = try await makeTranslationControllerFixture(
            modelOwnedBy: "base-owner",
            availableModels: catalog
        ) { _, _ in
            .completing(["result"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        fixture.controller.selectModel(catalog[1])
        #expect(await fixture.engine.waitForRequestCount(2))

        let reloadedController = TranslationSessionController(
            configStore: fixture.configStore,
            preferencesStore: fixture.preferencesStore,
            secrets: fixture.secrets,
            engine: fixture.engine
        )
        await reloadedController.loadAndStart(initialText: "hello again")

        #expect(reloadedController.selectedModelID == "claude-sonnet-4")
        #expect(reloadedController.activeModel == catalog[1])
        #expect(await fixture.engine.waitForRequestCount(3))
        let requests = await fixture.engine.recordedRequests
        #expect(requests[2].modelID == "claude-sonnet-4")
        #expect(requests[2].modelOwnedBy == "anthropic")
    }

    @Test func reloadAfterMainAppModelChangeClearsStaleOverrideAndUsesNewBaseModel() async throws {
        let overrideModel = CPAModel(id: "claude-sonnet-4", ownedBy: "anthropic")
        let catalog = [
            CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner"),
            overrideModel
        ]
        let fixture = try await makeTranslationControllerFixture(
            modelOwnedBy: "base-owner",
            availableModels: catalog
        ) { _, _ in
            .completing(["result"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        fixture.controller.selectModel(overrideModel)
        #expect(await fixture.engine.waitForRequestCount(2))

        let server = try #require(fixture.configStore.read()?.server)
        let updatedConfig = try TranslationSharedConfiguration(
            server: server,
            modelID: "new-base-model",
            modelOwnedBy: "new-base-owner",
            availableModels: [
                CPAModel(id: "new-base-model", ownedBy: "new-base-owner"),
                overrideModel
            ]
        )
        try fixture.configStore.write(updatedConfig)

        let reloadedController = TranslationSessionController(
            configStore: fixture.configStore,
            preferencesStore: fixture.preferencesStore,
            secrets: fixture.secrets,
            engine: fixture.engine
        )
        await reloadedController.loadAndStart(initialText: "hello again")

        #expect(reloadedController.selectedModelID == nil)
        #expect(reloadedController.activeModelID == "new-base-model")
        #expect(await fixture.engine.waitForRequestCount(3))
        let requests = await fixture.engine.recordedRequests
        #expect(requests[2].modelID == "new-base-model")
        #expect(requests[2].modelOwnedBy == "new-base-owner")
    }

    @Test func reloadAfterServerSwitchClearsStaleOverrideAndUsesNewServerModel() async throws {
        let overrideModel = CPAModel(id: "claude-sonnet-4", ownedBy: "anthropic")
        let catalog = [
            CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner"),
            overrideModel
        ]
        let fixture = try await makeTranslationControllerFixture(
            modelOwnedBy: "base-owner",
            availableModels: catalog
        ) { _, _ in
            .completing(["result"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        fixture.controller.selectModel(overrideModel)
        #expect(await fixture.engine.waitForRequestCount(2))

        let newServer = try CPAServer(baseURL: "https://other-cpa.example.com")
        let newConfig = try TranslationSharedConfiguration(
            server: newServer,
            modelID: "other-server-model",
            modelOwnedBy: "other-owner",
            availableModels: [
                CPAModel(id: "other-server-model", ownedBy: "other-owner"),
                overrideModel
            ]
        )
        try fixture.configStore.write(newConfig)
        try await fixture.secrets.saveSecret(
            #"{"v":1,"key":"sk-test-0001","manual":false}"#,
            account: newConfig.apiKeyAccount
        )

        let reloadedController = TranslationSessionController(
            configStore: fixture.configStore,
            preferencesStore: fixture.preferencesStore,
            secrets: fixture.secrets,
            engine: fixture.engine
        )
        await reloadedController.loadAndStart(initialText: "hello again")

        #expect(reloadedController.selectedModelID == nil)
        #expect(reloadedController.activeModelID == "other-server-model")
        #expect(await fixture.engine.waitForRequestCount(3))
        let requests = await fixture.engine.recordedRequests
        #expect(requests[2].modelID == "other-server-model")
        #expect(requests[2].modelOwnedBy == "other-owner")
    }

    @Test func reloadWhenOverriddenModelDisappearsFallsBackToBaseModel() async throws {
        let overrideModel = CPAModel(id: "claude-sonnet-4", ownedBy: "anthropic")
        let catalog = [
            CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner"),
            overrideModel
        ]
        let fixture = try await makeTranslationControllerFixture(
            modelOwnedBy: "base-owner",
            availableModels: catalog
        ) { _, _ in
            .completing(["result"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        fixture.controller.selectModel(overrideModel)
        #expect(await fixture.engine.waitForRequestCount(2))

        let server = try #require(fixture.configStore.read()?.server)
        let updatedConfig = try TranslationSharedConfiguration(
            server: server,
            modelID: "gpt-4.1-mini",
            modelOwnedBy: "base-owner",
            availableModels: [CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner")]
        )
        try fixture.configStore.write(updatedConfig)

        let reloadedController = TranslationSessionController(
            configStore: fixture.configStore,
            preferencesStore: fixture.preferencesStore,
            secrets: fixture.secrets,
            engine: fixture.engine
        )
        await reloadedController.loadAndStart(initialText: "hello again")

        #expect(reloadedController.selectedModelID == nil)
        #expect(reloadedController.activeModelID == "gpt-4.1-mini")
        #expect(await fixture.engine.waitForRequestCount(3))
        let requests = await fixture.engine.recordedRequests
        #expect(requests[2].modelID == "gpt-4.1-mini")
        #expect(requests[2].modelOwnedBy == "base-owner")
    }

    @Test func languageAndStyleChangesPreserveInlineModelOverride() async throws {
        let overrideModel = CPAModel(id: "claude-sonnet-4", ownedBy: "anthropic")
        let catalog = [
            CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner"),
            overrideModel
        ]
        let fixture = try await makeTranslationControllerFixture(
            modelOwnedBy: "base-owner",
            availableModels: catalog
        ) { _, _ in
            .completing(["result"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        fixture.controller.selectModel(overrideModel)
        #expect(await fixture.engine.waitForRequestCount(2))

        fixture.controller.selectTargetLanguage(.language(.ja))
        #expect(await fixture.engine.waitForRequestCount(3))
        fixture.controller.selectStyleMode(.formal)
        #expect(await fixture.engine.waitForRequestCount(4))

        let config = try #require(fixture.configStore.read())
        let stored = try #require(fixture.preferencesStore.read())
        #expect(stored.target == .language(.ja))
        #expect(stored.style == .formal)
        #expect(stored.selectedModelID == overrideModel.id)
        #expect(stored.selectedModelServerID == config.server.identifier)
        #expect(stored.baseConfigModelID == config.modelID)
        #expect(fixture.controller.selectedModelID == overrideModel.id)

        let requests = await fixture.engine.recordedRequests
        #expect(requests[2].modelID == overrideModel.id)
        #expect(requests[2].modelOwnedBy == overrideModel.ownedBy)
        #expect(requests[3].modelID == overrideModel.id)
        #expect(requests[3].modelOwnedBy == overrideModel.ownedBy)
    }

    @Test func selectingDefaultModelOrResettingPreferencesClearsInlineModelOverride() async throws {
        let overrideModel = CPAModel(id: "claude-sonnet-4", ownedBy: "anthropic")
        let defaultModel = CPAModel(id: "gpt-4.1-mini", ownedBy: "base-owner")
        let fixture = try await makeTranslationControllerFixture(
            modelOwnedBy: "base-owner",
            availableModels: [defaultModel, overrideModel]
        ) { _, _ in
            .completing(["result"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        fixture.controller.selectModel(overrideModel)
        #expect(await fixture.engine.waitForRequestCount(2))
        #expect(fixture.controller.selectedModelID == overrideModel.id)

        fixture.controller.selectModel(defaultModel)
        #expect(fixture.controller.selectedModelID == nil)
        #expect(fixture.controller.activeModel == defaultModel)
        #expect(await fixture.engine.waitForRequestCount(3))
        let stored = try #require(fixture.preferencesStore.read())
        #expect(stored.selectedModelID == nil)
        #expect(stored.selectedModelServerID == nil)
        #expect(stored.baseConfigModelID == nil)

        fixture.controller.selectModel(overrideModel)
        #expect(await fixture.engine.waitForRequestCount(4))
        #expect(fixture.controller.selectedModelID == overrideModel.id)
        fixture.controller.resetPreferencesToDefault()
        #expect(fixture.controller.selectedModelID == nil)
        #expect(fixture.preferencesStore.read() == nil)

        let requests = await fixture.engine.recordedRequests
        #expect(requests[2].modelID == defaultModel.id)
        #expect(requests[2].modelOwnedBy == defaultModel.ownedBy)
    }

    @Test func liveControllerSubmitAfterSharedConfigurationRevokedStopsWithoutNewRequest() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)

        try fixture.configStore.clear()
        fixture.controller.submitCurrentTranslation()

        #expect(fixture.controller.phase == .unconfigured(.missingConfiguration))
        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 1)
    }

    @Test func liveControllerSubmitAfterServerSwitchUsesNewServerCredentialsAndBaseModel() async throws {
        let baseModel = CPAModel(id: "gpt-4.1-mini", ownedBy: "server-a-owner")
        let overrideModel = CPAModel(id: "server-a-override", ownedBy: "override-owner")
        let fixture = try await makeTranslationControllerFixture(
            modelOwnedBy: baseModel.ownedBy,
            availableModels: [baseModel, overrideModel]
        ) { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        #expect(await fixture.engine.waitForRequestCount(1))
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)

        fixture.controller.selectModel(overrideModel)
        #expect(fixture.controller.selectedModelID == overrideModel.id)
        #expect(await fixture.engine.waitForRequestCount(2))

        let serverB = try CPAServer(baseURL: "https://server-b.translation.example")
        let serverBModel = CPAModel(id: "server-b-base", ownedBy: "server-b-owner")
        let serverBConfig = try TranslationSharedConfiguration(
            server: serverB,
            modelID: serverBModel.id,
            modelOwnedBy: serverBModel.ownedBy,
            availableModels: [serverBModel]
        )
        try fixture.configStore.write(serverBConfig)
        try await fixture.secrets.saveSecret(
            #"{"v":1,"key":"sk-server-b-0002","manual":false}"#,
            account: serverBConfig.apiKeyAccount
        )

        fixture.controller.submitCurrentTranslation()
        #expect(await fixture.engine.waitForRequestCount(3))

        let requests = await fixture.engine.recordedRequests
        #expect(requests.count == 3)
        let serverBRequest = try #require(requests.dropFirst(2).first)
        let expectedKey = try #require(CPAClientAPIKey("sk-server-b-0002"))
        #expect(serverBRequest.baseURL == serverBConfig.inferenceBaseURL)
        #expect(serverBRequest.apiKey == expectedKey)
        #expect(serverBRequest.modelID == serverBModel.id)
        #expect(serverBRequest.modelOwnedBy == serverBModel.ownedBy)
        #expect(fixture.controller.selectedModelID == nil)
        #expect(fixture.controller.activeModelID == serverBModel.id)
    }

    @Test func reportsMissingConfigurationWhenStoreEmpty() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationEmptyTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SharedTranslationConfigurationStore(directoryURL: dir)
        let engine = StubTranslationEngine { _, _ in .completing([]) }
        let controller = TranslationSessionController(
            configStore: store,
            preferencesStore: MemoryTranslationPreferencesStore(),
            secrets: MemorySecretStore(),
            engine: engine
        )

        await controller.loadAndStart(initialText: "hello")
        #expect(controller.phase == .unconfigured(.missingConfiguration))
    }

    @Test func editingLeadingCommentSystemSelectionKeepsVerbatimDraftSendable() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "// TODO: fix bug")
        #expect(await fixture.engine.waitForRequestCount(1))

        fixture.controller.beginEditing()
        fixture.controller.sourceText = "// TODO: fix bugs"
        #expect(fixture.controller.previewedEditedDirective == nil)
        #expect(fixture.controller.hasSendableEditedDraft)
        #expect(fixture.controller.parsedEditedDraft.sourceText == "// TODO: fix bugs")

        fixture.controller.applyEditsAndTranslate()
        #expect(!fixture.controller.usesManualDirectiveParsing)
        #expect(fixture.controller.activeDirective == nil)

        #expect(await fixture.engine.waitForRequestCount(2))
        let requests = await fixture.engine.recordedRequests
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(secondRequest.prompt.contains("// TODO: fix bugs"))
        #expect(!secondRequest.prompt.contains("<custom_instruction>"))
    }

    @Test func deletingTrailingLinesBeforeCodeCommentDoesNotPromoteComment() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "let x = 1 // counter\nnext line")
        #expect(await fixture.engine.waitForRequestCount(1))

        fixture.controller.beginEditing()
        fixture.controller.sourceText = "let x = 1 // counter"
        #expect(fixture.controller.previewedEditedDirective == nil)
        #expect(fixture.controller.hasSendableEditedDraft)

        fixture.controller.applyEditsAndTranslate()
        #expect(!fixture.controller.usesManualDirectiveParsing)
        #expect(await fixture.engine.waitForRequestCount(2))
        let requests = await fixture.engine.recordedRequests
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(secondRequest.prompt.contains("let x = 1 // counter"))
        #expect(!secondRequest.prompt.contains("<custom_instruction>"))
    }

    @Test func clearDraftDirectiveStripsInlineDirectiveWithoutSendingRequestAndProtectsExposedComment() async throws {
        let fixture = try await makeTranslationControllerFixture { _, _ in
            .completing(["translated"])
        }
        defer { fixture.cleanup() }

        let controller = TranslationSessionController(
            configStore: fixture.configStore,
            preferencesStore: fixture.preferencesStore,
            secrets: fixture.secrets,
            engine: fixture.engine,
            initialText: "",
            allowsInlineDirectives: true
        )
        controller.sourceText = "let x = 1 // counter // 翻译成日文"
        #expect(controller.phase == .idle)
        #expect(controller.previewedEditedDirective == "翻译成日文")

        controller.clearDraftDirective()
        #expect(controller.sourceText == "let x = 1 // counter")
        #expect(controller.previewedEditedDirective == nil)
        #expect(controller.phase == .idle)
        #expect(await fixture.engine.recordedRequests.isEmpty)

        // Submitting the protected literal must not re-parse `// counter`.
        controller.submitManualDraft()
        #expect(controller.previewedEditedDirective == nil)
        #expect(await fixture.engine.waitForRequestCount(1))
        let firstCompleted = await waitUntil {
            if case .completed = controller.phase { return true }
            return false
        }
        #expect(firstCompleted)
        let firstRequest = try #require(await fixture.engine.recordedRequests.first)
        #expect(firstRequest.prompt.contains("let x = 1 // counter"))
        #expect(!firstRequest.prompt.contains("<custom_instruction>"))

        // Appending a new trailing directive after protection restores preview and clearing.
        controller.sourceText = "let x = 1 // counter // 润色"
        #expect(controller.previewedEditedDirective == "润色")
        controller.clearDraftDirective()
        #expect(controller.sourceText == "let x = 1 // counter")
        #expect(controller.previewedEditedDirective == nil)
        #expect(await fixture.engine.recordedRequests.count == 1)
    }

    @Test func leadingWhitespaceBeforeReasoningDoesNotHideThinkingIndicator() async throws {
        let gate = TestGate()
        let events: [TranslationStreamEvent] = [
            .text("\n"),
            .reasoning("正在思考"),
            .text("译文")
        ]
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: events,
                terminal: .finish,
                gateAfterEventCount: 2,
                gate: gate
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let thinkingOnly = await waitUntil { fixture.controller.isThinkingOnly }
        #expect(thinkingOnly)
        #expect(fixture.controller.currentResultText.isEmpty)
        #expect(!fixture.controller.canCopy)
        #expect(fixture.controller.isStreaming)

        await gate.open()
        let completed = await waitUntil {
            if case .completed = fixture.controller.phase { return true }
            return false
        }
        #expect(completed)
        #expect(fixture.controller.phase == .completed(finalText: "译文"))
        #expect(!fixture.controller.isThinkingOnly)
    }

    @Test func visibleOutputExceeding512KiBBufferTruncatesSafelyOnScalarBoundaryAndCancelsStream() async throws {
        // Each "汉" is 3 UTF-8 bytes; 174_763 copies = 524_289 bytes (1 byte over 524_288).
        let hugeText = String(repeating: "汉", count: 174_763)
        let fixture = try await makeTranslationControllerFixture { _, _ in
            TranslationStreamPlan(
                events: [.text(hugeText), .text("more")],
                terminal: .hold
            )
        }
        defer { fixture.cleanup() }

        await fixture.controller.loadAndStart(initialText: "hello")
        let truncated = await waitUntil {
            if case .failed(.truncated, _) = fixture.controller.phase { return true }
            return false
        }
        #expect(truncated)
        guard case .failed(.truncated, let partialText) = fixture.controller.phase else {
            Issue.record("Expected truncated failure, got \(fixture.controller.phase)")
            return
        }
        #expect(partialText.utf8.count == 524_286)
        #expect(partialText.allSatisfy { $0 == "汉" })
        #expect(fixture.controller.canCopy)
        #expect(!fixture.controller.canReplace)
    }

    @Test func openingEditorDuringSlowKeychainLookupSubmitsOriginalSelectionNotUnacceptedDraft() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationSlowKeyEdit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SharedTranslationConfigurationStore(directoryURL: dir)
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let config = try TranslationSharedConfiguration(server: server, modelID: "gpt-4.1-mini")
        try store.write(config)

        let loadStarted = CompletionProbe()
        let keyGate = TestGate()
        let slowSecrets = SlowKeyTranslationSecretStore(
            secret: #"{"v":1,"key":"sk-test-0001","manual":false}"#,
            loadStarted: loadStarted,
            gate: keyGate
        )
        let engine = StubTranslationEngine { _, _ in .completing(["你好"]) }
        let controller = TranslationSessionController(
            configStore: store,
            preferencesStore: MemoryTranslationPreferencesStore(),
            secrets: slowSecrets,
            engine: engine,
            initialText: "original selection"
        )

        let startTask = Task { await controller.startHydratedTranslation() }
        #expect(await loadStarted.wait())

        controller.beginEditing()
        controller.sourceText = "unaccepted draft"
        await keyGate.open()
        await startTask.value

        #expect(await engine.waitForRequestCount(1))
        let firstRequest = try #require(await engine.recordedRequests.first)
        #expect(firstRequest.prompt.contains("original selection"))
        #expect(!firstRequest.prompt.contains("unaccepted draft"))
        #expect(controller.isEditingInput)
    }

    @Test func deallocatingControllerCancelsInFlightStreamTask() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationDeinitCancel-\(UUID().uuidString)", isDirectory: true)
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
        let started = CompletionProbe()
        let cancelled = CompletionProbe()
        let engine = CancelTrackingTranslationEngine(started: started, cancelled: cancelled)

        var controller: TranslationSessionController? = TranslationSessionController(
            configStore: store,
            preferencesStore: MemoryTranslationPreferencesStore(),
            secrets: secrets,
            engine: engine,
            initialText: "hello"
        )
        await controller?.startHydratedTranslation()
        #expect(await started.wait())

        controller = nil
        #expect(await cancelled.wait())
    }
}

private actor SlowKeyTranslationSecretStore: ChatSecretStore {
    private let secret: String
    private let loadStarted: CompletionProbe
    private let gate: TestGate

    init(secret: String, loadStarted: CompletionProbe, gate: TestGate) {
        self.secret = secret
        self.loadStarted = loadStarted
        self.gate = gate
    }

    func loadSecret(account: String) async throws -> String? {
        await loadStarted.mark()
        await gate.enter()
        return secret
    }

    func saveSecret(_ value: String, account: String) async throws {}
    func removeSecret(account: String) async throws {}
}

private struct CancelTrackingTranslationEngine: TranslationEngine {
    let started: CompletionProbe
    let cancelled: CompletionProbe

    func stream(_ request: TranslationRequest) -> AsyncThrowingStream<TranslationStreamEvent, any Error> {
        let started = self.started
        let cancelled = self.cancelled
        return AsyncThrowingStream { continuation in
            let task = Task {
                await started.mark()
                do {
                    try await Task.sleep(for: .seconds(30))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
                Task { await cancelled.mark() }
            }
        }
    }
}

private final class RecordingTranslationConfigurationStore: TranslationSharedConfigurationStore, @unchecked Sendable {
    private let backing: SharedTranslationConfigurationStore
    private let lock = NSLock()
    private var recordedWrites: [TranslationSharedConfiguration] = []
    private var recordedClearCount = 0

    init(backing: SharedTranslationConfigurationStore) {
        self.backing = backing
    }

    var writes: [TranslationSharedConfiguration] {
        lock.withLock { recordedWrites }
    }

    var clearCount: Int {
        lock.withLock { recordedClearCount }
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
        lock.withLock { recordedClearCount += 1 }
    }
}

private actor CompletionProbe {
    private var marked = false

    func mark() {
        marked = true
    }

    func wait(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if marked { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return marked
    }
}

private actor GatedChatSecretStore: ChatSecretStore {
    private var secrets: [String: String] = [:]
    private var loadGates: [String: TestGate] = [:]

    func setLoadGate(_ gate: TestGate?, for account: String) {
        loadGates[account] = gate
    }


    func loadSecret(account: String) async throws -> String? {
        if let gate = loadGates[account] {
            await gate.enter()
        }
        return secrets[account]
    }

    func saveSecret(_ value: String, account: String) async throws {
        secrets[account] = value
    }

    func removeSecret(account: String) async throws {
        secrets.removeValue(forKey: account)
    }
}

private struct InjectedTranslationStoreError: Error, Sendable {}

private final class FailingTranslationConfigStore: TranslationSharedConfigurationStore, @unchecked Sendable {
    private let lock = NSLock()
    private var configuration: TranslationSharedConfiguration?
    private var writeFails = false
    private var clearFails = false

    init(configuration: TranslationSharedConfiguration? = nil) {
        self.configuration = configuration
    }


    func failWrites() {
        lock.withLock { writeFails = true }
    }

    func failClears() {
        lock.withLock { clearFails = true }
    }

    func read() -> TranslationSharedConfiguration? {
        lock.withLock { configuration }
    }

    func write(_ configuration: TranslationSharedConfiguration) throws {
        let fails = lock.withLock { writeFails }
        if fails { throw InjectedTranslationStoreError() }
        lock.withLock { self.configuration = configuration }
    }

    func clear() throws {
        let fails = lock.withLock { clearFails }
        if fails { throw InjectedTranslationStoreError() }
        lock.withLock { self.configuration = nil }
    }
}

private struct GatedModelCatalog: ChatModelCatalog {
    let gate: TestGate
    let availableModels: [CPAModel]
    let completion: CompletionProbe?

    init(gate: TestGate, availableModels: [CPAModel], completion: CompletionProbe? = nil) {
        self.gate = gate
        self.availableModels = availableModels
        self.completion = completion
    }

    func models() async throws -> [CPAModel] {
        await gate.enter()
        if let completion {
            await completion.mark()
        }
        return availableModels
    }
}

private struct TranslationSyncFixture {
    let directory: URL
    let server: CPAServer
    let session: CPAQuotaSession
    let chat: ChatWorkspaceModel
    let configStore: RecordingTranslationConfigurationStore
    let secrets: any ChatSecretStore
}

@Suite("Translation configuration synchronization")
@MainActor
struct TranslationConfigurationSyncTests {
    private func makeConnectedFixture(
        settings: ChatSettings,
        rememberInKeychain: Bool,
        models: [CPAModel] = [CPAModel(id: "test-model")],
        seedPreexistingConfig: Bool = false,
        preexistingConfigServer: CPAServer? = nil,
        preexistingModelID: String = "stale-model",
        modelCatalogError: CPAError? = nil,
        modelCatalogGate: TestGate? = nil,
        modelCatalogCompletion: CompletionProbe? = nil,
        seedClientKey: Bool = true,
        secretStore: (any ChatSecretStore)? = nil,
        serverAddress: String = "https://translation-sync.example"
    ) async throws -> TranslationSyncFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationSyncTest-\(UUID().uuidString)", isDirectory: true)
        let sharedConfigStore = SharedTranslationConfigurationStore(directoryURL: dir)
        let configStore = RecordingTranslationConfigurationStore(backing: sharedConfigStore)
        let server = try CPAServer(baseURL: serverAddress)
        if seedPreexistingConfig {
            let stale = try TranslationSharedConfiguration(
                server: preexistingConfigServer ?? server,
                modelID: preexistingModelID
            )
            try sharedConfigStore.write(stale)
        }

        let persistence = ChatMemoryPersistence()
        try await persistence.saveSettings(settings)
        let secrets: any ChatSecretStore
        if let secretStore {
            secrets = secretStore
        } else {
            secrets = MemorySecretStore()
        }
        if seedClientKey {
            try await secrets.saveSecret(
                #"{"v":1,"key":"test-client-key-0001","manual":true}"#,
                account: ChatSecrets.clientAPIKeyAccount(for: server)
            )
        }

        let catalog: any ChatModelCatalog
        if let modelCatalogGate {
            catalog = GatedModelCatalog(gate: modelCatalogGate, availableModels: models, completion: modelCatalogCompletion)
        } else if let modelCatalogError {
            catalog = FakeModelCatalog(result: .failure(modelCatalogError))
        } else {
            catalog = FakeModelCatalog(result: .success(models))
        }
        let chat = ChatWorkspaceModel(
            persistence: persistence,
            secrets: secrets,
            modelCatalog: { _, _ in catalog }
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
            configStore: configStore,
            secrets: secrets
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
        #expect(written.availableModels == [CPAModel(id: "custom-model", ownedBy: "custom-owner")])
        #expect(written.defaultInstruction == "译为日文")
        #expect(!fixture.configStore.writes.isEmpty)
        #expect(fixture.configStore.writes.allSatisfy {
            $0.server == fixture.server
                && $0.modelID == "custom-model"
                && $0.modelOwnedBy == "custom-owner"
                && $0.defaultInstruction == "译为日文"
        })
    }

    @Test func oversizedSharedConfigFallsBackToActiveModelOnlyWrite() async throws {
        let activeModel = CPAModel(id: "test-model", ownedBy: "active-owner")
        let fillerModels = (0..<199).map { index in
            CPAModel(
                id: String(repeating: "m", count: 240) + "-\(index)",
                ownedBy: String(repeating: "o", count: 180) + "-\(index)"
            )
        }
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(
                translationEnabled: true,
                translationModelID: activeModel.id
            ),
            rememberInKeychain: true,
            models: [activeModel] + fillerModels
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let synced = await waitUntil {
            fixture.configStore.read()?.modelID == activeModel.id
                && fixture.configStore.read()?.availableModels.isEmpty == true
        }

        #expect(synced)
        let written = try #require(fixture.configStore.read())
        #expect(written.availableModels.isEmpty)
        #expect(written.selectableModels == [activeModel])
        #expect(written.modelID == activeModel.id)
        #expect(written.modelOwnedBy == activeModel.ownedBy)
        #expect(!fixture.configStore.writes.isEmpty)
        #expect(fixture.configStore.writes.allSatisfy { $0.availableModels.isEmpty })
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

    @Test func missingClientKeyClearsSharedConfigAndReportsBlockingReason() async throws {
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: true,
            seedPreexistingConfig: true,
            seedClientKey: false
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let missing = await waitUntil {
            fixture.chat.isLoaded
                && fixture.chat.credentialState == .missingKey
                && fixture.configStore.read() == nil
        }
        #expect(missing)
        #expect(fixture.configStore.writes.isEmpty)

        let readiness = fixture.session.systemTranslationReadiness
        #expect(!readiness.isReady)
        #expect(!readiness.isAPIKeyReady)
        #expect(readiness.blockingReason == "尚未选择客户端 API Key。")
    }

    @Test func forgetCurrentConnectionClearsSharedConfig() async throws {
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let synced = await waitUntil {
            fixture.configStore.read()?.server == fixture.server
        }
        #expect(synced)

        await fixture.session.forgetCurrentConnection()
        let cleared = await waitUntil {
            fixture.configStore.read() == nil
        }
        #expect(cleared)
        #expect(fixture.session.currentServer == nil)
        #expect(fixture.session.authState == .unconfigured)
    }

    @Test func coldStartModelLoadingPreservesValidSameServerSharedConfig() async throws {
        let gate = TestGate()
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: true,
            seedPreexistingConfig: true,
            modelCatalogGate: gate
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let loading = await waitUntil {
            fixture.chat.modelListState == .loading
        }
        #expect(loading)
        #expect(fixture.configStore.read()?.server == fixture.server)
        #expect(fixture.configStore.read()?.modelID == "stale-model")

        await gate.open()
        let synced = await waitUntil {
            fixture.configStore.read()?.modelID == "test-model"
        }
        #expect(synced)
    }

    @Test func coldStartUnbindPreservesValidSameServerSharedConfig() async throws {
        let gate = TestGate()
        let completion = CompletionProbe()
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: true,
            seedPreexistingConfig: true,
            modelCatalogGate: gate,
            modelCatalogCompletion: completion
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let loading = await waitUntil {
            fixture.chat.modelListState == .loading
        }
        #expect(loading)
        #expect(fixture.configStore.read()?.server == fixture.server)
        #expect(fixture.configStore.read()?.modelID == "stale-model")

        fixture.chat.unbind()
        #expect(fixture.configStore.read()?.server == fixture.server)
        #expect(fixture.configStore.read()?.modelID == "stale-model")

        await gate.open()
        #expect(await completion.wait())
        await Task.yield()
        #expect(fixture.chat.modelListState == .idle)
        #expect(fixture.configStore.read()?.server == fixture.server)
        #expect(fixture.configStore.read()?.modelID == "stale-model")
    }

    @Test func transientModelCatalogFailurePreservesValidSameServerSharedConfig() async throws {
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: true,
            seedPreexistingConfig: true,
            preexistingModelID: "test-model",
            modelCatalogError: CPAError(.network)
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let failed = await waitUntil {
            if case .failed = fixture.chat.modelListState {
                return fixture.configStore.read()?.modelID == "test-model"
            }
            return false
        }
        #expect(failed)
        #expect(fixture.configStore.read()?.server == fixture.server)

        let readiness = fixture.session.systemTranslationReadiness
        #expect(readiness.isReady)
        #expect(readiness.blockingReason == nil)
        #expect(readiness.effectiveModelID == "test-model")
    }

    @Test func differentServerWithUnloadedModelsClearsStaleSharedConfig() async throws {
        let oldServer = try CPAServer(baseURL: "https://old-translation-sync.example")
        let gate = TestGate()
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: true,
            seedPreexistingConfig: true,
            preexistingConfigServer: oldServer,
            modelCatalogGate: gate,
            serverAddress: "https://new-translation-sync.example"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let loading = await waitUntil {
            fixture.chat.modelListState == .loading
        }
        #expect(loading)
        #expect(fixture.configStore.read() == nil)

        await gate.open()
        let synced = await waitUntil {
            fixture.configStore.read()?.server == fixture.server
                && fixture.configStore.read()?.modelID == "test-model"
        }
        #expect(synced)
    }

    @Test func loadedEmptyModelCatalogClearsSameServerSnapshotAndReportsNoUsableModel() async throws {
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let synced = await waitUntil {
            fixture.chat.modelListState == .loaded
                && fixture.configStore.read()?.server == fixture.server
        }
        #expect(synced)

        fixture.chat.models = []
        fixture.chat.modelListState = .loaded
        fixture.session.synchronizeTranslationConfiguration()

        #expect(fixture.configStore.read() == nil)
        let readiness = fixture.session.systemTranslationReadiness
        #expect(!readiness.isModelReady)
        #expect(!readiness.isReady)
        #expect(!readiness.isSyncFailed)
        #expect(!readiness.isSyncedForCurrentServer)
        #expect(readiness.blockingReason == "当前服务器没有可用于系统翻译的模型。")
    }

    @Test func serverSwitchClearsPreviousSharedConfigBeforeNewCredentialReadCompletes() async throws {
        let gatedSecrets = GatedChatSecretStore()
        let fixture = try await makeConnectedFixture(
            settings: ChatSettings(translationEnabled: true),
            rememberInKeychain: true,
            secretStore: gatedSecrets,
            serverAddress: "https://translation-switch-a.example"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let synced = await waitUntil {
            fixture.configStore.read()?.server == fixture.server
        }
        #expect(synced)

        let serverB = try CPAServer(baseURL: "https://translation-switch-b.example")
        let serverBAccount = ChatSecrets.clientAPIKeyAccount(for: serverB)
        try await gatedSecrets.saveSecret(
            #"{"v":1,"key":"sk-server-b-0002","manual":true}"#,
            account: serverBAccount
        )
        let serverBKeyGate = TestGate()
        await gatedSecrets.setLoadGate(serverBKeyGate, for: serverBAccount)

        await fixture.session.connect(
            serverAddress: serverB.identifier,
            managementKeyInput: "fixture-key",
            rememberInKeychain: true
        )
        let loadingServerBCredentials = await waitUntil {
            fixture.chat.server == serverB && fixture.chat.credentialState == .loading
        }

        #expect(loadingServerBCredentials)
        #expect(fixture.session.currentServer == serverB)
        #expect(fixture.chat.credentialState == .loading)
        #expect(fixture.configStore.read() == nil)

        await serverBKeyGate.open()
        let credentialReady = await waitUntil {
            if case .ready = fixture.chat.credentialState { return true }
            return false
        }
        #expect(credentialReady)
    }
}

private struct TranslationReadinessHarness {
    let directory: URL
    let server: CPAServer
    let chat: ChatWorkspaceModel
    let session: CPAQuotaSession
    let configStore: any TranslationSharedConfigurationStore

    @MainActor
    func markReady(modelID: String = "test-model") throws {
        chat.isLoaded = true
        chat.settingsLoadFailed = false
        chat.server = server
        chat.persistsKey = true
        chat.credentialState = .ready(hint: "••••0001", isManual: true)
        chat.models = [CPAModel(id: modelID, ownedBy: "fixture-owner")]
        chat.modelListState = .loaded
        chat.settings = ChatSettings(translationEnabled: true)
        let config = try TranslationSharedConfiguration(
            server: server,
            modelID: modelID,
            modelOwnedBy: "fixture-owner"
        )
        try configStore.write(config)
    }

    @MainActor
    func setSystemTranslationEnabled(_ enabled: Bool) {
        var settings = chat.settings
        settings.isSystemTranslationEnabled = enabled
        chat.settings = settings
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private func makeTranslationReadinessHarness(
    savedServerIdentifier: String? = nil,
    configStore: (any TranslationSharedConfigurationStore)? = nil
) throws -> TranslationReadinessHarness {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("TranslationReadinessTest-\(UUID().uuidString)", isDirectory: true)
    let store: any TranslationSharedConfigurationStore
    if let configStore {
        store = configStore
    } else {
        store = SharedTranslationConfigurationStore(directoryURL: dir)
    }
    let server = try CPAServer(baseURL: "https://translation-readiness.example")
    let chat = ChatWorkspaceModel(
        persistence: ChatMemoryPersistence(),
        secrets: MemorySecretStore()
    )
    let preferences = MemoryPreferencesStore(serverIdentifier: savedServerIdentifier)
    let session = CPAQuotaSession(
        credentialStore: MemoryCredentialStore(),
        preferences: preferences,
        chatWorkspace: chat,
        translationConfigStore: store
    )
    return TranslationReadinessHarness(
        directory: dir,
        server: server,
        chat: chat,
        session: session,
        configStore: store
    )
}

@Suite("System translation readiness")
@MainActor
struct SystemTranslationReadinessTests {
    @Test func readinessReportsReadyWhenConfigurationIsSyncedForCurrentServer() throws {
        let harness = try makeTranslationReadinessHarness()
        defer { harness.cleanup() }
        try harness.markReady()

        let readiness = harness.session.systemTranslationReadiness
        #expect(readiness.isEnabled)
        #expect(readiness.isConnectionRemembered)
        #expect(readiness.isAPIKeyReady)
        #expect(readiness.isModelReady)
        #expect(readiness.effectiveModelID == "test-model")
        #expect(!readiness.isCustomModelFallbackActive)
        #expect(readiness.syncedAt != nil)
        #expect(readiness.isSyncedForCurrentServer)
        #expect(readiness.isReady)
        #expect(readiness.blockingReason == nil)
    }

    @Test func readinessReportsEachBlockingStateInPriorityOrder() throws {
        let harness = try makeTranslationReadinessHarness()
        defer { harness.cleanup() }
        try harness.markReady()

        harness.chat.isLoaded = false
        #expect(harness.session.systemTranslationReadiness.blockingReason == "正在读取对话设置。")
        harness.chat.isLoaded = true

        harness.chat.settingsLoadFailed = true
        #expect(harness.session.systemTranslationReadiness.blockingReason == "对话设置读取失败，无法确认翻译偏好。")
        harness.chat.settingsLoadFailed = false

        harness.setSystemTranslationEnabled(false)
        #expect(harness.session.systemTranslationReadiness.blockingReason == "系统翻译共享已关闭。")
        harness.setSystemTranslationEnabled(true)

        harness.chat.server = nil
        harness.chat.credentialState = .unbound
        harness.chat.modelListState = .idle
        harness.chat.models = []
        try harness.configStore.clear()
        #expect(harness.session.systemTranslationReadiness.blockingReason == "尚未连接并记住 CPA 服务。")

        harness.chat.server = harness.server
        harness.chat.persistsKey = false
        #expect(harness.session.systemTranslationReadiness.blockingReason == "当前连接未记住，无法共享客户端 API Key。")
        harness.chat.persistsKey = true

        harness.chat.credentialState = .missingKey
        #expect(harness.session.systemTranslationReadiness.blockingReason == "尚未选择客户端 API Key。")
        harness.chat.credentialState = .loading
        #expect(harness.session.systemTranslationReadiness.blockingReason == "正在检查客户端 API Key。")
        harness.chat.credentialState = .failed(CPAError(.secureStorageFailure))
        #expect(harness.session.systemTranslationReadiness.blockingReason == "客户端 API Key 读取失败。")

        harness.chat.credentialState = .ready(hint: "••••0001", isManual: true)
        try harness.configStore.clear()
        harness.chat.models = []
        harness.chat.modelListState = .loading
        #expect(harness.session.systemTranslationReadiness.blockingReason == "正在读取可用模型。")
        harness.chat.modelListState = .failed(.network)
        #expect(harness.session.systemTranslationReadiness.blockingReason == "模型列表读取失败，且没有当前服务器的已同步配置。")
        harness.chat.modelListState = .idle
        #expect(harness.session.systemTranslationReadiness.blockingReason == "可用翻译模型尚未就绪。")

        harness.chat.models = [CPAModel(id: "test-model")]
        harness.chat.modelListState = .loaded
        #expect(harness.session.systemTranslationReadiness.blockingReason == "翻译配置尚未同步到系统扩展。")

        try harness.markReady()
        #expect(harness.session.systemTranslationReadiness.isReady)
        #expect(harness.session.systemTranslationReadiness.blockingReason == nil)
    }

    @Test func readinessReportsRestoringSavedConnection() throws {
        let server = try CPAServer(baseURL: "https://translation-readiness.example")
        let harness = try makeTranslationReadinessHarness(savedServerIdentifier: server.identifier)
        defer { harness.cleanup() }

        harness.chat.isLoaded = true
        harness.chat.settingsLoadFailed = false
        let readiness = harness.session.systemTranslationReadiness
        #expect(!readiness.isReady)
        #expect(readiness.blockingReason == "正在恢复已保存的连接。")
    }

    @Test func failedTranslationConfigWriteRetainsDiskSnapshotAndReportsSyncFailure() async throws {
        let server = try CPAServer(baseURL: "https://translation-readiness.example")
        let store = FailingTranslationConfigStore()
        let harness = try makeTranslationReadinessHarness(
            savedServerIdentifier: server.identifier,
            configStore: store
        )
        defer { harness.cleanup() }
        try harness.markReady(modelID: "M1")
        #expect(store.read()?.modelID == "M1")

        harness.chat.models = [CPAModel(id: "M2", ownedBy: "m2-owner")]
        harness.chat.modelListState = .loaded
        store.failWrites()
        harness.session.synchronizeTranslationConfiguration()

        #expect(harness.session.lastTranslationSyncError == .writeFailed)
        #expect(store.read()?.modelID == "M1")
        let readiness = harness.session.systemTranslationReadiness
        #expect(readiness.isSyncFailed)
        #expect(!readiness.isSyncedForCurrentServer)
        #expect(!readiness.isReady)
        #expect(readiness.syncedModelID == "M1")
        #expect(readiness.effectiveModelID == "M1")
        #expect(readiness.blockingReason == "翻译配置写入失败，扩展可能仍在使用旧配置。")
    }

    @Test func failedTranslationConfigClearRetainsSnapshotAndReportsSyncFailure() async throws {
        let server = try CPAServer(baseURL: "https://translation-readiness.example")
        let store = FailingTranslationConfigStore()
        let harness = try makeTranslationReadinessHarness(
            savedServerIdentifier: server.identifier,
            configStore: store
        )
        defer { harness.cleanup() }
        try harness.markReady(modelID: "M1")

        store.failClears()
        harness.setSystemTranslationEnabled(false)

        #expect(harness.session.lastTranslationSyncError == .clearFailed)
        #expect(store.read()?.modelID == "M1")
        let readiness = harness.session.systemTranslationReadiness
        #expect(!readiness.isEnabled)
        #expect(readiness.isSyncFailed)
        #expect(!readiness.isReady)
        #expect(readiness.blockingReason == "系统翻译共享已关闭，但旧翻译配置清除失败，扩展可能仍在使用旧配置。")
    }

    @Test func reenablingSharingAfterFailedClearWithFailedModelCatalogClearsStaleSyncError() async throws {
        let server = try CPAServer(baseURL: "https://translation-readiness.example")
        let store = FailingTranslationConfigStore()
        let harness = try makeTranslationReadinessHarness(
            savedServerIdentifier: server.identifier,
            configStore: store
        )
        defer { harness.cleanup() }
        try harness.markReady(modelID: "M1")

        harness.chat.models = []
        harness.chat.modelListState = .failed(.network)
        store.failClears()
        harness.setSystemTranslationEnabled(false)
        #expect(harness.session.lastTranslationSyncError == .clearFailed)
        #expect(harness.session.systemTranslationReadiness.isSyncFailed)

        harness.setSystemTranslationEnabled(true)
        #expect(harness.session.lastTranslationSyncError == nil)
        let readiness = harness.session.systemTranslationReadiness
        #expect(readiness.isEnabled)
        #expect(!readiness.isSyncFailed)
        #expect(readiness.isSyncedForCurrentServer)
        #expect(readiness.isReady)
        #expect(readiness.blockingReason == nil)
    }

    @Test func failedModelCatalogDefaultInstructionRewriteKeepsExistingSyncedModel() async throws {
        let server = try CPAServer(baseURL: "https://translation-readiness.example")
        let harness = try makeTranslationReadinessHarness(savedServerIdentifier: server.identifier)
        defer { harness.cleanup() }
        try harness.markReady(modelID: "M1")

        harness.chat.modelListState = .failed(.network)
        var updatedSettings = harness.chat.settings
        updatedSettings.translationDefaultInstruction = "保留产品名为原文"
        harness.chat.settings = updatedSettings

        let snapshot = try #require(harness.configStore.read())
        #expect(snapshot.server == harness.server)
        #expect(snapshot.modelID == "M1")
        #expect(snapshot.defaultInstruction == "保留产品名为原文")
        #expect(harness.session.lastTranslationSyncError == nil)
    }
}

@Suite("Per-server translation model selection")
@MainActor
struct TranslationModelSelectionTests {
    @Test func settingsIsolateTranslationModelsPerServerAndDecodeLegacyFallback() throws {
        var settings = ChatSettings()
        settings.setTranslationModelID("legacy-model", for: nil)
        settings.setTranslationModelID("model-a", for: "server-a")
        settings.setTranslationModelID("model-b", for: "server-b")

        #expect(settings.configuredTranslationModelID(for: "server-a") == "model-a")
        #expect(settings.configuredTranslationModelID(for: "server-b") == "model-b")
        #expect(settings.configuredTranslationModelID(for: "server-c") == "legacy-model")
        #expect(settings.translationModelIDsByServer == ["server-a": "model-a", "server-b": "model-b"])

        let legacyJSON = #"{"globalInstructions":"","isMemoryEnabled":true,"notifiesOnBackgroundCompletion":true,"generatesTitles":true,"translationEnabled":true,"translationModelID":"legacy-model"}"#
        let decoded = try JSONDecoder().decode(ChatSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.translationModelID == "legacy-model")
        #expect(decoded.translationModelIDsByServer == nil)
        #expect(decoded.configuredTranslationModelID(for: "server-a") == "legacy-model")
    }

    @Test func unavailableCustomTranslationModelIsFlaggedAndFallsBackToDefaultModel() throws {
        let server = try CPAServer(baseURL: "https://translation-model.example")
        let chat = ChatWorkspaceModel(
            persistence: ChatMemoryPersistence(),
            secrets: MemorySecretStore()
        )
        chat.server = server
        chat.models = [
            CPAModel(id: "fallback-model", ownedBy: "fallback-owner"),
            CPAModel(id: "other-model", ownedBy: "other-owner")
        ]
        chat.modelListState = .loaded
        chat.settings = ChatSettings(
            translationEnabled: true,
            translationModelIDsByServer: [server.identifier: "missing-model"]
        )

        #expect(chat.configuredTranslationModelID == "missing-model")
        #expect(chat.isCustomTranslationModelUnavailable)
        #expect(chat.resolvedTranslationModel?.id == "fallback-model")

        var updatedSettings = chat.settings
        updatedSettings.setTranslationModelID("other-model", for: server.identifier)
        chat.settings = updatedSettings
        #expect(chat.configuredTranslationModelID == "other-model")
        #expect(!chat.isCustomTranslationModelUnavailable)
        #expect(chat.resolvedTranslationModel?.id == "other-model")
    }

    @Test func clearingServerSpecificTranslationModelKeepsLegacyGlobalFallbackAfterCodableRoundTrip() throws {
        var settings = ChatSettings(translationModelID: "legacy-model")
        settings.setTranslationModelID(nil, for: "server-a")

        #expect(settings.configuredTranslationModelID(for: "server-a") == nil)
        #expect(settings.configuredTranslationModelID(for: "server-b") == "legacy-model")
        #expect(settings.translationFollowsDefaultServers == ["server-a"])

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(ChatSettings.self, from: encoded)
        #expect(decoded.configuredTranslationModelID(for: "server-a") == nil)
        #expect(decoded.configuredTranslationModelID(for: "server-b") == "legacy-model")
        #expect(decoded.translationModelID == "legacy-model")
        #expect(decoded.translationFollowsDefaultServers == ["server-a"])
    }
}
