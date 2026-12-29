import AVFAudio
import PackageManager
import SwiftUI
import UniformTypeIdentifiers
import VoiceKit

@MainActor
private final class VoiceSettings: ObservableObject {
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

    enum Change: Sendable {
        case reload, enable, download, install(URL), remove
    }

    func cancelDownload() {
        activeTask?.cancel()
    }

    /// iOS suspends the transfer with the app, so the screen must not lock during a download.
    private func keepAwake(_ value: Bool) {
        #if canImport(UIKit)
            UIApplication.shared.isIdleTimerDisabled = value
        #endif
    }

    func apply(_ change: Change) {
        guard !busy else { return }
        guard let store = VoicePreferences.store else {
            if case .reload = change, !VoicePreferences.isEnabled { return }
            error = String(localized: "无法读取语音模型，请重新打开松烟。")
            return
        }
        busy = true
        if case .download = change {
            progress = VoiceDownloadProgress(downloadedBytes: 0, totalBytes: 0)
            keepAwake(true)
        }
        activeTask = Task {
            defer {
                busy = false
                if progress != nil { keepAwake(false) }
                progress = nil
                activeTask = nil
            }
            do {
                let work = Task.detached(priority: .userInitiated) {
                    switch change {
                    case .download:
                        _ = try await store.install { folder in
                            try await VoiceModelDownloader.download(into: folder) { progress in
                                Task { @MainActor in
                                    if self.progress != nil { self.progress = progress }
                                }
                            }
                        }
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
                    let license = ["NOTICE", "MODEL_LICENSE", "LICENSE"].compactMap { name -> String? in
                        guard let file = model?.folder.appendingPathComponent(name) else { return nil }
                        return try? String(contentsOf: file, encoding: .utf8)
                    }.joined(separator: "\n\n")
                    return (model, license)
                }
                let (current, terms) = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                model = current
                license = terms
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
                } else if case .download = change {
                    self.error = String(localized: "语音模型下载失败，请检查网络后重试。")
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
    private enum MicrophoneStatus {
        case granted, denied, undetermined
    }

    @State private var deleting = false
    @State private var preview = ""
    @State private var microphoneStatus: MicrophoneStatus = .undetermined
    @State private var fullAccessSeen = false
    @State private var readinessExpanded = false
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

    private var modelReady: Bool { settings.model != nil }
    private var microphoneReady: Bool { microphoneStatus == .granted }
    private var allReady: Bool { modelReady && microphoneReady && fullAccessSeen }

    private func refreshFullAccess() {
        fullAccessSeen = KeyboardPresenceStamp.lastFullAccessSeen() != nil
    }

    private func updateMicrophoneStatus() {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: microphoneStatus = .granted
        case .denied: microphoneStatus = .denied
        case .undetermined: microphoneStatus = .undetermined
        @unknown default: microphoneStatus = .undetermined
        }
    }

    private func checkMicrophone(asking: Bool) {
        refreshFullAccess()
        updateMicrophoneStatus()
        guard asking else { return }
        Task {
            _ = await AVAudioApplication.requestRecordPermission()
            updateMicrophoneStatus()
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }

    private func readinessRow(ready: Bool, title: String, subtitle: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(ready ? Color.accentColor : Color.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var readinessItems: some View {
        readinessRow(
            ready: modelReady,
            title: modelReady ? String(localized: "语音模型已就绪") : String(localized: "语音模型未安装"),
            subtitle: modelReady ? String(localized: "已安装离线模型") : String(localized: "需先下载或导入离线语音模型")
        )
        if !modelReady, !settings.busy {
            Button {
                settings.apply(.download)
            } label: {
                Label(String(localized: "下载语音模型（约 694 MB）"), systemImage: "icloud.and.arrow.down")
            }
            Button {
                settings.picking = true
            } label: {
                Label(String(localized: "导入语音模型"), systemImage: "square.and.arrow.down")
            }
        }

        readinessRow(
            ready: microphoneReady,
            title: microphoneReady
                ? String(localized: "麦克风权限已开启")
                : (microphoneStatus == .denied
                    ? String(localized: "麦克风权限未开启")
                    : String(localized: "等待麦克风权限")),
            subtitle: microphoneReady ? nil : String(localized: "语音输入需要使用设备麦克风，录音仅在本地处理")
        )
        if !microphoneReady {
            if microphoneStatus == .denied {
                Button {
                    openSettings()
                } label: {
                    HStack {
                        Text(String(localized: "前往系统设置开启麦克风"))
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .font(.subheadline)
                    }
                }
                .accessibilityIdentifier("voice.microphone-openSettings")
            } else {
                Button(String(localized: "授权使用麦克风")) {
                    checkMicrophone(asking: true)
                }
                .accessibilityIdentifier("voice.microphone-request")
            }
        }

        readinessRow(
            ready: fullAccessSeen,
            title: fullAccessSeen ? String(localized: "已检测到允许完全访问") : String(localized: "允许完全访问未检测到"),
            subtitle: fullAccessSeen ? nil : String(localized: "在其他 App 中使用语音输入需开启此权限")
        )
        if !fullAccessSeen {
            Button {
                openSettings()
            } label: {
                HStack {
                    Text(String(localized: "前往系统设置开启"))
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.subheadline)
                }
            }
            .accessibilityIdentifier("voice.fullAccess-openSettings")
        }
        NavigationLink(String(localized: "查看完全访问说明")) {
            FullAccessView()
        }
        .accessibilityIdentifier("voice.fullAccess-guide")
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
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "支持普通话、粤语和英语，录音只在设备上处理。"))
                    if settings.model?.hasEditor == true {
                        Text(String(localized: "后处理会补上标点，整理数字格式，去掉重复的词和语气词。"))
                    }
                }
            }

            if enabled {
                Section {
                    if allReady {
                        DisclosureGroup(isExpanded: $readinessExpanded) {
                            readinessItems
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(Color.accentColor)
                                    .accessibilityHidden(true)
                                Text(String(localized: "语音输入已就绪"))
                            }
                        }
                        .accessibilityIdentifier("voice.readiness-summary")
                    } else {
                        readinessItems
                    }
                } header: {
                    Text(String(localized: "使用前准备"))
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
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "按住说话，松开结束。下滑取消，上滑保持听写，轻点结束。"))
                        if !fullAccessSeen {
                            Text(String(localized: "在松烟 App 内可直接试说；在其他 App 中使用时需先开启「允许完全访问」。"))
                        }
                    }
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
        .onChange(of: enabled) { _, on in
            refreshFullAccess()
            if on { checkMicrophone(asking: true) }
        }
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
