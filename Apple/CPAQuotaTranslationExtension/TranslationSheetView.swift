import SwiftUI
import Observation
import TranslationUIProvider
import CPAQuotaKit
import CPAQuotaDesign
import CPAQuotaTranslation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AVFAudio)
import AVFAudio
#endif

#if canImport(AVFAudio)
/// Non-isolated Objective-C delegate bridge so `AVSpeechSynthesizerDelegate`
/// callbacks satisfy Swift 6 strict concurrency without `@preconcurrency` hacks.
private final class TranslationSpeechDelegateProxy: NSObject, AVSpeechSynthesizerDelegate {
    private let onDidEnd: @Sendable (ObjectIdentifier) -> Void

    init(onDidEnd: @escaping @Sendable (ObjectIdentifier) -> Void) {
        self.onDidEnd = onDidEnd
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onDidEnd(ObjectIdentifier(utterance))
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onDidEnd(ObjectIdentifier(utterance))
    }
}

@MainActor
@Observable
private final class TranslationSpeechController {
    private(set) var isSpeaking = false
    /// Created only by the first Speak tap. Instantiating the synthesizer wakes
    /// the AVFAudio / speech-synthesis XPC daemon, which must not happen at launch.
    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private var delegateProxy: TranslationSpeechDelegateProxy?
    @ObservationIgnored private var activeUtteranceID: ObjectIdentifier?

    func toggle(text: String, localeIdentifier: String) {
        if isSpeaking {
            stop()
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let synthesizer = self.synthesizer ?? makeSynthesizer()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: localeIdentifier)
            ?? AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        activeUtteranceID = ObjectIdentifier(utterance)
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        activeUtteranceID = nil
        synthesizer?.stopSpeaking(at: .immediate)
        isSpeaking = false
    }

    private func makeSynthesizer() -> AVSpeechSynthesizer {
        let synthesizer = AVSpeechSynthesizer()
        let proxy = TranslationSpeechDelegateProxy { [weak self] endedID in
            Task { @MainActor in
                guard let self, self.activeUtteranceID == endedID else { return }
                self.activeUtteranceID = nil
                self.isSpeaking = false
            }
        }
        synthesizer.delegate = proxy
        delegateProxy = proxy
        self.synthesizer = synthesizer
        return synthesizer
    }
}
#endif

/// The single content surface of the sheet. A semantic system color keeps text
/// contrast predictable on Light, Dark and Increased Contrast; Liquid Glass is
/// reserved for the controls, which the system already renders as glass.
private struct TranslationCardSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.background(
            Color(uiColor: .secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
    }
}

/// Banner and pill fill that stays visible on both the light and dark sheet.
private var translationInsetFill: Color {
    Color(uiColor: .quaternarySystemFill)
}

private struct TranslationProminentButtonModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        let palette = BrandPalette(colorScheme: colorScheme, contrast: contrast)
        if #available(iOS 26.0, *) {
            content
                .buttonStyle(.glassProminent)
                .tint(palette.accent)
                .foregroundStyle(Color.white)
                .controlSize(.large)
        } else {
            content
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(palette.accent)
                .foregroundStyle(Color.white)
                .controlSize(.large)
        }
    }
}

private struct TranslationSecondaryButtonModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .buttonStyle(.glass)
                .controlSize(.large)
        } else {
            content
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
        }
    }
}

@available(iOS 18.4, *)
struct TranslationSheetView: View {
    private static let resultBottomAnchor = "translation.result.bottom"
    private static let autoScrollThreshold = 220
    /// Roughly three body lines, so the card does not resize as the first tokens arrive.
    private static let translationBodyMinHeight: CGFloat = 76

    let contextBox: TranslationContextBox
    private var context: any TranslationUIProviderContext { contextBox.context }
    @State private var controller: TranslationSessionController
    @State private var hydratedInputText: String
    #if canImport(AVFAudio)
    @State private var speechController = TranslationSpeechController()
    #endif
    @State private var copiedRecently = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var isSourceExpanded = false
    @State private var userScrolledUp = false
    @State private var openURLFallbackVisible = false
    @FocusState private var isSourceFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    /// Hydrates source text, saved preferences and model on Frame 0 so the sheet
    /// never renders an empty placeholder before the first translation starts.
    init(contextBox: TranslationContextBox) {
        self.contextBox = contextBox
        let text = contextBox.context.inputText.map { String($0.characters) } ?? ""
        _hydratedInputText = State(initialValue: text)
        _controller = State(initialValue: TranslationSessionController(
            initialText: text,
            allowsInlineDirectives: false
        ))
    }

    private var palette: BrandPalette {
        BrandPalette(colorScheme: colorScheme, contrast: contrast)
    }

    var body: some View {
        VStack(spacing: 0) {
            if case .unconfigured(let reason) = controller.phase {
                unconfiguredView(reason: reason)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 12)
            } else {
                topControlRow

                if controller.isEditingInput {
                    editingCard
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .padding(.bottom, 8)
                } else {
                    readOnlyScrollContent
                }

                if !controller.isEditingInput, case .failed(let failure, _) = controller.phase {
                    pinnedErrorBanner(failure: failure)
                        .padding(.horizontal, 16)
                        .padding(.bottom, shouldShowBottomActionBar ? 8 : 12)
                }

                if shouldShowBottomActionBar {
                    actionBar
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .tint(palette.actionTint)
        .preferredColorScheme(colorSchemeOverride(for: controller.configuration?.themeMode))
        .task(id: initialInputText) {
            stopSpeech()
            isSourceExpanded = false
            userScrolledUp = false
            openURLFallbackVisible = false
            let text = initialInputText
            if text == hydratedInputText {
                if case .stopped(let partial) = controller.phase, partial.isEmpty {
                    await controller.loadAndStart(initialText: text)
                } else {
                    await controller.startHydratedTranslation()
                }
            } else {
                hydratedInputText = text
                await controller.loadAndStart(initialText: text)
            }
        }
        .onChange(of: controller.phase) { oldPhase, newPhase in
            handlePhaseTransition(from: oldPhase, to: newPhase)
        }
        .onChange(of: controller.sourceLanguage) { _, _ in
            handleTranslationSettingChange()
        }
        .onChange(of: controller.targetLanguage) { _, _ in
            handleTranslationSettingChange()
        }
        .onChange(of: controller.styleMode) { _, _ in
            handleTranslationSettingChange()
        }
        .onChange(of: controller.activeModelID) { _, _ in
            handleTranslationSettingChange()
        }
        .onDisappear {
            controller.stopStreaming()
            copyResetTask?.cancel()
            copyResetTask = nil
            stopSpeech()
        }
    }

    private var initialInputText: String {
        context.inputText.map { String($0.characters) } ?? ""
    }

    private var displayedSourceText: String {
        let parsed = controller.parsedInput.sourceText
        return parsed.isEmpty ? controller.sourceText : parsed
    }

    private var shouldOfferSourceExpansion: Bool {
        displayedSourceText.count > 85
            || displayedSourceText.split(separator: "\n", omittingEmptySubsequences: false).count >= 3
    }

    private var shouldShowBottomActionBar: Bool {
        if controller.isEditingInput {
            return true
        }
        return !controller.isStreaming && context.allowsReplacement && controller.canReplace
    }

    private var shouldShowIdleUtilityRow: Bool {
        controller.canCopy || controller.hasSendableSource || controller.activeModelID != nil
    }

    @ViewBuilder
    private func glassActionGroup<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 10) {
                content()
            }
        } else {
            content()
        }
    }

    // MARK: - Top Control Row

    private var topControlRow: some View {
        HStack(spacing: 6) {
            sourceLanguageMenu

            Button {
                triggerSelectionHaptic()
                controller.swapLanguages()
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("交换源语言与目标语言")

            targetLanguageMenu

            Spacer(minLength: 6)

            styleModeMenu

            closeButton
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .disabled(controller.isEditingInput)
        .opacity(controller.isEditingInput ? 0.4 : 1)
    }

    private var closeButton: some View {
        Button {
            closeSheet()
        } label: {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(translationInsetFill, in: Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("关闭")
    }

    private var sourceLanguageMenu: some View {
        Menu {
            commonPresetsMenuSection

            Section {
                Button {
                    triggerSelectionHaptic()
                    controller.selectSourceLanguage(.auto)
                } label: {
                    menuSelectionLabel("自动检测", selected: controller.sourceLanguage == .auto)
                }
            }

            ForEach(TranslationLanguage.Region.allCases) { region in
                Section(region.displayName) {
                    ForEach(region.languages) { language in
                        Button {
                            triggerSelectionHaptic()
                            controller.selectSourceLanguage(.language(language))
                        } label: {
                            menuSelectionLabel(
                                language.displayName,
                                selected: controller.sourceLanguage == .language(language)
                            )
                        }
                    }
                }
            }
        } label: {
            languageMenuLabel(controller.sourceLanguage.displayName)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("源语言：\(controller.sourceLanguage.displayName)")
    }

    private var targetLanguageMenu: some View {
        Menu {
            commonPresetsMenuSection

            Section {
                Button {
                    triggerSelectionHaptic()
                    controller.selectTargetLanguage(.smartZhEn)
                } label: {
                    menuSelectionLabel("中⇄英智能", selected: controller.targetLanguage == .smartZhEn)
                }
            }

            ForEach(TranslationLanguage.Region.allCases) { region in
                Section(region.displayName) {
                    ForEach(region.languages) { language in
                        Button {
                            triggerSelectionHaptic()
                            controller.selectTargetLanguage(.language(language))
                        } label: {
                            menuSelectionLabel(
                                language.displayName,
                                selected: controller.targetLanguage == .language(language)
                            )
                        }
                    }
                }
            }
        } label: {
            languageMenuLabel(controller.targetLanguage.displayName)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("目标语言：\(controller.targetLanguage.displayName)")
    }

    private var commonPresetsMenuSection: some View {
        Section("常用") {
            ForEach(Array(TranslationQuickPreset.builtInPresets.prefix(7))) { preset in
                Button {
                    triggerSelectionHaptic()
                    controller.applyPreset(preset)
                } label: {
                    menuSelectionLabel(
                        preset.title,
                        selected: controller.activeQuickPresetID == preset.id
                    )
                }
            }
        }
    }

    private func languageMenuLabel(_ title: String) -> some View {
        HStack(spacing: 3) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.78)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .opacity(0.75)
                .accessibilityHidden(true)
        }
        .foregroundStyle(palette.actionTint)
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }

    private var styleModeMenu: some View {
        let isCustomStyle = controller.styleMode != .standard
        return Menu {
            ForEach(TranslationStyleMode.allCases) { mode in
                Button {
                    triggerSelectionHaptic()
                    controller.selectStyleMode(mode)
                } label: {
                    menuSelectionLabel(
                        mode.displayName,
                        symbol: mode.symbolName,
                        selected: controller.styleMode == mode
                    )
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: controller.styleMode.symbolName)
                    .font(.caption.weight(.medium))
                    .accessibilityHidden(true)
                Text(controller.styleMode.shortName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.7)
                    .accessibilityHidden(true)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isCustomStyle ? palette.actionTint : Color.secondary)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("翻译风格：\(controller.styleMode.displayName)")
    }

    @ViewBuilder
    private func menuSelectionLabel(_ title: String, symbol: String? = nil, selected: Bool) -> some View {
        if selected {
            Label(title, systemImage: "checkmark")
        } else if let symbol {
            Label(title, systemImage: symbol)
        } else {
            Text(title)
        }
    }

    // MARK: - Read-Only Unified Scrollable Card

    private var readOnlyScrollContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    readOnlyCard

                    Color.clear
                        .frame(height: 1)
                        .id(Self.resultBottomAnchor)
                }
                .padding(.horizontal, 16)
                .padding(.top, 5)
                .padding(.bottom, 12)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 6).onChanged { value in
                    let translation = value.translation
                    if controller.isStreaming,
                       translation.height > 8,
                       abs(translation.height) > abs(translation.width) {
                        userScrolledUp = true
                    }
                }
            )
            .onChange(of: controller.currentResultText) { _, newText in
                guard controller.isStreaming,
                      !userScrolledUp,
                      newText.count > Self.autoScrollThreshold else {
                    return
                }
                scrollToResultBottom(proxy)
            }
            .overlay(alignment: .bottomTrailing) {
                if controller.isStreaming && userScrolledUp {
                    Button {
                        userScrolledUp = false
                        scrollToResultBottom(proxy)
                    } label: {
                        Label("跟随最新", systemImage: "arrow.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .padding(.trailing, 20)
                    .padding(.bottom, 16)
                    .accessibilityLabel("滚动到最新译文")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var readOnlyCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            readOnlySourceSection
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Divider()
                .padding(.horizontal, 14)

            readOnlyTranslationBody
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 8)

            if controller.isStreaming {
                streamingUtilityRow
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            } else if shouldShowIdleUtilityRow {
                idleUtilityRow
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .modifier(TranslationCardSurfaceModifier())
    }

    private var readOnlySourceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if displayedSourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("点按右上角编辑输入待翻译原文。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    sourceTextView
                }

                Button {
                    beginEditingSource()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 30, minHeight: 28, alignment: .topTrailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("编辑原文")
            }

            if let directive = controller.activeDirective {
                HStack(spacing: 4) {
                    Image(systemName: "sparkle")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.actionTint)
                        .accessibilityHidden(true)
                    Text("指令：\(directive)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Button {
                        triggerSelectionHaptic()
                        controller.clearActiveDirectiveAndRetranslate()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .frame(minWidth: 22, minHeight: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("清除指令并重新翻译")
                }
            }
        }
    }

    @ViewBuilder
    private var sourceTextView: some View {
        let baseText = Text(displayedSourceText)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(isSourceExpanded ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)

        if shouldOfferSourceExpansion {
            baseText
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        isSourceExpanded.toggle()
                    }
                }
                .accessibilityHint("轻点展开或收起原文")
                .accessibilityAddTraits(.isButton)
        } else {
            baseText
        }
    }

    private var readOnlyTranslationBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if controller.canCopy {
                Text(controller.currentResultText)
                    .font(.body)
                    .lineSpacing(4)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if controller.isStreaming {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在生成…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
            } else if controller.isStreaming {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(controller.isThinkingOnly ? "正在思考…" : "正在翻译…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            } else if case .idle = controller.phase {
                Text("点按右上角编辑输入待翻译内容。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if case .stopped = controller.phase {
                Text("已停止生成")
                    .font(.caption)
                    .foregroundStyle(palette.statusWarn)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, minHeight: Self.translationBodyMinHeight, alignment: .topLeading)
    }

    private var streamingUtilityRow: some View {
        HStack {
            Spacer(minLength: 8)
            Button {
                controller.stopStreaming()
            } label: {
                Label("停止", systemImage: "stop.fill")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .accessibilityLabel("停止生成")
        }
    }

    private var idleUtilityRow: some View {
        HStack(spacing: 2) {
            if controller.canCopy {
                Button {
                    copyResult()
                } label: {
                    Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(copiedRecently ? palette.actionTint : Color.secondary)
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityLabel(copiedRecently ? "已复制译文" : "复制译文")

                #if canImport(AVFAudio)
                Button {
                    speechController.toggle(
                        text: controller.currentResultText,
                        localeIdentifier: controller.speechLocaleIdentifier
                    )
                } label: {
                    Image(systemName: speechController.isSpeaking ? "stop.circle.fill" : "speaker.wave.2")
                        .font(.subheadline)
                        .foregroundStyle(speechController.isSpeaking ? palette.actionTint : Color.secondary)
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityLabel(speechController.isSpeaking ? "停止朗读" : "朗读译文")
                #endif
            }

            if controller.hasSendableSource {
                Button {
                    triggerSelectionHaptic()
                    controller.submitCurrentTranslation()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("重译")
            }

            Spacer(minLength: 8)

            inlineModelPicker
        }
    }

    @ViewBuilder
    private var inlineModelPicker: some View {
        if controller.availableModels.count > 1, let activeID = controller.activeModelID {
            Menu {
                ForEach(controller.availableModels) { model in
                    Button {
                        triggerSelectionHaptic()
                        controller.selectModel(model)
                    } label: {
                        menuSelectionLabel(model.id, selected: model.id == activeID)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(activeID)
                        .font(.footnote)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .medium))
                        .opacity(0.7)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("切换翻译模型，当前：\(activeID)")
        } else if let activeID = controller.activeModelID {
            Text(activeID)
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 4)
        }
    }

    // MARK: - Editing Unified Card

    private var editingCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("编辑原文")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.actionTint)
                    Spacer(minLength: 6)
                    Text("末尾支持 //要求")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                TextField(
                    "输入或修改原文，末尾可加 //翻译成日文 等要求",
                    text: $controller.sourceText,
                    axis: .vertical
                )
                .font(.body)
                .foregroundStyle(.primary)
                .lineLimit(3...8)
                .focused($isSourceFocused)
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Button("//") {
                            insertDirectiveDelimiter()
                        }
                        .font(.subheadline.weight(.semibold))
                        .accessibilityLabel("插入斜杠指令分隔符")

                        Spacer()

                        Button("收起") {
                            dismissKeyboard()
                        }

                        Button("完成") {
                            commitEditsAndTranslate()
                        }
                        .fontWeight(.semibold)
                        .disabled(!controller.hasSendableEditedDraft)
                    }
                }

                if let previewDirective = controller.previewedEditedDirective {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkle")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.actionTint)
                            .accessibilityHidden(true)
                        Text("将执行要求：\(previewDirective)")
                            .font(.caption)
                            .foregroundStyle(palette.actionTint)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(translationInsetFill, in: Capsule())
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()
                .padding(.horizontal, 14)

            ScrollView {
                readOnlyTranslationBody
                    .padding(.horizontal, 14)
                    .padding(.top, 11)
                    .padding(.bottom, 12)
            }
            .opacity(0.4)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .modifier(TranslationCardSurfaceModifier())
    }

    // MARK: - Pinned Error Banner

    private func pinnedErrorBanner(failure: TranslationFailure) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(Color(uiColor: .systemRed))
                .accessibilityHidden(true)
            Text(failureMessage(failure))
                .font(.footnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("重试") {
                triggerSelectionHaptic()
                controller.submitCurrentTranslation()
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(!controller.hasSendableSource)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            translationInsetFill,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    // MARK: - Conditional Bottom Action Bar

    @ViewBuilder
    private var actionBar: some View {
        if controller.isEditingInput {
            glassActionGroup {
                HStack(spacing: 10) {
                    Button {
                        cancelEdits()
                    } label: {
                        Text("取消")
                            .frame(maxWidth: .infinity)
                    }
                    .modifier(TranslationSecondaryButtonModifier())

                    Button {
                        commitEditsAndTranslate()
                    } label: {
                        Text("应用并重译")
                            .frame(maxWidth: .infinity)
                    }
                    .modifier(TranslationProminentButtonModifier())
                    .disabled(!controller.hasSendableEditedDraft)
                }
            }
        } else if !controller.isStreaming, context.allowsReplacement, controller.canReplace {
            glassActionGroup {
                Button {
                    stopSpeech()
                    context.finish(translation: AttributedString(controller.currentResultText))
                } label: {
                    Text("替换原文")
                        .frame(maxWidth: .infinity)
                }
                .modifier(TranslationProminentButtonModifier())
            }
        }
    }

    // MARK: - Unconfigured State

    private func unconfiguredView(reason: TranslationSessionController.UnconfiguredReason) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            ContentUnavailableView {
                Label(unconfiguredTitle(reason), systemImage: "key.slash")
            } description: {
                Text(unconfiguredDetail(reason))
            } actions: {
                Button {
                    openConfiguration()
                } label: {
                    Label("前往 CPA Quota 配置", systemImage: "arrow.up.forward.app")
                }
                .modifier(TranslationProminentButtonModifier())

                Button {
                    closeSheet()
                } label: {
                    Text("关闭")
                        .frame(minWidth: 88, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("关闭")

                if openURLFallbackVisible {
                    Text("当前应用无法直接跳转。请手动打开 CPA Quota，前往「AI 对话 › 对话设置 › 系统翻译」查看并完成配置。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions & Helpers

    private func openConfiguration() {
        if let url = URL(string: "cpaquota://chat-settings") {
            openURL(url) { accepted in
                if !accepted {
                    openURLFallbackVisible = true
                }
            }
        } else {
            openURLFallbackVisible = true
        }
    }

    private func beginEditingSource() {
        controller.beginEditing()
        context.expandSheet()
        isSourceFocused = true
    }

    private func cancelEdits() {
        dismissKeyboard()
        controller.cancelEditing()
    }

    private func commitEditsAndTranslate() {
        dismissKeyboard()
        guard controller.hasSendableEditedDraft else { return }
        controller.applyEditsAndTranslate()
    }

    private func insertDirectiveDelimiter() {
        let current = controller.sourceText
        let trimmedEnd = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard controller.parsedEditedDraft.customDirective == nil,
              !trimmedEnd.hasSuffix("//") else {
            return
        }
        if current.isEmpty || current.last?.isWhitespace == true {
            controller.sourceText += "//"
        } else {
            controller.sourceText += " //"
        }
    }

    private func dismissKeyboard() {
        isSourceFocused = false
    }

    private func stopSpeech() {
        #if canImport(AVFAudio)
        speechController.stop()
        #endif
    }

    private func closeSheet() {
        isSourceFocused = false
        stopSpeech()
        controller.stopStreaming()
        copyResetTask?.cancel()
        copyResetTask = nil
        context.finish(translation: nil)
    }

    private func handleTranslationSettingChange() {
        stopSpeech()
        userScrolledUp = false
    }

    private func colorSchemeOverride(for themeMode: String?) -> ColorScheme? {
        switch themeMode {
        case "dark":
            return .dark
        case "light":
            return .light
        default:
            return nil
        }
    }

    private func scrollToResultBottom(_ proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(Self.resultBottomAnchor, anchor: .bottom)
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                proxy.scrollTo(Self.resultBottomAnchor, anchor: .bottom)
            }
        }
    }

    private func handlePhaseTransition(
        from oldPhase: TranslationSessionController.Phase,
        to newPhase: TranslationSessionController.Phase
    ) {
        switch newPhase {
        case .streaming:
            if case .streaming = oldPhase {
                return
            }
            userScrolledUp = false
            stopSpeech()
        case .completed:
            if case .completed = oldPhase {
                return
            }
            AccessibilityNotification.Announcement("翻译已完成").post()
            #if canImport(UIKit)
            if case .streaming = oldPhase {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
            #endif
        case .failed(let failure, _):
            if case .failed = oldPhase {
                return
            }
            AccessibilityNotification.Announcement("翻译失败：\(failureMessage(failure))").post()
            #if canImport(UIKit)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
        case .stopped, .idle, .unconfigured:
            break
        }
    }

    private func triggerSelectionHaptic() {
        #if canImport(UIKit)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    private func copyResult() {
        let text = controller.currentResultText
        guard !text.isEmpty else { return }
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        copiedRecently = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedRecently = false
        }
    }

    private func unconfiguredTitle(_ reason: TranslationSessionController.UnconfiguredReason) -> String {
        switch reason {
        case .missingConfiguration: "尚未启用系统翻译共享"
        case .missingAPIKey: "未读取到 CPA 客户端 API Key"
        case .storageFailure: "无法读取钥匙串凭据"
        }
    }

    private func unconfiguredDetail(_ reason: TranslationSessionController.UnconfiguredReason) -> String {
        switch reason {
        case .missingConfiguration:
            "请先在 CPA Quota 连接并「记住」服务、选择客户端 API Key，再在「AI 对话 › 对话设置 › 系统翻译」查看就绪状态。"
        case .missingAPIKey:
            "请在 CPA Quota 的「AI 对话 › 对话设置」中选择并记住一把客户端 API Key。"
        case .storageFailure:
            "请解锁设备或确认主应用与翻译扩展具有相同的 Keychain Sharing 签名配置。"
        }
    }

    private func failureMessage(_ failure: TranslationFailure) -> String {
        switch failure {
        case .unauthorized:
            return "API Key 无效或未授权，请检查对话设置。"
        case .forbidden:
            return "当前 API Key 无权访问该模型。"
        case .modelUnavailable:
            return "所选翻译模型不可用，请在主应用重新选择。"
        case .rateLimited(let retryAfter):
            if let retryAfter, retryAfter > Date() {
                let seconds = max(1, Int(retryAfter.timeIntervalSinceNow.rounded(.up)))
                return "上游触发限流，请在约 \(seconds) 秒后重试。"
            }
            return "上游触发限流，请稍后重试。"
        case .upstream(let statusCode):
            return "翻译服务暂时异常（HTTP \(statusCode)），请稍后重试。"
        case .redirectRefused:
            return "翻译服务地址被重定向，已拒绝连接。请检查服务配置。"
        case .timeout:
            return "请求超时，请点按重试。"
        case .network:
            return "网络连接失败，请检查网络后重试。"
        case .streamInterrupted:
            return "传输中断，已保留已生成的内容。请点按重试。"
        case .truncated:
            return controller.canCopy
                ? "译文因长度或内容策略提前截断，可复制部分译文，不支持直接替换原文，请重试或分段翻译。"
                : "译文因长度或内容策略提前截断，未生成可复制内容，请重试或分段翻译。"
        case .invalidResponse:
            return "模型未返回有效译文，请重试或切换其他翻译模型。"
        case .cancelled:
            return "翻译已取消。"
        }
    }
}
