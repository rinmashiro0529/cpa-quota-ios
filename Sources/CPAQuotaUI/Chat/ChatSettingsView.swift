#if canImport(SwiftUI)
import SwiftUI
import CPAQuotaKit
import CPAQuotaChat
import CPAQuotaTranslation
#if os(iOS)
import UIKit
#endif

/// Workspace-wide chat settings: credential, default model, system translation, rules, memory, skills, search and notifications.
struct ChatSettingsView: View {
    @Bindable var chat: ChatWorkspaceModel
    var session: CPAQuotaSession? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.brandPalette) private var palette
    @State private var manualKeyDraft = ""
    @State private var manualKeyRejected = false
    @State private var searchKeyDraft = ""
    @State private var searchKeyStatus: ChatSearchKeyStatus?
    @State private var searchKeyRejected = false
    @State private var searchKeyRemovalFailed = false
    @State private var notificationStatus: ChatNotificationAuthorization?
    @State private var isConfirmingDeleteAll = false
    @State private var isDeletingAll = false
    @State private var deleteAllFailed = false
    @State private var savedTranslationPreferences: TranslationUserPreferences? = nil
    @State private var preferenceResetFailed = false
    @State private var hasSharedKeychainGroup: Bool? = nil
    @State private var isPresentingTranslationSandbox = false

    var body: some View {
        Form {
            credentialSection(palette)
            modelSection(palette)
            if #available(iOS 18.4, *) {
                systemTranslationSection(palette)
            }

            Section {
                if chat.settingsLoadFailed {
                    ChatStorageWarningRow(
                        message: "偏好设置读取失败，已暂时停用记忆附加，请重试读取。",
                        retryTitle: "重试读取设置",
                        retryAction: { await chat.retryLoadMetadata() }
                    )
                }
                if chat.unsavedSettings {
                    ChatStorageWarningRow(
                        message: "偏好设置未能保存到本机，重启后可能恢复旧状态。",
                        retryTitle: "重试保存设置",
                        retryAction: { _ = await chat.retrySaveSettings() }
                    )
                }
                NavigationLink {
                    ChatTextEditorView(
                        title: "全局规则",
                        text: $chat.settings.globalInstructions,
                        footer: "对所有对话生效，例如回答语言、格式偏好或身份设定。"
                    )
                } label: {
                    LabeledContent("全局规则", value: chat.settings.globalInstructions.isEmpty ? "未设置" : "已设置")
                }
                Toggle("使用记忆", isOn: $chat.settings.isMemoryEnabled)
                NavigationLink {
                    ChatMemoryListView(chat: chat)
                } label: {
                    LabeledContent("管理记忆", value: "\(chat.memories.count) 条")
                }
                NavigationLink {
                    ChatSkillListView(chat: chat)
                } label: {
                    LabeledContent("斜杠技能", value: "\(chat.skills.count) 个")
                }
            } header: {
                Text("规则、记忆与技能")
            } footer: {
                Text("发送时依次附加全局规则、记忆和本对话设定。全局规则与记忆作用于所有已连接的 CPA 服务；切换服务时如不希望附带，可先关闭“使用记忆”。")
            }
            .listRowBackground(palette.contentSurface)

            searchSection(palette)

            Section {
                // Shown as on only when the system will actually deliver the notification.
                Toggle("后台完成时通知", isOn: Binding(
                    get: { chat.settings.notifiesOnBackgroundCompletion && notificationStatus == .authorized },
                    set: { enabled in
                        chat.settings.notifiesOnBackgroundCompletion = enabled
                        guard enabled, notificationStatus != .authorized else { return }
                        Task { await requestNotificationAuthorization() }
                    }
                ))
                .disabled(notificationStatus == .denied)
                switch notificationStatus {
                case .notDetermined:
                    Button {
                        Task { await requestNotificationAuthorization() }
                    } label: {
                        Label("允许系统通知", systemImage: "bell.badge")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("chat.notifications.request")
                case .denied:
                    Label("系统未允许通知，可在“设置”中为 CPA Quota 开启。", systemImage: "bell.slash")
                        .font(.footnote)
                        .foregroundStyle(palette.textSecondary)
                    #if os(iOS)
                    if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        Link(destination: settingsURL) {
                            Label("前往系统设置", systemImage: "gear")
                                .frame(minHeight: 44)
                        }
                    }
                    #endif
                default:
                    EmptyView()
                }
                Toggle("自动生成对话标题", isOn: $chat.settings.generatesTitles)
            } header: {
                Text("通知与标题")
            } footer: {
                Text("离开应用后，系统通常只允许继续生成约 30 秒；超时会保存已生成的内容并标记为中断。通知只提示回复已完成，不显示对话标题或消息内容。自动标题会额外发送一次简短请求。")
            }
            .listRowBackground(palette.contentSurface)

            Section {
                if deleteAllFailed || chat.deleteAllStateUnknown {
                    Label(chat.deleteAllStateUnknown
                          ? "删除全部对话失败，且未能确认本机是否仍有剩余记录。请重试。"
                          : "部分对话未能从本机删除，列表中保留的就是仍然存在的记录。可以重试。",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(palette.statusWarn)
                        .accessibilityIdentifier("chat.deleteAll.failed")
                }
                Button(role: .destructive) {
                    isConfirmingDeleteAll = true
                } label: {
                    Label((deleteAllFailed || chat.deleteAllStateUnknown) ? "重试删除全部对话" : "删除全部对话", systemImage: "trash")
                        .frame(minHeight: 44)
                }
                .disabled((chat.conversationSummaries.isEmpty && !deleteAllFailed && !chat.deleteAllStateUnknown) || isDeletingAll)
            } footer: {
                Text("对话、记忆、技能与附件保存在本机；发送消息时内容会传给当前连接的 CPA 服务，开启联网搜索时消息正文还会发往所选第三方搜索服务。")
            }
            .listRowBackground(palette.contentSurface)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(BrandCanvasBackground())
        .navigationTitle("对话设置")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        .confirmationDialog("删除全部对话？", isPresented: $isConfirmingDeleteAll, titleVisibility: .visible) {
            Button("删除全部", role: .destructive) {
                isDeletingAll = true
                Task {
                    deleteAllFailed = !(await chat.deleteAllConversations())
                    isDeletingAll = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将移除本机保存的全部对话记录，记忆与技能保留。")
        }
        .task(id: chat.settings.searchProvider) { await refreshSearchKeyState() }
        .task { notificationStatus = await chat.notificationAuthorizationStatus() }
        .onChange(of: chat.settings.searchProvider) { _, _ in
            // A draft typed for one service must never be saved under another.
            searchKeyDraft = ""
            searchKeyRejected = false
            searchKeyRemovalFailed = false
        }
        .onChange(of: chat.server) { _, _ in
            manualKeyDraft = ""
            manualKeyRejected = false
        }
        .task {
            refreshSavedTranslationPreferences()
        }
        #if os(iOS)
        .task {
            guard hasSharedKeychainGroup == nil else { return }
            hasSharedKeychainGroup = await Task.detached(priority: .utility) {
                CPAQuotaSharedStorage.hasResolvedSharedKeychainGroup()
            }.value
        }
        #endif
        .onChange(of: isPresentingTranslationSandbox) { _, presented in
            if !presented {
                refreshSavedTranslationPreferences()
            }
        }
        .sheet(isPresented: $isPresentingTranslationSandbox) {
            NavigationStack {
                InAppTranslationSandboxSheet(
                    configStore: session?.sharedTranslationConfigStore ?? SharedTranslationConfigurationStore(),
                    readiness: session?.systemTranslationReadiness
                )
            }
            .brandPaletteEnvironment()
            .tint(palette.actionTint)
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: System Translation

    @available(iOS 18.4, *)
    private func systemTranslationSection(_ palette: BrandPalette) -> some View {
        Section {
            Toggle("启用系统翻译共享", isOn: $chat.settings.isSystemTranslationEnabled)

            if let readiness = session?.systemTranslationReadiness {
                systemTranslationReadinessBlock(readiness, palette: palette)
            }

            if chat.settings.isSystemTranslationEnabled {
                Picker(
                    "翻译模型",
                    selection: Binding(
                        get: { chat.configuredTranslationModelID },
                        set: { chat.setTranslationModelID($0) }
                    )
                ) {
                    Text("跟随 AI 对话默认模型").tag(String?.none)
                    if let custom = chat.configuredTranslationModelID,
                       !chat.models.contains(where: { $0.id == custom }) {
                        Text("\(custom)（当前服务不可用，将回退默认）").tag(Optional(custom))
                    }
                    ForEach(chat.models) { model in
                        Text(model.id).tag(Optional(model.id))
                    }
                }
                #if os(iOS)
                .pickerStyle(.navigationLink)
                #else
                .pickerStyle(.menu)
                #endif

                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("默认语言与风格")
                            .foregroundStyle(palette.textPrimary)
                        Text(savedTranslationPreferenceSummary)
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                        if preferenceResetFailed {
                            Text("恢复默认失败，请稍后重试。")
                                .font(.caption)
                                .foregroundStyle(palette.statusError)
                        }
                    }
                    Spacer(minLength: 8)
                    Button("恢复默认") {
                        resetSavedTranslationPreferences()
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(hasCustomTranslationPreferences ? palette.actionTint : palette.textMuted)
                    .buttonStyle(.borderless)
                    .disabled(!hasCustomTranslationPreferences)
                }
                .padding(.vertical, 2)

                NavigationLink {
                    ChatTextEditorView(
                        title: "默认翻译要求",
                        text: Binding(
                            get: {
                                let value = chat.settings.translationDefaultInstruction ?? ""
                                return value.isEmpty ? TranslationPromptBuilder.defaultBaseInstruction : value
                            },
                            set: { updated in
                                let trimmed = updated.trimmingCharacters(in: .whitespacesAndNewlines)
                                chat.settings.translationDefaultInstruction =
                                    trimmed.isEmpty || trimmed == TranslationPromptBuilder.defaultBaseInstruction ? nil : trimmed
                            }
                        ),
                        footer: "当系统翻译小窗使用「自动检测 → 中⇄英智能 · 标准」且未附带额外要求时，将使用此基础规则；若切换了具体语言、风格模式，或在手动编辑/试翻时于最后一行末尾新增 //要求（如 //翻译成日文），将优先遵循当前要求；原文中已有的 // 注释不会被当作要求。"
                    )
                } label: {
                    LabeledContent(
                        "默认翻译要求",
                        value: (chat.settings.translationDefaultInstruction?.isEmpty == false) ? "已自定义" : "默认"
                    )
                }

                Button {
                    isPresentingTranslationSandbox = true
                } label: {
                    Label("立即试翻（验证扩展配置）", systemImage: "sparkles")
                        .frame(minHeight: 44)
                }

                #if os(iOS)
                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    Link(destination: settingsURL) {
                        Label("打开 CPA Quota 系统设置", systemImage: "gear")
                            .frame(minHeight: 44)
                    }
                }
                #endif
            }
        } header: {
            Text("系统翻译（iOS 18.4+）")
        } footer: {
            Text("复用当前已记住的 CPA 端点与客户端 API Key（不共享管理密钥，且系统翻译自动关闭推理模式以提速）。前往系统「设置 › App › 默认 App › 翻译」选择 CPA Quota 后，在任意 App 选中文本点「翻译」即可呼出，小窗内支持 22 种语言、风格切换、编辑原文时在最后一行末尾新增 //要求 与朗读。")
        }
        .listRowBackground(palette.contentSurface)
    }

    @available(iOS 18.4, *)
    private func systemTranslationReadinessBlock(
        _ readiness: CPAQuotaSession.SystemTranslationReadiness,
        palette: BrandPalette
    ) -> some View {
        let badgeColor: Color = readiness.isReady
            ? palette.statusOK
            : (readiness.isEnabled ? palette.statusError : palette.statusWarn)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("扩展就绪诊断")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer(minLength: 6)
                Label(
                    readiness.isReady ? "已就绪" : "尚未就绪",
                    systemImage: readiness.isReady ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(badgeColor.opacity(palette.isDark ? 0.18 : 0.12), in: Capsule())
            }

            if let blockingReason = readiness.blockingReason, !blockingReason.isEmpty {
                Text(blockingReason)
                    .font(.footnote)
                    .foregroundStyle(badgeColor)
            }

            VStack(alignment: .leading, spacing: 6) {
                readinessStatusRow(
                    title: "连接已记住",
                    isOK: readiness.isConnectionRemembered,
                    detail: readiness.isConnectionRemembered ? "已记住" : "未记住",
                    palette: palette
                )

                readinessStatusRow(
                    title: "客户端 API Key",
                    isOK: readiness.isAPIKeyReady,
                    detail: readiness.isAPIKeyReady ? "已就绪" : "未就绪",
                    palette: palette
                )

                VStack(alignment: .leading, spacing: 3) {
                    readinessStatusRow(
                        title: "当前生效翻译模型",
                        isOK: readiness.isModelReady,
                        detail: readiness.effectiveModelID ?? "未解析",
                        monospacedDetail: readiness.effectiveModelID != nil,
                        palette: palette
                    )
                    if readiness.isCustomModelFallbackActive {
                        Text("已选自定义翻译模型在当前服务不可用，已回退默认模型。")
                            .font(.caption)
                            .foregroundStyle(palette.statusWarn)
                            .padding(.leading, 22)
                    }
                    if readiness.isSyncFailed,
                       let syncedModel = readiness.syncedModelID,
                       let selectedModel = chat.resolvedTranslationModel?.id,
                       syncedModel != selectedModel {
                        Text("扩展磁盘仍使用 \(syncedModel)，所选模型 \(selectedModel) 尚未生效。")
                            .font(.caption)
                            .foregroundStyle(palette.statusError)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 22)
                    }
                }

                HStack(spacing: 8) {
                    Image(systemName: readiness.isSyncFailed
                        ? "xmark.circle.fill"
                        : (readiness.isSyncedForCurrentServer ? "checkmark.circle.fill" : "exclamationmark.circle.fill"))
                        .font(.footnote)
                        .foregroundStyle(readiness.isSyncFailed
                            ? palette.statusError
                            : (readiness.isSyncedForCurrentServer ? palette.statusOK : palette.statusWarn))
                        .accessibilityHidden(true)
                    Text("配置已同步至系统扩展")
                        .font(.footnote)
                        .foregroundStyle(palette.textSecondary)
                    Spacer(minLength: 8)
                    if readiness.isSyncFailed {
                        Text("同步失败")
                            .font(.caption)
                            .foregroundStyle(palette.statusError)
                    } else if readiness.isSyncedForCurrentServer {
                        if let syncedAt = readiness.syncedAt {
                            HStack(spacing: 4) {
                                Text("已同步")
                                Text("·")
                                Text(syncedAt, format: .relative(presentation: .named))
                            }
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                        } else {
                            Text("已同步")
                                .font(.caption)
                                .foregroundStyle(palette.textMuted)
                        }
                    } else {
                        Text("未同步")
                            .font(.caption)
                            .foregroundStyle(palette.statusWarn)
                    }
                }

                if readiness.isSyncFailed {
                    Button {
                        session?.synchronizeTranslationConfiguration()
                    } label: {
                        Label("重试同步", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(palette.actionTint)
                    .padding(.leading, 22)
                }
            }
            .padding(.top, 2)

            #if os(iOS)
            if hasSharedKeychainGroup == false {
                Label(
                    "当前为未签名或模拟器构建，系统无法在主应用与翻译扩展间共享钥匙串凭据。",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(palette.textMuted)
                .padding(.top, 2)
            }
            #endif
        }
        .padding(.vertical, 4)
    }

    private func readinessStatusRow(
        title: String,
        isOK: Bool,
        detail: String,
        monospacedDetail: Bool = false,
        palette: BrandPalette
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isOK ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(isOK ? palette.statusOK : palette.statusWarn)
                .accessibilityHidden(true)
            Text(title)
                .font(.footnote)
                .foregroundStyle(palette.textSecondary)
            Spacer(minLength: 8)
            Text(detail)
                .font(monospacedDetail ? .caption.monospaced() : .caption)
                .foregroundStyle(isOK ? palette.textMuted : palette.statusWarn)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var savedTranslationPreferenceSummary: String {
        let prefs = savedTranslationPreferences ?? .default
        let summary = "\(prefs.source.displayName) → \(prefs.target.displayName) · \(prefs.style.shortName)"
        guard let modelID = prefs.selectedModelID else { return summary }
        let currentServerID = chat.server?.identifier
        let currentBaseModelID = chat.resolvedTranslationModel?.id ?? session?.systemTranslationReadiness.syncedModelID
        let isOverrideStale: Bool = {
            if let currentServerID, prefs.selectedModelServerID != currentServerID {
                return true
            }
            if let currentBaseModelID, prefs.baseConfigModelID != currentBaseModelID {
                return true
            }
            if !chat.models.isEmpty, !chat.models.contains(where: { $0.id == modelID }) {
                return true
            }
            return false
        }()
        return summary + (isOverrideStale ? " · 模型：\(modelID)（已失效）" : " · 模型：\(modelID)")
    }

    private var hasCustomTranslationPreferences: Bool {
        guard let prefs = savedTranslationPreferences else { return false }
        return prefs.source != .auto || prefs.target != .smartZhEn || prefs.style != .standard
            || prefs.selectedModelID != nil
    }

    private func refreshSavedTranslationPreferences() {
        savedTranslationPreferences = SharedTranslationPreferencesStore().read()
    }

    private func resetSavedTranslationPreferences() {
        do {
            try SharedTranslationPreferencesStore().clear()
            savedTranslationPreferences = nil
            preferenceResetFailed = false
        } catch {
            preferenceResetFailed = true
        }
    }

    // MARK: Credential

    private func credentialSection(_ palette: BrandPalette) -> some View {
        Section {
            ChatCredentialStatusRow(chat: chat)
            if chat.keyRemovalFailed {
                Label("未能移除保存的 Key。请重试。", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(palette.statusWarn)
            }

            if !chat.discoveredKeys.isEmpty {
                ForEach(chat.discoveredKeys, id: \.self) { key in
                    Button {
                        Task { await chat.selectKey(key) }
                    } label: {
                        HStack {
                            Label(key.hint, systemImage: "key")
                                .font(QuotaTypography.dataDetail)
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            if isSelected(key) {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(palette.actionTint)
                                    .accessibilityLabel("当前使用")
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("chat.key.option")
                }
            }

            Button {
                Task { await chat.discoverKeys() }
            } label: {
                Label(chat.isDiscoveringKeys ? "正在读取" : "从 CPA 读取可用 Key", systemImage: "arrow.down.circle")
                    .frame(minHeight: 44)
            }
            .disabled(chat.server == nil || chat.isDiscoveringKeys)
            .accessibilityIdentifier("chat.key.discover")

            SecureField("手动填写客户端 API Key", text: $manualKeyDraft)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .accessibilityIdentifier("chat.key.manual")
            if manualKeyRejected {
                Label("Key 不能为空，也不能包含换行等控制字符。", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(palette.statusWarn)
            }
            Button {
                let input = manualKeyDraft
                let server = chat.server
                manualKeyRejected = CPAClientAPIKey(input) == nil
                guard !manualKeyRejected else { return }
                Task {
                    guard chat.server == server else { return }
                    if await chat.useManualKey(input), chat.server == server, manualKeyDraft == input {
                        manualKeyDraft = ""
                    }
                }
            } label: {
                Label("使用手动填写的 Key", systemImage: "checkmark.circle")
                    .frame(minHeight: 44)
            }
            .disabled(chat.server == nil || manualKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if isCredentialReady || (chat.keyRemovalFailed && chat.credentialState != .loading) {
                Button(role: .destructive) {
                    let server = chat.server
                    Task {
                        guard chat.server == server else { return }
                        await chat.removeStoredKey()
                    }
                } label: {
                    Label(chat.persistsKey ? "移除本机保存的 Key" : "停止使用此 Key", systemImage: "trash")
                        .frame(minHeight: 44)
                }
            }
        } header: {
            Text("API Key")
        } footer: {
            Text(chat.persistsKey
                 ? "读取 Key 列表使用已保存的 CPA 管理密钥；对话请求只使用所选的客户端 API Key。所选 Key 存入仅限本设备的系统钥匙串，界面只显示末尾 4 位。"
                 : "当前连接未记住，所选的客户端 API Key 只保留到断开连接，不写入系统钥匙串；界面只显示末尾 4 位。")
        }
        .listRowBackground(palette.contentSurface)
    }

    private func isSelected(_ key: CPAClientAPIKey) -> Bool {
        if case .ready(let hint, let isManual) = chat.credentialState { return !isManual && hint == key.hint }
        return false
    }

    // MARK: Models

    private func modelSection(_ palette: BrandPalette) -> some View {
        Section {
            Picker("新对话模型", selection: $chat.settings.newConversationModelStrategy) {
                Text("沿用上次选择").tag(ChatModelStrategy.mostRecent)
                Text("固定指定模型").tag(ChatModelStrategy.fixed)
            }
            if chat.settings.newConversationModelStrategy == .fixed {
                Picker("固定模型", selection: $chat.settings.defaultModelID) {
                    Text("列表中的第一个").tag(String?.none)
                    ForEach(chat.models) { model in
                        Text(model.id).tag(Optional(model.id))
                    }
                }
                #if os(iOS)
                .pickerStyle(.navigationLink)
                #else
                .pickerStyle(.menu)
                #endif
            }
            switch chat.modelListState {
            case .idle:
                EmptyView()
            case .loading:
                ProgressView("正在读取模型列表")
            case .loaded:
                QuotaLabeledValue(title: "可用模型", value: "\(chat.models.count) 个")
            case .failed(let failure):
                ChatFailureNotice(failure: failure)
            }
            Button {
                Task { await chat.refreshModels() }
            } label: {
                Label("刷新模型列表", systemImage: "arrow.clockwise")
                    .frame(minHeight: 44)
            }
            .disabled(!isCredentialReady || chat.modelListState == .loading)
        } header: {
            Text("模型")
        } footer: {
            Text("模型列表来自 CPA 的 /v1/models，取决于服务端配置的账号与别名。")
        }
        .listRowBackground(palette.contentSurface)
    }

    private var isCredentialReady: Bool {
        if case .ready = chat.credentialState { return true }
        return false
    }

    // MARK: Search

    private func searchSection(_ palette: BrandPalette) -> some View {
        Section {
            Picker("搜索服务", selection: $chat.settings.searchProvider) {
                Text("不使用").tag(ChatSearchProvider?.none)
                ForEach(ChatSearchProvider.allCases) { provider in
                    Text(provider.displayName).tag(Optional(provider))
                }
            }
            if let provider = chat.settings.searchProvider {
                QuotaLabeledValue(
                    title: "\(provider.displayName) Key",
                    value: searchKeyStatusLabel,
                    monospaced: false
                )
                if searchKeyRemovalFailed {
                    Label("未能移除保存的搜索 Key，旧 Key 可能仍然生效，请重试。", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(palette.statusWarn)
                } else if searchKeyStatus == .unknown {
                    Label("无法核实搜索 Key 的钥匙串状态，请稍后重试。", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(palette.statusWarn)
                }
                SecureField("填写 \(provider.displayName) API Key", text: $searchKeyDraft)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                if searchKeyRejected {
                    Label("Key 格式无效或未能保存。", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(palette.statusWarn)
                }
                Button {
                    // Capture the service and the draft together at tap time.
                    let draft = searchKeyDraft
                    Task {
                        guard chat.settings.searchProvider == provider else { return }
                        let saved = await chat.saveSearchKey(draft, for: provider)
                        guard chat.settings.searchProvider == provider else { return }
                        searchKeyRejected = !saved
                        if saved {
                            searchKeyRemovalFailed = false
                            if searchKeyDraft == draft { searchKeyDraft = "" }
                        }
                        await refreshSearchKeyState()
                    }
                } label: {
                    Label("保存搜索 Key", systemImage: "checkmark.circle")
                        .frame(minHeight: 44)
                }
                .disabled(searchKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if searchKeyStatus == .present || searchKeyStatus == .unknown || searchKeyRemovalFailed {
                    Button(role: .destructive) {
                        Task {
                            guard chat.settings.searchProvider == provider else { return }
                            let removed = await chat.removeSearchKey(for: provider)
                            guard chat.settings.searchProvider == provider else { return }
                            searchKeyRemovalFailed = !removed
                            await refreshSearchKeyState()
                        }
                    } label: {
                        Label(searchKeyRemovalFailed ? "重试移除搜索 Key" : "移除搜索 Key", systemImage: "trash")
                            .frame(minHeight: 44)
                    }
                }
            }
        } header: {
            Text("联网搜索")
        } footer: {
            Text(chat.settings.searchProvider == .serpAPI
                 ? "搜索由所选的第三方服务完成，需要该服务自己的 API Key；搜索词会发送给该服务。注意：SerpAPI 接口要求通过 URL 查询参数传递 API Key，可能出现在代理或服务端访问日志中。在对话中点按地球图标开启。"
                 : "搜索由所选的第三方服务完成，需要该服务自己的 API Key；搜索词会发送给该服务。在对话中点按地球图标开启。")
        }
        .listRowBackground(palette.contentSurface)
    }

    private func requestNotificationAuthorization() async {
        _ = await chat.requestNotificationAuthorization()
        notificationStatus = await chat.notificationAuthorizationStatus()
        if notificationStatus == .authorized {
            chat.settings.notifiesOnBackgroundCompletion = true
        }
    }

    private var searchKeyStatusLabel: String {
        switch searchKeyStatus {
        case nil: "检查中"
        case .present: "已保存"
        case .absent: "未设置"
        case .unknown: "无法核实"
        }
    }

    private func refreshSearchKeyState() async {
        guard let provider = chat.settings.searchProvider else {
            searchKeyStatus = nil
            return
        }
        searchKeyStatus = nil
        let status = await chat.searchKeyStatus(for: provider)
        guard chat.settings.searchProvider == provider else { return }
        searchKeyStatus = status
    }
}

/// A full-height editor for long free-form instructions. Edits stay local until
/// saved or dismissed so typing never triggers per-keystroke disk writes.
struct ChatTextEditorView: View {
    let title: String
    @Binding var text: String
    let footer: String
    @State private var draftText: String
    @Environment(\.brandPalette) private var palette

    init(title: String, text: Binding<String>, footer: String) {
        self.title = title
        _text = text
        self.footer = footer
        _draftText = State(initialValue: text.wrappedValue)
    }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $draftText)
                    .frame(minHeight: 240)
            } footer: {
                Text(footer)
            }
            .listRowBackground(palette.contentSurface)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(BrandCanvasBackground())
        .navigationTitle(title)
        .onDisappear {
            if text != draftText {
                text = draftText
            }
        }
    }
}

/// Primary sandbox CTA: Liquid Glass on iOS 26 / macOS 26, a capsule
/// bordered-prominent button before that. White ink pairs with the
/// terracotta fill in both appearances.
private struct SandboxProminentButtonModifier: ViewModifier {
    @Environment(\.brandPalette) private var palette

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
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

private struct SandboxSecondaryButtonModifier: ViewModifier {
    @Environment(\.brandPalette) private var palette

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .buttonStyle(.glass)
                .controlSize(.large)
        } else {
            content
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .foregroundStyle(palette.textPrimary)
                .controlSize(.large)
        }
    }
}

/// Interactive in-app sandbox that exercises the exact `TranslationSessionController`
/// pipeline, shared configuration store, and saved preferences used by the iOS extension.
private struct InAppTranslationSandboxSheet: View {
    private static let sampleText = "Good design is as little design as possible."
    private static let resultBottomAnchor = "sandbox.translation.result.bottom"
    private static let autoScrollThreshold = 220

    let readiness: CPAQuotaSession.SystemTranslationReadiness?
    @State private var controller: TranslationSessionController
    @State private var copiedRecently = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var userScrolledUp = false
    @FocusState private var isSourceFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.brandPalette) private var palette
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        configStore: any TranslationSharedConfigurationStore,
        readiness: CPAQuotaSession.SystemTranslationReadiness?
    ) {
        self.readiness = readiness
        // Frame-0 hydration: the sample text, saved preferences and model are
        // resolved before the first render, so the sheet never flashes empty.
        let controller = TranslationSessionController(
            configStore: configStore,
            preferencesStore: SharedTranslationPreferencesStore(),
            initialText: "",
            allowsInlineDirectives: true
        )
        controller.sourceText = Self.sampleText
        _controller = State(initialValue: controller)
    }

    var body: some View {
        ZStack(alignment: .top) {
            BrandCanvasBackground()

            VStack(spacing: 12) {
                notReadyWarningBanner
                topControlRow
                unifiedTranslationCard
                actionBar
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
        .navigationTitle("系统翻译试翻")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    controller.stopStreaming()
                    dismiss()
                }
            }
        }
        .onChange(of: controller.phase) { oldPhase, newPhase in
            if case .streaming = newPhase {
                if case .streaming = oldPhase {
                    return
                }
                userScrolledUp = false
            }
        }
        .onDisappear {
            controller.stopStreaming()
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var activeModelID: String? {
        controller.activeModelID ?? readiness?.effectiveModelID
    }

    private var isUnconfiguredPhase: Bool {
        if case .unconfigured = controller.phase { return true }
        return false
    }

    private var shouldShowCardUtilityBar: Bool {
        !controller.isStreaming && (controller.canCopy || controller.hasSendableEditedDraft || activeModelID != nil)
    }

    // MARK: - Warning Banner (Only When Not Ready)

    @ViewBuilder
    private var notReadyWarningBanner: some View {
        if let readiness, !readiness.isReady {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(palette.statusWarn)
                    .accessibilityHidden(true)
                Text(readiness.blockingReason ?? "扩展配置尚未就绪，请先在对话设置中完成配置。")
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                palette.statusWarn.opacity(palette.isDark ? 0.16 : 0.10),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
    }

    // MARK: - Top Control Row

    private var topControlRow: some View {
        HStack(spacing: 6) {
            sourceLanguageMenu

            Button {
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
        }
    }

    private var sourceLanguageMenu: some View {
        Menu {
            commonPresetsMenuSection

            Section {
                Button {
                    controller.selectSourceLanguage(.auto)
                } label: {
                    menuSelectionLabel("自动检测", selected: controller.sourceLanguage == .auto)
                }
            }

            ForEach(TranslationLanguage.Region.allCases) { region in
                Section(region.displayName) {
                    ForEach(region.languages) { language in
                        Button {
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
                    controller.selectTargetLanguage(.smartZhEn)
                } label: {
                    menuSelectionLabel("中⇄英智能", selected: controller.targetLanguage == .smartZhEn)
                }
            }

            ForEach(TranslationLanguage.Region.allCases) { region in
                Section(region.displayName) {
                    ForEach(region.languages) { language in
                        Button {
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

    // MARK: - Unified Two-Section Card

    private var unifiedTranslationCard: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let borderColor: Color = isSourceFocused
            ? palette.actionTint
            : Color.primary.opacity(contrast == .increased ? 0.35 : (palette.isDark ? 0.08 : 0.06))

        return VStack(alignment: .leading, spacing: 0) {
            sourceSection
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Divider()
                .opacity(0.55)
                .padding(.horizontal, 14)

            translationSection
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.contentSurface, in: shape)
        .overlay {
            shape.strokeBorder(borderColor, lineWidth: isSourceFocused ? 1.25 : 0.5)
                .allowsHitTesting(false)
        }
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("原文")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textMuted)
                Spacer(minLength: 6)
                Text("末尾可加 //要求（如 //翻译成日文）")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            sourceInputField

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
                    Button {
                        if case .idle = controller.phase {
                            controller.clearDraftDirective()
                        } else {
                            controller.clearActiveDirectiveAndRetranslate()
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.actionTint.opacity(0.75))
                            .frame(minWidth: 24, minHeight: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(controller.phase == .idle ? "清除草稿指令" : "清除指令并重新试翻")
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(palette.accentSoft, in: Capsule())
                .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private var sourceInputField: some View {
        let field = TextField(
            "输入要试翻的原文，末尾可加 //翻译成日文 等要求",
            text: $controller.sourceText,
            axis: .vertical
        )
        .font(.body)
        .foregroundStyle(palette.textPrimary)
        .lineLimit(2...6)
        .focused($isSourceFocused)

        #if os(iOS)
        field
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
                        isSourceFocused = false
                    }

                    Button("试翻") {
                        submitDraft()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(palette.actionTint)
                    .disabled(!controller.hasSendableEditedDraft)
                }
            }
        #else
        field
        #endif
    }

    private var translationSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .unconfigured(let reason) = controller.phase {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "key.slash")
                        .font(.footnote)
                        .foregroundStyle(palette.statusWarn)
                        .accessibilityHidden(true)
                    Text(unconfiguredMessage(reason))
                        .font(.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                Spacer(minLength: 0)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if controller.canCopy {
                                Text(controller.currentResultText)
                                    .font(.body)
                                    .lineSpacing(4)
                                    .foregroundStyle(palette.textPrimary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                if controller.isStreaming {
                                    HStack(spacing: 6) {
                                        ProgressView()
                                            .controlSize(.mini)
                                        Text("正在生成…")
                                            .font(.caption)
                                            .foregroundStyle(palette.textMuted)
                                    }
                                    .padding(.top, 2)
                                }
                            } else if controller.isStreaming {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(controller.isThinkingOnly ? "正在思考…" : "正在翻译…")
                                        .font(.subheadline)
                                        .foregroundStyle(palette.textSecondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                            } else if case .idle = controller.phase {
                                Text("输入原文后点击下方「开始试翻」。")
                                    .font(.subheadline)
                                    .foregroundStyle(palette.textMuted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            if case .stopped = controller.phase {
                                Text("已停止生成")
                                    .font(.caption)
                                    .foregroundStyle(palette.statusWarn)
                                    .padding(.top, 2)
                            }

                            Color.clear
                                .frame(height: 1)
                                .id(Self.resultBottomAnchor)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 11)
                        .padding(.bottom, 8)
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
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if case .failed(let failure, _) = controller.phase {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(palette.statusError)
                            .accessibilityHidden(true)
                        Text(failureMessage(failure))
                            .font(.footnote)
                            .foregroundStyle(palette.statusError)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        palette.statusError.opacity(palette.isDark ? 0.16 : 0.10),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, shouldShowCardUtilityBar ? 4 : 12)
                }

                if shouldShowCardUtilityBar {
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
                        }

                        if controller.hasSendableEditedDraft {
                            Button {
                                submitDraft()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 34, minHeight: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("重新试翻")
                        }

                        Spacer(minLength: 8)

                        inlineModelPicker
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
            }
        }
    }

    @ViewBuilder
    private var inlineModelPicker: some View {
        if controller.availableModels.count > 1, let activeID = controller.activeModelID {
            Menu {
                ForEach(controller.availableModels) { model in
                    Button {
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
        } else if let activeID = activeModelID {
            Text(activeID)
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 4)
        }
    }

    // MARK: - Bottom Action Bar

    private var actionBar: some View {
        HStack(spacing: 10) {
            if controller.isStreaming {
                Button("停止生成") {
                    controller.stopStreaming()
                }
                .modifier(SandboxSecondaryButtonModifier())
            } else {
                Button(primaryActionTitle) {
                    if isUnconfiguredPhase {
                        isSourceFocused = false
                        Task {
                            await controller.loadAndStart(
                                initialText: controller.sourceText,
                                allowsInlineDirectives: true
                            )
                        }
                    } else {
                        submitDraft()
                    }
                }
                .modifier(SandboxProminentButtonModifier())
                .disabled(!isUnconfiguredPhase && !controller.hasSendableEditedDraft)
            }
        }
    }

    private var primaryActionTitle: String {
        switch controller.phase {
        case .failed: "重试"
        case .stopped: "重新翻译"
        case .completed: "重新试翻"
        case .unconfigured: "重新检查并试翻"
        case .idle, .streaming: "开始试翻"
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

    private func submitDraft() {
        isSourceFocused = false
        guard controller.hasSendableEditedDraft else { return }
        controller.submitManualDraft()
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

    private func scrollToResultBottom(_ proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(Self.resultBottomAnchor, anchor: .bottom)
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                proxy.scrollTo(Self.resultBottomAnchor, anchor: .bottom)
            }
        }
    }

    private func copyResult() {
        let text = controller.currentResultText
        guard !text.isEmpty else { return }
        ChatClipboard.copy(text)
        copiedRecently = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedRecently = false
        }
    }

    private func unconfiguredMessage(_ reason: TranslationSessionController.UnconfiguredReason) -> String {
        switch reason {
        case .missingConfiguration:
            "尚未读取到已同步的系统翻译配置。请确认已连接并「记住」CPA 服务、启用系统翻译共享且模型列表已加载。"
        case .missingAPIKey:
            "未能从共享钥匙串读取客户端 API Key。请确认已选择客户端 API Key，且当前为支持钥匙串共享的签名构建。"
        case .storageFailure:
            "读取共享钥匙串失败，请解锁设备后重试。"
        }
    }

    private func failureMessage(_ failure: TranslationFailure) -> String {
        switch failure {
        case .unauthorized:
            return "API Key 无效或未授权，请检查对话设置。"
        case .forbidden:
            return "当前 API Key 无权访问该模型。"
        case .modelUnavailable:
            return "所选翻译模型不可用，请更换翻译模型。"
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
            return "请求超时，请重试。"
        case .network:
            return "网络连接失败，请检查网络后重试。"
        case .streamInterrupted:
            return "传输中断，已保留已生成的内容。请重试。"
        case .truncated:
            return controller.canCopy
                ? "译文因长度或内容策略提前截断，已保留部分译文，请重试或分段试翻。"
                : "译文因长度或内容策略提前截断，未生成可复制内容，请重试或分段试翻。"
        case .invalidResponse:
            return "模型未返回有效译文，请重试或切换其他翻译模型。"
        case .cancelled:
            return "翻译已取消。"
        }
    }
}
#endif
