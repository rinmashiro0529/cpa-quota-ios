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
    public private(set) var isThinkingOnly: Bool = false
    public private(set) var isEditingInput: Bool = false

    /// Legacy alias for the source text retained so the first translation
    /// sheet still compiles. It deliberately does not parse `//`; structured
    /// custom requirements belong in `customInstruction`.
    public var draftInput: String {
        get { sourceText }
        set { sourceText = newValue }
    }

    public var parsedInput: ParsedTranslationInput {
        ParsedTranslationInput(sourceText: sourceText, customDirective: activeDirective)
    }

    public var activeDirective: String? {
        let trimmed = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var hasSendableSource: Bool {
        !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    private let configStore: any TranslationSharedConfigurationStore
    private let preferencesStore: any TranslationPreferencesStore
    private let secrets: any ChatSecretStore
    private let engine: any ChatEngine
    @ObservationIgnored private var activeAPIKey: CPAClientAPIKey?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var requestGeneration: UInt64 = 0
    @ObservationIgnored private var editSnapshot: (sourceText: String, customInstruction: String)?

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
    /// starts streaming the unmodified system-selected text when it is sendable.
    public func loadAndStart(initialText: String) async {
        cancelActiveStream(markStopped: false)
        if let preferences = preferencesStore.read() {
            sourceLanguage = preferences.source
            targetLanguage = preferences.target
            styleMode = preferences.style
        }
        sourceText = initialText
        customInstruction = ""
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
            editSnapshot = (sourceText: sourceText, customInstruction: customInstruction)
        }
        isEditingInput = true
    }

    public func cancelEditing() {
        if let snapshot = editSnapshot {
            sourceText = snapshot.sourceText
            customInstruction = snapshot.customInstruction
        }
        editSnapshot = nil
        isEditingInput = false
    }

    public func applyEditsAndTranslate() {
        editSnapshot = nil
        isEditingInput = false
        submitCurrentTranslation()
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

    public func resetPreferencesToDefault() {
        try? preferencesStore.clear()
        sourceLanguage = .auto
        targetLanguage = .smartZhEn
        styleMode = .standard
    }

    /// Cancels the in-flight stream cleanly without clearing partial output.
    public func stopStreaming() {
        cancelActiveStream(markStopped: true)
    }

    /// Cancels any previous request and starts streaming a fresh translation
    /// for the structured source text, language selection, style, and optional
    /// custom instruction. The raw source text is never parsed for `//`.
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
        guard let request = TranslationPromptBuilder.buildRequest(
            sourceText: sourceText,
            source: sourceLanguage,
            target: targetLanguage,
            style: styleMode,
            customInstruction: activeDirective,
            configuration: configuration,
            apiKey: apiKey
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
