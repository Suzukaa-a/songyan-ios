import AVFAudio
import PackageManager
import SwiftUI
import UniformTypeIdentifiers
import VoiceKit

@MainActor
final class VoiceSettings: ObservableObject {
    static let shared = VoiceSettings()
    @Published private(set) var model: VoiceModel?
    @Published private(set) var license = ""
    @Published private(set) var busy = false
    /// Set only while a model downloads.
    @Published private(set) var progress: VoiceDownloadProgress?
    /// Set when resumable staged progress exists on disk.
    @Published private(set) var stagedProgress: VoiceDownloadProgress?
    /// Turning voice input on without a model or starting a download confirms Wi-Fi first.
    @Published var offering = false
    @Published var picking = false
    @Published var error: String?
    private var activeTask: Task<Void, Never>?
    private var backgroundConnected = false

    enum Change: Sendable {
        case reload, enable, download(allowExpensiveNetwork: Bool), install(URL), remove
    }

    func connectBackgroundSession() {
        guard !backgroundConnected, let store = VoicePreferences.store else { return }
        backgroundConnected = true
        VoiceModelDownloadCoordinator.shared.configure(stagingDirectory: store.staging) { [weak self] event in
            Task { @MainActor in
                self?.handleDownloadEvent(event)
            }
        }
        Task {
            await VoiceModelDownloadCoordinator.shared.reconnectPendingTasks()
        }
    }

    func pauseDownload() {
        VoiceModelDownloadCoordinator.shared.pause()
    }

    func cancelDownload(discardStaging: Bool = true) {
        activeTask?.cancel()
        VoiceModelDownloadCoordinator.shared.cancel(discardStaging: discardStaging)
    }

    func discardStagedDownload() {
        guard !busy, let store = VoicePreferences.store else { return }
        try? store.discardStaging()
        stagedProgress = nil
    }

    private func handleDownloadEvent(_ event: VoiceModelDownloadCoordinator.Event) {
        switch event {
        case .progress(let value):
            busy = true
            progress = value
            stagedProgress = value
        case .paused(let value):
            busy = false
            progress = nil
            stagedProgress = value.totalBytes > 0 ? value : nil
        case .cancelled(let discarded):
            busy = false
            progress = nil
            if discarded {
                stagedProgress = nil
            } else if let store = VoicePreferences.store {
                stagedProgress = VoiceModelDownloadCoordinator.stagedProgress(in: store.staging)
            }
        case .readyToPromote:
            promoteStagedDownload()
        case .failed(let failure):
            busy = false
            progress = nil
            if let store = VoicePreferences.store {
                stagedProgress = VoiceModelDownloadCoordinator.stagedProgress(in: store.staging)
            }
            if case VoiceModelDownloader.Failure.insufficientStorage(let needed) = failure {
                let size = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
                error = String(localized: "存储空间不足，请先腾出约 \(size)，再试一次。")
            } else if (failure as NSError).code == NSFileWriteOutOfSpaceError {
                error = String(localized: "存储空间不足，请先腾出空间，再试一次。")
            } else {
                error = String(localized: "语音模型下载失败，请检查网络后重试。")
            }
        }
    }

    private func promoteStagedDownload() {
        guard let store = VoicePreferences.store else {
            busy = false
            progress = nil
            return
        }
        busy = true
        progress = nil
        activeTask = Task {
            defer {
                busy = false
                activeTask = nil
            }
            do {
                let work = Task.detached(priority: .userInitiated) {
                    _ = try store.promoteStaging()
                    let current = store.current()
                    let terms = Self.readLicense(for: current)
                    return (current, terms)
                }
                let (current, terms) = try await work.value
                model = current
                license = terms
                stagedProgress = nil
                if current != nil {
                    VoicePreferences.defaults.set(true, forKey: VoicePreferences.enabled)
                }
                if current?.hasEditor != true {
                    VoicePreferences.defaults.set(false, forKey: VoicePreferences.polish)
                }
            } catch {
                stagedProgress = VoiceModelDownloadCoordinator.stagedProgress(in: store.staging)
                self.error = String(localized: "语音模型下载失败，请检查网络后重试。")
            }
        }
    }

    private nonisolated static func readLicense(for model: VoiceModel?) -> String {
        ["NOTICE", "MODEL_LICENSE", "LICENSE"].compactMap { name -> String? in
            guard let file = model?.folder.appendingPathComponent(name) else { return nil }
            return try? String(contentsOf: file, encoding: .utf8)
        }.joined(separator: "\n\n")
    }

    func apply(_ change: Change) {
        guard !busy else { return }
        guard let store = VoicePreferences.store else {
            if case .reload = change, !VoicePreferences.isEnabled { return }
            error = String(localized: "无法读取语音模型，请重新打开松烟。")
            return
        }
        if case .download(let allowExpensiveNetwork) = change {
            connectBackgroundSession()
            do {
                let staging = try store.prepareStaging()
                busy = true
                progress = stagedProgress ?? VoiceDownloadProgress(downloadedBytes: 0, totalBytes: 0)
                VoiceModelDownloadCoordinator.shared.startOrResume(
                    in: staging, allowExpensiveNetwork: allowExpensiveNetwork)
            } catch {
                busy = false
                progress = nil
                if (error as NSError).code == NSFileWriteOutOfSpaceError {
                    self.error = String(localized: "存储空间不足，请先腾出空间，再试一次。")
                } else {
                    self.error = String(localized: "语音模型下载失败，请检查网络后重试。")
                }
            }
            return
        }
        busy = true
        activeTask = Task {
            defer {
                busy = false
                activeTask = nil
            }
            do {
                let work = Task.detached(priority: .userInitiated) {
                    switch change {
                    case .download:
                        break
                    case .install(let url):
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        _ = try await store.install { try VoicePackageArchive.unpack(url, into: $0) }
                    case .remove:
                        try store.remove()
                    case .reload, .enable:
                        break
                    }
                    let model = store.current()
                    let license = Self.readLicense(for: model)
                    let staged = VoiceModelDownloadCoordinator.stagedProgress(in: store.staging)
                    return (model, license, staged)
                }
                let (current, terms, staged) = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                model = current
                license = terms
                stagedProgress = staged
                switch change {
                case .enable, .download, .install:
                    guard current != nil else {
                        offering = true
                        return
                    }
                    VoicePreferences.defaults.set(true, forKey: VoicePreferences.enabled)
                case .remove:
                    VoicePreferences.defaults.set(false, forKey: VoicePreferences.enabled)
                case .reload:
                    guard VoicePreferences.isEnabled else { return }
                    if current == nil {
                        VoicePreferences.defaults.set(false, forKey: VoicePreferences.enabled)
                        error = String(localized: "找不到语音模型，请重新下载或导入。")
                    }
                }
                if current?.hasEditor != true { VoicePreferences.defaults.set(false, forKey: VoicePreferences.polish) }
            } catch is CancellationError {
                return
            } catch VoiceModelDownloader.Failure.insufficientStorage(let needed) {
                let size = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
                error = String(localized: "存储空间不足，请先腾出约 \(size)，再试一次。")
            } catch {
                if case .remove = change {
                    self.error = String(localized: "未能删除语音模型，请重试。")
                } else if (error as NSError).code == NSFileWriteOutOfSpaceError {
                    self.error = String(localized: "存储空间不足，请先腾出空间，再试一次。")
                } else {
                    self.error = String(localized: "导入失败，请选择完整的语音模型 ZIP 文件。")
                }
            }
        }
    }
}

struct VoiceInputSettingsView: View {
    @ObservedObject private var settings = VoiceSettings.shared
    @AppStorage(VoicePreferences.enabled, store: VoicePreferences.defaults) private var enabled = false
    @AppStorage(VoicePreferences.polish, store: VoicePreferences.defaults) private var polish = false
    @AppStorage(VoicePreferences.spaced, store: VoicePreferences.defaults) private var spaced = false
    @AppStorage(VoicePreferences.reviewBeforeInsert, store: VoicePreferences.defaults) private var reviewBeforeInsert =
        false
    @AppStorage(VoicePreferences.ending, store: VoicePreferences.defaults) private var ending =
        VoicePreferences.defaultEnding.rawValue
    @State private var deleting = false
    @State private var cancellingDownload = false
    @State private var preview = ""
    @State private var microphoneDenied = false
    @Environment(\.openURL) private var openURL

    private static func formattedProgressBytes(_ progress: VoiceDownloadProgress) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = false
        let downloaded = formatter.string(fromByteCount: progress.downloadedBytes)
        let total = formatter.string(fromByteCount: progress.totalBytes)
        return "\(downloaded) / \(total)"
    }

    private var recognition: Binding<Bool> {
        Binding(
            get: { enabled },
            set: { requested in
                if requested {
                    settings.apply(.enable)
                } else {
                    enabled = false
                    preview = ""
                }
            })
    }

    private func checkMicrophone(asking: Bool) {
        Task {
            if asking { _ = await AVAudioApplication.requestRecordPermission() }
            microphoneDenied = AVAudioApplication.shared.recordPermission == .denied
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(String(localized: "离线识别"), isOn: recognition)
                    .disabled(settings.busy)
                    .accessibilityIdentifier("voice.recognition-toggle")
                if settings.model?.hasEditor == true {
                    Toggle(String(localized: "后处理"), isOn: $polish)
                        .disabled(!enabled || settings.busy)
                }
                if enabled, microphoneDenied {
                    Button(String(localized: "在系统设置中允许使用麦克风")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "支持普通话、粤语和英语。"))
                    if settings.model?.hasEditor == true {
                        Text(String(localized: "后处理会补上标点，整理数字格式，去掉重复的词和语气词。"))
                    }
                    if enabled {
                        Text(String(localized: "在其他 App 里使用时，请为松烟键盘打开「允许完全访问」。"))
                    }
                }
            }

            if settings.model != nil {
                Section {
                    Toggle(String(localized: "中英文之间加空格"), isOn: $spaced)
                        .disabled(!enabled || settings.busy)
                        .accessibilityIdentifier("voice.spacing-toggle")
                } footer: {
                    Text(
                        spaced
                            ? String(localized: "例如：我很 like 这样的设计。") : String(localized: "例如：我很like这样的设计。"))
                }
            }

            if settings.model?.hasEditor == true, polish {
                Section {
                    Picker(String(localized: "句末标点"), selection: $ending) {
                        Text(String(localized: "关")).tag(Dictation.Ending.off.rawValue)
                        Text(String(localized: "仅长句")).tag(Dictation.Ending.long.rawValue)
                        Text(String(localized: "开")).tag(Dictation.Ending.on.rawValue)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!enabled || settings.busy)
                    .accessibilityIdentifier("voice.ending-picker")
                } header: {
                    Text(String(localized: "句末标点"))
                } footer: {
                    if ending == Dictation.Ending.long.rawValue {
                        Text(String(localized: "超过 15 个字才加。"))
                    }
                }
            }

            Section {
                Picker(String(localized: "听写结束后"), selection: $reviewBeforeInsert) {
                    Text(String(localized: "直接上屏")).tag(false)
                    Text(String(localized: "先校对")).tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("voice.commit-picker")
            } header: {
                Text(String(localized: "听写结束后"))
            }

            Section {
                if let progress = settings.progress, progress.totalBytes == 0 || progress.fraction < 1 {
                    VStack(alignment: .leading, spacing: 8) {
                        let percent = progress.fraction.formatted(.percent.precision(.fractionLength(0)))
                        HStack {
                            Text(String(localized: "正在下载语音模型… \(percent)"))
                                .font(.subheadline)
                                .monospacedDigit()
                            if progress.totalBytes > 0 {
                                Spacer()
                                Text(verbatim: Self.formattedProgressBytes(progress))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        ProgressView(value: progress.fraction)
                    }
                    .padding(.vertical, 4)
                    Button(String(localized: "暂停下载")) { settings.pauseDownload() }
                    Button(String(localized: "取消下载"), role: .destructive) { cancellingDownload = true }
                } else if settings.busy {
                    ProgressView(String(localized: "正在读取语音模型…"))
                } else {
                    if let staged = settings.stagedProgress, staged.totalBytes > 0,
                        staged.downloadedBytes < staged.totalBytes
                    {
                        VStack(alignment: .leading, spacing: 8) {
                            let percent = staged.fraction.formatted(.percent.precision(.fractionLength(0)))
                            HStack {
                                Text(String(localized: "已暂停下载… \(percent)"))
                                    .font(.subheadline)
                                    .monospacedDigit()
                                Spacer()
                                Text(verbatim: Self.formattedProgressBytes(staged))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            ProgressView(value: staged.fraction)
                        }
                        .padding(.vertical, 4)
                        Button {
                            settings.offering = true
                        } label: {
                            Label(String(localized: "继续下载"), systemImage: "play.fill")
                        }
                        Button(String(localized: "删除已下载文件"), role: .destructive) {
                            settings.discardStagedDownload()
                        }
                    } else if settings.model == nil {
                        Button {
                            settings.offering = true
                        } label: {
                            Label(String(localized: "下载语音模型（约 694 MB）"), systemImage: "icloud.and.arrow.down")
                        }
                    }
                    Button {
                        settings.picking = true
                    } label: {
                        Label(String(localized: "导入语音模型"), systemImage: "square.and.arrow.down")
                    }
                    if !settings.license.isEmpty {
                        NavigationLink {
                            ScrollView {
                                Text(verbatim: settings.license).font(.footnote).textSelection(.enabled).padding()
                            }.navigationTitle(String(localized: "模型许可"))
                        } label: {
                            Text(String(localized: "模型许可"))
                        }
                    }
                    if settings.model != nil {
                        Button(String(localized: "删除语音模型"), role: .destructive) { deleting = true }
                    }
                }
            }

            if enabled, settings.model != nil {
                Section {
                    VoiceToolbarButton(target: .preview(show: { preview = $0 }))
                        .frame(minWidth: 44, minHeight: 44)
                    if !preview.isEmpty {
                        Text(verbatim: preview).textSelection(.enabled)
                    }
                } header: {
                    Text(String(localized: "试说一句"))
                } footer: {
                    Text(String(localized: "按住说话，松开结束。下滑取消，上滑保持听写，轻点结束。"))
                }
            }
        }
        .navigationTitle(String(localized: "语音输入"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // The installed package can outlive the microphone preference.
            settings.connectBackgroundSession()
            settings.apply(.reload)
            checkMicrophone(asking: false)
        }
        .onChange(of: enabled) { _, on in if on { checkMicrophone(asking: true) } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            checkMicrophone(asking: false)
        }
        .confirmationDialog(
            settings.stagedProgress != nil
                ? String(localized: "继续下载语音模型") : String(localized: "还没有语音模型"),
            isPresented: $settings.offering, titleVisibility: .visible
        ) {
            if settings.stagedProgress != nil {
                Button(String(localized: "仅用 Wi-Fi 继续下载")) {
                    settings.apply(.download(allowExpensiveNetwork: false))
                }
                Button(String(localized: "使用流量继续下载")) {
                    settings.apply(.download(allowExpensiveNetwork: true))
                }
            } else {
                Button(String(localized: "仅用 Wi-Fi 下载")) {
                    settings.apply(.download(allowExpensiveNetwork: false))
                }
                Button(String(localized: "使用流量下载")) {
                    settings.apply(.download(allowExpensiveNetwork: true))
                }
                Button(String(localized: "从文件导入")) { settings.picking = true }
            }
        } message: {
            Text(String(localized: "下载时建议连接 Wi-Fi。"))
        }
        .confirmationDialog(
            String(localized: "要取消下载吗？"), isPresented: $cancellingDownload, titleVisibility: .visible
        ) {
            Button(String(localized: "暂停并保留进度")) { settings.pauseDownload() }
            Button(String(localized: "取消并删除已下载文件"), role: .destructive) {
                settings.cancelDownload(discardStaging: true)
            }
        }
        .fileImporter(isPresented: $settings.picking, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url): settings.apply(.install(url))
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    settings.error = String(localized: "文件打不开，请重新选择。")
                }
            }
        }
        .confirmationDialog(String(localized: "要删除语音模型吗？"), isPresented: $deleting, titleVisibility: .visible) {
            Button(String(localized: "删除"), role: .destructive) {
                preview = ""
                settings.apply(.remove)
            }
        }
        .alert(
            String(localized: "语音输入"),
            isPresented: Binding(
                get: { settings.error != nil }, set: { if !$0 { settings.error = nil } }
            )
        ) {
            Button(String(localized: "好")) { settings.error = nil }
        } message: {
            Text(verbatim: settings.error ?? "")
        }
    }
}
