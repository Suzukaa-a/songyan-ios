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
    @State private var showingImporter = false
    @State private var applying = false
    @State private var notice: String?
    @State private var errorMessage: String?

    private var directory: URL { RimePaths.neuralModelsDirectory() }
    private var busy: Bool { applying || center.busy }
    private var degradedStatus: SongyanLMRuntime.ModelLoadStatus? {
        guard settings.activeModel != nil,
            let status = runtimeReceipt?.neuralStatus,
            status.isFailure
        else { return nil }
        return status
    }

    var body: some View {
        List {
            if let status = degradedStatus {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(String(localized: "语言模型未生效"), systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(Self.degradedStatusMessage(for: status))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        switch status {
                        case .fileNotFound, .invalidHeaderOrCorrupt, .unsupportedVersion:
                            Button(String(localized: "导入语言模型")) {
                                showingImporter = true
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        case .outOfMemory:
                            Button(String(localized: "关闭语言模型")) {
                                selectModel(nil)
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        case .ioOrMmapFailed:
                            Button(String(localized: "重试")) {
                                retryActiveModel()
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        case .ok, .notConfigured:
                            EmptyView()
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("neural-model.degraded-banner")
                }
            }

            if applying {
                Section {
                    ProgressView(String(localized: "正在保存…"))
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
                }
                .onDelete(perform: deleteModels)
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
                (SongyanLMRuntime.loadSettings(in: dir), SongyanLMRuntime.loadRuntimeReceipt(in: dir))
            }.value
            settings = loaded.0
            runtimeReceipt = loaded.1
        }
    }

    private func retryActiveModel() {
        guard settings.activeModel != nil, !busy else { return }
        SongyanLMRuntime.clearRuntimeReceipt(in: directory)
        runtimeReceipt = nil
        applying = true
        errorMessage = nil
        notice = nil
        Task {
            let ok = await center.applyNeuralModelWiring(enabled: true, prediction: settings.predictionEnabled)
            applying = false
            if ok {
                notice = String(localized: "已保存，下次打开键盘时生效。")
            } else {
                errorMessage = center.error ?? String(localized: "无法保存语言模型设置，请重试。")
            }
        }
    }

    private static func degradedStatusMessage(for status: SongyanLMRuntime.ModelLoadStatus) -> String {
        switch status {
        case .fileNotFound:
            return String(localized: "模型文件缺失，当前已回退到基础词库。重新导入即可恢复智能候选。")
        case .invalidHeaderOrCorrupt:
            return String(localized: "模型文件已损坏，当前已回退到基础词库。重新导入即可恢复智能候选。")
        case .unsupportedVersion:
            return String(localized: "模型版本与当前应用不兼容，当前已回退到基础词库。请导入兼容版本。")
        case .outOfMemory:
            return String(localized: "设备可用内存不足，无法加载当前模型，已回退到基础词库。建议关闭或更换更轻的模型。")
        case .ioOrMmapFailed:
            return String(localized: "暂时无法读取模型文件，当前已回退到基础词库。请重试加载。")
        case .ok, .notConfigured:
            return ""
        }
    }

    private func selectModel(_ name: String?) {
        guard settings.activeModel != name, !busy else { return }
        let previous = settings
        var next = settings
        next.activeModel = name
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
            SongyanLMRuntime.clearRuntimeReceipt(in: directory)
            settings = next
            runtimeReceipt = nil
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
                notice = String(localized: "已保存，下次打开键盘时生效。")
            } else {
                try? SongyanLMRuntime.saveSettings(previous, in: directory)
                settings = previous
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

    private func deleteModels(at offsets: IndexSet) {
        var next = settings
        let removed = offsets.map { next.models[$0] }
        let wasActive = removed.contains { $0.name == next.activeModel }
        next.models.remove(atOffsets: offsets)
        for item in removed {
            if next.activeModel == item.name {
                next.activeModel = nil
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(item.name))
        }
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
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
        guard case .success(let urls) = result, let picked = urls.first else { return }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            try storeModelFile(from: picked, displayName: picked.lastPathComponent)
            notice = String(localized: "模型已导入，轻点列表中的模型即可启用。")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func storeModelFile(from source: URL, displayName: String) throws {
        guard SongyanLMRuntime.validateModelFile(at: source) else {
            throw NSError(
                domain: "SongyanLM", code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "无法读取语言模型，请选择 .sylm 文件。")])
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

        var next = settings
        for old in next.models where old.displayName == displayName && old.name != next.activeModel {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(old.name))
        }
        next.models.removeAll { $0.displayName == displayName && $0.name != next.activeModel }
        next.models.append(SongyanLMRuntime.StoredModel(name: storedName, displayName: displayName, size: size))
        try SongyanLMRuntime.saveSettings(next, in: directory)
        settings = next
        errorMessage = nil
    }
}
