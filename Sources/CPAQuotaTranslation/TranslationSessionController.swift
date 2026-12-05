import Foundation
import Observation
import CPAQuotaKit

@MainActor
@Observable
public final class TranslationSessionController {
    public enum UnconfiguredReason: Equatable, Sendable {
        case missingConfiguration
        case missingAPIKey
        case storageFailure
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case unconfigured(UnconfiguredReason)
        case streaming(partialText: String)
        case stopped(partialText: String)
        case completed(finalText: String)
        case failed(failure: TranslationFailure, partialText: String)
    }

    public var sourceText: String = ""
    public var customInstruction: String = ""
    public var sourceLanguage: TranslationSourceSelection = .auto
    public var targetLanguage: TranslationTargetSelection = .smartZhEn
    public var styleMode: TranslationStyleMode = .standard
    public private(set) var phase: Phase = .idle
    public private(set) var configuration: TranslationSharedConfiguration?
    public private(set) var selectedModelID: String? = nil
    public private(set) var isThinkingOnly: Bool = false
    public private(set) var isEditingInput: Bool = false
    public private(set) var usesManualDirectiveParsing: Bool = false

    /// Legacy alias for the source text retained so the first translation
    /// sheet still compiles. Parsing of inline `//` directives is enabled only
    /// for explicit manual input flows; system-selected text remains verbatim.
    public var draftInput: String {
        get { sourceText }
        set { sourceText = newValue }
    }

    /// Effective input used for translation. In manual input mode this is the
    /// parsed source and directive; otherwise it is the verbatim source text.
    public var parsedInput: ParsedTranslationInput {
        effectiveParsedInput
    }

    /// Raw parse of the editable draft, exposed so manual input UI can preview
    /// or validate an inline `//` directive before submitting it.
    public var parsedEditedDraft: ParsedTranslationInput {
        TranslationInputParser.parse(sourceText)
    }

    public var activeDirective: String? {
        effectiveParsedInput.customDirective
    }

    public var hasSendableSource: Bool {
        if usesManualDirectiveParsing {
            return effectiveParsedInput.hasSendableSource
        }
        return !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Sendability for a manually edited draft. Unlike system-selected text,
    /// a draft containing only `// directive` has no source text to translate.
    public var hasSendableEditedDraft: Bool {
        parsedEditedDraft.hasSendableSource
    }

    public var isStreaming: Bool {
        if case .streaming = phase { return true }
        return false
    }

    public var currentResultText: String {
        switch phase {
        case .streaming(let text), .stopped(let text), .completed(let text), .failed(_, let text):
            return text
        case .idle, .unconfigured:
            return ""
        }
    }

    public var canCopy: Bool {
        !currentResultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var canReplace: Bool {
        guard case .completed(let text) = phase else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var canCopyOrReplace: Bool { canReplace }

    public var speechLocaleIdentifier: String {
        TranslationLanguage.speechLocaleIdentifier(for: targetLanguage, renderedText: currentResultText)
    }

    public var activeQuickPresetID: String? {
        TranslationQuickPreset.builtInPresets.first {
            $0.matches(source: sourceLanguage, target: targetLanguage, style: styleMode)
        }?.id
    }

    public var availableModels: [CPAModel] {
        configuration?.selectableModels ?? []
    }

    public var activeModel: CPAModel? {
        guard let configuration else { return nil }
        if let selectedModelID {
            return availableModels.first(where: { $0.id == selectedModelID })
                ?? CPAModel(id: configuration.modelID, ownedBy: configuration.modelOwnedBy)
        }
        return availableModels.first(where: { $0.id == configuration.modelID })
            ?? CPAModel(id: configuration.modelID, ownedBy: configuration.modelOwnedBy)
    }

    public var activeModelID: String? {
        activeModel?.id
    }

    private var effectiveParsedInput: ParsedTranslationInput {
        Self.input(sourceText, customInstruction, usesManualDirectiveParsing)
    }

    private static func input(_ sourceText: String, _ instruction: String, _ manual: Bool) -> ParsedTranslationInput {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitDirective = trimmed.isEmpty ? nil : trimmed
        if manual {
            let parsed = TranslationInputParser.parse(sourceText)
            return ParsedTranslationInput(
                sourceText: parsed.sourceText,
                customDirective: explicitDirective ?? parsed.customDirective
            )
        }
        return ParsedTranslationInput(sourceText: sourceText, customDirective: explicitDirective)
    }

    private let configStore: any TranslationSharedConfigurationStore
    private let preferencesStore: any TranslationPreferencesStore
    private let credentials: TranslationCredentialReader
    private let engine: any TranslationEngine
    @ObservationIgnored private var activeAPIKey: CPAClientAPIKey?
    @ObservationIgnored private var needsStartup = false
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var frameTask: Task<Void, Never>?
    @ObservationIgnored private var activeBuffer: TranslationStreamBuffer?
    @ObservationIgnored private var lastFrame = ContinuousClock().now
    @ObservationIgnored private var requestGeneration: UInt64 = 0
    @ObservationIgnored private var editSnapshot: (
        sourceText: String,
        customInstruction: String,
        usesManualDirectiveParsing: Bool
    )?

    public init(
        configStore: any TranslationSharedConfigurationStore = SharedTranslationConfigurationStore(),
        preferencesStore: any TranslationPreferencesStore = SharedTranslationPreferencesStore(),
        secrets: (any ChatSecretStore)? = nil,
        engine: any TranslationEngine = URLSessionTranslationEngine(),
        initialText: String? = nil,
        allowsInlineDirectives: Bool = false
    ) {
        self.configStore = configStore
        self.preferencesStore = preferencesStore
        self.credentials = TranslationCredentialReader(secrets: secrets)
        self.engine = engine
        if let initialText {
            hydrate(initialText: initialText, allowsInlineDirectives: allowsInlineDirectives)
        }
    }

    deinit {
        startupTask?.cancel()
        streamTask?.cancel()
        frameTask?.cancel()
    }

    /// Explicit reload (e.g. another system selection, or the app's manual sandbox).
    public func loadAndStart(initialText: String, allowsInlineDirectives: Bool = false) async {
        hydrate(initialText: initialText, allowsInlineDirectives: allowsInlineDirectives)
        await startHydratedTranslation()
    }

    private func hydrate(initialText: String, allowsInlineDirectives: Bool) {
        cancelActiveStream(markStopped: false)
        activeAPIKey = nil
        selectedModelID = nil
        let preferences = preferencesStore.read()
        sourceLanguage = preferences?.source ?? .auto
        targetLanguage = preferences?.target ?? .smartZhEn
        styleMode = preferences?.style ?? .standard
        sourceText = initialText
        customInstruction = ""
        usesManualDirectiveParsing = allowsInlineDirectives
        editSnapshot = nil
        isEditingInput = false
        isThinkingOnly = false

        guard let config = configStore.read() else {
            configuration = nil
            phase = .unconfigured(.missingConfiguration)
            return
        }
        configuration = config
        if let persistedModelID = preferences?.selectedModelID,
           preferences?.selectedModelServerID == config.server.identifier,
           preferences?.baseConfigModelID == config.modelID,
           config.selectableModels.contains(where: { $0.id == persistedModelID }),
           persistedModelID != config.modelID {
            selectedModelID = persistedModelID
        }

        needsStartup = true
        phase = hasSendableSource ? .streaming(partialText: "") : .idle
    }

    /// Starts the already-hydrated input once, without reading either shared file again.
    /// Returns after credential lookup and stream launch, not after the network response.
    public func startHydratedTranslation() async {
        guard needsStartup, let configuration, !Task.isCancelled else { return }
        let task = loadCredentialsAndSubmit(configuration)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func loadCredentialsAndSubmit(_ config: TranslationSharedConfiguration) -> Task<Void, Never> {
        if let startupTask { return startupTask }
        needsStartup = false
        let generation = requestGeneration
        let reader = credentials
        let task = Task { @MainActor [weak self] in
            let result: Result<CPAClientAPIKey?, any Error>
            do { result = .success(try await reader.read(account: config.apiKeyAccount)) }
            catch { result = .failure(error) }
            guard let self, generation == self.requestGeneration else { return }
            startupTask = nil
            guard !Task.isCancelled else {
                cancelActiveStream(markStopped: true)
                return
            }
            switch result {
            case .success(let key?):
                activeAPIKey = key
                // Opening the editor during credential lookup must not submit an unaccepted draft.
                let input = editSnapshot.map {
                    Self.input($0.sourceText, $0.customInstruction, $0.usesManualDirectiveParsing)
                } ?? effectiveParsedInput
                startStream(config, key: key, input: input, keepEditing: isEditingInput)
            case .success(nil): phase = .unconfigured(.missingAPIKey)
            case .failure: phase = .unconfigured(.storageFailure)
            }
        }
        startupTask = task
        return task
    }

    /// Opens edit mode and snapshots the values that Cancel must restore. An
    /// in-flight translation is intentionally allowed to continue.
    public func beginEditing() {
        if editSnapshot == nil {
            editSnapshot = (
                sourceText: sourceText,
                customInstruction: customInstruction,
                usesManualDirectiveParsing: usesManualDirectiveParsing
            )
        }
        isEditingInput = true
    }

    public func cancelEditing() {
        if let snapshot = editSnapshot {
            sourceText = snapshot.sourceText
            customInstruction = snapshot.customInstruction
            usesManualDirectiveParsing = snapshot.usesManualDirectiveParsing
        }
        editSnapshot = nil
        isEditingInput = false
    }

    /// Applies an explicit edit-session submission. Inline `//` parsing turns
    /// on only when the user actually changed the source or instruction, while
    /// re-applying an untouched system selection preserves verbatim mode.
    public func applyEditsAndTranslate() {
        let didEditInput: Bool
        if let snapshot = editSnapshot {
            didEditInput = sourceText != snapshot.sourceText
                || customInstruction != snapshot.customInstruction
        } else {
            didEditInput = true
        }
        usesManualDirectiveParsing = usesManualDirectiveParsing || didEditInput
        editSnapshot = nil
        isEditingInput = false
        submitCurrentTranslation()
    }

    /// Submits a manually composed draft, such as the in-app translation
    /// sandbox. Manual drafts always use inline `//` directive parsing.
    public func submitManualDraft() {
        usesManualDirectiveParsing = true
        editSnapshot = nil
        isEditingInput = false
        submitCurrentTranslation()
    }

    /// Clears the active custom requirement. In manual mode this also removes
    /// a trailing inline `//` directive from the draft before retranslating.
    public func clearActiveDirectiveAndRetranslate() {
        customInstruction = ""
        if usesManualDirectiveParsing {
            sourceText = TranslationInputParser.parse(sourceText).sourceText
        }
        if hasSendableSource {
            submitCurrentTranslation()
        }
    }

    /// Legacy focus-driven editing hook: closes edit mode while keeping edits.
    public func endEditing() {
        editSnapshot = nil
        isEditingInput = false
    }

    public func selectSourceLanguage(_ selection: TranslationSourceSelection) {
        sourceLanguage = selection
        persistPreferencesAndRetranslateIfNeeded()
    }

    public func selectTargetLanguage(_ selection: TranslationTargetSelection) {
        targetLanguage = selection
        persistPreferencesAndRetranslateIfNeeded()
    }

    public func swapLanguages() {
        let swapped = TranslationLanguageSwap.swapped(source: sourceLanguage, target: targetLanguage)
        sourceLanguage = swapped.source
        targetLanguage = swapped.target
        persistPreferencesAndRetranslateIfNeeded()
    }

    public func selectStyleMode(_ mode: TranslationStyleMode) {
        styleMode = mode
        persistPreferencesAndRetranslateIfNeeded()
    }

    public func applyPreset(_ preset: TranslationQuickPreset) {
        sourceLanguage = preset.source
        targetLanguage = preset.target
        styleMode = preset.style
        persistPreferencesAndRetranslateIfNeeded()
    }

    public func selectModel(_ model: CPAModel) {
        guard let configuration else { return }
        guard availableModels.contains(where: { $0.id == model.id }) else { return }
        let nextSelectedID: String? = model.id == configuration.modelID ? nil : model.id
        guard nextSelectedID != selectedModelID else { return }
        selectedModelID = nextSelectedID
        persistPreferencesAndRetranslateIfNeeded()
    }

    public func resetPreferencesToDefault() {
        try? preferencesStore.clear()
        sourceLanguage = .auto
        targetLanguage = .smartZhEn
        styleMode = .standard
        selectedModelID = nil
    }

    /// Cancels the in-flight stream cleanly without clearing partial output.
    public func stopStreaming() {
        cancelActiveStream(markStopped: true)
    }

    /// Cancels any previous request and starts streaming a fresh translation
    /// for the effective source text, language selection, style, and optional
    /// custom instruction. Only explicit manual input flows parse inline `//`.
    public func submitCurrentTranslation() {
        guard let configuration else {
            cancelActiveStream(markStopped: false)
            phase = .unconfigured(.missingConfiguration)
            return
        }
        guard let apiKey = activeAPIKey else {
            phase = hasSendableSource ? .streaming(partialText: "") : .idle
            _ = loadCredentialsAndSubmit(configuration)
            return
        }
        startStream(configuration, key: apiKey, input: effectiveParsedInput, keepEditing: false)
    }

    private func startStream(_ configuration: TranslationSharedConfiguration, key: CPAClientAPIKey,
                             input: ParsedTranslationInput, keepEditing: Bool) {
        guard let request = TranslationPromptBuilder.buildRequest(
            sourceText: input.sourceText,
            source: sourceLanguage,
            target: targetLanguage,
            style: styleMode,
            customInstruction: input.customDirective,
            configuration: configuration,
            apiKey: key,
            selectedModel: activeModel
        ) else {
            cancelActiveStream(markStopped: false)
            isThinkingOnly = false
            phase = .idle
            return
        }

        cancelActiveStream(markStopped: false)
        if !keepEditing {
            editSnapshot = nil
            isEditingInput = false
        }
        isThinkingOnly = false
        if phase != .streaming(partialText: "") { phase = .streaming(partialText: "") }

        let engine = self.engine
        let buffer = TranslationStreamBuffer()
        activeBuffer = buffer
        lastFrame = ContinuousClock().now
        streamTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try Task.checkCancellation()
                for try await event in engine.stream(request) {
                    try Task.checkCancellation()
                    if let delivery = buffer.append(event) {
                        await self?.scheduleFrame(delivery, from: buffer)
                    }
                }
                try Task.checkCancellation()
                await self?.finishStream(buffer, failure: nil)
            } catch {
                await self?.finishStream(buffer, failure: TranslationFailure.mapped(error))
            }
        }
    }

    private func scheduleFrame(_ delivery: TranslationStreamBuffer.Delivery, from buffer: TranslationStreamBuffer) {
        guard buffer === activeBuffer else { return }
        let deadline = lastFrame.advanced(by: .milliseconds(33))
        if delivery == .immediate || ContinuousClock().now >= deadline {
            frameTask?.cancel()
            publishFrame(buffer)
        } else if frameTask == nil {
            frameTask = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                self?.publishFrame(buffer)
            }
        }
    }

    private func publishFrame(_ buffer: TranslationStreamBuffer) {
        guard buffer === activeBuffer else { return }
        frameTask = nil
        lastFrame = ContinuousClock().now
        let snapshot = buffer.snapshot()
        if isThinkingOnly != snapshot.thinking { isThinkingOnly = snapshot.thinking }
        phase = .streaming(partialText: snapshot.text)
    }

    private func finishStream(_ buffer: TranslationStreamBuffer, failure: TranslationFailure?) {
        guard buffer === activeBuffer else { return }
        let text = buffer.snapshot().text
        frameTask?.cancel()
        frameTask = nil
        activeBuffer = nil
        streamTask = nil
        isThinkingOnly = false
        if failure == .cancelled {
            phase = .stopped(partialText: text)
        } else if failure == .invalidResponse, !text.contains(where: { !$0.isWhitespace }) {
            phase = .failed(failure: .invalidResponse, partialText: "")
        } else if let failure {
            phase = .failed(failure: failure, partialText: text)
        } else {
            let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
            phase = final.isEmpty ? .failed(failure: .invalidResponse, partialText: "") : .completed(finalText: final)
        }
    }

    /// Legacy alias retained for callers from the first translation sheet.
    public func submitCurrentDraft() {
        submitCurrentTranslation()
    }

    private func persistPreferencesAndRetranslateIfNeeded() {
        let preferences = TranslationUserPreferences(
            source: sourceLanguage,
            target: targetLanguage,
            style: styleMode,
            selectedModelID: selectedModelID,
            selectedModelServerID: selectedModelID != nil ? configuration?.server.identifier : nil,
            baseConfigModelID: selectedModelID != nil ? configuration?.modelID : nil,
            updatedAt: Date()
        )
        try? preferencesStore.write(preferences)
        guard configuration != nil,
              activeAPIKey != nil,
              hasSendableSource,
              !isEditingInput else {
            return
        }
        submitCurrentTranslation()
    }

    private func cancelActiveStream(markStopped: Bool) {
        requestGeneration &+= 1
        needsStartup = false
        startupTask?.cancel()
        startupTask = nil
        streamTask?.cancel()
        streamTask = nil
        frameTask?.cancel()
        frameTask = nil
        isThinkingOnly = false
        if markStopped, case .streaming(let partial) = phase {
            phase = .stopped(partialText: activeBuffer?.snapshot().text ?? partial)
        }
        activeBuffer = nil
    }
}

/// In particular, evaluating `sharedDefault` (not just loadSecret) must be off the main actor.
private actor TranslationCredentialReader {
    let secrets: (any ChatSecretStore)?

    init(secrets: (any ChatSecretStore)?) { self.secrets = secrets }

    func read(account: String) async throws -> CPAClientAPIKey? {
        try Task.checkCancellation()
        let store = secrets ?? KeychainSecretStore.sharedDefault
        let raw = try await store.loadSecret(account: account)
        return raw.flatMap(TranslationClientKeyDecoder.decode)
    }
}

/// The consumer appends off-main; Stop can synchronously snapshot even an unpublished frame.
/// All mutable fields are accessed under the same lock. Reasoning text is never retained.
private final class TranslationStreamBuffer: @unchecked Sendable {
    enum Delivery: Sendable { case immediate, nextFrame }
    private let lock = NSLock()
    private var text = ""
    private var visible = false
    private var thinking = false
    private var pending = false

    func append(_ event: TranslationStreamEvent) -> Delivery? {
        lock.withLock {
            switch event {
            case .reasoning(let delta):
                guard !visible, !thinking, delta.contains(where: { !$0.isWhitespace }) else { return nil }
                thinking = true
                pending = true
                return .immediate
            case .text(let delta):
                guard !delta.isEmpty else { return nil }
                text += delta
                if !visible, delta.contains(where: { !$0.isWhitespace }) {
                    visible = true
                    thinking = false
                    pending = true
                    return .immediate
                }
                guard !pending else { return nil }
                pending = true
                return .nextFrame
            }
        }
    }

    func snapshot() -> (text: String, thinking: Bool) {
        lock.withLock {
            pending = false
            return (text, thinking)
        }
    }
}
