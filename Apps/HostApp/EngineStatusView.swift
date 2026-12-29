import KeyboardCore
import PackageManager
import SwiftUI
import UIKit

/// Engine and integration status (technical detail page under Developer Options): shows the current engine source and adapter layer.
/// Not exposed in the regular UI; reachable only via Settings & About > Developer Options.
struct EngineStatusView: View {
    private var provider: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("RimeBridge（真实 librime）")
                    .font(.headline)
            } icon: {
                Image(systemName: "cpu")
                    .foregroundStyle(.green)
            }

            Text(EngineIntegration.currentEngineDescription)
                .font(.footnote)
                .foregroundStyle(.secondary)

        }
    }

    var body: some View {
        List {
            Section(String(localized: "引擎")) {
                provider
            }

            Section(String(localized: "键盘扩展")) {
                Text("需在系统「设置」中添加并启用键盘扩展。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(String(localized: "引擎与集成"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings & About: common preferences, privacy, and about. Does not repeat the home page's management navigation
/// (scheme/layout/appearance management is only entered from home). Developer Options is off by default and not shown on the page:
/// tap "Version" 7 times in a row to enable it; once on, a "Developer" group appears at the bottom (where it can be turned off),
/// along with debug info and entry points to diagnostic pages (engine integration, resource check, runtime self-test).
struct SettingsAndAboutView: View {
    @AppStorage(HostAppKeys.developerOptionsEnabled) private var developerOptions = false
    @ObservedObject private var selectionCenter = KeyboardSelectionCenter.shared
    @ObservedObject private var schemeImports = SchemeImportCenter.shared
    /// Consecutive-tap counter on the "Version" row; reaching the threshold enables Developer Options.
    @State private var versionTapCount = 0
    @State private var showingDeveloperEnabled = false
    @State private var searchText = ""
    private static let developerUnlockTaps = 7

    private var activeSongyanPackageID: String? {
        guard let pkgID = selectionCenter.lastReadSnapshot?.packageID,
            let pkg = schemeImports.installedPackages.first(where: { $0.id == pkgID }),
            SongyanPinyinScheme.isSongyanPinyin(schemaIDs: pkg.schemas.map(\.id))
        else { return nil }
        return pkgID
    }

    private var isActiveSongyanPinyin: Bool {
        activeSongyanPackageID != nil
    }

    private var bundleVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "—"
        let b = info?["CFBundleVersion"] as? String ?? "—"
        return "\(v) (\(b))"
    }

    private var documentsPath: String {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .first?.path ?? String(localized: "不可用")
    }

    private enum Route: String, CaseIterable, Identifiable {
        case inputOptions, songyanPinyinSettings, grammarModel, neuralModel, quickContent, keyboardAccess, advanced
        case symbols, userKeyboards, appearance, dictionary, learningBackup
        case voiceInput, inputSchemes, scripts, fuzzyPinyin
        var id: String { rawValue }
        var visibleByDefault: Bool {
            switch self {
            // Input options, Songyan Pinyin settings, and 常用语 live on the home page; here they are found by search only.
            case .grammarModel, .neuralModel, .keyboardAccess, .advanced:
                return true
            default: return false
            }
        }
        var title: String {
            switch self {
            case .inputOptions: return String(localized: "输入选项")
            case .songyanPinyinSettings: return String(localized: "松烟拼音设置")
            case .grammarModel: return UserTerminology.grammarModel
            case .neuralModel: return String(localized: "语言模型")
            case .quickContent: return String(localized: "常用语")
            case .keyboardAccess: return String(localized: "键盘与完全访问")
            case .advanced: return String(localized: "高级")
            case .symbols: return String(localized: "符号与颜文字")
            case .userKeyboards: return UserTerminology.userKeyboard
            case .appearance: return UserTerminology.keyboardAppearance
            case .dictionary: return UserTerminology.dictionary
            case .learningBackup: return String(localized: "备份与恢复")
            case .voiceInput: return String(localized: "语音输入")
            case .inputSchemes: return UserTerminology.inputScheme
            case .scripts: return UserTerminology.script
            case .fuzzyPinyin: return String(localized: "模糊音")
            }
        }
        func keywords(isActiveSongyanPinyin: Bool) -> String {
            switch self {
            case .inputOptions:
                return isActiveSongyanPinyin
                    ? String(localized: "输入选项 声音 触感 纠错 联想 九键 拼写 高度 紧凑 宽松 双拼 提示 单手 滑行输入 滑动输入 光标 弱 适中 强 符号页 分类符号")
                    : String(localized: "输入选项 声音 触感 纠错 联想 九键 拼写 高度 紧凑 宽松 双拼 提示 单手 模糊音 弱 适中 强 符号页 分类符号")
            case .songyanPinyinSettings:
                return String(localized: "松烟拼音 设置 简繁 繁体 智能模型 档位 标点 引号 粤语 表情 快捷输入")
            case .grammarModel: return String(localized: "语法模型 模型 sygr")
            case .neuralModel: return String(localized: "语言模型 联想 候选 模型 sylm")
            case .quickContent: return String(localized: "常用语 快捷短语")
            case .keyboardAccess: return String(localized: "键盘 完全访问 权限 添加 引导")
            case .advanced: return String(localized: "高级 自定义 布局 扩展 诊断 日志")
            case .symbols: return String(localized: "符号 颜文字 标点 特殊符号")
            case .userKeyboards: return String(localized: "我的键盘 输入方式 键盘布局 全拼 双拼 九键 26键 14键")
            case .appearance: return String(localized: "键盘外观 皮肤 颜色 主题")
            case .dictionary: return String(localized: "词库 词典 词汇 热词 热词库 自动同步")
            case .learningBackup: return String(localized: "iCloud 备份 恢复 学习数据 词频 设置 换机")
            case .voiceInput: return String(localized: "语音输入 语音 麦克风 听写 识别 语音模型 后处理")
            case .inputSchemes: return String(localized: "输入方案 方案 方案包 导入 拼音 五笔 仓颉 粤拼")
            case .scripts: return String(localized: "脚本 扩展 插件 自动化 Lua")
            case .fuzzyPinyin: return String(localized: "模糊音 纠错 拼写 前后鼻音 平翘舌 拼音")
            }
        }
    }

    private var visibleRoutes: [Route] {
        Route.allCases.filter { route in
            if isActiveSongyanPinyin && (route == .grammarModel || route == .neuralModel) {
                return false
            }
            if !isActiveSongyanPinyin && route == .songyanPinyinSettings {
                return false
            }
            return searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? route.visibleByDefault : matches(route.keywords(isActiveSongyanPinyin: isActiveSongyanPinyin))
        }
    }

    @ViewBuilder private func destination(_ route: Route) -> some View {
        switch route {
        case .inputOptions: InputOptionsView()
        case .songyanPinyinSettings:
            if let packageID = activeSongyanPackageID {
                SongyanPinyinSettingsView(packageID: packageID)
            } else {
                InputOptionsView()
            }
        case .grammarModel: GrammarModelSettingsView()
        case .neuralModel: NeuralModelSettingsView()
        case .quickContent: QuickContentManagementView()
        case .keyboardAccess: OnboardingView(presentation: .pushed)
        case .advanced: AdvancedSettingsView()
        case .symbols: SymbolCatalogManagementView()
        case .userKeyboards: UserKeyboardManagementView(source: KeyboardSelectionCenter.shared.userKeyboardSource)
        case .appearance: SkinManagementView()
        case .dictionary: DictionaryImportView()
        case .learningBackup: LearningBackupView()
        case .voiceInput: VoiceInputSettingsView()
        case .inputSchemes: InputSchemeListView()
        case .scripts: ScriptAddonCenterView(center: ScriptAddonCenter.shared)
        case .fuzzyPinyin: FuzzyPinyinSettingsView()
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(visibleRoutes) { route in
                    NavigationLink {
                        destination(route)
                    } label: {
                        Text(route.title)
                    }
                    .accessibilityIdentifier("settings." + route.rawValue)
                }
            }

            if matches(String(localized: "隐私 网络 完全访问 权限 关于 版本 许可")) {
                Section {
                    privacyRow(
                        String(localized: "键盘不联网"), systemImage: "wifi.slash",
                        text: String(localized: "输入内容只在设备上处理，不会上传。"))
                    NavigationLink {
                        FullAccessView()
                    } label: {
                        privacyRow(
                            String(localized: "允许完全访问"), systemImage: "lock.open",
                            text: String(localized: "不开启也能正常打字；按键声音、常用语等少数功能需要开启。"))
                    }
                    .accessibilityIdentifier("settings.fullAccess")
                    privacyRow(
                        String(localized: "App 何时联网"), systemImage: "arrow.down.circle",
                        text: String(localized: "仅在你下载文件或检查更新时联网。若你开启了热词自动同步，松烟 App 还会在后台自动联网检查并下载热词更新。"))
                    versionRow
                    NavigationLink(String(localized: "第三方许可")) { ThirdPartyLicensesView() }
                        .accessibilityIdentifier("settings.licenses")
                } header: {
                    Text("隐私与关于")
                }
            }

            if developerOptions, matches(String(localized: "开发者 引擎 文档 构建")) {
                Section(String(localized: "开发者")) {
                    Toggle(String(localized: "开发者选项"), isOn: $developerOptions)
                        .accessibilityIdentifier("settings.developerOptions")
                    LabeledRow(label: String(localized: "引擎来源"), value: EngineIntegration.currentEngineDescription)
                    LabeledRow(label: String(localized: "文档目录"), value: documentsPath)
                    LabeledRow(label: String(localized: "构建配置"), value: buildConfigurationName)
                }
            }
        }
        .navigationTitle(String(localized: "设置"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: String(localized: "搜索设置"))
        .overlay {
            if visibleRoutes.isEmpty && !matches(String(localized: "隐私 网络 完全访问 权限 关于 版本 许可"))
                && !(developerOptions && matches(String(localized: "开发者 引擎 文档 构建")))
            {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .alert(String(localized: "已开启开发者选项"), isPresented: $showingDeveloperEnabled) {
            Button(String(localized: "好")) {}
        } message: {
            Text("可随时在「设置」底部关闭。")
        }
    }

    private func matches(_ keywords: String) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || keywords.localizedStandardContains(query)
    }

    private func privacyRow(_ title: String, systemImage: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.bold())
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    /// "Version" row: 7 consecutive taps enable Developer Options (no prompt once enabled).
    private var versionRow: some View {
        HStack {
            Text("版本")
            Spacer()
            Text(bundleVersion).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !developerOptions else { return }
            versionTapCount += 1
            if versionTapCount >= Self.developerUnlockTaps {
                versionTapCount = 0
                developerOptions = true
                showingDeveloperEnabled = true
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var buildConfigurationName: String {
        #if DEBUG
            "Debug"
        #else
            "Release"
        #endif
    }
}

struct ThirdPartyLicensesView: View {

    var body: some View {
        List {
            Section(String(localized: "Rime 与组件")) {
                if let url = Bundle.main.resourceURL?.appendingPathComponent("Legal/ThirdPartyNotices.txt"),
                    FileManager.default.fileExists(atPath: url.path)
                {
                    NavigationLink(String(localized: "Rime 与第三方组件 · 归属及许可全文")) {
                        LicenseTextView(title: String(localized: "Rime 与组件"), resource: "Legal/ThirdPartyNotices.txt")
                    }
                }
                if let url = Bundle.main.resourceURL?.appendingPathComponent("Legal/ThirdPartyNotices-iOS.txt"),
                    FileManager.default.fileExists(atPath: url.path)
                {
                    NavigationLink(String(localized: "iOS 版专用组件 · 归属及许可")) {
                        LicenseTextView(
                            title: String(localized: "iOS 版专用组件"), resource: "Legal/ThirdPartyNotices-iOS.txt")
                    }
                }
                NavigationLink("librime-lua · BSD-3-Clause") {
                    LicenseTextView(
                        title: "librime-lua", resource: "EngineResources/licenses/librime-lua-ad1e4a6-LICENSE.txt")
                }
                NavigationLink("librime-lua · MIT") {
                    LicenseTextView(
                        title: "librime-lua",
                        resource: "EngineResources/licenses/librime-lua-ad1e4a6-MIT-NOTICES.txt")
                }
                NavigationLink("Lua · MIT") {
                    LicenseTextView(title: "Lua", resource: "EngineResources/licenses/Lua-5.4.9-LICENSE.txt")
                }
                NavigationLink("librime-octagram · BSD-3-Clause") {
                    LicenseTextView(
                        title: "librime-octagram", resource: "EngineResources/licenses/librime-octagram-LICENSE")
                }
                NavigationLink("librime-predict · BSD-3-Clause") {
                    LicenseTextView(
                        title: "librime-predict", resource: "EngineResources/licenses/librime-predict-LICENSE")
                }
                NavigationLink("ZIPFoundation · MIT") {
                    LicenseTextView(
                        title: "ZIPFoundation", resource: "Legal/ios/licenses/ZIPFoundation-0.9.20-LICENSE.txt")
                }
                NavigationLink("Yams · MIT") {
                    LicenseTextView(title: "Yams", resource: "Legal/ios/licenses/Yams-5.4.0-LICENSE.txt")
                }
                NavigationLink("RapidJSON · MIT") {
                    LicenseTextView(title: "RapidJSON", resource: "Legal/licenses/rapidjson-1.1.0-LICENSE.txt")
                }
                NavigationLink("LibYAML · MIT") {
                    LicenseTextView(title: "LibYAML", resource: "Legal/ios/licenses/libyaml-LICENSE.txt")
                }
                NavigationLink("X11 keysym · MIT") {
                    LicenseTextView(title: "X11 keysym", resource: "Legal/licenses/X11-keysym-NOTICE.txt")
                }
                NavigationLink("UTF8-CPP · BSL-1.0") {
                    LicenseTextView(title: "UTF8-CPP", resource: "Legal/licenses/boost-1.89.0-LICENSE_1_0.txt")
                }
                NavigationLink("rime-prelude · LGPL-3.0") {
                    LicenseTextView(
                        title: "rime-prelude", resource: "PackageManager_PackageManager.bundle/RimePrelude/LICENSE")
                }
                NavigationLink(String(localized: "14 键规则来源 · LGPL-3.0")) {
                    LicenseTextView(title: "rime-clover-flypy", resource: "Legal/licenses/LGPL-3.0.txt")
                }
                NavigationLink(String(localized: "项目源码与规则 · GPL-3.0")) {
                    LicenseTextView(title: "GPL-3.0", resource: "Legal/licenses/GPL-3.0.txt")
                }
            }
            Section {
                upstreamLicense("librime · RIME Developers · BSD-3-Clause", "rime/librime", "1.17.0", "LICENSE")
                upstreamLicense("glog · Google · BSD-3-Clause", "google/glog", "v0.7.1", "COPYING")
                upstreamLicense("LevelDB · Google · BSD-3-Clause", "google/leveldb", "1.23", "LICENSE")
                upstreamLicense("marisa-trie · Susumu Yata · BSD / LGPL", "s-yata/marisa-trie", "v0.3.1", "COPYING.md")
                upstreamLicense("OpenCC · Carbo Kuo · Apache-2.0", "BYVoid/OpenCC", "ver.1.1.9", "LICENSE")
                upstreamLicense(
                    "yaml-cpp · Jesse Beder · MIT", "jbeder/yaml-cpp", "2f86d13775d119edbb69af52e5f566fd65c6953b",
                    "LICENSE")
                Link(
                    "Boost · Boost Software License 1.0",
                    destination: URL(string: "https://www.boost.org/LICENSE_1_0.txt")!)
                upstreamLicense("darts-clone · Susumu Yata · BSD-2-Clause", "s-yata/darts-clone", "master", "COPYING")
            } header: {
                Text("在线许可全文")
            }
        }
        .navigationTitle(String(localized: "第三方许可"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func upstreamLicense(_ title: String, _ repository: String, _ revision: String, _ file: String) -> some View
    {
        Link(title, destination: URL(string: "https://github.com/\(repository)/blob/\(revision)/\(file)")!)
    }
}

private struct LicenseTextView: View {
    let title: String
    let resource: String
    @State private var content = String(localized: "正在读取…")

    var body: some View {
        ScrollView {
            Text(content).font(.footnote).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard let url = Bundle.main.resourceURL?.appendingPathComponent(resource) else {
                content = String(localized: "无法读取许可文件")
                return
            }
            do {
                content = try await KeyboardResourceReadQueue.async {
                    String(decoding: try Data(contentsOf: url), as: UTF8.self)
                }
            } catch { content = String(localized: "无法读取许可文件") }
        }
    }
}
