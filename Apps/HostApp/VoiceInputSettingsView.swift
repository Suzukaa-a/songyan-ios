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
    /// Turning voice input on without a model asks where to get one.
    @Published var offering = false
    @Published var picking = false
    @Published var error: String?
    private var activeTask: Task<Void, Never>?
    private var connected = false
    private var promoting = false
    private var cancelled = false
    private var downloadAttempt = 0

    #if canImport(UIKit)
        private var prepareTaskID = UIBackgroundTaskIdentifier.invalid
        private var promoteTaskID = UIBackgroundTaskIdentifier.invalid

        private func endTask(_ id: inout UIBackgroundTaskIdentifier) {
            guard id != .invalid else { return }
            let current = id
            id = .invalid
            UIApplication.shared.endBackgroundTask(current)
        }

        private func beginPrepareTask() {
            endTask(&prepareTaskID)
            prepareTaskID = UIApplication.shared.beginBackgroundTask(withName: "PrepareVoiceModelDownload") {
                [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.endTask(&self.prepareTaskID)
                }
            }
        }

        private func beginPromoteTask() {
            endTask(&promoteTaskID)
            promoteTaskID = UIApplication.shared.beginBackgroundTask(withName: "PromoteVoiceModelDownload") {
                [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.endTask(&self.promoteTaskID)
                }
            }
        }
    #endif

    enum Change: Sendable {
        case reload, enable, download, install(URL), remove
    }

    func connectBackgroundSession() {
        guard !connected, let store = VoicePreferences.store else { return }
        connected = true
        let coordinator = VoiceModelDownloadCoordinator.shared
        coordinator.configure(stagingDirectory: store.staging) { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event) }
            }
        }
        Task { await coordinator.reconnect() }
    }

    func cancelDownload() {
        downloadAttempt &+= 1
        cancelled = true
        activeTask?.cancel()
        activeTask = nil
        #if canImport(UIKit)
            endTask(&prepareTaskID)
        #endif
        VoiceModelDownloadCoordinator.shared.cancel()
        if let store = VoicePreferences.store { try? store.discardStaging() }
        busy = false
        progress = nil
    }

    private func handle(_ event: VoiceModelDownloadCoordinator.Event) {
        guard !cancelled else { return }
        switch event {
        case .progress(let value):
            busy = true
            progress = value
        case .readyToPromote:
            promoteDownloadedModel()
        case .failed(let failure):
            if let store = VoicePreferences.store { try? store.discardStaging() }
            busy = false
            progress = nil
            reportDownloadError(failure)
        }
    }

    private func promoteDownloadedModel() {
        guard !promoting, let store = VoicePreferences.store else { return }
        promoting = true
        busy = true
        progress = nil
        #if canImport(UIKit)
            beginPromoteTask()
        #endif
        Task {
            defer {
                #if canImport(UIKit)
                    endTask(&promoteTaskID)
                #endif
                promoting = false
                if progress == nil { busy = false }
            }
            do {
                let (current, terms) = try await Task.detached(priority: .userInitiated) {
                    if FileManager.default.fileExists(atPath: store.staging.path) { _ = try store.promoteStaging() }
                    return Self.loadInstalled(from: store)
                }.value
                model = current
                license = terms
                if current != nil { VoicePreferences.defaults.set(true, forKey: VoicePreferences.enabled) }
                if current?.hasEditor != true { VoicePreferences.defaults.set(false, forKey: VoicePreferences.polish) }
            } catch {
                self.error = String(localized: "语音模型下载失败，请检查网络后重试。")
            }
        }
    }

    private func reportDownloadError(_ failure: Error) {
        if case VoiceModelDownloader.Failure.insufficientStorage(let needed) = failure {
            let size = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
            error = String(localized: "存储空间不足，请先腾出约 \(size)，再试一次。")
        } else if (failure as NSError).code == NSFileWriteOutOfSpaceError {
            error = String(localized: "存储空间不足，请先腾出空间，再试一次。")
        } else {
            error = String(localized: "语音模型下载失败，请检查网络后重试。")
        }
    }

    private nonisolated static func loadInstalled(from store: VoiceStore) -> (VoiceModel?, String) {
        let model = store.current()
        let license = ["NOTICE", "MODEL_LICENSE", "LICENSE"].compactMap { name -> String? in
            guard let file = model?.folder.appendingPathComponent(name) else { return nil }
            return try? String(contentsOf: file, encoding: .utf8)
        }.joined(separator: "\n\n")
        return (model, license)
    }

    func apply(_ change: Change) {
        guard !busy else { return }
        guard let store = VoicePreferences.store else {
            if case .reload = change, !VoicePreferences.isEnabled { return }
            error = String(localized: "无法读取语音模型，请重新打开松烟。")
            return
        }
        if case .download = change {
            startDownload(in: store)
            return
        }
        busy = true
        activeTask = Task {
            defer {
                if progress == nil { busy = false }
                activeTask = nil
            }
            do {
                let work = Task.detached(priority: .userInitiated) {
                    switch change {
                    case .install(let url):
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        _ = try await store.install { try VoicePackageArchive.unpack(url, into: $0) }
                    case .remove:
                        try store.remove()
                    case .reload, .enable, .download:
                        break
                    }
                    return Self.loadInstalled(from: store)
                }
                let (current, terms) = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                model = current
                license = terms
                switch change {
                case .enable, .install:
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
                case .download:
                    break
                }
                if current?.hasEditor != true { VoicePreferences.defaults.set(false, forKey: VoicePreferences.polish) }
            } catch is CancellationError {
                return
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

    private func startDownload(in store: VoiceStore) {
        connectBackgroundSession()
        downloadAttempt &+= 1
        let attempt = downloadAttempt
        cancelled = false
        busy = true
        progress = VoiceDownloadProgress(downloadedBytes: 0, totalBytes: 0)
        #if canImport(UIKit)
            beginPrepareTask()
        #endif
        activeTask = Task {
            defer {
                if downloadAttempt == attempt {
                    #if canImport(UIKit)
                        endTask(&prepareTaskID)
                    #endif
                    activeTask = nil
                }
            }
            do {
                let allowExpensive = await VoiceModelDownloadCoordinator.isCurrentNetworkExpensive()
                let work = Task.detached(priority: .userInitiated) {
                    try await VoiceModelDownloadCoordinator.shared.start(
                        in: store.prepareStaging(), allowExpensiveNetwork: allowExpensive)
                }
                try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
            } catch is CancellationError {
                guard downloadAttempt == attempt else { return }
                try? store.discardStaging()
                (busy, progress) = (false, nil)
            } catch {
                guard downloadAttempt == attempt else { return }
                try? store.discardStaging()
                (busy, progress) = (false, nil)
                reportDownloadError(error)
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
    @State private var preview = ""
    @State private var microphoneDenied = false
    @Environment(\.openURL) private var openURL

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
                        Text(String(localized: "正在下载语音模型… \(percent)"))
                            .font(.subheadline)
                            .monospacedDigit()
                        ProgressView(value: progress.fraction)
                    }
                    .padding(.vertical, 4)
                    Button(String(localized: "取消下载"), role: .cancel) { settings.cancelDownload() }
                } else if settings.busy {
                    ProgressView(String(localized: "正在读取语音模型…"))
                } else {
                    if settings.model == nil {
                        Button {
                            settings.apply(.download)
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
            settings.apply(.reload)
            checkMicrophone(asking: false)
        }
        .onChange(of: enabled) { _, on in if on { checkMicrophone(asking: true) } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            checkMicrophone(asking: false)
        }
        .confirmationDialog(
            String(localized: "还没有语音模型"), isPresented: $settings.offering, titleVisibility: .visible
        ) {
            Button(String(localized: "下载（约 694 MB）")) { settings.apply(.download) }
            Button(String(localized: "从文件导入")) { settings.picking = true }
        } message: {
            Text(String(localized: "下载时建议连接 Wi-Fi。"))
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
