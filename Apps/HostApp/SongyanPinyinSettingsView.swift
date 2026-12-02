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
                scriptSection
                fuzzySection
                candidatesSection
                punctuationSection
                modelsSection
                actionsSection
            }
        }
        .navigationTitle(String(localized: "松烟拼音设置"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await center.load() }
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
                .disabled(center.saving)
                if center.draft.scriptMode == .traditionalTW {
                    Toggle(
                        String(localized: "转换台湾常用词"),
                        isOn: Binding(
                            get: { center.draft.taiwanPhrases },
                            set: { center.draft.taiwanPhrases = $0 }
                        )
                    )
                    .disabled(center.saving)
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
                    .disabled(center.saving)
                    if !center.draft.normalizedFuzzyPairs.isEmpty {
                        Button(String(localized: "清空")) {
                            center.clearFuzzyPairs()
                        }
                        .buttonStyle(.bordered)
                        .disabled(center.saving)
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
                    .disabled(center.saving)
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
                .disabled(center.saving)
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
                .disabled(center.saving)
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
                .disabled(center.saving)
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
                .disabled(center.saving)
                Toggle(
                    String(localized: "默认全角"),
                    isOn: Binding(
                        get: { center.draft.fullShape },
                        set: { center.draft.fullShape = $0 }
                    )
                )
                .disabled(center.saving)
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
                .disabled(center.saving)
            }
        } header: {
            Text(String(localized: "标点与快捷输入"))
        }
    }

    private var modelsSection: some View {
        Section {
            NavigationLink {
                GrammarModelManagementView(packageID: packageID)
            } label: {
                Label(UserTerminology.grammarModel, systemImage: "brain")
            }
            NavigationLink {
                NeuralModelSettingsView()
            } label: {
                Label(String(localized: "语言模型"), systemImage: "cpu")
            }
        } header: {
            Text(String(localized: "语法与语言模型"))
        }
    }

    private var actionsSection: some View {
        Section {
            Button {
                Task { await center.save() }
            } label: {
                Text(String(localized: "保存"))
                    .frame(maxWidth: .infinity)
            }
            .disabled(center.saving || !center.hasUnsavedChanges)

            Button(String(localized: "恢复默认"), role: .destructive) {
                center.resetDraftToDefaults()
            }
            .disabled(center.saving || !center.canReset)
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
