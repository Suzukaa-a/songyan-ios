import KeyboardCore
import PackageManager
import RimeBridge
import SwiftUI

/// Dedicated SwiftUI settings page for `songyan-pinyin`.
///
/// Only reachable from `SchemePackageDetailView` when the inspected scheme package passes
/// `SongyanPinyinScheme.isSongyanPinyin`. Feature groups explicitly customized by the user in
/// `<schema>.custom.yaml` are marked as user-managed and never overwritten.
struct SongyanPinyinSettingsView: View {
    let packageID: String
    @StateObject private var center: SongyanPinyinSettingsCenter
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingUnsavedAlert = false
    @State private var showingClearModelsConfirm = false

    init(packageID: String) {
        self.packageID = packageID
        _center = StateObject(wrappedValue: SongyanPinyinSettingsCenter(packageID: packageID))
    }

    var body: some View {
        List {
            if center.saving {
                Section {
                    ProgressView(String(localized: "正在保存…"))
                }
            } else if let failure = center.failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            } else if let notice = center.notice {
                Section {
                    Label(notice, systemImage: "checkmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            }

            if center.loading {
                Section {
                    ProgressView(String(localized: "正在读取…"))
                }
            } else if !center.available {
                Section {
                    Text(String(localized: "只有松烟拼音支持这里的设置。"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                performanceTierSection
                modelManagementSection
                Section {
                    NavigationLink {
                        DictionaryImportView()
                    } label: {
                        LabeledContent(String(localized: "词库"), value: String(localized: "热词库与自定义词库"))
                    }
                }
                scriptSection
                candidatesSection
                punctuationSection
                actionsSection
            }
        }
        .navigationTitle(String(localized: "松烟拼音设置"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(center.hasUnsavedChanges)
        .toolbar {
            if center.hasUnsavedChanges {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingUnsavedAlert = true
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .accessibilityLabel(String(localized: "返回"))
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(String(localized: "保存")) {
                    Task { await center.save() }
                }
                .disabled(center.saving || center.tierBusy || !center.hasUnsavedChanges)
            }
        }
        .confirmationDialog(
            String(localized: "有未保存的更改"),
            isPresented: $showingUnsavedAlert,
            titleVisibility: .visible
        ) {
            Button(String(localized: "保存并离开")) {
                Task {
                    await center.save()
                    if !center.hasUnsavedChanges { dismiss() }
                }
            }
            Button(String(localized: "放弃更改"), role: .destructive) {
                dismiss()
            }
            Button(String(localized: "继续编辑"), role: .cancel) {}
        }
        .task {
            await center.load()
        }
        .onAppear {
            if center.available {
                Task { await center.refreshManagedModelStorage() }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active, center.available {
                Task { await center.refreshManagedModelStorage() }
            }
        }
        .onDisappear { center.stopOngoingTasks() }
        .confirmationDialog(
            String(localized: "清除已下载模型"),
            isPresented: $showingClearModelsConfirm,
            titleVisibility: .visible
        ) {
            Button(String(localized: "清除"), role: .destructive) {
                Task { await center.clearManagedModels() }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(String(localized: "会删除自动下载的语法和语言模型，不影响你手动导入的模型。"))
        }
        .alert(
            String(localized: "需要下载模型"),
            isPresented: Binding(
                get: { center.pendingDownload != nil },
                set: { presented in
                    if !presented { center.cancelPendingDownloadConfirmation() }
                }
            ),
            presenting: center.pendingDownload
        ) { pending in
            Button(String(localized: "取消"), role: .cancel) {
                center.cancelPendingDownloadConfirmation()
            }
            Button(
                pending.purpose == .switchTier
                    ? String(localized: "下载并启用")
                    : String(localized: "重新下载")
            ) {
                center.confirmPendingDownload()
            }
        } message: { pending in
            Text(SongyanPinyinSettingsCenter.downloadConfirmationMessage(for: pending))
        }
    }

    private var performanceTierSection: some View {
        Section {
            if let warning = center.degradedWarning {
                degradedStatusBanner(for: warning)
            }
            VStack(alignment: .leading, spacing: 10) {
                Picker(
                    String(localized: "档位"),
                    selection: Binding(
                        get: { center.displayedPerformanceTier },
                        set: { tier in
                            center.requestPerformanceTier(tier)
                        }
                    )
                ) {
                    ForEach(SongyanPinyinSettings.PerformanceTier.allCases) { tier in
                        Text(SongyanPinyinSettingsCenter.tierTitle(tier)).tag(tier)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("songyan-pinyin.performance-picker")
                .disabled(center.tierBusy || center.saving)

                Text(SongyanPinyinSettingsCenter.tierSummary(center.displayedPerformanceTier))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

            if center.downloadingTier != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if let progress = center.downloadProgress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView()
                    }
                    HStack {
                        Text(center.downloadStatusText ?? String(localized: "正在下载模型…"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(String(localized: "取消"), role: .cancel) {
                            center.cancelTierDownload()
                        }
                    }
                }
            } else if center.checkingTierFiles {
                ProgressView(String(localized: "正在检查本地模型…"))
            } else if center.applyingTier {
                ProgressView(String(localized: "正在切换档位…"))
            } else if center.repairingModel {
                ProgressView(String(localized: "正在保存…"))
            } else if center.clearingModels {
                ProgressView(String(localized: "正在清除模型…"))
            }

            if center.upgradeAvailable, !center.tierBusy, !center.saving {
                Button(String(localized: "更新当前档位模型")) {
                    center.requestUpgradeCurrentTier()
                }
                .accessibilityIdentifier("songyan-pinyin.upgrade-tier-models")
            }

            Toggle(
                String(localized: "上屏联想预测"),
                isOn: Binding(
                    get: { center.saved.performanceTier != .off && center.saved.neuralPrediction },
                    set: { center.setNeuralPrediction($0) }
                )
            )
            .disabled(center.saved.performanceTier == .off || center.saving || center.tierBusy)
        } header: {
            Text(String(localized: "智能纠错与整句"))
        } footer: {
            if center.displayedPerformanceTier == .off {
                Text(String(localized: "开启「轻量」或「均衡」后可使用上屏联想预测。"))
            }
        }
    }

    @ViewBuilder
    private func degradedStatusBanner(for warning: SongyanPinyinSettingsCenter.DegradedModelWarning) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(String(localized: "模型未加载"), systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(Self.degradedStatusMessage(for: warning.action))
                .font(.footnote)
                .foregroundStyle(.secondary)
            switch warning.action {
            case .downloadAgain:
                Button(String(localized: "重新下载")) {
                    center.reDownloadDegradedModel()
                }
                .buttonStyle(.bordered)
                .disabled(center.tierBusy || center.saving)
            case .importAgain:
                if warning.kind == .neural {
                    NavigationLink(String(localized: "重新导入")) {
                        NeuralModelSettingsView()
                    }
                    .buttonStyle(.bordered)
                    .disabled(center.tierBusy || center.saving)
                } else {
                    NavigationLink(String(localized: "重新导入")) {
                        GrammarModelManagementView(packageID: packageID)
                    }
                    .buttonStyle(.bordered)
                    .disabled(center.tierBusy || center.saving)
                }
            case .retry:
                Button(String(localized: "重试")) {
                    center.retryDegradedModel()
                }
                .buttonStyle(.bordered)
                .disabled(center.tierBusy || center.saving)
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("songyan-pinyin.model-degraded-banner")
    }

    private static func degradedStatusMessage(
        for action: SongyanLMRuntime.RecoveryAction
    ) -> String {
        switch action {
        case .downloadAgain:
            return String(localized: "模型文件无法使用，请重新下载。")
        case .importAgain:
            return String(localized: "模型文件无法使用，请重新导入。")
        case .retry:
            return String(localized: "无法加载模型，请重试。")
        }
    }

    private var modelManagementSection: some View {
        Section {
            LabeledContent(
                String(localized: "已下载模型"),
                value: center.managedModelsBytes > 0
                    ? ByteCountFormatter.string(fromByteCount: center.managedModelsBytes, countStyle: .file)
                    : String(localized: "无"))

            Button(String(localized: "清除已下载模型"), role: .destructive) {
                showingClearModelsConfirm = true
            }
            .disabled(center.managedModelsBytes <= 0 || center.tierBusy || center.saving)
            .accessibilityIdentifier("songyan-pinyin.clear-managed-models")

            NavigationLink(String(localized: "语言模型")) { NeuralModelSettingsView() }
                .accessibilityIdentifier("songyan-pinyin.neural-models")
            NavigationLink(UserTerminology.grammarModel) { GrammarModelManagementView(packageID: packageID) }
                .accessibilityIdentifier("songyan-pinyin.grammar-models")
        } header: {
            Text(String(localized: "模型管理"))
        }
    }

    private var scriptSection: some View {
        Section {
            if center.userOwned.contains(.scriptMode) {
                userManagedRow
            } else {
                Picker(
                    String(localized: "简繁输出"),
                    selection: Binding(
                        get: { center.draft.scriptMode },
                        set: { center.draft.scriptMode = $0 }
                    )
                ) {
                    Text(String(localized: "简体")).tag(SongyanPinyinSettings.ScriptMode.simplified)
                    Text(String(localized: "繁体")).tag(SongyanPinyinSettings.ScriptMode.traditional)
                    Text(String(localized: "台湾")).tag(SongyanPinyinSettings.ScriptMode.traditionalTW)
                    Text(String(localized: "香港")).tag(SongyanPinyinSettings.ScriptMode.traditionalHK)
                }
                .pickerStyle(.segmented)
                .disabled(center.saving || center.tierBusy)
                if center.draft.scriptMode == .traditionalTW {
                    Toggle(
                        String(localized: "转换台湾常用词"),
                        isOn: Binding(
                            get: { center.draft.taiwanPhrases },
                            set: { center.draft.taiwanPhrases = $0 }
                        )
                    )
                    .disabled(center.saving || center.tierBusy)
                }
            }
        } header: {
            Text(String(localized: "简繁输出"))
        }
    }

    private var candidatesSection: some View {
        Section {
            if center.userOwned.contains(.englishMixed) {
                LabeledRow(
                    label: String(localized: "中英混输"),
                    value: String(localized: "由你的自定义配置控制"))
            } else {
                Toggle(
                    String(localized: "中英混输"),
                    isOn: Binding(
                        get: { center.draft.englishMixed },
                        set: { center.draft.englishMixed = $0 }
                    )
                )
                .disabled(center.saving || center.tierBusy)
            }
            if center.userOwned.contains(.emoji) {
                LabeledRow(
                    label: String(localized: "表情与颜文字"),
                    value: String(localized: "由你的自定义配置控制"))
            } else {
                Toggle(
                    String(localized: "表情与颜文字"),
                    isOn: Binding(
                        get: { center.draft.emojiEnabled },
                        set: { center.draft.emojiEnabled = $0 }
                    )
                )
                .disabled(center.saving || center.tierBusy)
            }
            if center.userOwned.contains(.cantoneseLexicon) {
                LabeledRow(
                    label: String(localized: "粤语词库"),
                    value: String(localized: "由你的自定义配置控制"))
            } else {
                Toggle(
                    String(localized: "粤语词库"),
                    isOn: Binding(
                        get: { center.cantoneseLexiconSupported && center.draft.cantoneseLexicon },
                        set: { center.draft.cantoneseLexicon = $0 }
                    )
                )
                .disabled(!center.cantoneseLexiconSupported || center.saving || center.tierBusy)
                .accessibilityIdentifier("songyan-pinyin.cantoneseLexicon")
            }
        } header: {
            Text(String(localized: "候选与混输"))
        } footer: {
            if center.cantoneseLexiconSupported {
                Text(String(localized: "开启粤语词库后，用拼音或双拼可输入常见粤语字词。"))
            } else {
                Text(String(localized: "更新松烟拼音后可开启粤语词库。"))
            }
        }
    }

    private var punctuationSection: some View {
        Section {
            if center.userOwned.contains(.punctuation) {
                userManagedRow
            } else {
                Picker(
                    String(localized: "标点样式"),
                    selection: Binding(
                        get: { center.draft.punctuationMode },
                        set: { center.draft.punctuationMode = $0 }
                    )
                ) {
                    Text(String(localized: "中文标点")).tag(SongyanPinyinSettings.PunctuationMode.chineseFull)
                    Text(String(localized: "英文标点")).tag(SongyanPinyinSettings.PunctuationMode.englishHalf)
                }
                .pickerStyle(.segmented)
                .disabled(center.saving || center.tierBusy)
                Picker(
                    String(localized: "引号与括号样式"),
                    selection: Binding(
                        get: { center.draft.pairedPunctuationStyle },
                        set: { center.draft.pairedPunctuationStyle = $0 }
                    )
                ) {
                    Text(String(localized: "弯引号 “”")).tag(SongyanPinyinSettings.PairedPunctuationStyle.paired)
                    Text(String(localized: "直角 「」")).tag(SongyanPinyinSettings.PairedPunctuationStyle.corner)
                    Text(String(localized: "候选选择")).tag(SongyanPinyinSettings.PairedPunctuationStyle.standard)
                }
                .pickerStyle(.segmented)
                .disabled(center.saving || center.tierBusy)
                Toggle(
                    String(localized: "默认全角"),
                    isOn: Binding(
                        get: { center.draft.fullShape },
                        set: { center.draft.fullShape = $0 }
                    )
                )
                .disabled(center.saving || center.tierBusy)
            }
            if center.userOwned.contains(.quickTriggers) {
                LabeledRow(
                    label: String(localized: "日期、时间与星期快输"),
                    value: String(localized: "由你的自定义配置控制"))
            } else {
                Toggle(
                    String(localized: "日期、时间与星期快输"),
                    isOn: Binding(
                        get: { center.draft.quickDateTime },
                        set: { center.draft.quickDateTime = $0 }
                    )
                )
                .disabled(center.saving || center.tierBusy)
            }
        } header: {
            Text(String(localized: "标点与快捷输入"))
        }
    }

    private var actionsSection: some View {
        Section {
            Button(String(localized: "保存")) {
                Task { await center.save() }
            }
            .disabled(center.saving || center.tierBusy || !center.hasUnsavedChanges)

            Button(String(localized: "恢复默认"), role: .destructive) {
                center.resetDraftToDefaults()
            }
            .disabled(center.saving || center.tierBusy || !center.canReset)
        } footer: {
            Text(String(localized: "这些设置会独立保存，不会改动你手写的自定义配置。"))
        }
    }

    private var userManagedRow: some View {
        Text(String(localized: "由你的自定义配置控制，无法在这里修改。"))
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}
