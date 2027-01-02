import Foundation
import RimeBridge
import SwiftUI
import UniformTypeIdentifiers

/// Settings > 语言模型: import, select, and delete on-device SongyanLM models.
struct NeuralModelSettingsView: View {
    private static func friendlyName(for displayName: String) -> String {
        switch displayName.lowercased() {
        case "songyan_lm_18m_q4.sylm":
            return String(localized: "松烟语言模型（18M）")
        case "songyan_lm_30m_q4.sylm":
            return String(localized: "松烟语言模型（30M）")
        default:
            return displayName
        }
    }

    @ObservedObject private var center = SchemeImportCenter.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings = SongyanLMRuntime.Settings()
    @State private var runtimeReceipt: SongyanLMRuntime.RuntimeLoadReceipt?
    @State private var failingNeuralFileExists = true
    @State private var failingNeuralFileValid = true
    @State private var showingImporter = false
    @State private var pendingDeleteModel: SongyanLMRuntime.StoredModel?
    @State private var applying = false
    @State private var applyingMessage: String?
    @State private var notice: String?
    @State private var errorMessage: String?

    private var directory: URL { RimePaths.neuralModelsDirectory() }
    private var busy: Bool { applying || center.busy }
    private var degradedAction: SongyanLMRuntime.RecoveryAction? {
        guard settings.activeModel != nil,
            let status = SongyanLMRuntime.effectiveFailureStatus(
                receiptEntry: runtimeReceipt?.neural,
                fileExists: failingNeuralFileExists,
                fileValid: failingNeuralFileValid
            )
        else { return nil }
        return SongyanLMRuntime.recoveryAction(
            status: status,
            isManaged: false,
            fileExists: failingNeuralFileExists
        )
    }

    var body: some View {
        List {
            if let action = degradedAction {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(String(localized: "语言模型未生效"), systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(Self.degradedStatusMessage(for: action))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        switch action {
                        case .importAgain, .downloadAgain:
                            Button(String(localized: "重新导入")) {
                                showingImporter = true
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        case .retry:
                            Button(String(localized: "重试")) {
                                retryActiveModel()
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("neural-model.degraded-banner")
                }
            }

            if applying {
                Section {
                    ProgressView(applyingMessage ?? String(localized: "正在保存…"))
                }
            } else if let notice {
                Section {
                    Label(notice, systemImage: "checkmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            }

            Section {
                Button {
                    selectModel(nil)
                } label: {
                    HStack {
                        Text("关闭")
                            .foregroundStyle(.primary)
                        Spacer()
                        if settings.activeModel == nil {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                        }
                    }
                }
                .disabled(busy)
                ForEach(settings.models) { model in
                    Button {
                        selectModel(model.name)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.friendlyName(for: model.displayName))
                                    .foregroundStyle(.primary)
                                Text(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if settings.activeModel == model.name {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .disabled(busy)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(String(localized: "删除")) {
                            guard !busy else { return }
                            pendingDeleteModel = model
                        }
                        .tint(.red)
                        .disabled(busy)
                    }
                }
            } header: {
                Text("正在使用")
            }

            Section {
                Toggle(
                    String(localized: "上屏联想预测"),
                    isOn: Binding(
                        get: { settings.predictionEnabled },
                        set: { setPredictionEnabled($0) }
                    )
                )
                .disabled(settings.activeModel == nil || busy)
            } footer: {
                Text(String(localized: "关闭后仍保留打字时的候选重排，不再在词句上屏后弹出联想。"))
            }

            Section {
                Button(String(localized: "导入语言模型")) {
                    showingImporter = true
                }
                .accessibilityIdentifier("neural-model.import-file")
                .disabled(busy)
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(String(localized: "语言模型"))
        .accessibilityIdentifier("neural-model.settings")
        .onAppear(perform: reload)
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                reload()
            }
        }
        .onChange(of: busy) { _, isBusy in
            if isBusy {
                pendingDeleteModel = nil
            }
        }
        .confirmationDialog(
            String(
                localized: "删除「\(Self.friendlyName(for: pendingDeleteModel?.displayName ?? ""))」？"
            ),
            isPresented: Binding(
                get: { pendingDeleteModel != nil },
                set: { if !$0 { pendingDeleteModel = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteModel
        ) { model in
            Button(String(localized: "删除"), role: .destructive) {
                pendingDeleteModel = nil
                deleteModel(model)
            }
            .disabled(busy)
            Button(String(localized: "取消"), role: .cancel) {
                pendingDeleteModel = nil
            }
        } message: { _ in
            Text("模型文件会被删除；如果正在使用，打字时会停用它。")
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
    }

    private func reload() {
        let dir = directory
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                let loadedSettings = SongyanLMRuntime.loadSettings(in: dir)
                let receipt = SongyanLMRuntime.loadRuntimeReceipt(in: dir)
                let failingName = receipt?.neural?.modelName ?? loadedSettings.activeModel
                let fileURL = failingName.flatMap { $0.isEmpty ? nil : dir.appendingPathComponent($0) }
                let fileExists = fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                let fileValid = fileExists && fileURL.map { SongyanLMRuntime.validateModelFile(at: $0) } == true
                return (loadedSettings, receipt, fileExists, fileValid)
            }.value
            settings = loaded.0
            runtimeReceipt = loaded.1
            failingNeuralFileExists = loaded.2
            failingNeuralFileValid = loaded.3
        }
    }

    private func retryActiveModel() {
        guard settings.activeModel != nil, !busy else { return }
        let dir = directory
        errorMessage = nil
        notice = nil
        Task {
            await Task.detached(priority: .utility) {
                _ = SongyanLMRuntime.clearNeuralFailure(in: dir)
            }.value
            runtimeReceipt?.neural = nil
            notice = String(localized: "下次打开键盘时会重新加载模型。")
        }
    }

    private static func degradedStatusMessage(for action: SongyanLMRuntime.RecoveryAction) -> String {
        switch action {
        case .importAgain, .downloadAgain:
            return String(localized: "模型文件无法使用，请重新导入。")
        case .retry:
            return String(localized: "无法加载模型，请重试。")
        }
    }

    private func selectModel(_ name: String?) {
        guard settings.activeModel != name, !busy else { return }
        let previous = settings
        var next = settings
        next.activeModel = name
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
            SongyanLMRuntime.clearNeuralFailure(in: directory)
            settings = next
            runtimeReceipt?.neural = nil
            failingNeuralFileExists = true
            failingNeuralFileValid = true
            errorMessage = nil
            notice = nil
        } catch {
            errorMessage = String(localized: "无法保存语言模型设置，请重试。")
            return
        }
        applying = true
        Task {
            let ok = await center.applyNeuralModelWiring(enabled: name != nil, prediction: next.predictionEnabled)
            applying = false
            if ok {
                reload()
                notice = String(localized: "已保存，下次打开键盘时生效。")
            } else {
                try? SongyanLMRuntime.saveSettings(previous, in: directory)
                settings = previous
                reload()
                errorMessage = center.error ?? String(localized: "无法保存语言模型设置，请重试。")
            }
        }
    }

    private func setPredictionEnabled(_ enabled: Bool) {
        guard settings.predictionEnabled != enabled, !busy else { return }
        let previous = settings
        var next = settings
        next.predictionEnabled = enabled
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
            settings = next
            errorMessage = nil
            notice = nil
        } catch {
            errorMessage = String(localized: "无法保存语言模型设置，请重试。")
            return
        }
        guard settings.activeModel != nil else { return }
        applying = true
        Task {
            let ok = await center.applyNeuralModelWiring(enabled: true, prediction: enabled)
            applying = false
            if ok {
                notice = String(localized: "已保存，下次打开键盘时生效。")
            } else {
                try? SongyanLMRuntime.saveSettings(previous, in: directory)
                settings = previous
                errorMessage = center.error ?? String(localized: "无法保存语言模型设置，请重试。")
            }
        }
    }

    private func deleteModel(_ model: SongyanLMRuntime.StoredModel) {
        guard !busy else { return }
        var next = settings
        let wasActive = model.name == next.activeModel
        let removedFailedModel = model.name == runtimeReceipt?.neural?.modelName
        next.models.removeAll { $0.name == model.name }
        if next.activeModel == model.name {
            next.activeModel = nil
        }
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(model.name))
            if wasActive || removedFailedModel {
                SongyanLMRuntime.clearNeuralFailure(in: directory)
                runtimeReceipt?.neural = nil
            }
            settings = next
            if wasActive {
                applying = true
                Task {
                    _ = await center.applyNeuralModelWiring(enabled: false, prediction: next.predictionEnabled)
                    applying = false
                }
            }
        } catch {
            errorMessage = String(localized: "删除语言模型失败，请重试。")
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard !busy, case .success(let urls) = result, let picked = urls.first else { return }
        let dir = directory
        let displayName = picked.lastPathComponent
        let invalidMessage = String(localized: "无法读取语言模型，请选择 .sylm 文件。")
        notice = nil
        errorMessage = nil
        applying = true
        applyingMessage = String(localized: "正在导入…")
        Task {
            do {
                let updated = try await Task.detached(priority: .userInitiated) {
                    let scoped = picked.startAccessingSecurityScopedResource()
                    defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
                    return try Self.storeModelFile(
                        from: picked,
                        displayName: displayName,
                        in: dir,
                        invalidMessage: invalidMessage
                    )
                }.value
                applying = false
                applyingMessage = nil
                runtimeReceipt?.neural = nil
                settings = updated
                notice = String(localized: "模型已导入，轻点列表中的模型即可启用。")
            } catch {
                applying = false
                applyingMessage = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    private nonisolated static func storeModelFile(
        from source: URL,
        displayName: String,
        in directory: URL,
        invalidMessage: String
    ) throws -> SongyanLMRuntime.Settings {
        guard SongyanLMRuntime.validateModelFile(at: source) else {
            throw NSError(
                domain: "SongyanLM", code: 1,
                userInfo: [NSLocalizedDescriptionKey: invalidMessage])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storedName = "songyan-lm-\(UUID().uuidString.prefix(8)).sylm"
        let dest = directory.appendingPathComponent(storedName)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        let size = (attrs[.size] as? Int64) ?? 0

        var next = SongyanLMRuntime.loadSettings(in: directory)
        let superseded = next.models.filter { $0.displayName == displayName && $0.name != next.activeModel }
        next.models.removeAll { $0.displayName == displayName && $0.name != next.activeModel }
        next.models.append(SongyanLMRuntime.StoredModel(name: storedName, displayName: displayName, size: size))
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
        for old in superseded {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(old.name))
        }
        SongyanLMRuntime.clearNeuralFailure(in: directory)
        return next
    }
}
