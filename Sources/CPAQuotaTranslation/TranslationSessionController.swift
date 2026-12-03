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

    public var draftInput: String = ""
    public private(set) var phase: Phase = .idle
    public private(set) var configuration: TranslationSharedConfiguration?
    public private(set) var activeDirective: String?
    public var isEditingInput: Bool = false

    public var parsedInput: ParsedTranslationInput {
        TranslationInputParser.parse(draftInput)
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

    public var canCopyOrReplace: Bool {
        switch phase {
        case .completed(let text), .stopped(let text):
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .streaming, .idle, .unconfigured, .failed:
            return false
        }
    }

    private let configStore: any TranslationSharedConfigurationStore
    private let secrets: any ChatSecretStore
    private let engine: any ChatEngine
    @ObservationIgnored private var activeAPIKey: CPAClientAPIKey?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var requestGeneration: UInt64 = 0

    public init(
        configStore: any TranslationSharedConfigurationStore = SharedTranslationConfigurationStore(),
        secrets: any ChatSecretStore = KeychainSecretStore.sharedDefault,
        engine: any ChatEngine = AnyLanguageModelChatEngine()
    ) {
        self.configStore = configStore
        self.secrets = secrets
        self.engine = engine
    }

    /// Loads shared configuration and Keychain API key, then starts streaming immediately.
    public func loadAndStart(initialText: String) async {
        cancelActiveStream(markStopped: false)
        draftInput = initialText
        isEditingInput = false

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

        if parsedInput.hasSendableSource {
            submitCurrentDraft()
        } else {
            phase = .idle
        }
    }

    /// Interrupts any active stream when the user taps the source text to edit.
    public func beginEditing() {
        isEditingInput = true
        if isStreaming {
            cancelActiveStream(markStopped: true)
        }
    }

    public func endEditing() {
        isEditingInput = false
    }

    /// Cancels the in-flight stream cleanly without clearing partial output.
    public func stopStreaming() {
        cancelActiveStream(markStopped: true)
    }

    /// Cancels any previous request and starts streaming a fresh translation for `draftInput`.
    public func submitCurrentDraft() {
        guard let configuration else {
            phase = .unconfigured(.missingConfiguration)
            return
        }
        guard let apiKey = activeAPIKey else {
            phase = .unconfigured(.missingAPIKey)
            return
        }
        let parsed = parsedInput
        guard let request = TranslationPromptBuilder.buildRequest(
            parsed: parsed,
            configuration: configuration,
            apiKey: apiKey
        ) else {
            cancelActiveStream(markStopped: false)
            activeDirective = parsed.customDirective
            phase = .idle
            return
        }

        cancelActiveStream(markStopped: false)
        isEditingInput = false
        activeDirective = parsed.customDirective
        requestGeneration &+= 1
        let generation = requestGeneration
        phase = .streaming(partialText: "")

        let engine = self.engine
        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var latestText = ""
            do {
                for try await event in engine.stream(request) {
                    try Task.checkCancellation()
                    guard self.requestGeneration == generation else { return }
                    if case .snapshot(let text, _) = event {
                        latestText = text
                        self.phase = .streaming(partialText: text)
                    }
                }
                try Task.checkCancellation()
                guard self.requestGeneration == generation else { return }
                let finalText = latestText.trimmingCharacters(in: .whitespacesAndNewlines)
                self.phase = .completed(finalText: finalText)
                self.streamTask = nil
            } catch {
                guard self.requestGeneration == generation else { return }
                self.streamTask = nil
                if let failure = AnyLanguageModelChatEngine.failure(for: error) {
                    self.phase = .failed(failure: failure, partialText: latestText)
                } else {
                    self.phase = .stopped(partialText: latestText)
                }
            }
        }
    }

    private func cancelActiveStream(markStopped: Bool) {
        requestGeneration &+= 1
        streamTask?.cancel()
        streamTask = nil
        if markStopped, case .streaming(let partial) = phase {
            phase = .stopped(partialText: partial)
        }
    }
}
