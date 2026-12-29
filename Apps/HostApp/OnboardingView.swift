import KeyboardCore
import PackageManager
import SwiftUI

/// First-run setup guide (can be re-entered):
///  1. add the keyboard to the system and explain Full Access (the built-in offline pinyin types without any scheme);
///  2. add / start using an input scheme as needed; an applied source that supports management links straight to "User Keyboards";
///  3. finally, try typing.
///
/// Navigation is actionable: with no source enabled it opens the "Input Schemes" page, and custom pinyin does not open the
/// inapplicable user-keyboard management page.
/// Real install/apply state is refreshed on return.
///
/// `Presentation` decides navigation ownership; never nest a second stack inside an existing one:
///  - `.standalone`: owned by first launch (`HostRootView`); this page creates its own `NavigationStack`.
///  - `.pushed`: entered from Settings (which already has an outer stack); this page creates no stack and registers path navigation on the outer one.
///
/// With no published scheme, the keyboard uses its bundled pinyin; the guide keeps that default visible alongside downloads.
/// "Skip" only enters the home page and does not mark the guide completed; only finishing the guide does.
struct OnboardingView: View {
    /// Navigation ownership: standalone on first launch (own stack), pushed when reused from Settings (outer stack).
    enum Presentation { case standalone, pushed }

    let presentation: Presentation
    /// Finish the guide (host writes the completion mark and enters home); when nil this page marks completion and dismisses itself (Settings reuse).
    var onFinish: (() -> Void)? = nil
    /// Skip (host enters home without marking completion); when nil, only dismisses.
    var onSkip: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var backups = ConfigurationBackupModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(AppSettings.onboardingCompletedKey) private var onboardingCompleted = false
    @StateObject private var center = KeyboardSelectionCenter.shared
    @StateObject private var imports = DictionaryImportCenter.shared
    @StateObject private var schemeImports = SchemeImportCenter.shared

    @State private var step = 0
    @State private var downloadedSource: SchemeURLDownloadService.Result?
    @State private var showingDownloadedScheme = false
    @State private var verificationText = ""
    @FocusState private var verificationFocused: Bool
    @State private var statusLine = String(localized: "读取中…")
    @State private var hasRealScheme = false
    @State private var activeSupportsUserKeyboards = false
    @State private var activeSongyanPinyinPackageID: String?
    /// Structured refresh tick: bumped on return to foreground / install-apply state changes, rerunning `.task(id:)`.
    @State private var refreshTick = 0
    /// Whether the keyboard has ever appeared with Full Access (judged by a presence marker the keyboard writes; refreshed on return to foreground).
    @State private var keyboardSeenWithFullAccess = false

    init(
        presentation: Presentation = .pushed,
        initialStep: Int = 0,
        onFinish: (() -> Void)? = nil,
        onSkip: (() -> Void)? = nil
    ) {
        self.presentation = presentation
        _step = State(initialValue: initialStep)
        self.onFinish = onFinish
        self.onSkip = onSkip
    }

    /// Pages reachable from the guide (all generic, not tied to any source).
    private enum Destination: Hashable {
        case schemeList
        case addScheme
        case userKeyboard
    }

    var body: some View {
        switch presentation {
        case .standalone:
            // First launch: this page owns the navigation stack.
            NavigationStack { content }
        case .pushed:
            // Settings reuse: no stack is created; destinations register on the outer stack; NavigationStack is not nested.
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 0) {
            TabView(selection: $step) {
                ForEach(Array(steps.enumerated()), id: \.offset) { i, item in
                    stepCard(i, item)
                        .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            // Only someone who already has a backup in iCloud has anything to restore.
            if presentation == .standalone && step == 0 && !backups.cloudItems.isEmpty {
                NavigationLink(String(localized: "已有备份？从 iCloud 恢复")) { LearningBackupView() }
                    .padding(.top, 8)
            }

            // Native page dots overlay the scroll view and obscure large text.
            HStack(spacing: 8) {
                ForEach(steps.indices, id: \.self) { index in
                    Circle()
                        .fill(index == step ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: 8, height: 8)
                }
            }
            .padding(.vertical, 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "引导进度"))
            .accessibilityValue(String(localized: "第 \(step + 1) 步，共 \(steps.count) 步"))
            .accessibilityAdjustableAction { direction in
                withAnimation {
                    switch direction {
                    case .increment: step = min(step + 1, steps.count - 1)
                    case .decrement: step = max(step - 1, 0)
                    @unknown default: break
                    }
                }
            }

            let navigationLayout =
                dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout())
            navigationLayout {
                if step > 0 {
                    Button {
                        withAnimation { step -= 1 }
                    } label: {
                        Text("上一步")
                            .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                    }
                    .buttonStyle(.bordered)
                }
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                Button {
                    if step < steps.count - 1 { withAnimation { step += 1 } } else { finish() }
                } label: {
                    Text(
                        step == 1
                            ? String(localized: "继续试打")
                            : (step < steps.count - 1 ? String(localized: "下一步") : String(localized: "完成"))
                    )
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .navigationTitle(presentation == .standalone ? String(localized: "欢迎使用松烟") : String(localized: "键盘与完全访问"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if presentation == .standalone {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "跳过")) { skip() }
                }
            }
        }
        // Destinations use view-based NavigationLink: pushing this page from the home page (a view-based link) and then appending a
        // value-based path makes SwiftUI rebuild the stack and reset this page to the first step.
        // Refresh exactly once on the first frame: `.task(id:)` runs once on first appearance and reruns when the refresh key
        // changes, which only reacts to return-to-foreground and real install/apply changes; paging does not reread the scheme list.
        // Not `.onAppear { Task { ... } }`: that would run the first frame twice, and a bare `Task` is not cancelled when the view
        // disappears, leaving a late-write race on `statusLine`.
        .task {
            // Start installing the bundled Songyan Pinyin scheme while the user sets up the
            // keyboard in Step 1 so it is ready by Step 2 without skipping onboarding.
            await schemeImports.installBuiltinPackage().value
            refreshTick &+= 1
        }
        .task(id: refreshKey) { await refreshStatus() }
        .onChange(of: step) { _, value in
            if value != 2 { verificationFocused = false }
            if presentation == .standalone {
                UserDefaults.standard.set(value, forKey: AppSettings.onboardingStepKey)
            }
        }
        .onDisappear { verificationFocused = false }
        .navigationDestination(isPresented: $showingDownloadedScheme) {
            SchemePackageImportView(downloadedSource: downloadedSource)
        }
        .onChange(of: scenePhase) { _, value in
            if value == .active {
                refreshTick &+= 1
                if hasBundledSongyanPinyin && !hasRealScheme {
                    Task {
                        await schemeImports.installBuiltinPackage().value
                        refreshTick &+= 1
                    }
                }
            }
        }
        // Structured replacement for "refresh in onAppear on return to this page": reruns only on real install/apply state changes,
        // not on every redraw, and does not race the first-frame `.task` (`onChange` ignores the initial value).
        .onChange(of: center.applicationPhase) { _, _ in refreshTick &+= 1 }
        .onChange(of: imports.selectionRevision) { _, _ in refreshTick &+= 1 }
        .onChange(of: schemeImports.selectionRevision) { _, _ in refreshTick &+= 1 }
    }

    /// Status refresh key: reruns on appear, return to foreground and real install/apply changes, not on step changes.
    private var refreshKey: OnboardingRefreshKey {
        OnboardingRefreshKey(refreshTick: refreshTick)
    }

    @ViewBuilder
    private func destinationView(_ destination: Destination) -> some View {
        switch destination {
        case .schemeList:
            InputSchemeListView()
        case .addScheme:
            SchemePackageImportView()
        case .userKeyboard:
            UserKeyboardManagementView()
        }
    }

    private var hasBundledSongyanPinyin: Bool {
        SchemeImportCenter.bundledSongyanPinyinURL != nil
    }

    /// The bundled scheme is still being checked or installed (nil: the check has not run yet).
    private var preparingBundledScheme: Bool {
        guard hasBundledSongyanPinyin, !hasRealScheme else { return false }
        return schemeImports.busy || schemeImports.bundledInstallResult == nil
            || schemeImports.bundledInstallResult == .inProgress
    }

    /// Retrying only helps after a failed attempt; a package the user deleted stays deleted.
    private var bundledSchemeFailed: Bool {
        hasBundledSongyanPinyin && !hasRealScheme && schemeImports.bundledInstallResult == .failed
    }

    /// Steps: add the keyboard to the system first, review the bundled Songyan Pinyin (or add schemes), and finally try typing.
    private var steps: [(title: String, body: String)] {
        let step2: (title: String, body: String)
        if activeSongyanPinyinPackageID != nil {
            step2 = (
                String(localized: "松烟拼音已就绪"),
                String(localized: "\(statusLine)\n\n松烟拼音已内置并默认启用，包含全拼以及小鹤、自然码、微软双拼，无需下载即可直接打字。")
            )
        } else if preparingBundledScheme {
            step2 = (
                String(localized: "输入方式"),
                String(localized: "正在准备内置的松烟拼音（包含全拼以及小鹤、自然码、微软双拼），稍候即可直接试打。")
            )
        } else if bundledSchemeFailed {
            step2 = (
                String(localized: "输入方式"),
                String(localized: "内置松烟拼音未能自动完成准备，请轻点下方按钮重试，或浏览更多输入方案。")
            )
        } else if hasRealScheme {
            step2 = (
                String(localized: "输入方式"),
                String(localized: "\(statusLine)\n\n你可以直接开始试打，或在这里调整键盘与输入方式。")
            )
        } else {
            step2 = (
                String(localized: "下载输入方式"),
                String(localized: "\(statusLine)\n\n下载推荐输入方案后即可开始打字。")
            )
        }
        return [
            (
                String(localized: "添加键盘"),
                String(
                    localized:
                        "前往系统「设置」，轻点「键盘」并添加「松烟」。\n\n键盘不会连接网络，输入内容仅在设备端处理。不开启「允许完全访问」也能正常打字；按键声音、常用语、离线语音输入等少数功能需要开启。")
            ),
            step2,
            (
                String(localized: "试一试"),
                String(localized: "轻点下方输入框，长按 🌐 键并选择「松烟」。")
            ),
        ]
    }

    private func stepIcon(_ index: Int) -> String {
        switch index {
        case 0: return "keyboard"
        case 1: return "character.book.closed"
        case 2: return "text.cursor"
        default: return "star"
        }
    }

    private func stepCard(_ index: Int, _ item: (title: String, body: String)) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header icon and step progress
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                            .frame(width: 52, height: 52)
                        Image(systemName: stepIcon(index))
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("第 \(index + 1) 步 / 共 \(steps.count) 步")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(item.title)
                            .font(.title2.bold())
                    }
                }
                .padding(.top, 4)

                Text(item.body)
                    .font(.body)
                    .lineSpacing(4)
                    .foregroundStyle(.primary)

                if index == 0 {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: keyboardSeenWithFullAccess ? "clock" : "circle.dashed")
                                .font(.system(size: 20))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                if keyboardSeenWithFullAccess {
                                    Text("曾检测到已开启完全访问。若更改了系统设置，请重新确认。")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("尚未检测到键盘状态")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text("不开启完全访问也能打字，只是这里确认不到；开启后调出一次键盘即可确认。")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemBackground))
                        )

                        Link(String(localized: "前往设置"), destination: URL(string: UIApplication.openSettingsURLString)!)
                            .accessibilityIdentifier("onboarding.openSettings")
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)

                        Text("打开后轻点「键盘」；也可以在「通用」→「键盘」→「键盘」中添加。")
                            .font(.footnote).foregroundStyle(.secondary)

                        NavigationLink(String(localized: "哪些功能需要完全访问")) { FullAccessView() }
                            .accessibilityIdentifier("onboarding.fullAccessDetails")
                    }
                }

                if index == 1 {
                    VStack(alignment: .leading, spacing: 12) {
                        if let songyanID = activeSongyanPinyinPackageID {
                            NavigationLink {
                                SongyanPinyinSettingsView(packageID: songyanID)
                            } label: {
                                HStack {
                                    Label(String(localized: "松烟拼音设置"), systemImage: "sparkles")
                                    Spacer()
                                    Image(systemName: "chevron.forward")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        } else if preparingBundledScheme {
                            ProgressView(String(localized: "正在安装…"))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 8)
                        } else if bundledSchemeFailed {
                            Button {
                                Task {
                                    await schemeImports.installBuiltinPackage().value
                                    refreshTick &+= 1
                                }
                            } label: {
                                Label(String(localized: "重试准备松烟拼音"), systemImage: "arrow.clockwise")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        } else if !hasRealScheme {
                            RecommendedInputMethodsView(center: schemeImports) { result in
                                downloadedSource = result
                                showingDownloadedScheme = true
                            }
                        }

                        NavigationLink {
                            destinationView(selectionDestination)
                        } label: {
                            HStack {
                                if activeSupportsUserKeyboards {
                                    Label(UserTerminology.userKeyboard, systemImage: "keyboard")
                                } else {
                                    Label(
                                        String(localized: "已安装的\(UserTerminology.inputScheme)"),
                                        systemImage: "list.bullet"
                                    )
                                }
                                Spacer()
                                Image(systemName: "chevron.forward")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        NavigationLink {
                            destinationView(.addScheme)
                        } label: {
                            HStack {
                                Label(String(localized: "浏览更多输入方案"), systemImage: "arrow.down.circle.fill")
                                Spacer()
                                Image(systemName: "chevron.forward")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                }

                if index == 2 {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("试打区域")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField(String(localized: "轻点此处输入"), text: $verificationText, axis: .vertical)
                                .focused($verificationFocused)
                                .padding(12)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color(uiColor: .secondarySystemBackground))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                                )
                        }

                        Label(String(localized: "成功调出「松烟」键盘即表示设置完成。"), systemImage: "hand.tap")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
            .padding(.bottom, 32)
        }
    }

    /// Step 2 goes straight to the management page only when the applied source supports user keyboards; first-time enablement or custom
    /// pinyin opens the scheme list first.
    private var selectionDestination: Destination {
        activeSupportsUserKeyboards ? .userKeyboard : .schemeList
    }

    private func finish() {
        verificationFocused = false
        onboardingCompleted = true
        if let onFinish { onFinish() } else { dismiss() }
    }

    /// Skip: enters home without marking completion (does not pretend it is done).
    private func skip() {
        verificationFocused = false
        if let onSkip { onSkip() } else { dismiss() }
    }

    /// A published scheme takes precedence; otherwise the bundled pinyin remains available.
    /// Driven by structured `.task(id:)`; once the task is cancelled (view disappears / key changes and reruns),
    /// nothing is written after a mid-way await, avoiding late writes.
    ///
    /// The `activation` read (`Data(contentsOf:)`) runs on `KeyboardResourceReadQueue` and never stays on the MainActor;
    /// only plain display inputs return to the main thread to derive text.
    private func refreshStatus() async {
        keyboardSeenWithFullAccess = KeyboardPresenceStamp.lastFullAccessSeen() != nil
        await center.refresh()
        await schemeImports.refresh()
        await imports.refresh()
        guard !Task.isCancelled else { return }
        let inputs = await AppliedSelectionDisplayLoader.load()
        guard !Task.isCancelled else { return }
        let summary = AppliedSelectionDisplaySummary.make(from: inputs)
        statusLine =
            summary.hasRealScheme
            ? summary.statusLine
            : (hasBundledSongyanPinyin ? String(localized: "正在准备松烟拼音…") : String(localized: "尚未安装输入方案"))
        hasRealScheme = summary.hasRealScheme
        activeSupportsUserKeyboards =
            summary.hasRealScheme
            && inputs?.resourceKind != KeyboardRecipeStore.ResourceKind.userDictionary.rawValue
        if summary.hasRealScheme, let packageID = center.lastReadSnapshot?.packageID,
            let pkg = schemeImports.installedPackages.first(where: { $0.id == packageID }),
            SongyanPinyinScheme.isSongyanPinyin(schemaIDs: pkg.schemas.map(\.id))
        {
            activeSongyanPinyinPackageID = packageID
        } else {
            activeSongyanPinyinPackageID = nil
        }
    }
}
