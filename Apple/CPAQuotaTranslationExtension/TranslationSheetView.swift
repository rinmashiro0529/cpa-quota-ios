import SwiftUI
import Observation
import TranslationUIProvider
import CPAQuotaKit
import CPAQuotaDesign
import CPAQuotaChat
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
    private let onDidEnd: @Sendable () -> Void

    init(onDidEnd: @escaping @Sendable () -> Void) {
        self.onDidEnd = onDidEnd
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onDidEnd()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onDidEnd()
    }
}

@MainActor
@Observable
private final class TranslationSpeechController {
    private(set) var isSpeaking = false
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var delegateProxy: TranslationSpeechDelegateProxy?

    init() {
        let proxy = TranslationSpeechDelegateProxy { [weak self] in
            Task { @MainActor in
                guard let self, !self.synthesizer.isSpeaking else { return }
                self.isSpeaking = false
            }
        }
        self.delegateProxy = proxy
        self.synthesizer.delegate = proxy
    }

    func toggle(text: String, localeIdentifier: String) {
        if isSpeaking {
            stop()
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: localeIdentifier)
            ?? AVSpeechSynthesisVoice(language: Locale.current.identifier)
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }
}
#endif

private struct TranslationPillButtonStyle: ButtonStyle {
    let backgroundColor: Color
    let foregroundColor: Color
    let borderColor: Color?
    let fontWeight: Font.Weight
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        StyledBody(
            configuration: configuration,
            backgroundColor: backgroundColor,
            foregroundColor: foregroundColor,
            borderColor: borderColor,
            fontWeight: fontWeight,
            reduceMotion: reduceMotion
        )
    }

    private struct StyledBody: View {
        let configuration: Configuration
        let backgroundColor: Color
        let foregroundColor: Color
        let borderColor: Color?
        let fontWeight: Font.Weight
        let reduceMotion: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.body.weight(fontWeight))
                .foregroundStyle(isEnabled ? foregroundColor : foregroundColor.opacity(0.68))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    isEnabled ? backgroundColor : backgroundColor.opacity(0.42),
                    in: Capsule()
                )
                .overlay {
                    if let borderColor {
                        Capsule()
                            .strokeBorder(borderColor, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
                .opacity(configuration.isPressed ? 0.84 : 1)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
                .contentShape(Capsule())
        }
    }
}

@available(iOS 18.4, *)
struct TranslationSheetView: View {
    private static let resultTopAnchor = "translation.result.top"
    private static let resultBottomAnchor = "translation.result.bottom"
    private static let autoScrollThreshold = 220

    let contextBox: TranslationContextBox
    private var context: any TranslationUIProviderContext { contextBox.context }
    @State private var controller = TranslationSessionController()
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

    private var palette: BrandPalette {
        BrandPalette(colorScheme: colorScheme, contrast: contrast)
    }

    private var cardSurfaceColor: Color {
        #if canImport(UIKit)
        colorScheme == .dark ? Color.white.opacity(0.075) : Color(uiColor: .systemBackground)
        #else
        colorScheme == .dark ? Color.white.opacity(0.075) : Color.white
        #endif
    }

    private var secondaryPillBackground: Color {
        colorScheme == .dark ? Color.white.opacity(0.11) : Color.primary.opacity(0.08)
    }

    private func cardBorderColor(_ palette: BrandPalette, isEditing: Bool) -> Color {
        isEditing
            ? palette.actionTint
            : Color.primary.opacity(contrast == .increased ? 0.35 : (colorScheme == .dark ? 0.08 : 0.06))
    }

    var body: some View {
        let activePalette = palette
        VStack(spacing: 0) {
            if case .unconfigured(let reason) = controller.phase {
                unconfiguredView(reason: reason, palette: activePalette)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 12)
            } else {
                topControlRow(activePalette)

                if controller.isEditingInput {
                    editingCard(activePalette)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .padding(.bottom, 8)
                } else {
                    readOnlyScrollContent(activePalette)
                }

                if !controller.isEditingInput, case .failed(let failure, _) = controller.phase {
                    pinnedErrorBanner(failure: failure, palette: activePalette)
                        .padding(.horizontal, 16)
                        .padding(.bottom, shouldShowBottomActionBar ? 8 : 12)
                }

                if shouldShowBottomActionBar {
                    actionBar(activePalette)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .tint(activePalette.actionTint)
        .task(id: initialInputText) {
            stopSpeech()
            isSourceExpanded = false
            userScrolledUp = false
            openURLFallbackVisible = false
            await controller.loadAndStart(initialText: initialInputText)
        }
        .onChange(of: controller.phase) { oldPhase, newPhase in
            handlePhaseTransition(from: oldPhase, to: newPhase)
        }
        .onChange(of: controller.sourceLanguage) { _, _ in
            stopSpeech()
        }
        .onChange(of: controller.targetLanguage) { _, _ in
            stopSpeech()
        }
        .onChange(of: controller.styleMode) { _, _ in
            stopSpeech()
        }
        .onChange(of: controller.activeModelID) { _, _ in
            stopSpeech()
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

    // MARK: - Top Control Row

    private func topControlRow(_ palette: BrandPalette) -> some View {
        HStack(spacing: 6) {
            sourceLanguageMenu(palette)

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
            .buttonStyle(.plain)
            .accessibilityLabel("交换源语言与目标语言")

            targetLanguageMenu(palette)

            Spacer(minLength: 6)

            styleModeMenu(palette)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .disabled(controller.isEditingInput)
        .opacity(controller.isEditingInput ? 0.4 : 1)
    }

    private func sourceLanguageMenu(_ palette: BrandPalette) -> some View {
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
            languageMenuLabel(controller.sourceLanguage.displayName, palette: palette)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("源语言：\(controller.sourceLanguage.displayName)")
    }

    private func targetLanguageMenu(_ palette: BrandPalette) -> some View {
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
            languageMenuLabel(controller.targetLanguage.displayName, palette: palette)
        }
        .buttonStyle(.plain)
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

    private func languageMenuLabel(_ title: String, palette: BrandPalette) -> some View {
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

    private func styleModeMenu(_ palette: BrandPalette) -> some View {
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
        .buttonStyle(.plain)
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

    private func readOnlyScrollContent(_ palette: BrandPalette) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .frame(height: 1)
                        .id(Self.resultTopAnchor)

                    readOnlyCard(palette)

                    Color.clear
                        .frame(height: 1)
                        .id(Self.resultBottomAnchor)
                }
                .padding(.horizontal, 16)
                .padding(.top, 5)
                .padding(.bottom, 12)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 6).onChanged { _ in
                    if controller.isStreaming {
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
            .onChange(of: controller.phase) { oldPhase, newPhase in
                if case .streaming = oldPhase,
                   case .completed(let finalText) = newPhase,
                   !userScrolledUp,
                   finalText.count > Self.autoScrollThreshold {
                    scrollToResultTop(proxy)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if controller.isStreaming && userScrolledUp {
                    Button {
                        userScrolledUp = false
                        scrollToResultBottom(proxy)
                    } label: {
                        Label("跟随最新", systemImage: "arrow.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule())
                            .overlay {
                                Capsule()
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                                    .allowsHitTesting(false)
                            }
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 20)
                    .padding(.bottom, 16)
                    .accessibilityLabel("滚动到最新译文")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func readOnlyCard(_ palette: BrandPalette) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        return VStack(alignment: .leading, spacing: 0) {
            readOnlySourceSection(palette)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Divider()
                .opacity(0.55)
                .padding(.horizontal, 14)

            readOnlyTranslationBody(palette)
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 8)

            if controller.isStreaming {
                streamingUtilityRow
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            } else if shouldShowIdleUtilityRow {
                idleUtilityRow(palette)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(cardSurfaceColor, in: shape)
        .overlay {
            shape.strokeBorder(cardBorderColor(palette, isEditing: false), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func readOnlySourceSection(_ palette: BrandPalette) -> some View {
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
                .buttonStyle(.plain)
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
                    .buttonStyle(.plain)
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

    private func readOnlyTranslationBody(_ palette: BrandPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !controller.currentResultText.isEmpty {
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
    }

    private var streamingUtilityRow: some View {
        HStack {
            Spacer(minLength: 8)
            Button {
                controller.stopStreaming()
            } label: {
                Label("停止", systemImage: "stop.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("停止生成")
        }
    }

    private func idleUtilityRow(_ palette: BrandPalette) -> some View {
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
                .buttonStyle(.plain)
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
                .buttonStyle(.plain)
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
                .buttonStyle(.plain)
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
            .buttonStyle(.plain)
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

    private func editingCard(_ palette: BrandPalette) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        return VStack(alignment: .leading, spacing: 0) {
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
                        .foregroundStyle(palette.actionTint)
                        .accessibilityLabel("插入斜杠指令分隔符")

                        Spacer()

                        Button("收起") {
                            dismissKeyboard()
                        }

                        Button("完成") {
                            commitEditsAndTranslate()
                        }
                        .fontWeight(.semibold)
                        .foregroundStyle(palette.actionTint)
                        .disabled(!controller.hasSendableEditedDraft)
                    }
                }

                if let previewDirective = controller.parsedEditedDraft.customDirective {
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
                    .background(
                        palette.actionTint.opacity(colorScheme == .dark ? 0.16 : 0.10),
                        in: Capsule()
                    )
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()
                .opacity(0.55)
                .padding(.horizontal, 14)

            ScrollView {
                readOnlyTranslationBody(palette)
                    .padding(.horizontal, 14)
                    .padding(.top, 11)
                    .padding(.bottom, 12)
            }
            .opacity(0.4)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(cardSurfaceColor, in: shape)
        .overlay {
            shape.strokeBorder(cardBorderColor(palette, isEditing: true), lineWidth: 1.25)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Pinned Error Banner

    private func pinnedErrorBanner(failure: ChatFailure, palette: BrandPalette) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(palette.statusError)
                .accessibilityHidden(true)
            Text(failureMessage(failure))
                .font(.footnote)
                .foregroundStyle(palette.statusError)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("重试") {
                triggerSelectionHaptic()
                controller.submitCurrentTranslation()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(palette.actionTint)
            .buttonStyle(.plain)
            .disabled(!controller.hasSendableSource)
            .opacity(controller.hasSendableSource ? 1 : 0.45)
            .padding(.leading, 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            palette.statusError.opacity(colorScheme == .dark ? 0.16 : 0.10),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    // MARK: - Conditional Bottom Action Bar

    private func actionBar(_ palette: BrandPalette) -> some View {
        let primaryStyle = TranslationPillButtonStyle(
            backgroundColor: palette.accent,
            foregroundColor: Color.white,
            borderColor: nil,
            fontWeight: .semibold,
            reduceMotion: reduceMotion
        )
        let secondaryStyle = TranslationPillButtonStyle(
            backgroundColor: secondaryPillBackground,
            foregroundColor: Color.primary,
            borderColor: contrast == .increased ? Color.primary.opacity(0.35) : nil,
            fontWeight: .medium,
            reduceMotion: reduceMotion
        )

        return HStack(spacing: 10) {
            if controller.isEditingInput {
                Button("取消") {
                    cancelEdits()
                }
                .buttonStyle(secondaryStyle)

                Button("应用并重译") {
                    commitEditsAndTranslate()
                }
                .buttonStyle(primaryStyle)
                .disabled(!controller.hasSendableEditedDraft)
            } else if !controller.isStreaming && context.allowsReplacement && controller.canReplace {
                Button("替换原文") {
                    stopSpeech()
                    context.finish(translation: AttributedString(controller.currentResultText))
                }
                .buttonStyle(primaryStyle)
            }
        }
    }

    // MARK: - Unconfigured State

    private func unconfiguredView(
        reason: TranslationSessionController.UnconfiguredReason,
        palette: BrandPalette
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let primaryStyle = TranslationPillButtonStyle(
            backgroundColor: palette.accent,
            foregroundColor: Color.white,
            borderColor: nil,
            fontWeight: .semibold,
            reduceMotion: reduceMotion
        )

        return VStack(spacing: 14) {
            Spacer()
            Image(systemName: "key.slash")
                .font(.largeTitle)
                .foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            Text(unconfiguredTitle(reason))
                .font(.headline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
            Text(unconfiguredDetail(reason))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            Button {
                if let url = URL(string: "cpaquota://chat-settings") {
                    openURL(url) { accepted in
                        if !accepted {
                            openURLFallbackVisible = true
                        }
                    }
                } else {
                    openURLFallbackVisible = true
                }
            } label: {
                Label("前往 CPA Quota 配置", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(primaryStyle)
            .padding(.top, 6)

            if openURLFallbackVisible {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(palette.actionTint)
                        .accessibilityHidden(true)
                    Text("当前应用无法直接跳转。请手动打开 CPA Quota，前往「AI 对话 › 对话设置 › 系统翻译」查看并完成配置。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(
                    secondaryPillBackground,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(cardSurfaceColor, in: shape)
        .overlay {
            shape.strokeBorder(cardBorderColor(palette, isEditing: false), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Actions & Helpers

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

    private func scrollToResultBottom(_ proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(Self.resultBottomAnchor, anchor: .bottom)
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                proxy.scrollTo(Self.resultBottomAnchor, anchor: .bottom)
            }
        }
    }

    private func scrollToResultTop(_ proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(Self.resultTopAnchor, anchor: .top)
        } else {
            withAnimation(.easeOut(duration: 0.22)) {
                proxy.scrollTo(Self.resultTopAnchor, anchor: .top)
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

    private func failureMessage(_ failure: ChatFailure) -> String {
        switch failure {
        case .missingAPIKey, .unauthorized: "API Key 无效或未授权，请检查对话设置。"
        case .forbidden: "当前 API Key 无权访问该模型。"
        case .modelUnavailable, .missingModel: "所选翻译模型不可用，请在主应用重新选择。"
        case .rateLimited: "上游触发限流，请稍后重试。"
        case .timeout: "请求超时，请点按重试。"
        case .network, .streamInterrupted: "网络连接中断，请点按重试。"
        case .invalidResponse: "模型未返回有效译文，请重试或切换其他翻译模型。"
        default: "翻译请求未能完成，请重试。"
        }
    }
}
