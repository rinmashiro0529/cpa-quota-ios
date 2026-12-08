import Foundation
import Testing
import CPAQuotaTranslation

@Suite("Translation language catalog")
struct TranslationLanguageTests {
    @Test func allLanguagesHaveCompleteMetadataAndUniqueRegionalCoverage() {
        #expect(TranslationLanguage.allCases.count == 22)
        for language in TranslationLanguage.allCases {
            #expect(!language.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!language.shortName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!language.promptName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!language.speechLocaleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }

        let regionalLanguages = TranslationLanguage.Region.allCases.flatMap(\.languages)
        #expect(regionalLanguages.count == TranslationLanguage.allCases.count)
        #expect(Set(regionalLanguages).count == TranslationLanguage.allCases.count)
        #expect(Set(regionalLanguages) == Set(TranslationLanguage.allCases))

        #expect(TranslationStyleMode.allCases.count == 7)
        for mode in TranslationStyleMode.allCases {
            #expect(!mode.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!mode.shortName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!mode.promptRule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @Test func builtInQuickPresetsHaveUniqueIDsAndMatchExactSelections() throws {
        let presets = TranslationQuickPreset.builtInPresets
        #expect(presets.count == 10)
        #expect(Set(presets.map(\.id)).count == presets.count)

        for title in ["自动→中文", "中→英", "英→中", "中⇄英智能", "自动→日语", "自动→韩语"] {
            #expect(presets.contains { $0.title == title })
        }

        let zhEn = try #require(presets.first { $0.id == "zh-en" })
        #expect(zhEn.matches(source: .language(.zhHans), target: .language(.en), style: .standard))
        #expect(!zhEn.matches(source: .auto, target: .language(.en), style: .standard))
        #expect(!zhEn.matches(source: .language(.zhHans), target: .language(.zhHans), style: .standard))
        #expect(!zhEn.matches(source: .language(.zhHans), target: .language(.en), style: .polish))

        let smart = try #require(presets.first { $0.id == "smart-zh-en" })
        #expect(smart.matches(source: .auto, target: .smartZhEn, style: .standard))
        #expect(!smart.matches(source: .auto, target: .language(.en), style: .standard))
    }

    @Test func swapsConcreteLanguagePairsBothWays() {
        let zhEn = TranslationLanguageSwap.swapped(source: .language(.zhHans), target: .language(.en))
        #expect(zhEn.source == .language(.en))
        #expect(zhEn.target == .language(.zhHans))

        let jaDe = TranslationLanguageSwap.swapped(source: .language(.ja), target: .language(.de))
        #expect(jaDe.source == .language(.de))
        #expect(jaDe.target == .language(.ja))
    }

    @Test func swapsAutomaticSourceWithConcreteTargets() {
        let zhHans = TranslationLanguageSwap.swapped(source: .auto, target: .language(.zhHans))
        #expect(zhHans.source == .language(.zhHans))
        #expect(zhHans.target == .language(.en))

        let zhHant = TranslationLanguageSwap.swapped(source: .auto, target: .language(.zhHant))
        #expect(zhHant.source == .language(.zhHant))
        #expect(zhHant.target == .language(.en))

        let japanese = TranslationLanguageSwap.swapped(source: .auto, target: .language(.ja))
        #expect(japanese.source == .language(.ja))
        #expect(japanese.target == .language(.zhHans))
    }

    @Test func swapsSmartChineseEnglishTarget() {
        let automatic = TranslationLanguageSwap.swapped(source: .auto, target: .smartZhEn)
        #expect(automatic.source == .language(.en))
        #expect(automatic.target == .language(.zhHans))

        let chinese = TranslationLanguageSwap.swapped(source: .language(.zhHans), target: .smartZhEn)
        #expect(chinese.source == .language(.en))
        #expect(chinese.target == .language(.zhHans))

        let traditionalChinese = TranslationLanguageSwap.swapped(source: .language(.zhHant), target: .smartZhEn)
        #expect(traditionalChinese.source == .language(.en))
        #expect(traditionalChinese.target == .language(.zhHant))

        let japanese = TranslationLanguageSwap.swapped(source: .language(.ja), target: .smartZhEn)
        #expect(japanese.source == .language(.zhHans))
        #expect(japanese.target == .language(.ja))
    }

    @Test func speechLocaleSelectionUsesConcreteLanguageOrRenderedSmartOutput() {
        for language in TranslationLanguage.allCases {
            #expect(
                TranslationLanguage.speechLocaleIdentifier(for: .language(language), renderedText: "fixture")
                    == language.speechLocaleIdentifier
            )
        }
        #expect(TranslationLanguage.speechLocaleIdentifier(for: .smartZhEn, renderedText: "你好，世界") == "zh-CN")
        #expect(TranslationLanguage.speechLocaleIdentifier(for: .smartZhEn, renderedText: "Hello world") == "en-US")
        #expect(TranslationLanguage.speechLocaleIdentifier(for: .smartZhEn, renderedText: "") == "en-US")
    }
}

@Suite("Translation preferences store")
struct TranslationPreferencesStoreTests {
    @Test func sharedStoreRoundTripsAndClearsPreferences() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationPreferencesTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SharedTranslationPreferencesStore(directoryURL: dir)
        #expect(store.read() == nil)

        let preferences = TranslationUserPreferences(
            source: .language(.zhHans),
            target: .language(.ja),
            style: .formal,
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        try store.write(preferences)
        #expect(store.read() == preferences)

        try store.clear()
        #expect(store.read() == nil)
    }

    @Test func sharedStoreRejectsInvalidVersionAndOversizedFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationPreferencesRejectTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let store = SharedTranslationPreferencesStore(directoryURL: dir)
        var invalid = TranslationUserPreferences()
        invalid.version = TranslationUserPreferences.currentVersion + 1
        #expect(throws: TranslationPreferencesStoreError.invalidPreferences) {
            try store.write(invalid)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let invalidData = try encoder.encode(invalid)
        let fileURL = dir.appendingPathComponent(SharedTranslationPreferencesStore.filename, isDirectory: false)
        try invalidData.write(to: fileURL, options: .atomic)
        #expect(store.read() == nil)

        let oversized = Data(repeating: 0x20, count: SharedTranslationPreferencesStore.maximumEncodedBytes + 1)
        try oversized.write(to: fileURL, options: .atomic)
        #expect(store.read() == nil)
    }

    @Test func memoryStoreRoundTripsAndClearsPreferences() throws {
        let store = MemoryTranslationPreferencesStore()
        #expect(store.read() == nil)

        let preferences = TranslationUserPreferences(
            source: .auto,
            target: .smartZhEn,
            style: .bilingual,
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        try store.write(preferences)
        #expect(store.read() == preferences)

        try store.clear()
        #expect(store.read() == nil)
    }
}
