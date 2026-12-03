import Foundation
import Testing
import CPAQuotaKit
import CPAQuotaChat
import CPAQuotaTranslation

@Suite("Translation prompt builder")
struct TranslationPromptBuilderTests {
    @Test func buildsDefaultRequestWithReasoningOff() throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let key = try #require(CPAClientAPIKey("sk-test-1234"))
        let config = try TranslationSharedConfiguration(server: server, modelID: "gpt-4.1-mini")
        let parsed = TranslationInputParser.parse("hello")

        let request = try #require(
            TranslationPromptBuilder.buildRequest(parsed: parsed, configuration: config, apiKey: key)
        )
        #expect(request.baseURL.absoluteString == "https://cpa.example.com/v1")
        #expect(request.modelID == "gpt-4.1-mini")
        #expect(request.reasoningEffort == .off)
        #expect(request.history.isEmpty)
        #expect(request.instructions.contains("<default_rule>"))
        #expect(request.prompt.contains("<text>"))
        #expect(request.prompt.contains("hello"))
        #expect(!request.prompt.contains("<custom_instruction>"))
    }

    @Test func customDirectiveTakesPriorityInPrompt() throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let key = try #require(CPAClientAPIKey("sk-test-1234"))
        let config = try TranslationSharedConfiguration(
            server: server,
            modelID: "claude-sonnet-4",
            defaultInstruction: "默认译为中文"
        )
        let parsed = TranslationInputParser.parse("hello //翻译到日语")

        let request = try #require(
            TranslationPromptBuilder.buildRequest(parsed: parsed, configuration: config, apiKey: key)
        )
        #expect(request.instructions.contains("默认译为中文"))
        #expect(request.prompt.contains("<custom_instruction>"))
        #expect(request.prompt.contains("翻译到日语"))
        #expect(request.prompt.contains("hello"))
    }

    @Test func returnsNilWhenSourceTextIsEmpty() throws {
        let server = try CPAServer(baseURL: "https://cpa.example.com")
        let key = try #require(CPAClientAPIKey("sk-test-1234"))
        let config = try TranslationSharedConfiguration(server: server, modelID: "gpt-4.1-mini")
        let parsed = TranslationInputParser.parse("//翻译到日语")

        #expect(TranslationPromptBuilder.buildRequest(parsed: parsed, configuration: config, apiKey: key) == nil)
    }
}
