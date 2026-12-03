import Foundation
import Testing
import CPAQuotaTranslation

@Suite("Translation inline directive parser")
struct TranslationInputParserTests {
    @Test func plainTextWithoutDirective() {
        let parsed = TranslationInputParser.parse("hello")
        #expect(parsed.sourceText == "hello")
        #expect(parsed.customDirective == nil)
        #expect(parsed.hasSendableSource)
    }

    @Test func inlineDirectiveAfterWhitespace() {
        let parsed = TranslationInputParser.parse("hello //翻译到日语")
        #expect(parsed.sourceText == "hello")
        #expect(parsed.customDirective == "翻译到日语")
        #expect(parsed.hasSendableSource)
    }

    @Test func urlDoubleSlashesAreNotTreatedAsDirective() {
        let parsed = TranslationInputParser.parse("Visit https://example.com/a//b for details")
        #expect(parsed.sourceText == "Visit https://example.com/a//b for details")
        #expect(parsed.customDirective == nil)
    }

    @Test func urlFollowedByInlineDirectiveSplitsAtTrailingDirective() {
        let parsed = TranslationInputParser.parse("Check https://example.com/docs //总结成三点中文")
        #expect(parsed.sourceText == "Check https://example.com/docs")
        #expect(parsed.customDirective == "总结成三点中文")
    }

    @Test func multilineTextWithTrailingDirectiveOnNewLine() {
        let input = """
        Line one
        Line two
        //改写得更礼貌
        """
        let parsed = TranslationInputParser.parse(input)
        #expect(parsed.sourceText == "Line one\nLine two")
        #expect(parsed.customDirective == "改写得更礼貌")
    }

    @Test func emptyDirectiveTreatedAsNil() {
        let parsed = TranslationInputParser.parse("hello //   ")
        #expect(parsed.sourceText == "hello")
        #expect(parsed.customDirective == nil)
    }

    @Test func directiveOnlyHasNoSendableSource() {
        let parsed = TranslationInputParser.parse("//翻译到日语")
        #expect(parsed.sourceText.isEmpty)
        #expect(parsed.customDirective == "翻译到日语")
        #expect(!parsed.hasSendableSource)
    }

    @Test func legacyParserWouldSplitCodeCommentsSoSystemSelectedTextBypassesIt() {
        let parsed = TranslationInputParser.parse("let x = 1 // counter")
        #expect(parsed.sourceText == "let x = 1")
        #expect(parsed.customDirective == "counter")
    }
}
