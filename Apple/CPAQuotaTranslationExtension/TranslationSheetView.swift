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

@available(iOS 18.4, *)
struct TranslationSheetView: View {
    private static let resultBottomAnchor = "translation.result.bottom"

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
    @FocusState private var isInstructionFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    private var palette: BrandPalette {
        BrandPalette(colorScheme: colorScheme, contrast: contrast)
    }

    var body: some View {
        let activePalette = palette
        ZStack {
            BrandCanvasBackground()
            VStack(spacing: 12) {
                headerBar(activePalette)
                if case .unconfigured(let reason) = controller.phase {
                    unconfiguredView(reason: reason, palette: activePalette)
                } else {
                    languageAndPresetControls(activePalette)
                    sourceCard(activePalette)
                    resultCard(activePalette)
                    actionBar(activePalette)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 14)
        }
        .preferredColorScheme(controller.configuration?.themeMode.preferredColorScheme)
        .tint(activePalette.actionTint)
        .brandPaletteEnvironment()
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

    private var shouldOfferSourceExpansion: Bool {
        controller.sourceText.count > 90
            || controller.sourceText.split(separator: "\n", omittingEmptySubsequences: false).count >= 3
    }

    // MARK: - Header

    private func headerBar(_ palette: BrandPalette) -> some View {
        HStack(spacing: 8) {
            Text("CPA 翻译")
                .font(QuotaTypography.brandTitle)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if let modelID = controller.configuration?.modelID {
                HStack(spacing: 6) {
                    Circle()
                        .fill(modelStatusColor(palette))
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(modelID)
                        .font(QuotaTypography.dataDetail)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.insetSurface, in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("当前模型 \(modelID)，\(modelLiveStateLabel)")
            }

            Button {
                closeSheet()
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 32, height: 32)
                    .background(palette.insetSurface, in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
    }

    // MARK: - Multi-Language Controls & Quick Presets

    private func languageAndPresetControls(_ palette: BrandPalette) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                sourceLanguageMenu(palette)

                Button {
                    triggerSelectionHaptic()
                    controller.swapLanguages()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 32, height: 32)
                        .background(palette.insetSurface, in: Circle())
                        .frame(minWidth: 38, minHeight: 38)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("交换源语言与目标语言")

                targetLanguageMenu(palette)

                Spacer(minLength: 2)

                styleModeMenu(palette)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(TranslationQuickPreset.builtInPresets) { preset in
                        let isActive = controller.activeQuickPresetID == preset.id
                        Button {
                            triggerSelectionHaptic()
                            controller.applyPreset(preset)
                        } label: {
                            Text(preset.title)
                                .font(.caption.weight(isActive ? .semibold : .medium))
                                .foregroundStyle(isActive ? palette.actionTint : palette.textSecondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .frame(minHeight: 30)
                                .background(
                                    isActive ? palette.accentSoft : palette.contentSurface,
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule()
                                        .strokeBorder(
                                            isActive ? palette.accent.opacity(0.65) : palette.trackBackground,
                                            lineWidth: isActive ? 1 : 0.75
                                        )
                                        .allowsHitTesting(false)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isActive ? [.isSelected] : [])
                    }
                }
                .padding(.vertical, 1)
            }
        }
        .disabled(controller.isEditingInput)
        .opacity(controller.isEditingInput ? 0.55 : 1)
    }

    private func sourceLanguageMenu(_ palette: BrandPalette) -> some View {
        Menu {
            Button {
                triggerSelectionHaptic()
                controller.selectSourceLanguage(.auto)
            } label: {
                menuSelectionLabel("自动检测", selected: controller.sourceLanguage == .auto)
            }

            Divider()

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
            languagePillLabel(controller.sourceLanguage.displayName, palette: palette)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("源语言：\(controller.sourceLanguage.displayName)")
    }

    private func targetLanguageMenu(_ palette: BrandPalette) -> some View {
        Menu {
            Button {
                triggerSelectionHaptic()
                controller.selectTargetLanguage(.smartZhEn)
            } label: {
                menuSelectionLabel("中⇄英智能", selected: controller.targetLanguage == .smartZhEn)
            }

            Divider()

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
            languagePillLabel(controller.targetLanguage.displayName, palette: palette)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("目标语言：\(controller.targetLanguage.displayName)")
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
            HStack(spacing: 4) {
                Image(systemName: controller.styleMode.symbolName)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
                Text(controller.styleMode.shortName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(isCustomStyle ? palette.actionTint : palette.textPrimary)
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(isCustomStyle ? palette.accentSoft : palette.contentSurface, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(
                        isCustomStyle ? palette.accent.opacity(0.6) : palette.trackBackground,
                        lineWidth: isCustomStyle ? 1 : 0.75
                    )
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("翻译风格：\(controller.styleMode.displayName)")
    }

    private func languagePillLabel(_ title: String, palette: BrandPalette) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.textMuted)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        .background(palette.contentSurface, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(
                    contrast == .increased ? palette.textSecondary : palette.trackBackground,
                    lineWidth: contrast == .increased ? 1 : 0.75
                )
                .allowsHitTesting(false)
        }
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

    // MARK: - Source Card

    private func sourceCard(_ palette: BrandPalette) -> some View {
        let isEditing = controller.isEditingInput
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(isEditing ? "编辑原文与附加要求" : "原文")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isEditing ? palette.actionTint : palette.textMuted)

                Spacer(minLength: 6)

                if !isEditing {
                    if shouldOfferSourceExpansion {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                isSourceExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(isSourceExpanded ? "收起" : "展开")
                                Image(systemName: isSourceExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 34)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isSourceExpanded ? "收起原文" : "展开全部原文")
                    }

                    Button {
                        beginEditingSource()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "pencil")
                                .font(.caption2.weight(.semibold))
                            Text("编辑")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(palette.actionTint)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.accentSoft, in: Capsule())
                        .frame(minWidth: 44, minHeight: 36)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("编辑原文与附加要求")
                }
            }

            Divider()
                .overlay(palette.trackBackground)

            if isEditing {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("输入或修改待翻译原文", text: $controller.sourceText, axis: .vertical)
                        .font(.body)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(2...6)
                        .focused($isSourceFocused)

                    Divider()
                        .overlay(palette.trackBackground)

                    HStack(spacing: 8) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                            .accessibilityHidden(true)

                        TextField(
                            "附加要求（可选，如：保留专业术语、更口语）",
                            text: $controller.customInstruction
                        )
                        .font(.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .focused($isInstructionFocused)
                        .submitLabel(.send)
                        .onSubmit {
                            commitEditsAndTranslate()
                        }

                        if !controller.customInstruction.isEmpty {
                            Button {
                                controller.customInstruction = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                                    .frame(minWidth: 32, minHeight: 32)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清空附加要求")
                        }
                    }
                }
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Button("收起") {
                            dismissKeyboard()
                        }

                        Spacer()

                        Button("应用并重译") {
                            commitEditsAndTranslate()
                        }
                        .fontWeight(.semibold)
                        .foregroundStyle(palette.actionTint)
                        .disabled(!controller.hasSendableSource)
                    }
                }
            } else {
                if controller.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("点按右上角「编辑」输入待翻译原文。")
                        .font(.subheadline)
                        .foregroundStyle(palette.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(controller.sourceText)
                        .font(.body)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(isSourceExpanded ? nil : 3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let directive = controller.activeDirective {
                    HStack(spacing: 6) {
                        Text("要求：\(directive)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.actionTint)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Button {
                            clearDirectiveAndRetranslate()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(palette.actionTint.opacity(0.85))
                                .frame(minWidth: 28, minHeight: 28)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除附加要求并重新翻译")
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 4)
                    .padding(.vertical, 2)
                    .background(palette.accentSoft, in: Capsule())
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(palette.contentSurface, in: shape)
        .overlay {
            shape.strokeBorder(
                isEditing ? palette.accent : (contrast == .increased ? palette.textSecondary : palette.trackBackground),
                lineWidth: isEditing ? 1.5 : (contrast == .increased ? 1 : 0.5)
            )
            .allowsHitTesting(false)
        }
    }

    // MARK: - Result Card

    private func resultCard(_ palette: BrandPalette) -> some View {
        let isEditing = controller.isEditingInput
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("译文")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textMuted)

                if controller.styleMode != .standard {
                    Text(controller.styleMode.displayName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.actionTint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(palette.accentSoft, in: Capsule())
                }

                Spacer(minLength: 6)

                #if canImport(AVFAudio)
                if controller.canCopy {
                    Button {
                        speechController.toggle(
                            text: controller.currentResultText,
                            localeIdentifier: controller.speechLocaleIdentifier
                        )
                    } label: {
                        Image(systemName: speechController.isSpeaking ? "stop.circle.fill" : "speaker.wave.2")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(speechController.isSpeaking ? palette.actionTint : palette.textSecondary)
                            .frame(minWidth: 36, minHeight: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(speechController.isSpeaking ? "停止朗读" : "朗读译文")
                }
                #endif

                statusBadge(palette)
            }

            Divider()
                .overlay(palette.trackBackground)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !controller.currentResultText.isEmpty {
                            Text(controller.currentResultText)
                                .font(isEditing ? .subheadline : .title3)
                                .foregroundStyle(palette.textPrimary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else if controller.isStreaming {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(controller.isThinkingOnly ? "模型正在思考，等待输出译文…" : "正在请求 CPA 模型…")
                                    .font(.subheadline)
                                    .foregroundStyle(palette.textSecondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6)
                        } else if case .idle = controller.phase {
                            Text("点按上方「编辑」输入待翻译内容。")
                                .font(.subheadline)
                                .foregroundStyle(palette.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if case .failed(let failure, _) = controller.phase {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(palette.statusError)
                                    .accessibilityHidden(true)
                                Text(failureMessage(failure))
                                    .font(.footnote)
                                    .foregroundStyle(palette.statusError)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(10)
                            .background(
                                palette.statusError.opacity(palette.isDark ? 0.16 : 0.10),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }

                        Color.clear
                            .frame(height: 1)
                            .id(Self.resultBottomAnchor)
                    }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6).onChanged { _ in
                        if controller.isStreaming {
                            userScrolledUp = true
                        }
                    }
                )
                .onChange(of: controller.currentResultText) { _, _ in
                    guard controller.isStreaming, !userScrolledUp else { return }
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
                                .foregroundStyle(palette.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule())
                                .overlay {
                                    Capsule()
                                        .strokeBorder(palette.trackBackground, lineWidth: 0.75)
                                        .allowsHitTesting(false)
                                }
                        }
                        .buttonStyle(.plain)
                        .padding(4)
                        .accessibilityLabel("滚动到最新译文")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(
            maxWidth: .infinity,
            minHeight: isEditing ? 76 : 120,
            maxHeight: isEditing ? 136 : .infinity
        )
        .quotaContentSurface(cornerRadius: 18)
    }

    @ViewBuilder
    private func statusBadge(_ palette: BrandPalette) -> some View {
        switch controller.phase {
        case .streaming:
            HStack(spacing: 5) {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(controller.isThinkingOnly ? "思考中…" : "流式生成中…")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.actionTint)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(controller.isThinkingOnly ? "状态：模型正在思考" : "状态：正在流式生成译文")
        case .completed:
            HStack(spacing: 5) {
                Circle()
                    .fill(palette.statusOK)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text("已完成")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.statusOK)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("状态：翻译已完成")
        case .stopped:
            HStack(spacing: 4) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(palette.statusWarn)
                    .accessibilityHidden(true)
                Text("已中断")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.statusWarn)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("状态：已中断生成")
        case .failed:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(palette.statusError)
                    .accessibilityHidden(true)
                Text("请求失败")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.statusError)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("状态：翻译请求失败")
        case .idle, .unconfigured:
            EmptyView()
        }
    }

    // MARK: - Strict State-Machine Action Bar

    private func actionBar(_ palette: BrandPalette) -> some View {
        NativeGlassActionGroup(spacing: 10) {
            HStack(spacing: 10) {
                if controller.isEditingInput {
                    Button {
                        cancelEdits()
                    } label: {
                        Text("取消")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaSecondaryButtonStyle()

                    Button {
                        commitEditsAndTranslate()
                    } label: {
                        Text("应用并重译")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaPrimaryButtonStyle()
                    .disabled(!controller.hasSendableSource)
                } else if controller.isStreaming {
                    Button {
                        controller.stopStreaming()
                    } label: {
                        Text("停止生成")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaSecondaryButtonStyle()

                    Button {} label: {
                        Text(context.allowsReplacement ? "替换原文" : "复制并关闭")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaPrimaryButtonStyle()
                    .disabled(true)
                } else if case .stopped = controller.phase {
                    Button {
                        copyResult()
                    } label: {
                        Text(copiedRecently ? "已复制" : "复制")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaSecondaryButtonStyle()
                    .disabled(!controller.canCopy)

                    Button {
                        controller.submitCurrentTranslation()
                    } label: {
                        Text("重新翻译")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaPrimaryButtonStyle()
                    .disabled(!controller.hasSendableSource)
                } else if case .failed = controller.phase {
                    if controller.canCopy {
                        Button {
                            copyResult()
                        } label: {
                            Text(copiedRecently ? "已复制" : "复制部分译文")
                                .frame(maxWidth: .infinity)
                        }
                        .quotaSecondaryButtonStyle()
                    }

                    Button {
                        controller.submitCurrentTranslation()
                    } label: {
                        Text("重试")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaPrimaryButtonStyle()
                    .disabled(!controller.hasSendableSource)
                } else {
                    Button {
                        copyResult()
                    } label: {
                        Text(copiedRecently ? "已复制" : "复制")
                            .frame(minWidth: 52)
                    }
                    .quotaSecondaryButtonStyle()
                    .disabled(!controller.canCopy)

                    Button {
                        controller.submitCurrentTranslation()
                    } label: {
                        Text("重译")
                            .frame(minWidth: 52)
                    }
                    .quotaSecondaryButtonStyle()
                    .disabled(!controller.hasSendableSource)

                    if context.allowsReplacement {
                        Button {
                            stopSpeech()
                            context.finish(translation: AttributedString(controller.currentResultText))
                        } label: {
                            Text("替换原文")
                                .frame(maxWidth: .infinity)
                        }
                        .quotaPrimaryButtonStyle()
                        .disabled(!controller.canReplace)
                    } else {
                        Button {
                            copyResult()
                            stopSpeech()
                            context.finish(translation: nil)
                        } label: {
                            Text("复制并关闭")
                                .frame(maxWidth: .infinity)
                        }
                        .quotaPrimaryButtonStyle()
                        .disabled(!controller.canCopy)
                    }
                }
            }
        }
    }

    // MARK: - Unconfigured State

    private func unconfiguredView(
        reason: TranslationSessionController.UnconfiguredReason,
        palette: BrandPalette
    ) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "key.slash")
                .font(.largeTitle)
                .foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            Text(unconfiguredTitle(reason))
                .font(QuotaTypography.brandHeadline)
                .foregroundStyle(palette.textPrimary)
            Text(unconfiguredDetail(reason))
                .font(.subheadline)
                .foregroundStyle(palette.textSecondary)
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
                    .frame(maxWidth: .infinity)
            }
            .quotaPrimaryButtonStyle()
            .padding(.top, 6)

            if openURLFallbackVisible {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(palette.actionTint)
                        .accessibilityHidden(true)
                    Text("当前应用无法直接跳转。请手动打开 CPA Quota，前往「AI 对话 › 对话设置 › 系统翻译」查看并完成配置。")
                        .font(.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(
                    palette.insetSurface,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .quotaContentSurface(cornerRadius: 20)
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
        guard controller.hasSendableSource else { return }
        controller.applyEditsAndTranslate()
    }

    private func clearDirectiveAndRetranslate() {
        controller.customInstruction = ""
        if controller.hasSendableSource {
            controller.submitCurrentTranslation()
        }
    }

    private func dismissKeyboard() {
        isSourceFocused = false
        isInstructionFocused = false
    }

    private func closeSheet() {
        dismissKeyboard()
        controller.stopStreaming()
        copyResetTask?.cancel()
        copyResetTask = nil
        stopSpeech()
        context.finish(translation: nil)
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

    private func modelStatusColor(_ palette: BrandPalette) -> Color {
        switch controller.phase {
        case .streaming: palette.accent
        case .completed, .idle: palette.statusOK
        case .stopped: palette.statusWarn
        case .failed, .unconfigured: palette.statusError
        }
    }

    private var modelLiveStateLabel: String {
        switch controller.phase {
        case .streaming: controller.isThinkingOnly ? "正在思考" : "正在生成"
        case .completed: "已完成"
        case .stopped: "已中断"
        case .failed: "请求失败"
        case .idle: "就绪"
        case .unconfigured: "未配置"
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
