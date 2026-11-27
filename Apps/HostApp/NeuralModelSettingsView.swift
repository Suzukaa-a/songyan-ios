import Foundation
import RimeBridge
import SwiftUI
import UniformTypeIdentifiers

/// Settings > 语言模型: import and choose an on-device SongyanLM (.sylm) model.
struct NeuralModelSettingsView: View {
    @State private var settings = SongyanLMRuntime.Settings()
    @State private var showingImporter = false
    @State private var errorMessage: String?

    private var directory: URL { RimePaths.neuralModelsDirectory() }

    var body: some View {
        List {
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
                ForEach(settings.models) { model in
                    Button {
                        selectModel(model.name)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.displayName)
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
                }
                .onDelete(perform: deleteModels)
            } header: {
                Text("正在使用")
            } footer: {
                Text("开启后，按上下文排候选并预测后续用词。")
            }

            Section {
                Toggle(
                    String(localized: "上屏联想预测"),
                    isOn: Binding(
                        get: { settings.predictionEnabled },
                        set: { setPredictionEnabled($0) }
                    )
                )
                .disabled(settings.activeModel == nil)
            } footer: {
                Text(String(localized: "关闭后仍保留打字时的候选重排，不再在词句上屏后弹出联想。"))
            }

            Section {
                Button(String(localized: "导入语言模型（.sylm）")) {
                    showingImporter = true
                }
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
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
    }

    private func reload() {
        settings = SongyanLMRuntime.loadSettings(in: directory)
    }

    private func selectModel(_ name: String?) {
        var next = settings
        next.activeModel = name
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
            settings = next
            errorMessage = nil
        } catch {
            errorMessage = String(localized: "无法保存语言模型设置，请重试。")
        }
    }

    private func setPredictionEnabled(_ enabled: Bool) {
        var next = settings
        next.predictionEnabled = enabled
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
            settings = next
            errorMessage = nil
        } catch {
            errorMessage = String(localized: "无法保存语言模型设置，请重试。")
        }
    }

    private func deleteModels(at offsets: IndexSet) {
        var next = settings
        let removed = offsets.map { next.models[$0] }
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
        } catch {
            errorMessage = String(localized: "删除语言模型失败，请重试。")
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let picked = urls.first else { return }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }

        guard SongyanLMRuntime.validateModelFile(at: picked) else {
            errorMessage = String(localized: "所选文件不是可用的语言模型（.sylm）。")
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let displayName = picked.lastPathComponent
            let storedName = "songyan-lm-\(UUID().uuidString.prefix(8)).sylm"
            let dest = directory.appendingPathComponent(storedName)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: picked, to: dest)
            let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
            let size = (attrs[.size] as? Int64) ?? 0

            var next = settings
            next.models.removeAll { $0.displayName == displayName }
            next.models.append(SongyanLMRuntime.StoredModel(name: storedName, displayName: displayName, size: size))
            next.activeModel = storedName
            try SongyanLMRuntime.saveSettings(next, in: directory)
            settings = next
            errorMessage = nil
        } catch {
            errorMessage = String(localized: "无法导入语言模型文件，请重试。")
        }
    }
}
