import AppearanceKit
import CandidateKit
import KeyboardCore
import LayoutKit
import PhotosUI
import SkinKit
import SwiftUI
import UniformTypeIdentifiers

enum AppearancePreviewLoader {
    /// Reads the selected keyboard and its saved composition together for appearance previews.
    static func load() async throws -> (layouts: [LayoutDefinition], selectedID: String) {
        try await KeyboardResourceReadQueue.async {
            let activation = try KeyboardRecipeStore.activation()
            let registry = try LayoutStore(directoryURL: RimePaths.layoutStoreReadLocation().url).load()
            let key = KeyboardCompositionKey(
                inputMethodID: activation?.selectedSchemaID ?? "songyan_quanpin",
                layout: (activation?.selectedLayout ?? .qwerty26).builtinLayout)
            // An older catalog can lack a bundled preset the composition still selects.
            let layouts = registry.usableLayouts { _ in true }
            // The same pairing rule the keyboard and 我的键盘 use: an unsaved traditional keyboard
            // previews its own board instead of the 26-key default.
            let selected = HostLayoutAvailability.effectiveMainLayoutID(
                schemaID: key.inputMethodID, layout: KeyboardLayoutKind(key.layout),
                board: activation?.selectedBoard, descriptors: activation?.schemas ?? [], in: registry)
            return (layouts, layouts.contains { $0.id == selected } ? selected : layouts.first?.id ?? selected)
        }
    }

}

/// Appearance project file document (for export/import; one file = skin + candidate-bar layout + display mode).
struct SkinFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Keyboard appearance: **one** appearance project decides both the keyboard skin and the candidate-bar layout.
///
/// Production UI has only this one list, no standalone candidate-bar entry and no standalone candidate-bar "Apply".
struct SkinManagementView: View {
    @StateObject private var manager = AppearanceManager.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @State private var importing = false
    @State private var isImportingFile = false
    @State private var pastingJSON = false
    @State private var importError: String?
    @State private var savedDestination: AppearanceDocument?
    @State private var showsSaved = false
    @State private var scalesKeyGaps = KeyGapScalingPreferences.current
    @State private var drawsSkinBackground = SkinBackgroundPreferences.current
    var body: some View {
        List {
            Section {
                if let message = manager.message { Text(message).font(.footnote) }
                if let error = manager.error { Text(error).font(.footnote).foregroundStyle(.red) }
                if let degraded = manager.appliedSourceNotice {
                    Text(degraded).font(.footnote).foregroundStyle(.orange)
                }
                if manager.error != nil {
                    Button(String(localized: "重试")) { manager.reload() }
                }
                if manager.isMutating { ProgressView(String(localized: "正在保存外观…")) }
            }
            if !manager.unreadable.isEmpty {
                Section(String(localized: "无法读取的外观")) {
                    ForEach(manager.unreadable) { item in
                        NavigationLink {
                            UnreadableAppearanceView(item: item)
                        } label: {
                            Label(item.fileName, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            Section(String(localized: "外观")) {
                ForEach(manager.projects) { project in
                    NavigationLink {
                        AppearanceDetailView(document: project)
                    } label: {
                        let rowLayout =
                            dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                            : AnyLayout(HStackLayout(spacing: 12))
                        rowLayout {
                            SkinThumbnailBadge(
                                document: project,
                                isDark: colorScheme == .dark
                            )
                            .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(project.displayName)
                                    .font(.body.weight(.medium))
                                Text(manager.candidateSummary(for: project))
                                    .font(.caption).foregroundStyle(.secondary)
                                if let status = manager.applicationStatus(for: project) {
                                    let active = status == UserTerminology.statusInUse
                                    HStack(spacing: 4) {
                                        Image(systemName: active ? "checkmark.circle.fill" : "circle.dashed")
                                        Text(status)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(active ? Color.green : Color.secondary)
                                }
                            }
                            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            Button {
                importing = true
            } label: {
                Label(String(localized: "导入外观文件"), systemImage: "square.and.arrow.down")
            }
            .disabled(isImportingFile || manager.isMutating)
            Button {
                pastingJSON = true
            } label: {
                Label(String(localized: "粘贴外观 JSON"), systemImage: "doc.on.clipboard")
            }
            .disabled(isImportingFile || manager.isMutating)
            .accessibilityIdentifier("appearance.pasteJSON")
            Section {
                Toggle(String(localized: "大屏时放大间距和字号"), isOn: $scalesKeyGaps)
                    .onChange(of: scalesKeyGaps) { KeyGapScalingPreferences.current = scalesKeyGaps }
            } footer: {
                Text(String(localized: "横屏和 iPad 上，按键间距、字号和圆角随按键一起变大。"))
            }
            Section {
                Toggle(String(localized: "显示外观背景"), isOn: $drawsSkinBackground)
                    .onChange(of: drawsSkinBackground) { SkinBackgroundPreferences.current = drawsSkinBackground }
                    .accessibilityIdentifier("appearance.skinBackground")
            } footer: {
                Text(String(localized: "在按键后方显示外观的键盘底色和背景；候选栏保持系统外观。"))
            }
            NavigationLink {
                SkinEditorView(document: manager.applied)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "编辑当前外观"))
                    Text(String(localized: "配色、背景、按键圆角与字号"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("appearance.editCurrent")
            NavigationLink {
                CandidateBarStyleView()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("候选栏样式")
                    Text("行高、展开方式与间距")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            NavigationLink {
                DisplayFontsView()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("字体")
                    Text("候选和按键的字体")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("appearance.fonts")
            if let importError { Text(importError).foregroundStyle(.red) }
        }.navigationTitle(UserTerminology.keyboardAppearance)
            .onAppear {
                drawsSkinBackground = SkinBackgroundPreferences.current
                manager.reload()
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    guard !isImportingFile, !manager.isMutating else { return }
                    isImportingFile = true
                    importError = nil
                    Task {
                        defer { isImportingFile = false }
                        do {
                            var imported = try await HostConfigIOQueue.async {
                                try AppearanceImportSupport.decode(documentAt: url).normalized()
                            }
                            if imported.isBuiltin { imported = imported.copy() }
                            // Re-importing an edited file replaces the earlier copy with the same identity.
                            try await manager.save(imported, replacing: true)
                            savedDestination = imported
                            showsSaved = true
                        } catch {
                            importError = HostUserError.message(for: error, context: .appearanceImport)
                        }
                    }
                case .failure(let error):
                    if let message = HostUserError.message(for: error, context: .appearanceImport) {
                        importError = message
                    }
                }
            }
            .navigationDestination(isPresented: $showsSaved) {
                if let savedDestination {
                    AppearanceDetailView(document: savedDestination, notice: String(localized: "已保存"))
                }
            }
            .onChange(of: showsSaved) { if !showsSaved { savedDestination = nil } }
            .sheet(isPresented: $pastingJSON) {
                PasteAppearanceJSONSheet(manager: manager) { imported in
                    pastingJSON = false
                    savedDestination = imported
                    showsSaved = true
                } onCancel: {
                    pastingJSON = false
                }
            }
    }
}

private struct PasteAppearanceJSONSheet: View {
    @ObservedObject var manager: AppearanceManager
    let onImported: (AppearanceDocument) -> Void
    let onCancel: () -> Void
    @State private var pasteText = ""
    @State private var pasteError: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("粘贴外观 JSON 文本即可直接导入。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "从剪贴板粘贴")) {
                        if let text = UIPasteboard.general.string {
                            pasteText = text
                            pasteError = nil
                        }
                    }
                    .font(.footnote)
                }
                TextEditor(text: $pasteText)
                    .font(.system(.footnote, design: .monospaced))
                    .padding(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                    )
                if let pasteError {
                    Text(pasteError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .padding()
            .navigationTitle(String(localized: "粘贴外观 JSON"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { onCancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "导入")) {
                        let cleaned = Self.unwrapPastedJSON(pasteText)
                        guard !cleaned.isEmpty else {
                            pasteError = String(localized: "请先粘贴外观 JSON 内容。")
                            return
                        }
                        do {
                            var imported = try AppearanceDocument.decodeImported(Data(cleaned.utf8))
                                .normalized()
                            if imported.isBuiltin { imported = imported.copy() }
                            pasteError = nil
                            Task {
                                do {
                                    try await manager.save(imported, replacing: true)
                                    onImported(imported)
                                } catch {
                                    pasteError = HostUserError.message(for: error, context: .appearanceSave)
                                }
                            }
                        } catch {
                            pasteError = HostUserError.message(for: error, context: .appearancePasteJSON)
                        }
                    }
                    .disabled(
                        pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || manager.isMutating)
                }
            }
        }
        .onAppear {
            guard pasteText.isEmpty, let clip = UIPasteboard.general.string else { return }
            let cleaned = Self.unwrapPastedJSON(clip)
            if cleaned.hasPrefix("{") {
                pasteText = clip
            }
        }
    }

    private static func unwrapPastedJSON(_ raw: String) -> String {
        var text = raw
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```"), text.count > 6,
            let firstNewline = text.firstIndex(of: "\n")
        {
            let bodyStart = text.index(after: firstNewline)
            let bodyEnd = text.index(text.endIndex, offsetBy: -3)
            if bodyStart < bodyEnd {
                text = String(text[bodyStart..<bodyEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return text
    }
}

private struct UnreadableAppearanceView: View {
    let item: UnreadableAppearance
    @ObservedObject private var manager = AppearanceManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var exporting = false
    @State private var readingExport = false
    @State private var exportDocument = SkinFileDocument(data: Data())
    @State private var error: String?
    @State private var confirmingDelete = false
    @State private var confirmingRestore = false

    var body: some View {
        Form {
            Section {
                Label(
                    String(localized: "这个外观文件无法读取。"), systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.orange)
                Text(item.fileName).font(.footnote.monospaced()).textSelection(.enabled)
                DisclosureGroup(String(localized: "详细信息")) {
                    Text(item.reason).font(.footnote).textSelection(.enabled)
                }
            }
            Section(String(localized: "恢复")) {
                if let recovery = manager.recoveryDocument(for: item) {
                    Button(
                        recovery.isBuiltin
                            ? String(localized: "恢复内置外观") : String(localized: "从正在使用的外观恢复")
                    ) { confirmingRestore = true }
                }
                Button(String(localized: "从文件恢复")) { importing = true }
            }
            Section {
                Button(String(localized: "导出原文件"), systemImage: "square.and.arrow.up") {
                    readingExport = true
                    Task {
                        defer { readingExport = false }
                        do {
                            exportDocument = SkinFileDocument(data: try await manager.exportUnreadable(item))
                            exporting = true
                        } catch { self.error = String(localized: "文件没有导出，请重试。") }
                    }
                }
                Button(
                    String(localized: "删除文件"), systemImage: "trash", role: .destructive
                ) { confirmingDelete = true }
            }
            if manager.isMutating || readingExport { ProgressView(String(localized: "正在处理…")) }
            if let error = error ?? manager.error { Text(error).foregroundStyle(.red) }
        }
        .disabled(manager.isMutating || readingExport)
        .navigationTitle(String(localized: "恢复外观"))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            String(localized: "恢复这个外观？"), isPresented: $confirmingRestore,
            titleVisibility: .visible
        ) {
            Button(String(localized: "恢复外观"), role: .destructive) {
                Task { if await manager.restoreUnreadable(item) { dismiss() } }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text("原文件会替换为保存的外观。")
        }
        .confirmationDialog(
            String(localized: "删除这个外观文件？"), isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button(String(localized: "删除文件"), role: .destructive) {
                Task { if await manager.removeUnreadable(item) { dismiss() } }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text("删除后无法恢复。你可以先导出原文件。")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url):
                Task { if await manager.restoreUnreadable(item, from: url) { dismiss() } }
            case .failure: error = String(localized: "文件没有打开，请重新选择。")
            }
        }
        .fileExporter(
            isPresented: $exporting, document: exportDocument, contentType: .json, defaultFilename: item.fileName
        ) { result in
            if case .failure = result { error = String(localized: "文件没有导出，请重试。") }
        }
    }
}

/// Appearance detail: preview (keyboard + candidate bar shown together), apply, export.
/// The candidate-bar layout and skin belong to this one document, so there is no second "Apply" here.
struct AppearanceDetailView: View {
    private let initialDocument: AppearanceDocument
    /// `notice` is shown once when the page appears, for a save that led here.
    init(document: AppearanceDocument, notice: String? = nil) {
        initialDocument = document
        _toast = State(initialValue: notice)
    }
    @State private var toast: String?
    @ObservedObject private var manager = AppearanceManager.shared
    private var document: AppearanceDocument {
        manager.projects.first(where: { $0.id == initialDocument.id }) ?? initialDocument
    }
    private var isInUse: Bool { manager.applicationStatus(for: document) == UserTerminology.statusInUse }
    @State private var layoutID = ""
    @State private var layouts: [LayoutDefinition] = []
    @State private var dark = false
    @State private var showsExpandedCandidates = false
    @State private var exporting = false
    @State private var exportDocument = SkinFileDocument(data: Data())
    @State private var error: String?
    @State private var confirmingDelete = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Form {
            Section(String(localized: "预览")) {
                if layouts.isEmpty { DelayedSpinner() }
                Picker(String(localized: "键盘布局"), selection: $layoutID) {
                    ForEach(layouts) { Text($0.listName).tag($0.id) }
                }
                Toggle(String(localized: "深色预览"), isOn: $dark)
                if let layout = layouts.first(where: { $0.id == layoutID }) {
                    KeyboardPreviewView(
                        layout: layout, skin: document.skin, candidateBar: document.candidateBar, previewDark: dark)
                }
            }
            Section(String(localized: "候选栏")) {
                Toggle(String(localized: "展开预览"), isOn: $showsExpandedCandidates)
                CandidateBarPreviewView(
                    bar: document.candidateBar, skin: document.skin,
                    expanded: showsExpandedCandidates, dark: dark)
            }
            Section {
                if let status = manager.applicationStatus(for: document) {
                    Label(status, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
                NavigationLink {
                    SkinEditorView(document: document)
                } label: {
                    Label(String(localized: "编辑外观"), systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("appearance.edit")
                Button(String(localized: "导出文件"), systemImage: "square.and.arrow.up") {
                    do {
                        exportDocument = SkinFileDocument(data: try document.encoded())
                        exporting = true
                    } catch { self.error = HostUserError.message(for: error, context: .appearanceExport) }
                }
                Button(String(localized: "复制 JSON"), systemImage: "doc.on.doc") {
                    do {
                        UIPasteboard.general.string = String(decoding: try document.encoded(), as: UTF8.self)
                        toast = String(localized: "已复制外观 JSON")
                    } catch { self.error = HostUserError.message(for: error, context: .appearanceCopyJSON) }
                }
                if !document.isBuiltin {
                    Button(
                        String(localized: "删除外观"), systemImage: "trash", role: .destructive
                    ) { confirmingDelete = true }
                }
            }
            if let error = error ?? manager.error {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .confirmationDialog(
            String(localized: "删除外观「\(document.displayName)」？"), isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button(String(localized: "删除外观"), role: .destructive) {
                Task { if await manager.remove(document.id) { dismiss() } }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(
                manager.applicationStatus(for: document) != nil
                    ? "将从列表中删除，键盘会继续使用当前外观。" : "删除后无法恢复。")
        }
        .disabled(manager.isMutating)
        // The preview follows the system light/dark by default, matching the keyboard's actual behavior under "Follow System".
        .onAppear { dark = colorScheme == .dark }
        .onChange(of: colorScheme) { _, newScheme in dark = newScheme == .dark }
        .task {
            guard layouts.isEmpty else { return }
            do {
                let preview = try await AppearancePreviewLoader.load()
                guard !Task.isCancelled else { return }
                layouts = preview.layouts
                layoutID = preview.selectedID
            } catch { self.error = String(localized: "无法读取预览布局，请重新打开外观。") }
        }
        // Inside the bottom inset, so confirmations rise above the apply button instead of covering it.
        .savedToast($toast)
        .safeAreaInset(edge: .bottom) {
            Button {
                Task {
                    guard await manager.apply(document) else { return }
                    toast = manager.message
                    manager.message = nil
                }
            } label: {
                Group {
                    if manager.isMutating {
                        ProgressView()
                    } else if isInUse {
                        Label(UserTerminology.statusInUse, systemImage: "checkmark")
                    } else {
                        Text("应用")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(manager.isLoading || manager.isMutating || isInUse)
            .accessibilityIdentifier("appearance.apply")
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        }
        .navigationTitle(document.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(
            isPresented: $exporting, document: exportDocument, contentType: .json,
            defaultFilename: "\(document.id)\(AppearanceDocument.fileExtension)"
        ) { result in
            if case .failure(let e) = result,
                let message = HostUserError.message(for: e, context: .appearanceExport)
            {
                error = message
            }
        }
    }
}

/// Appearance thumbnail badge: a miniature keyboard visual of panel background, key color, and accent color.
struct SkinThumbnailBadge: View {
    let document: AppearanceDocument
    var isDark: Bool = false

    var body: some View {
        let appearance = KeyboardAppearance(skin: document.skin, dark: isDark)
        ZStack {
            // Stand-in for the system keyboard surface
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(appearance.previewSurface)

            // Stacked miniature keys
            VStack(spacing: 3) {
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(appearance.color("key"))
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .stroke(appearance.color("border").opacity(0.5), lineWidth: 0.5)
                        )
                        .frame(width: 14, height: 11)

                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(appearance.color("accent"))
                        .frame(width: 14, height: 11)
                }

                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(appearance.color("key"))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .stroke(appearance.color("border").opacity(0.5), lineWidth: 0.5)
                    )
                    .frame(width: 22, height: 9)
            }
        }
        .frame(width: 44, height: 44)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
        )
    }
}

/// Native in-app editor for an appearance's `SkinDefinition`: edits light/dark colors, solid/gradient/photo
/// backgrounds, keycap geometry, spacing, and typography against the real `KeyboardPreviewView`.
struct SkinEditorView: View {
    private enum EditorTab: Int, CaseIterable {
        case colors = 0
        case keycap = 1
        case typography = 2
    }

    private enum BackgroundMode: String, CaseIterable {
        case solid
        case gradient
        case image
    }

    private static let colorGroups: [(title: String, keys: [String])] = [
        (String(localized: "表面配色"), ["panel", "key", "control", "accent"]),
        (String(localized: "文字配色"), ["text", "secondaryText", "accentText"]),
        (String(localized: "状态与边框"), ["pressed", "selected", "border"]),
    ]

    let sourceDocument: AppearanceDocument
    @ObservedObject private var manager = AppearanceManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var draftName: String
    @State private var draftSkin: SkinDefinition
    private let initialName: String
    private let initialSkin: SkinDefinition

    @State private var editingDark = false
    @State private var selectedTab: EditorTab = .colors
    @State private var previewLayout: LayoutDefinition?
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var isEncodingPhoto = false
    @State private var saving = false
    @State private var confirmingDiscard = false
    @State private var error: String?

    init(document: AppearanceDocument) {
        self.sourceDocument = document
        let working = document.isBuiltin ? document.copy() : document
        let normalizedSkin = working.skin.normalized()
        let baseName = working.name
        self.initialName = baseName
        self.initialSkin = normalizedSkin
        _draftName = State(initialValue: baseName)
        _draftSkin = State(initialValue: normalizedSkin)
    }

    private var hasChanges: Bool {
        draftSkin != initialSkin
            || draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                != initialName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var activeVariant: SkinDefinition.Variant {
        (editingDark ? draftSkin.variants.dark : draftSkin.variants.light) ?? SkinDefinition.Variant()
    }

    private var resolvedColors: [String: SkinColor] {
        draftSkin.resolvedColors(dark: editingDark)
    }

    private var backgroundMode: BackgroundMode {
        switch activeVariant.background?.type {
        case "linearGradient": return .gradient
        case "image": return .image
        default: return .solid
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            previewHeader
            Divider()
            Form {
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                switch selectedTab {
                case .colors:
                    colorsTabContent
                case .keycap:
                    keycapTabContent
                case .typography:
                    typographyTabContent
                }
            }
        }
        .navigationTitle(String(localized: "编辑外观"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(hasChanges)
        .toolbar {
            if hasChanges {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { confirmingDiscard = true }
                }
            }
            ToolbarItemGroup(placement: .confirmationAction) {
                if hasChanges {
                    Button(String(localized: "还原")) {
                        draftSkin = initialSkin
                        draftName = initialName
                    }
                    .disabled(saving)
                }
                Button(String(localized: "保存")) { save() }
                    .disabled(saving || isEncodingPhoto)
                    .accessibilityIdentifier("appearance.editor.save")
            }
        }
        .confirmationDialog(
            String(localized: "放弃未保存的更改？"),
            isPresented: $confirmingDiscard,
            titleVisibility: .visible
        ) {
            Button(String(localized: "放弃"), role: .destructive) { dismiss() }
            Button(String(localized: "继续编辑"), role: .cancel) {}
        } message: {
            Text(String(localized: "当前外观修改尚未保存。"))
        }
        .onAppear { editingDark = colorScheme == .dark }
        .task {
            guard previewLayout == nil else { return }
            if let loaded = try? await AppearancePreviewLoader.load() {
                previewLayout =
                    loaded.layouts.first(where: { $0.id == loaded.selectedID }) ?? loaded.layouts.first
            }
        }
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            isEncodingPhoto = true
            error = nil
            Task {
                defer {
                    isEncodingPhoto = false
                    pickedPhoto = nil
                }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        error = String(localized: "无法读取这张图片。")
                        return
                    }
                    let encoded = await Task.detached(priority: .userInitiated) {
                        SkinBackgroundImageEncoder.encode(data)
                    }.value
                    guard let dataURL = encoded else {
                        error = String(localized: "无法读取这张图片。")
                        return
                    }
                    updateVariant { v in
                        var bg = SkinDefinition.Background()
                        bg.type = "image"
                        bg.image = dataURL
                        bg.align = v.background?.align ?? "center"
                        v.background = bg
                    }
                } catch {
                    self.error = String(localized: "无法读取这张图片。")
                }
            }
        }
    }

    private var previewHeader: some View {
        VStack(spacing: 8) {
            if let layout = previewLayout {
                KeyboardPreviewView(
                    layout: layout,
                    skin: draftSkin,
                    candidateBar: sourceDocument.candidateBar,
                    previewDark: editingDark,
                    drawsSkinBackground: true
                )
                .padding(.horizontal, 12)
            } else {
                DelayedSpinner().frame(height: 150)
            }
            HStack(spacing: 8) {
                Picker(String(localized: "配色模式"), selection: $editingDark) {
                    Text(String(localized: "浅色")).tag(false)
                    Text(String(localized: "深色")).tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 112)

                Picker(String(localized: "编辑分组"), selection: $selectedTab) {
                    Text(String(localized: "配色")).tag(EditorTab.colors)
                    Text(String(localized: "按键造型")).tag(EditorTab.keycap)
                    Text(String(localized: "间距与字号")).tag(EditorTab.typography)
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder
    private var colorsTabContent: some View {
        Section(String(localized: "外观名称")) {
            TextField(String(localized: "外观名称"), text: $draftName)
                .accessibilityIdentifier("appearance.editor.name")
        }

        Section(String(localized: "背景")) {
            Picker(
                String(localized: "背景类型"),
                selection: Binding(
                    get: { backgroundMode },
                    set: { setBackgroundMode($0) }
                )
            ) {
                Text(String(localized: "纯色")).tag(BackgroundMode.solid)
                Text(String(localized: "渐变")).tag(BackgroundMode.gradient)
                Text(String(localized: "图片")).tag(BackgroundMode.image)
            }
            .pickerStyle(.segmented)

            if backgroundMode == .gradient {
                let stops = gradientStops
                let direction = activeVariant.background?.direction ?? "vertical"
                Picker(
                    String(localized: "渐变方向"),
                    selection: Binding(
                        get: { direction },
                        set: { newDir in
                            updateGradient(stops: stops, direction: newDir)
                        }
                    )
                ) {
                    Text(String(localized: "垂直")).tag("vertical")
                    Text(String(localized: "水平")).tag("horizontal")
                    Text(String(localized: "对角")).tag("diagonal")
                }
                .pickerStyle(.segmented)

                ForEach(stops.indices, id: \.self) { index in
                    HStack {
                        ColorPicker(
                            String(localized: "渐变色 \(index + 1)"),
                            selection: Binding(
                                get: { SkinColorHex.swiftUIColor(from: stops[index]) },
                                set: { newColor in
                                    var updated = stops
                                    updated[index] = SkinColorHex.hexString(from: newColor)
                                    updateGradient(stops: updated, direction: direction)
                                }
                            ),
                            supportsOpacity: true
                        )
                        if stops.count > 2 {
                            Button(role: .destructive) {
                                var updated = stops
                                updated.remove(at: index)
                                updateGradient(stops: updated, direction: direction)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                if stops.count < 4 {
                    Button(String(localized: "添加渐变色"), systemImage: "plus.circle") {
                        updateGradient(stops: stops + [stops.last ?? "#2A593F"], direction: direction)
                    }
                }
            } else if backgroundMode == .image {
                let align = activeVariant.background?.align ?? "center"
                Picker(
                    String(localized: "对齐方式"),
                    selection: Binding(
                        get: { align },
                        set: { newAlign in
                            updateVariant { v in
                                var bg = v.background ?? SkinDefinition.Background()
                                bg.type = "image"
                                bg.align = newAlign
                                v.background = bg
                            }
                        }
                    )
                ) {
                    Text(String(localized: "顶部对齐")).tag("top")
                    Text(String(localized: "居中")).tag("center")
                    Text(String(localized: "底部对齐")).tag("bottom")
                }
                .pickerStyle(.segmented)

                PhotosPicker(selection: $pickedPhoto, matching: .images) {
                    if isEncodingPhoto {
                        ProgressView()
                    } else {
                        Label(
                            activeVariant.background?.image == nil
                                ? String(localized: "选择图片") : String(localized: "更换图片"),
                            systemImage: "photo"
                        )
                    }
                }
            }
        }

        ForEach(Self.colorGroups, id: \.keys) { group in
            Section(group.title) {
                ForEach(group.keys, id: \.self) { key in
                    let hex = activeVariant.colors?[key] ?? resolvedColors[key]?.hex ?? "#888888"
                    ColorPicker(
                        selection: Binding(
                            get: { SkinColorHex.swiftUIColor(from: hex) },
                            set: { newColor in
                                updateColor(key: key, hex: SkinColorHex.hexString(from: newColor))
                            }
                        ),
                        supportsOpacity: true
                    ) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(colorRoleTitle(key))
                            Text(hex.uppercased())
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var keycapTabContent: some View {
        Section(String(localized: "按键造型")) {
            editorSlider(
                title: String(localized: "按键圆角"),
                value: $draftSkin.keycap.cornerRadius,
                range: 0...16,
                step: 1,
                unit: "pt",
                decimals: 0
            )
            editorSlider(
                title: String(localized: "按键描边"),
                value: $draftSkin.keycap.borderWidth,
                range: 0...2,
                step: 0.5,
                unit: "pt",
                decimals: 1
            )
            Toggle(
                String(localized: "柔和阴影"),
                isOn: Binding(
                    get: { draftSkin.keycap.shadow == "subtle" },
                    set: { draftSkin.keycap.shadow = $0 ? "subtle" : "none" }
                )
            )
        }
    }

    @ViewBuilder
    private var typographyTabContent: some View {
        Section(String(localized: "间距与字号")) {
            editorSlider(
                title: String(localized: "按键水平内缩"),
                value: $draftSkin.spacing.visualInsetX,
                range: 0...6,
                step: 0.5,
                unit: "pt",
                decimals: 1
            )
            editorSlider(
                title: String(localized: "按键垂直内缩"),
                value: $draftSkin.spacing.visualInsetY,
                range: 0...6,
                step: 0.5,
                unit: "pt",
                decimals: 1
            )
            editorSlider(
                title: String(localized: "按键字号"),
                value: $draftSkin.typography.keySize,
                range: 16...28,
                step: 1,
                unit: "pt",
                decimals: 0
            )
            editorSlider(
                title: String(localized: "候选字号"),
                value: $draftSkin.typography.candidateSize,
                range: 16...30,
                step: 1,
                unit: "pt",
                decimals: 0
            )
        }
        Section(String(localized: "字体风格")) {
            Picker(String(localized: "字重"), selection: $draftSkin.typography.weight) {
                Text(String(localized: "常规")).tag("regular")
                Text(String(localized: "中等")).tag("medium")
                Text(String(localized: "半粗")).tag("semibold")
            }
            .pickerStyle(.segmented)

            Picker(String(localized: "字体风格"), selection: $draftSkin.typography.family) {
                Text(String(localized: "系统默认")).tag("system")
                Text(String(localized: "圆体")).tag("rounded")
                Text(String(localized: "衬线")).tag("serif")
                Text(String(localized: "等宽")).tag("monospaced")
            }
            .pickerStyle(.segmented)
        }
    }

    private func editorSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        unit: String,
        decimals: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.\(decimals)f \(unit)", value.wrappedValue))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
        }
        .padding(.vertical, 2)
    }

    private var gradientStops: [String] {
        if let colors = activeVariant.background?.colors, colors.count >= 2 { return colors }
        if let from = activeVariant.background?.from, let to = activeVariant.background?.to { return [from, to] }
        let panel = resolvedColors["panel"]?.hex ?? "#ECEFEA"
        let accent = resolvedColors["accent"]?.hex ?? "#2A593F"
        return [panel, accent]
    }

    private func updateVariant(_ transform: (inout SkinDefinition.Variant) -> Void) {
        var variant = activeVariant
        transform(&variant)
        if editingDark {
            draftSkin.variants.dark = variant
        } else {
            draftSkin.variants.light = variant
        }
    }

    private func updateColor(key: String, hex: String) {
        updateVariant { v in
            var map = v.colors ?? [:]
            map[key] = hex
            v.colors = map
            if key == "panel", v.background == nil || v.background?.type == "solid" {
                var bg = SkinDefinition.Background()
                bg.type = "solid"
                bg.color = hex
                v.background = bg
            }
        }
    }

    private func updateGradient(stops: [String], direction: String) {
        updateVariant { v in
            var bg = SkinDefinition.Background()
            bg.type = "linearGradient"
            bg.colors = stops
            bg.direction = direction
            v.background = bg
        }
    }

    private func setBackgroundMode(_ mode: BackgroundMode) {
        let panelHex = resolvedColors["panel"]?.hex ?? "#ECEFEA"
        switch mode {
        case .solid:
            updateVariant { v in
                var bg = SkinDefinition.Background()
                bg.type = "solid"
                bg.color = panelHex
                v.background = bg
            }
        case .gradient:
            updateGradient(stops: gradientStops, direction: activeVariant.background?.direction ?? "vertical")
        case .image:
            updateVariant { v in
                var bg = SkinDefinition.Background()
                bg.type = "image"
                bg.image = v.background?.image
                bg.align = v.background?.align ?? "center"
                v.background = bg
            }
        }
    }

    private func colorRoleTitle(_ key: String) -> String {
        switch key {
        case "panel": return String(localized: "键盘底色")
        case "key": return String(localized: "按键背景")
        case "control": return String(localized: "功能键背景")
        case "accent": return String(localized: "强调色")
        case "text": return String(localized: "主要文字")
        case "secondaryText": return String(localized: "次要文字")
        case "accentText": return String(localized: "强调键文字")
        case "pressed": return String(localized: "按键按下")
        case "selected": return String(localized: "候选高亮")
        case "border": return String(localized: "按键边框")
        default: return key
        }
    }

    private func save() {
        saving = true
        error = nil
        let trimmedName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        var sanitizedSkin = draftSkin
        // If user selected Image mode without choosing a photo yet, fall back cleanly to solid panel color.
        for isDark in [false, true] {
            var v = (isDark ? sanitizedSkin.variants.dark : sanitizedSkin.variants.light) ?? SkinDefinition.Variant()
            if v.background?.type == "image", v.background?.image == nil {
                var bg = SkinDefinition.Background()
                bg.type = "solid"
                bg.color = sanitizedSkin.resolvedColors(dark: isDark)["panel"]?.hex ?? "#ECEFEA"
                v.background = bg
                if isDark { sanitizedSkin.variants.dark = v } else { sanitizedSkin.variants.light = v }
            }
        }
        let hasRichBackground = [sanitizedSkin.variants.light, sanitizedSkin.variants.dark].contains {
            $0?.background?.type == "linearGradient" || $0?.background?.type == "image"
        }
        var target = sourceDocument.isBuiltin ? sourceDocument.copy() : sourceDocument
        if !trimmedName.isEmpty { target.name = trimmedName }
        target = target.replacing(skin: sanitizedSkin).normalized()
        Task {
            defer { saving = false }
            do {
                try await manager.save(target, replacing: true)
                if hasRichBackground { SkinBackgroundPreferences.current = true }
                if await manager.apply(target) {
                    dismiss()
                } else {
                    self.error =
                        manager.error
                        ?? HostUserError.message(
                            for: AppearanceApplyFailure(text: String(localized: "外观没有应用，请重试。")),
                            context: .appearanceApply)
                }
            } catch {
                self.error = HostUserError.message(for: error, context: .appearanceSave)
            }
        }
    }
}

private enum SkinColorHex {
    static func swiftUIColor(from hex: String) -> Color {
        guard let c = SkinColor(hex: hex) else { return .gray }
        return Color(.sRGB, red: c.red, green: c.green, blue: c.blue, opacity: c.alpha)
    }

    static func hexString(from color: Color) -> String {
        let uiColor = UIColor(color)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        uiColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        let ri = Int((max(0, min(1, r)) * 255).rounded())
        let gi = Int((max(0, min(1, g)) * 255).rounded())
        let bi = Int((max(0, min(1, b)) * 255).rounded())
        let ai = Int((max(0, min(1, a)) * 255).rounded())
        if ai < 255 {
            return String(format: "#%02X%02X%02X%02X", ri, gi, bi, ai)
        }
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}

private enum SkinBackgroundImageEncoder {
    private static let maxSide: CGFloat = 1080
    private static let targetMaxBytes = 450_000
    private static let qualities: [CGFloat] = [0.84, 0.72, 0.58, 0.44]

    static func encode(_ rawData: Data) -> String? {
        guard let image = UIImage(data: rawData) else { return nil }
        let scaled = scaleDownIfNeeded(image)
        for quality in qualities {
            guard let jpeg = scaled.jpegData(compressionQuality: quality) else { continue }
            if jpeg.count > targetMaxBytes, quality != qualities.last { continue }
            return "data:image/jpeg;base64," + jpeg.base64EncodedString()
        }
        return nil
    }

    private static func scaleDownIfNeeded(_ image: UIImage) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide, longest > 0 else { return image }
        let ratio = maxSide / longest
        let target = CGSize(
            width: max(1, (size.width * ratio).rounded()), height: max(1, (size.height * ratio).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
