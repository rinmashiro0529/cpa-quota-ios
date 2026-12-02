import Foundation
import CPAQuotaKit
import CPAQuotaChat

public enum TranslationPromptBuilder {
    public static let defaultBaseInstruction =
        "若原文主要是中文，则自然流畅地译为英文；否则自然流畅地译为中文。只输出最终译文，不要附加解释、前缀或多余引号。"

    public static func systemInstructions(defaultInstruction: String) -> String {
        let rule = defaultInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveRule = rule.isEmpty ? defaultBaseInstruction : rule
        return """
        你是 iOS 系统级文本翻译与处理助手。请严格遵守以下优先级规则：
        1. 如果输入中包含 <custom_instruction> 标签，必须优先按照 <custom_instruction> 的具体要求处理 <text> 中的内容（可覆盖默认的目标语言、语气、风格或改为润色、改写、解释等任务）。
        2. 如果输入中不包含 <custom_instruction> 标签，则按照默认基础规则处理 <text>：
        <default_rule>
        \(effectiveRule)
        </default_rule>
        3. 除非 <custom_instruction> 明确要求解释、分析或保留格式说明，否则只直接输出最终结果正文，不要添加“翻译结果：”等前缀、多余引号或客套话。
        """
    }

    public static func userPrompt(for parsed: ParsedTranslationInput) -> String {
        if let directive = parsed.customDirective, !directive.isEmpty {
            return """
            <custom_instruction>
            \(directive)
            </custom_instruction>
            <text>
            \(parsed.sourceText)
            </text>
            """
        }
        return """
        <text>
        \(parsed.sourceText)
        </text>
        """
    }

    public static func buildRequest(
        parsed: ParsedTranslationInput,
        configuration: TranslationSharedConfiguration,
        apiKey: CPAClientAPIKey
    ) -> ChatEngineRequest? {
        guard parsed.hasSendableSource else { return nil }
        return ChatEngineRequest(
            baseURL: configuration.inferenceBaseURL,
            apiKey: apiKey,
            modelID: configuration.modelID,
            modelOwnedBy: configuration.modelOwnedBy,
            instructions: systemInstructions(defaultInstruction: configuration.defaultInstruction),
            history: [],
            prompt: userPrompt(for: parsed),
            images: [],
            reasoningEffort: .off
        )
    }
}
