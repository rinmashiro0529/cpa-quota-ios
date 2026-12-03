import Foundation
import Observation
import CPAQuotaKit
import CPAQuotaChat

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
        case failed(failure: ChatFailure, partialText: String)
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

    private var trimmedCustomInstruction: String? {
        let trimmed = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var effectiveParsedInput: ParsedTranslationInput {
        if usesManualDirectiveParsing {
            let parsed = TranslationInputParser.parse(sourceText)
            return ParsedTranslationInput(
                sourceText: parsed.sourceText,
                customDirective: trimmedCustomInstruction ?? parsed.customDirective
            )
        }
        return ParsedTranslationInput(
            sourceText: sourceText,
            customDirective: trimmedCustomInstruction
        )
    }

    private let configStore: any TranslationSharedConfigurationStore
    private let preferencesStore: any TranslationPreferencesStore
    private let secrets: any ChatSecretStore
    private let engine: any ChatEngine
    @ObservationIgnored private var activeAPIKey: CPAClientAPIKey?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var requestGeneration: UInt64 = 0
    @ObservationIgnored private var editSnapshot: (
        sourceText: String,
        customInstruction: String,
        usesManualDirectiveParsing: Bool
    )?

    public init(
        configStore: any TranslationSharedConfigurationStore = SharedTranslationConfigurationStore(),
        preferencesStore: any TranslationPreferencesStore = SharedTranslationPreferencesStore(),
        secrets: any ChatSecretStore = KeychainSecretStore.sharedDefault,
        engine: any ChatEngine = AnyLanguageModelChatEngine()
    ) {
        self.configStore = configStore
        self.preferencesStore = preferencesStore
        self.secrets = secrets
        self.engine = engine
    }

    /// Loads preferences, shared configuration, and the Keychain API key, then
    /// starts streaming the input when it is sendable. System-selected text uses
    /// the default verbatim mode; manual input surfaces can opt into inline
    /// `//` directive parsing with `allowsInlineDirectives`.
    public func loadAndStart(initialText: String, allowsInlineDirectives: Bool = false) async {
        cancelActiveStream(markStopped: false)
        selectedModelID = nil
        let preferences = preferencesStore.read()
        if let preferences {
            sourceLanguage = preferences.source
            targetLanguage = preferences.target
            styleMode = preferences.style
        }
        sourceText = initialText
        customInstruction = ""
        usesManualDirectiveParsing = allowsInlineDirectives
        editSnapshot = nil
        isEditingInput = false
        isThinkingOnly = false

        guard let config = configStore.read() else {
            configuration = nil
            activeAPIKey = nil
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

        do {
            let stored = try await secrets.loadSecret(account: config.apiKeyAccount)
            guard !Task.isCancelled else { return }
            guard let stored, let key = TranslationClientKeyDecoder.decode(stored) else {
                activeAPIKey = nil
                phase = .unconfigured(.missingAPIKey)
                return
            }
            activeAPIKey = key
        } catch {
            activeAPIKey = nil
            phase = .unconfigured(.storageFailure)
            return
        }

        if hasSendableSource {
            submitCurrentTranslation()
        } else {
            phase = .idle
        }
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
            cancelActiveStream(markStopped: false)
            phase = .unconfigured(.missingAPIKey)
            return
        }
        let effectiveInput = effectiveParsedInput
        guard let request = TranslationPromptBuilder.buildRequest(
            sourceText: effectiveInput.sourceText,
            source: sourceLanguage,
            target: targetLanguage,
            style: styleMode,
            customInstruction: activeDirective,
            configuration: configuration,
            apiKey: apiKey,
            selectedModel: activeModel
        ) else {
            cancelActiveStream(markStopped: false)
            isThinkingOnly = false
            phase = .idle
            return
        }

        cancelActiveStream(markStopped: false)
        editSnapshot = nil
        isEditingInput = false
        isThinkingOnly = false
        requestGeneration &+= 1
        let generation = requestGeneration
        phase = .streaming(partialText: "")

        let engine = self.engine
        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var latestText = ""
            var sawNonEmptyReasoning = false
            do {
                for try await event in engine.stream(request) {
                    try Task.checkCancellation()
                    guard self.requestGeneration == generation else { return }
                    if case .snapshot(let text, let reasoning) = event {
                        latestText = text
                        if let reasoning, !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sawNonEmptyReasoning = true
                        }
                        self.isThinkingOnly = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && sawNonEmptyReasoning
                        self.phase = .streaming(partialText: text)
                    }
                }
                try Task.checkCancellation()
                guard self.requestGeneration == generation else { return }
                let finalText = latestText.trimmingCharacters(in: .whitespacesAndNewlines)
                self.isThinkingOnly = false
                if finalText.isEmpty {
                    self.phase = .failed(failure: .invalidResponse, partialText: "")
                } else {
                    self.phase = .completed(finalText: finalText)
                }
                self.streamTask = nil
            } catch {
                guard self.requestGeneration == generation else { return }
                self.streamTask = nil
                self.isThinkingOnly = false
                if let failure = AnyLanguageModelChatEngine.failure(for: error) {
                    self.phase = .failed(failure: failure, partialText: latestText)
                } else {
                    self.phase = .stopped(partialText: latestText)
                }
            }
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
        streamTask?.cancel()
        streamTask = nil
        isThinkingOnly = false
        if markStopped, case .streaming(let partial) = phase {
            phase = .stopped(partialText: partial)
        }
    }
}
