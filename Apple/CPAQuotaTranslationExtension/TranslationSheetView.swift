import SwiftUI
import TranslationUIProvider
import CPAQuotaKit
import CPAQuotaDesign
import CPAQuotaChat
import CPAQuotaTranslation
#if canImport(UIKit)
import UIKit
#endif

@available(iOS 18.4, *)
struct TranslationSheetView: View {
    let contextBox: TranslationContextBox
    private var context: any TranslationUIProviderContext { contextBox.context }
    @State private var controller = TranslationSessionController()
    @State private var copiedRecently = false
    @State private var copyResetTask: Task<Void, Never>?
    @FocusState private var isSourceFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.openURL) private var openURL

    private var palette: BrandPalette {
        BrandPalette(colorScheme: colorScheme, contrast: contrast)
    }

    var body: some View {
        let activePalette = palette
        ZStack {
            BrandCanvasBackground()
            VStack(spacing: 14) {
                headerBar(activePalette)
                if case .unconfigured(let reason) = controller.phase {
                    unconfiguredView(reason: reason, palette: activePalette)
                } else {
                    sourceCard(activePalette)
                    resultCard(activePalette)
                    actionBar(activePalette)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 16)
        }
        .preferredColorScheme(controller.configuration?.themeMode.preferredColorScheme)
        .tint(activePalette.actionTint)
        .brandPaletteEnvironment()
        .task(id: initialInputText) {
            await controller.loadAndStart(initialText: initialInputText)
        }
        .onChange(of: isSourceFocused) { _, focused in
            if focused {
                controller.beginEditing()
                context.expandSheet()
            } else {
                controller.endEditing()
            }
        }
    }

    private var initialInputText: String {
        context.inputText.map { String($0.characters) } ?? ""
    }

    // MARK: - Header

    private func headerBar(_ palette: BrandPalette) -> some View {
        HStack(spacing: 10) {
            Text("CPA 翻译")
                .font(QuotaTypography.brandTitle)
                .foregroundStyle(palette.textPrimary)

            Spacer(minLength: 8)

            if let modelID = controller.configuration?.modelID {
                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.isStreaming ? palette.accent : palette.statusOK)
                        .frame(width: 7, height: 7)
                    Text(modelID)
                        .font(QuotaTypography.dataDetail)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.insetSurface, in: Capsule())
            }

            Button {
                controller.stopStreaming()
                context.finish(translation: nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .background(palette.insetSurface, in: Circle())
            .accessibilityLabel("关闭")
        }
    }

    // MARK: - Source Card

    private func sourceCard(_ palette: BrandPalette) -> some View {
        let parsed = controller.parsedInput
        let isFocused = isSourceFocused || controller.isEditingInput
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(isFocused ? "编辑原文与指令" : "原文")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isFocused ? palette.actionTint : palette.textMuted)

                Spacer(minLength: 6)

                if let directive = parsed.customDirective {
                    Text("指令：\(directive)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.actionTint)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(palette.accentSoft, in: Capsule())
                } else {
                    Text("点按编辑 · 支持 //指令")
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                }
            }

            Divider()
                .overlay(palette.trackBackground)

            TextField("输入待翻译文本，可在末尾追加 //自定义要求", text: $controller.draftInput, axis: .vertical)
                .font(.body)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1...5)
                .focused($isSourceFocused)
                .submitLabel(.send)
                .onSubmit {
                    isSourceFocused = false
                    controller.submitCurrentDraft()
                }
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Button("// 指令") {
                            appendDirectivePrefix()
                        }
                        .font(QuotaTypography.dataDetail.weight(.semibold))
                        .foregroundStyle(palette.actionTint)

                        Spacer()

                        Button("收起") {
                            isSourceFocused = false
                        }

                        Button("发送") {
                            isSourceFocused = false
                            controller.submitCurrentDraft()
                        }
                        .fontWeight(.semibold)
                        .foregroundStyle(palette.actionTint)
                        .disabled(!parsed.hasSendableSource)
                    }
                }

            if isFocused {
                Text("支持在末尾输入 //翻译到日语、//更正式 等自定义要求")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
            }
        }
        .padding(14)
        .background(palette.contentSurface, in: shape)
        .overlay {
            shape.strokeBorder(
                isFocused ? palette.accent : (contrast == .increased ? palette.textSecondary : palette.trackBackground),
                lineWidth: isFocused ? 1.5 : (contrast == .increased ? 1 : 0.5)
            )
            .allowsHitTesting(false)
        }
    }

    // MARK: - Result Card

    private func resultCard(_ palette: BrandPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("译文")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
                Spacer()
                statusBadge(palette)
            }

            Divider()
                .overlay(palette.trackBackground)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !controller.currentResultText.isEmpty {
                        Text(controller.currentResultText)
                            .font(.title3)
                            .foregroundStyle(palette.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if controller.isStreaming {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在请求 CPA 模型…")
                                .font(.subheadline)
                                .foregroundStyle(palette.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                    } else if case .idle = controller.phase {
                        Text("输入待翻译内容后点击发送。")
                            .font(.subheadline)
                            .foregroundStyle(palette.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if case .failed(let failure, _) = controller.phase {
                        Label(failureMessage(failure), systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(palette.statusError)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let directive = controller.activeDirective, !directive.isEmpty {
                Text("已按自定义要求「\(directive)」覆盖默认规则")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
            } else {
                Text("点按上方原文可随时打断并修改，支持追加 //指令")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .quotaContentSurface(cornerRadius: 20)
    }

    @ViewBuilder
    private func statusBadge(_ palette: BrandPalette) -> some View {
        switch controller.phase {
        case .streaming:
            HStack(spacing: 5) {
                Circle().fill(palette.accent).frame(width: 6, height: 6)
                Text("流式生成中…")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.actionTint)
            }
        case .completed:
            HStack(spacing: 5) {
                Circle().fill(palette.statusOK).frame(width: 6, height: 6)
                Text("已完成")
                    .font(.caption2)
                    .foregroundStyle(palette.statusOK)
            }
        case .stopped:
            Text("已中断")
                .font(.caption2)
                .foregroundStyle(palette.statusWarn)
        case .failed:
            Text("请求失败")
                .font(.caption2)
                .foregroundStyle(palette.statusError)
        case .idle, .unconfigured:
            EmptyView()
        }
    }

    // MARK: - Action Bar

    private func actionBar(_ palette: BrandPalette) -> some View {
        NativeGlassActionGroup(spacing: 10) {
            HStack(spacing: 10) {
                if controller.isStreaming {
                    Button {
                        controller.stopStreaming()
                    } label: {
                        Text("停止生成")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaSecondaryButtonStyle()

                    Button {
                        isSourceFocused = false
                        controller.submitCurrentDraft()
                    } label: {
                        Text("重新发送")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaPrimaryButtonStyle()
                    .disabled(!controller.parsedInput.hasSendableSource)
                } else if isSourceFocused {
                    Button {
                        isSourceFocused = false
                    } label: {
                        Text("取消编辑")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaSecondaryButtonStyle()

                    Button {
                        isSourceFocused = false
                        controller.submitCurrentDraft()
                    } label: {
                        Text("按新内容重新发送")
                            .frame(maxWidth: .infinity)
                    }
                    .quotaPrimaryButtonStyle()
                    .disabled(!controller.parsedInput.hasSendableSource)
                } else {
                    Button {
                        copyResult()
                    } label: {
                        Text(copiedRecently ? "已复制" : "复制")
                            .frame(minWidth: 56)
                    }
                    .quotaSecondaryButtonStyle()
                    .disabled(!controller.canCopyOrReplace)

                    Button {
                        controller.submitCurrentDraft()
                    } label: {
                        Text("重译")
                            .frame(minWidth: 56)
                    }
                    .quotaSecondaryButtonStyle()
                    .disabled(!controller.parsedInput.hasSendableSource)

                    if context.allowsReplacement {
                        Button {
                            let text = controller.currentResultText
                            context.finish(translation: text.isEmpty ? nil : AttributedString(text))
                        } label: {
                            Text("替换原文")
                                .frame(maxWidth: .infinity)
                        }
                        .quotaPrimaryButtonStyle()
                        .disabled(!controller.canCopyOrReplace)
                    } else {
                        Button {
                            copyResult()
                            context.finish(translation: nil)
                        } label: {
                            Text("复制并关闭")
                                .frame(maxWidth: .infinity)
                        }
                        .quotaPrimaryButtonStyle()
                        .disabled(!controller.canCopyOrReplace)
                    }
                }
            }
        }
    }

    // MARK: - Unconfigured State

    private func unconfiguredView(reason: TranslationSessionController.UnconfiguredReason, palette: BrandPalette) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "key.slash")
                .font(.largeTitle)
                .foregroundStyle(palette.accent)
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
                    openURL(url)
                }
            } label: {
                Label("前往 CPA Quota 配置", systemImage: "arrow.up.forward.app")
                    .frame(maxWidth: .infinity)
            }
            .quotaPrimaryButtonStyle()
            .padding(.top, 6)
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .quotaContentSurface(cornerRadius: 20)
    }

    private func appendDirectivePrefix() {
        let trimmed = controller.draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            controller.draftInput = "//"
        } else if controller.draftInput.hasSuffix(" //") || controller.draftInput.hasSuffix("//") {
            return
        } else if controller.draftInput.last?.isWhitespace == true {
            controller.draftInput += "//"
        } else {
            controller.draftInput += " //"
        }
    }

    private func copyResult() {
        let text = controller.currentResultText
        guard !text.isEmpty else { return }
        #if canImport(UIKit)
        UIPasteboard.general.string = text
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
            "请先在 CPA Quota 连接服务并选择 AI 对话模型，再在「AI 对话 › 对话设置 › 系统翻译」确认已开启共享。"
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
        case .timeout: "请求超时，请点按重译。"
        case .network, .streamInterrupted: "网络连接中断，请点按重译。"
        default: "翻译请求未能完成，请重试。"
        }
    }
}
