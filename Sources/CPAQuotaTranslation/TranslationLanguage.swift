import Foundation

/// Major world languages supported by the system translation sheet.
public enum TranslationLanguage: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case zhHans
    case zhHant
    case en
    case ja
    case ko
    case fr
    case de
    case es
    case pt
    case ru
    case it
    case nl
    case pl
    case tr
    case uk
    case sv
    case th
    case vi
    case id
    case ms
    case ar
    case hi

    public enum Region: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
        case eastAsia
        case europe
        case asiaPacificAndMiddleEast

        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .eastAsia: "东亚"
            case .europe: "欧洲"
            case .asiaPacificAndMiddleEast: "亚太与中东"
            }
        }

        public var languages: [TranslationLanguage] {
            TranslationLanguage.allCases.filter { $0.region == self }
        }
    }

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zhHans: "简体中文"
        case .zhHant: "繁體中文"
        case .en: "英语"
        case .ja: "日语"
        case .ko: "韩语"
        case .fr: "法语"
        case .de: "德语"
        case .es: "西班牙语"
        case .pt: "葡萄牙语"
        case .ru: "俄语"
        case .it: "意大利语"
        case .nl: "荷兰语"
        case .pl: "波兰语"
        case .tr: "土耳其语"
        case .uk: "乌克兰语"
        case .sv: "瑞典语"
        case .th: "泰语"
        case .vi: "越南语"
        case .id: "印尼语"
        case .ms: "马来语"
        case .ar: "阿拉伯语"
        case .hi: "印地语"
        }
    }

    public var shortName: String {
        switch self {
        case .zhHans: "简中"
        case .zhHant: "繁中"
        case .en: "英"
        case .ja: "日"
        case .ko: "韩"
        case .fr: "法"
        case .de: "德"
        case .es: "西"
        case .pt: "葡"
        case .ru: "俄"
        case .it: "意"
        case .nl: "荷"
        case .pl: "波"
        case .tr: "土"
        case .uk: "乌"
        case .sv: "瑞"
        case .th: "泰"
        case .vi: "越"
        case .id: "印尼"
        case .ms: "马来"
        case .ar: "阿"
        case .hi: "印地"
        }
    }

    public var promptName: String {
        switch self {
        case .zhHans: "Simplified Chinese"
        case .zhHant: "Traditional Chinese"
        case .en: "English"
        case .ja: "Japanese"
        case .ko: "Korean"
        case .fr: "French"
        case .de: "German"
        case .es: "Spanish"
        case .pt: "Portuguese"
        case .ru: "Russian"
        case .it: "Italian"
        case .nl: "Dutch"
        case .pl: "Polish"
        case .tr: "Turkish"
        case .uk: "Ukrainian"
        case .sv: "Swedish"
        case .th: "Thai"
        case .vi: "Vietnamese"
        case .id: "Indonesian"
        case .ms: "Malay"
        case .ar: "Arabic"
        case .hi: "Hindi"
        }
    }

    /// BCP-47 locale identifier suitable for `AVSpeechSynthesizer`.
    public var speechLocaleIdentifier: String {
        switch self {
        case .zhHans: "zh-CN"
        case .zhHant: "zh-TW"
        case .en: "en-US"
        case .ja: "ja-JP"
        case .ko: "ko-KR"
        case .fr: "fr-FR"
        case .de: "de-DE"
        case .es: "es-ES"
        case .pt: "pt-PT"
        case .ru: "ru-RU"
        case .it: "it-IT"
        case .nl: "nl-NL"
        case .pl: "pl-PL"
        case .tr: "tr-TR"
        case .uk: "uk-UA"
        case .sv: "sv-SE"
        case .th: "th-TH"
        case .vi: "vi-VN"
        case .id: "id-ID"
        case .ms: "ms-MY"
        case .ar: "ar-SA"
        case .hi: "hi-IN"
        }
    }

    public var region: Region {
        switch self {
        case .zhHans, .zhHant, .en, .ja, .ko:
            .eastAsia
        case .fr, .de, .es, .pt, .ru, .it, .nl, .pl, .tr, .uk, .sv:
            .europe
        case .th, .vi, .id, .ms, .ar, .hi:
            .asiaPacificAndMiddleEast
        }
    }

    /// Picks a speech locale for a target selection. Smart Chinese/English
    /// output is resolved by looking for CJK ideographs in the rendered text.
    public static func speechLocaleIdentifier(
        for target: TranslationTargetSelection,
        renderedText: String
    ) -> String {
        switch target {
        case .language(let language):
            return language.speechLocaleIdentifier
        case .smartZhEn:
            return containsCJKIdeograph(renderedText) ? "zh-CN" : "en-US"
        }
    }

    private static func containsCJKIdeograph(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF,
                 0x4E00...0x9FFF,
                 0xF900...0xFAFF,
                 0x20000...0x2A6DF,
                 0x2A700...0x2B73F,
                 0x2B740...0x2B81F,
                 0x2B820...0x2CEAF,
                 0x2CEB0...0x2EBEF,
                 0x30000...0x3134F:
                return true
            default:
                return false
            }
        }
    }
}

public enum TranslationSourceSelection: Codable, Equatable, Hashable, Sendable {
    case auto
    case language(TranslationLanguage)

    public var displayName: String {
        switch self {
        case .auto: "自动检测"
        case .language(let language): language.displayName
        }
    }

    public var shortName: String {
        switch self {
        case .auto: "自动"
        case .language(let language): language.shortName
        }
    }
}

public enum TranslationTargetSelection: Codable, Equatable, Hashable, Sendable {
    case smartZhEn
    case language(TranslationLanguage)

    public var displayName: String {
        switch self {
        case .smartZhEn: "中⇄英智能"
        case .language(let language): language.displayName
        }
    }

    public var shortName: String {
        switch self {
        case .smartZhEn: "中⇄英"
        case .language(let language): language.shortName
        }
    }
}

public enum TranslationStyleMode: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case standard
    case polish
    case formal
    case casual
    case dictionary
    case bilingual
    case explain

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: "标准翻译"
        case .polish: "地道润色"
        case .formal: "专业正式"
        case .casual: "通俗口语"
        case .dictionary: "词典释义"
        case .bilingual: "双语对照"
        case .explain: "简洁解释"
        }
    }

    public var shortName: String {
        switch self {
        case .standard: "标准"
        case .polish: "润色"
        case .formal: "正式"
        case .casual: "口语"
        case .dictionary: "词典"
        case .bilingual: "对照"
        case .explain: "解释"
        }
    }

    public var symbolName: String {
        switch self {
        case .standard: "text.bubble"
        case .polish: "wand.and.stars"
        case .formal: "briefcase"
        case .casual: "message"
        case .dictionary: "book"
        case .bilingual: "rectangle.split.2x1"
        case .explain: "lightbulb"
        }
    }

    public var promptRule: String {
        switch self {
        case .standard:
            "忠实准确地翻译原文，保持原意、语气、术语与段落格式，只输出最终译文。"
        case .polish:
            "先理解原文，再用目标语言进行地道、自然、流畅的润色表达；可以调整措辞和句式，但不得改变核心含义。"
        case .formal:
            "使用专业、正式、严谨的目标语言表达，适合商务、学术、法律或官方场景，避免口语化措辞。"
        case .casual:
            "使用通俗、自然、口语化的目标语言表达，像日常交流一样易懂，避免生硬书面语。"
        case .dictionary:
            "以词典方式输出：给出简明释义、词性或用法、常见搭配和必要例句；若输入是句子或段落，先给简明翻译，再解释重点词句。"
        case .bilingual:
            "按原文与译文双语对照输出，尽量逐句或逐段排列，保留原有结构，便于逐行核对。"
        case .explain:
            "使用目标语言简洁解释原文含义、关键表达和语境；若目标为中⇄英智能，则用简体中文解释；必要时附简明翻译，不要展开冗长分析。"
        }
    }
}

public struct TranslationQuickPreset: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let source: TranslationSourceSelection
    public let target: TranslationTargetSelection
    public let style: TranslationStyleMode

    public init(
        id: String,
        title: String,
        source: TranslationSourceSelection,
        target: TranslationTargetSelection,
        style: TranslationStyleMode
    ) {
        self.id = id
        self.title = title
        self.source = source
        self.target = target
        self.style = style
    }

    public static let builtInPresets: [TranslationQuickPreset] = [
        TranslationQuickPreset(
            id: "auto-zh",
            title: "自动→中文",
            source: .auto,
            target: .language(.zhHans),
            style: .standard
        ),
        TranslationQuickPreset(
            id: "zh-en",
            title: "中→英",
            source: .language(.zhHans),
            target: .language(.en),
            style: .standard
        ),
        TranslationQuickPreset(
            id: "en-zh",
            title: "英→中",
            source: .language(.en),
            target: .language(.zhHans),
            style: .standard
        ),
        TranslationQuickPreset(
            id: "smart-zh-en",
            title: "中⇄英智能",
            source: .auto,
            target: .smartZhEn,
            style: .standard
        ),
        TranslationQuickPreset(
            id: "auto-zh-hant",
            title: "自动→繁中",
            source: .auto,
            target: .language(.zhHant),
            style: .standard
        ),
        TranslationQuickPreset(
            id: "auto-ja",
            title: "自动→日语",
            source: .auto,
            target: .language(.ja),
            style: .standard
        ),
        TranslationQuickPreset(
            id: "auto-ko",
            title: "自动→韩语",
            source: .auto,
            target: .language(.ko),
            style: .standard
        ),
        TranslationQuickPreset(
            id: "auto-fr",
            title: "自动→法语",
            source: .auto,
            target: .language(.fr),
            style: .standard
        ),
        TranslationQuickPreset(
            id: "auto-de",
            title: "自动→德语",
            source: .auto,
            target: .language(.de),
            style: .standard
        ),
        TranslationQuickPreset(
            id: "auto-es",
            title: "自动→西语",
            source: .auto,
            target: .language(.es),
            style: .standard
        )
    ]

    public func matches(
        source: TranslationSourceSelection,
        target: TranslationTargetSelection,
        style: TranslationStyleMode
    ) -> Bool {
        self.source == source && self.target == target && self.style == style
    }
}

public enum TranslationLanguageSwap {
    public static func swapped(
        source: TranslationSourceSelection,
        target: TranslationTargetSelection
    ) -> (source: TranslationSourceSelection, target: TranslationTargetSelection) {
        switch source {
        case .language(let sourceLanguage):
            switch target {
            case .language(let targetLanguage):
                return (source: .language(targetLanguage), target: .language(sourceLanguage))
            case .smartZhEn:
                if sourceLanguage == .zhHans || sourceLanguage == .zhHant {
                    return (source: .language(.en), target: .language(sourceLanguage))
                }
                return (source: .language(.zhHans), target: .language(sourceLanguage))
            }
        case .auto:
            switch target {
            case .language(let targetLanguage):
                if targetLanguage == .zhHans {
                    return (source: .language(.zhHans), target: .language(.en))
                }
                if targetLanguage == .zhHant {
                    return (source: .language(.zhHant), target: .language(.en))
                }
                return (source: .language(targetLanguage), target: .language(.zhHans))
            case .smartZhEn:
                return (source: .language(.en), target: .language(.zhHans))
            }
        }
    }
}
