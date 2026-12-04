import KeyboardCore
import PackageManager
import SwiftUI

/// Dedicated SwiftUI settings page for `songyan-pinyin`.
///
/// Only reachable from `SchemePackageDetailView` when the inspected scheme package passes
/// `SongyanPinyinScheme.isSongyanPinyin`. Feature groups explicitly customized by the user in
/// `<schema>.custom.yaml` are marked as user-managed and never overwritten.
struct SongyanPinyinSettingsView: View {
    let packageID: String
    @StateObject private var center: SongyanPinyinSettingsCenter
    @State private var isDraggingSlider = false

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
                scriptSection
                fuzzySection
                candidatesSection
                punctuationSection
                actionsSection
            }
        }
        .navigationTitle(String(localized: "松烟拼音设置"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(String(localized: "保存")) {
                    Task { await center.save() }
                }
                .disabled(center.saving || center.tierBusy || !center.hasUnsavedChanges)
            }
        }
        .task { await center.load() }
        .onDisappear { center.stopOngoingTasks() }
        .alert(
            String(localized: "需要下载模型"),
            isPresented: Binding(
                get: { center.pendingDownload != nil },
                set: { presented in
                    if !presented { center.cancelPendingDownloadConfirmation() }
                }
            ),
            presenting: center.pendingDownload
        ) { _ in
            Button(String(localized: "取消"), role: .cancel) {
                center.cancelPendingDownloadConfirmation()
            }
            Button(String(localized: "下载并启用")) {
                center.confirmPendingDownload()
            }
        } message: { pending in
            Text(SongyanPinyinSettingsCenter.downloadConfirmationMessage(for: pending))
        }
    }

    private var performanceTierSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(String(localized: "档位"))
                    Spacer()
                    Text(SongyanPinyinSettingsCenter.tierTitle(center.displayedPerformanceTier))
                        .foregroundStyle(.secondary)
                }

                Slider(
                    value: Binding(
                        get: { Double(center.displayedPerformanceTier.sliderIndex) },
                        set: { newValue in
                            let tier = SongyanPinyinSettings.PerformanceTier.fromSliderIndex(
                                Int(newValue.rounded()))
                            center.displayedPerformanceTier = tier
                            if !isDraggingSlider {
                                center.requestPerformanceTier(tier)
                            }
                        }
                    ),
                    in: 0...2,
                    step: 1,
                    onEditingChanged: { editing in
                        isDraggingSlider = editing
                        if !editing {
                            center.requestPerformanceTier(center.displayedPerformanceTier)
                        }
                    }
                )
                .accessibilityIdentifier("songyan-pinyin.performance-slider")
                .accessibilityValue(SongyanPinyinSettingsCenter.tierTitle(center.displayedPerformanceTier))
                .disabled(center.tierBusy || center.saving)

                HStack {
                    ForEach(SongyanPinyinSettings.PerformanceTier.allCases) { tier in
                        if tier != .off { Spacer() }
                        Button {
                            center.requestPerformanceTier(tier)
                        } label: {
                            Text(SongyanPinyinSettingsCenter.tierTitle(tier))
                                .font(.caption)
                                .fontWeight(center.displayedPerformanceTier == tier ? .semibold : .regular)
                                .foregroundStyle(
                                    center.displayedPerformanceTier == tier ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(center.tierBusy || center.saving)
                        .accessibilityIdentifier("songyan-pinyin.tier.\(tier.rawValue)")
                    }
                }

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

    private var fuzzySection: some View {
        Section {
            if center.userOwned.contains(.fuzzyPinyin) {
                userManagedRow
            } else {
                HStack(spacing: 12) {
                    Button(String(localized: "常用组合")) {
                        center.applyCommonFuzzyPreset()
                    }
                    .buttonStyle(.bordered)
                    .disabled(center.saving || center.tierBusy)
                    if !center.draft.normalizedFuzzyPairs.isEmpty {
                        Button(String(localized: "清空")) {
                            center.clearFuzzyPairs()
                        }
                        .buttonStyle(.bordered)
                        .disabled(center.saving || center.tierBusy)
                    }
                }
                ForEach(SongyanPinyinSettings.FuzzyPair.allCases) { pair in
                    Toggle(
                        pair.label,
                        isOn: Binding(
                            get: { center.draft.normalizedFuzzyPairs.contains(pair.id) },
                            set: { _ in center.toggleFuzzyPair(pair.id) }
                        )
                    )
                    .disabled(center.saving || center.tierBusy)
                }
            }
        } header: {
            Text(String(localized: "模糊音"))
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
        } header: {
            Text(String(localized: "候选与混输"))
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
