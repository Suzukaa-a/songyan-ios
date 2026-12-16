import Foundation
import RimeBridge
import SwiftUI
import UniformTypeIdentifiers

/// Settings > 语言模型: import, select, and delete on-device SongyanLM models and language packs.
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

    private static func localizedPackLanguage(_ code: String) -> String {
        switch code.lowercased() {
        case "cmn":
            return String(localized: "普通话")
        case "yue":
            return String(localized: "粤语")
        case "ja":
            return String(localized: "日语")
        case "en":
            return String(localized: "英语")
        default:
            return code
        }
    }

    @ObservedObject private var center = SchemeImportCenter.shared
    @State private var settings = SongyanLMRuntime.Settings()
    @State private var packLanguageCodes: [String: String] = [:]
    @State private var showingImporter = false
    @State private var applying = false
    @State private var notice: String?
    @State private var errorMessage: String?

    private var directory: URL { RimePaths.neuralModelsDirectory() }
    private var busy: Bool { applying || center.busy }

    var body: some View {
        List {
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

            if !settings.packs.isEmpty {
                Section {
                    ForEach(settings.packs) { pack in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pack.displayName)
                                    .foregroundStyle(.primary)
                                Text(packSubtitle(for: pack))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                removePack(pack)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(String(localized: "删除"))
                            .disabled(busy)
                        }
                    }
                    .onDelete(perform: deletePacks)
                } header: {
                    Text(String(localized: "语言包"))
                } footer: {
                    Text(String(localized: "启用兼容的语言模型后会自动使用已导入的语言包。"))
                }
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
                Button(String(localized: "导入语言模型或语言包")) {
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
                () -> (SongyanLMRuntime.Settings, [String: String]) in
                let loadedSettings = SongyanLMRuntime.loadSettings(in: dir)
                var codes: [String: String] = [:]
                for pack in loadedSettings.packs {
                    let fileURL = dir.appendingPathComponent(pack.name)
                    if let packName = SongyanLMRuntime.inspectModelFile(at: fileURL)?.packName, !packName.isEmpty {
                        codes[pack.name] = packName
                    }
                }
                return (loadedSettings, codes)
            }.value
            settings = loaded.0
            packLanguageCodes = loaded.1
        }
    }

    private func packSubtitle(for pack: SongyanLMRuntime.StoredModel) -> String {
        let sizeText = ByteCountFormatter.string(fromByteCount: pack.size, countStyle: .file)
        if let code = packLanguageCodes[pack.name], !code.isEmpty {
            return "\(Self.localizedPackLanguage(code)) · \(sizeText)"
        }
        return sizeText
    }

    private func selectModel(_ name: String?) {
        guard settings.activeModel != name, !busy else { return }
        let previous = settings
        var next = settings
        next.activeModel = name
        do {
            try SongyanLMRuntime.saveSettings(next, in: directory)
            settings = next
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

    private func deletePacks(at offsets: IndexSet) {
        let removed = offsets.map { settings.packs[$0] }
        for item in removed {
            removePack(item)
        }
    }

    private func removePack(_ pack: SongyanLMRuntime.StoredModel) {
        guard !busy else { return }
        do {
            settings = try SongyanLMRuntime.removePack(named: pack.name, in: directory)
            packLanguageCodes.removeValue(forKey: pack.name)
            errorMessage = nil
        } catch {
            errorMessage = String(localized: "删除语言包失败，请重试。")
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let picked = urls.first else { return }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            let kind = try storeModelFile(from: picked, displayName: picked.lastPathComponent)
            if kind == .v10Pack {
                notice = String(localized: "语言包已导入，启用兼容的语言模型后会自动生效。")
            } else {
                notice = String(localized: "模型已导入，轻点列表中的模型即可启用。")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Validates and stores a `.sylm`, `.sybase`, or `.sypack` file without triggering a Rime redeploy.
    private func storeModelFile(from source: URL, displayName: String) throws -> SongyanLMRuntime.ModelKind {
        guard let info = SongyanLMRuntime.inspectModelFile(at: source),
            info.kind == .legacyV9 || info.kind == .v10Base || info.kind == .v10Pack
        else {
            throw NSError(
                domain: "SongyanLM", code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "所选文件不是可用的语言模型或语言包。")])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = SongyanLMRuntime.fileExtension(for: info.kind)
        if info.kind == .v10Pack {
            let rawPack = info.packName ?? ""
            let safePack = rawPack.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
            let prefix = safePack.isEmpty ? "pack" : "pack-\(safePack)"
            let storedName = "songyan-\(prefix)-\(UUID().uuidString.prefix(8)).\(ext)"
            let stored = try SongyanLMRuntime.storePack(
                from: source, canonicalFileName: storedName, displayName: displayName, in: directory)
            settings = SongyanLMRuntime.loadSettings(in: directory)
            if let packName = info.packName, !packName.isEmpty {
                packLanguageCodes[stored.name] = packName
            }
            errorMessage = nil
            return .v10Pack
        }
        let storedName = "songyan-lm-\(UUID().uuidString.prefix(8)).\(ext)"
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
        return info.kind
    }
}
