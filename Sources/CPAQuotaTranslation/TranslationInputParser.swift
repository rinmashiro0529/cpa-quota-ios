import Foundation

/// Parsed result of legacy manually composed translation input.
/// Supports inline `//directive` suffix syntax (e.g. `hello //翻译到日语`)
/// while ignoring `//` inside URLs such as `https://example.com`.
/// Raw system-selected text must not be routed through this parser.
public struct ParsedTranslationInput: Equatable, Sendable {
    public let sourceText: String
    public let customDirective: String?

    public init(sourceText: String, customDirective: String?) {
        self.sourceText = sourceText
        self.customDirective = customDirective
    }

    public var hasSendableSource: Bool {
        !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public enum TranslationInputParser {
    /// Only the last line can contain a directive, at its start or after whitespace.
    public static func parse(_ rawInput: String) -> ParsedTranslationInput {
        let delimiterIndex = lastDirectiveDelimiterIndex(in: rawInput)
        guard let delimiterIndex else {
            return ParsedTranslationInput(
                sourceText: rawInput.trimmingCharacters(in: .whitespacesAndNewlines),
                customDirective: nil
            )
        }

        let left = rawInput[..<delimiterIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        let afterSlashes = rawInput.index(delimiterIndex, offsetBy: 2)
        let right = rawInput[afterSlashes...].trimmingCharacters(in: .whitespacesAndNewlines)

        return ParsedTranslationInput(
            sourceText: left,
            customDirective: right.isEmpty ? nil : right
        )
    }

    private static func lastDirectiveDelimiterIndex(in text: String) -> String.Index? {
        let lineStart = text.lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        var searchEnd = text.endIndex
        while let range = text.range(of: "//", options: .backwards, range: lineStart..<searchEnd) {
            let start = range.lowerBound
            if start == lineStart {
                return start
            }
            let prevIndex = text.index(before: start)
            if text[prevIndex].isWhitespace {
                return start
            }
            searchEnd = start
        }
        return nil
    }
}
