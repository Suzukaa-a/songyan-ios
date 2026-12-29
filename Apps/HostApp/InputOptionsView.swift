import CandidateKit
import Foundation
import KeyboardCore
import LayoutKit
import PackageManager
import SwiftUI
import UIKit

/// Input options (app side): same source as the in-keyboard instant options (capabilities are read from the actually deployed scheme,
/// saved per scheme identity; this page only reads/writes settings and never starts the engine, and whether an option takes effect is
/// decided by what the keyboard actually reads back). Says so when the current scheme has no verified options.
/// Live draggable keyboard height preview paired with a continuous slider (50%–150%).
private struct DraggableKeyboardHeightControl: View {
    @Binding var storedValue: String

    private var currentPercent: Int {
        KeyboardHeightPreset.resolvePercent(storedValue)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("\(currentPercent)%")
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                Spacer()
                if currentPercent != KeyboardHeightPreset.defaultPercent {
                    Button(String(localized: "标准")) {
                        storedValue = KeyboardHeightPreset.standard.rawValue
                    }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                }
            }

            Slider(
                value: Binding(
                    get: { Double(currentPercent) },
                    set: { storedValue = KeyboardHeightPreset.wireValue(percent: Int($0.rounded())) }
                ),
                in: Double(KeyboardHeightPreset.minPercent)...Double(KeyboardHeightPreset.maxPercent),
                step: 1
            )
            .accessibilityIdentifier("inputOptions.keyboardHeight")
        }
        .padding(.vertical, 4)
    }
}

/// Visibility rules for layout- and scheme-specific controls in InputOptionsView (and Settings search).
/// Pure logic over `KeyboardCore`, `LayoutKit`, and `CandidateKit` so unit probes compile it directly.
enum InputOptionsVisibility {
    /// Standard RIME full-pinyin schema IDs that never use Shuangpin hints.
    private static let knownQuanpinSchemaIDs: Set<String> = [
        "rime_ice", "rime_frost", "luna_pinyin", "luna_pinyin_simp", "terra_pinyin", "pinyin_simp",
    ]

    /// Whether `schemaID` is positively recognised as non-Shuangpin. Unrecognised or custom-named
    /// schemes return `false` so their users can still turn Shuangpin hints on.
    static func isKnownNonShuangpinSchema(
        _ schemaID: String, descriptors: [KeyboardSchemaDescriptor] = []
    ) -> Bool {
        if SongyanGlideProfile.from(schemaID: schemaID) == .quanpin { return true }
        if schemaID == BuiltinTemplateSchemas.quanpin || schemaID == "songyan_jyutping" { return true }
        if knownQuanpinSchemaIDs.contains(schemaID) { return true }
        if descriptors.first(where: { $0.id == schemaID })?.profile?.kind == .strokes { return true }
        switch InputLayoutPolicy.family(schemaID: schemaID, descriptors: descriptors) {
        case .japanese, .zhuyin, .cangjieRadicals, .latinPhonetic:
            return true
        case .generic:
            return false
        }
    }

    static func showsShuangpinHints(
        isEnabled: Bool,
        schemaIDs: some Collection<String>,
        descriptors: [KeyboardSchemaDescriptor] = []
    ) -> Bool {
        if isEnabled { return true }
        guard !schemaIDs.isEmpty else { return false }
        return schemaIDs.contains { !isKnownNonShuangpinSchema($0, descriptors: descriptors) }
    }

    static func showsReadingPlacement(
        storedValue: String, keyboards: some Collection<PublishedKeyboard>
    ) -> Bool {
        if ReadingPlacement.resolve(storedValue) != .row { return true }
        return keyboards.contains { $0.layout == .merged14 || $0.layout == .merged18 }
    }

    /// Resolves each keyboard's effective main layout (handling older records with `board == nil`
    /// and user-created copies of the 12-key kana board) and checks `Kana12Board.of(_:)`.
    static func usesKana12Board(
        _ keyboard: PublishedKeyboard,
        descriptors: [KeyboardSchemaDescriptor],
        in registry: LayoutRegistry
    ) -> Bool {
        let layoutID = HostLayoutAvailability.effectiveMainLayoutID(
            schemaID: keyboard.schemaID, layout: keyboard.layout, board: keyboard.board,
            descriptors: descriptors, in: registry)
        return Kana12Board.of(registry.resolvedLayout(id: layoutID)) != nil
    }

    static func showsKanaFlickOnly(
        isCustomized: Bool,
        keyboards: some Collection<PublishedKeyboard>,
        descriptors: [KeyboardSchemaDescriptor],
        in registry: LayoutRegistry
    ) -> Bool {
        if isCustomized { return true }
        return keyboards.contains { usesKana12Board($0, descriptors: descriptors, in: registry) }
    }
}

struct InputOptionsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Model of one toggle row: descriptor + current saved value (nil = not saved, use the scheme default).
    private struct OptionRow: Identifiable, Sendable {
        let state: EngineOptionState
        let descriptor: EngineOptionDescriptor
        var id: OptionPreferenceKey { OptionPreferenceKey(descriptor) }
    }

    @ObservedObject private var layoutManager = LayoutManager.shared
    @State private var rows: [OptionRow] = []
    @State private var hasActiveScheme = true
    @State private var isSongyanPinyinActive: Bool
    @State private var publishedKeyboards: [PublishedKeyboard]
    @State private var activeSchemaIDs: [String]
    @State private var activeSchemas: [KeyboardSchemaDescriptor]
    @State private var loadError: String?
    @State private var saveErrors: [OptionPreferenceKey: String] = [:]
    @State private var saveRequests: [OptionPreferenceKey: UUID] = [:]
    @State private var viewRevision = UUID()
    @State private var loadRequest = UUID()
    /// Composition display toggle: shared definition (same key + App Group store); no second copy is created.
    /// The default is shared with the Host / Extension composition adapters.
    @AppStorage(
        KeyboardCompositionPreferences.enabledKey,
        store: KeyboardCompositionPreferences.defaults)
    private var inlineEnabled = KeyboardCompositionPreferences.defaultInlineEnabled
    @AppStorage(KeyboardIdleToolbarPreferences.key, store: KeyboardIdleToolbarPreferences.defaults)
    private var idleToolbarEnabled = KeyboardIdleToolbarPreferences.defaultEnabled
    /// Key feedback: the same App Group keys (KeyboardFeedbackPreferences) as the keyboard's
    /// instant settings.
    @AppStorage(
        KeyboardFeedbackPreferences.soundKey,
        store: KeyboardFeedbackPreferences.defaults)
    private var keySoundEnabled = true
    @AppStorage(
        KeyboardFeedbackPreferences.hapticKey,
        store: KeyboardFeedbackPreferences.defaults)
    private var keyHapticEnabled = false
    @AppStorage(
        KeyboardFeedbackPreferences.soundLevelKey,
        store: KeyboardFeedbackPreferences.defaults)
    private var keySoundLevelValue = KeyboardFeedbackLevel.medium.rawValue
    @AppStorage(
        KeyboardFeedbackPreferences.hapticLevelKey,
        store: KeyboardFeedbackPreferences.defaults)
    private var keyHapticLevelValue = KeyboardFeedbackLevel.medium.rawValue
    @AppStorage(KeyboardHeightPreferences.presetKey, store: KeyboardHeightPreferences.defaults)
    private var heightPresetValue = KeyboardHeightPreset.standard.rawValue
    @AppStorage(KeyboardOneHandPreferences.modeKey, store: KeyboardOneHandPreferences.defaults)
    private var oneHandValue = KeyboardOneHandMode.off.rawValue
    @AppStorage(KeyboardOneHandPreferences.widthPercentKey, store: KeyboardOneHandPreferences.defaults)
    private var oneHandWidthValue = KeyboardOneHandLayoutPolicy.defaultWidthPercent
    @State private var oneHandWidthDraft: Double?
    @AppStorage(KeyboardCursorSwipePreferences.key, store: KeyboardOneHandPreferences.defaults)
    private var cursorSwipeEnabled = false
    @AppStorage(KeyboardGlideTypingPreferences.key, store: KeyboardOneHandPreferences.defaults)
    private var glideTypingEnabled = false
    @ObservedObject private var shuangpinHintManager = ShuangpinHintManager.shared
    @AppStorage(KeyboardDeleteSwipePreferences.key, store: KeyboardOneHandPreferences.defaults)
    private var deleteSwipeEnabled = false
    @AppStorage(KeyboardSwipeUpDeleteClearPreferences.key, store: KeyboardOneHandPreferences.defaults)
    private var swipeUpDeleteClearEnabled = false
    @AppStorage(KeyboardCommitUndoPreferences.key, store: KeyboardOneHandPreferences.defaults)
    private var commitUndoEnabled = false
    @AppStorage(KeyboardReadingPlacementPreferences.key, store: KeyboardReadingPlacementPreferences.defaults)
    private var readingPlacementValue = ReadingPlacement.row.rawValue
    /// Per-physical wide-screen dock. Read once per visit, written through the same shared
    /// preference path the keyboard reads at presentation, never from a per-key disk read.
    @State private var keyFlick = KeyboardKeyFeelPreferences.storedFlick
    /// Milliseconds; 0 follows each keyboard layout's own delay.
    @AppStorage(KeyboardKeyFeelPreferences.longPressDelayKey, store: KeyboardKeyFeelPreferences.defaults)
    private var longPressDelayValue = 0
    /// The Japanese twelve-key board's flick-only option (default off), read by the keyboard at
    /// each presentation like the key-feel options above.
    @AppStorage(KeyboardKana12Preferences.flickOnlyKey, store: KeyboardKana12Preferences.defaults)
    private var kanaFlickOnly = KeyboardKana12Preferences.defaultFlickOnly
    @State private var wideDockValues: [String: KeyboardContentDock] = [:]
    @AppStorage(NineKeyCandidateSidePreferences.key, store: NineKeyCandidateSidePreferences.defaults)
    private var nineKeyCandidateSide = NineKeyCandidateSide.left.rawValue
    /// The split width and side margin being dragged; stored once the finger lifts, so the panel
    /// does not rebuild its keys on every tick.
    @State private var splitWidthDraft = Double(KeyboardWidthSettings.defaultSplitWidth)
    @State private var marginWidthDraft = Double(KeyboardWidthSettings.defaultSplitWidth)
    @State private var middleGapDraft = Double(WideMiddleGap.defaultPercent)
    @State private var splitModeDraft = KeyboardSplitMode.layout
    @State private var sideMarginPercentDraft = KeyboardWidthSettings.defaultSideMarginPercent
    @State private var largeScreenLayoutExpanded = false

    init() {
        // Seed from what the home screen already read so layout-specific rows are settled on the
        // first frame instead of appearing after `.task` returns.
        if let snapshot = KeyboardSelectionCenter.shared.lastReadSnapshot, snapshot.recipeEnabled {
            let active = Set(snapshot.requiredSchemaIDs + (snapshot.selectedSchemaID.map { [$0] } ?? []))
            _isSongyanPinyinActive = State(initialValue: SongyanPinyinScheme.isSongyanPinyin(schemaIDs: active))
            _publishedKeyboards = State(initialValue: snapshot.effectiveKeyboards)
            _activeSchemaIDs = State(initialValue: snapshot.activeKeyboardSchemaIDs)
            _activeSchemas = State(initialValue: snapshot.schemas)
        } else {
            _isSongyanPinyinActive = State(initialValue: false)
            _publishedKeyboards = State(initialValue: [])
            _activeSchemaIDs = State(initialValue: [])
            _activeSchemas = State(initialValue: [])
        }
    }

    var body: some View {
        List {
            inlineCompositionSection
            Section {
                Toggle(String(localized: "快捷工具栏"), isOn: $idleToolbarEnabled)
                    .accessibilityIdentifier("inputOptions.idleToolbar")
                NavigationLink {
                    IdleToolbarSettingsView()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("工具栏")
                        Text("选择要显示的按钮和顺序")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("inputOptions.idleToolbarLayout")
            }
            Section {
                if isSongyanPinyinActive {
                    Toggle(
                        isOn: Binding(
                            get: { glideTypingEnabled },
                            set: { on in
                                KeyboardGlideTypingPreferences.setEnabled(on)
                                glideTypingEnabled = on
                                if on { cursorSwipeEnabled = false }
                            }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("滑行输入")
                            Text("在键盘上连滑字母打字（不支持 9 键）。开启后会关闭「横滑移动光标」。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("inputOptions.glideTyping")
                }
                Toggle(
                    isOn: Binding(
                        get: { cursorSwipeEnabled },
                        set: { on in
                            KeyboardCursorSwipePreferences.setEnabled(on)
                            cursorSwipeEnabled = on
                            if on { glideTypingEnabled = false }
                        }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("横滑移动光标")
                        Text("没在打字时，在键盘上左右拖动来移动光标。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("inputOptions.cursorSwipe")
                Toggle(isOn: $deleteSwipeEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("左滑删除键选择文字")
                        Text("按住删除键向左滑，选中要删的文字，松手删除。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("inputOptions.deleteSwipe")
                Toggle(isOn: $swipeUpDeleteClearEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("上滑删除键清空输入")
                        Text("打字时在删除键上向上滑，清空尚未上屏的内容。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("inputOptions.swipeUpDeleteClear")
                Toggle(isOn: $commitUndoEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("上屏后提示撤销")
                        Text("中文上屏后短暂显示撤销按钮，轻点可恢复刚才的拼音重选。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("inputOptions.commitUndo")
            }
            keyboardHeightSection
            if showReadingPlacement {
                readingPlacementSection
            }
            if UIDevice.current.userInterfaceIdiom == .phone {
                oneHandSection
                Section {
                    NavigationLink {
                        List {
                            wideDockSection
                            keyboardWidthSection
                        }
                        .navigationTitle(String(localized: "大屏与拆分"))
                        .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("大屏与拆分")
                            Text("横屏与宽屏下的键盘位置、拆分方式与两侧留白")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("inputOptions.largeScreen")
                }
            } else {
                wideDockSection
                keyboardWidthSection
            }
            if showShuangpinHints {
                Section {
                    NavigationLink {
                        ShuangpinHintManagementView()
                    } label: {
                        HStack {
                            Text("双拼提示")
                            Spacer()
                            Text(shuangpinStatusSummary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("inputOptions.shuangpinHints")
                }
            }
            feedbackSection
            keyFeelSection
            if !isSongyanPinyinActive {
                optionSection
            }
        }
        .navigationTitle(String(localized: "输入选项"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            reloadWideDocks()
            reloadWidthSettings()
            await reload()
        }
        .onDisappear {
            viewRevision = UUID()
            loadRequest = UUID()
            saveRequests = [:]
        }
    }

    private var showShuangpinHints: Bool {
        InputOptionsVisibility.showsShuangpinHints(
            isEnabled: shuangpinHintManager.isEnabled,
            schemaIDs: activeSchemaIDs,
            descriptors: activeSchemas)
    }

    private var showReadingPlacement: Bool {
        InputOptionsVisibility.showsReadingPlacement(
            storedValue: readingPlacementValue,
            keyboards: publishedKeyboards)
    }

    private var showKanaFlickOnly: Bool {
        InputOptionsVisibility.showsKanaFlickOnly(
            isCustomized: kanaFlickOnly != KeyboardKana12Preferences.defaultFlickOnly,
            keyboards: publishedKeyboards,
            descriptors: activeSchemas,
            in: layoutManager.registry)
    }

    private var shuangpinStatusSummary: String {
        guard shuangpinHintManager.isEnabled else { return String(localized: "已关闭") }
        let name =
            shuangpinHintManager.presets
            .first(where: { $0.id == shuangpinHintManager.selectedPresetID })?.name
            ?? String(localized: "已开启")
        return String(localized: "已开启 · \(name)")
    }

    private var oneHandSection: some View {
        Section {
            Picker(
                String(localized: "位置"),
                selection: Binding(
                    get: { KeyboardOneHandMode.resolve(oneHandValue) },
                    set: { oneHandValue = $0.rawValue }
                )
            ) {
                Text("关闭").tag(KeyboardOneHandMode.off)
                Text("左手").tag(KeyboardOneHandMode.left)
                Text("右手").tag(KeyboardOneHandMode.right)
            }
            .accessibilityIdentifier("inputOptions.oneHandMode")
            if KeyboardOneHandMode.resolve(oneHandValue) != .off {
                let width = oneHandWidthDraft ?? Double(oneHandWidthValue)
                widthRow(
                    title: String(localized: "键盘宽度"),
                    subtitle: String(localized: "屏幕宽度的 \(Int(width))%"),
                    value: Binding(get: { width }, set: { oneHandWidthDraft = $0 }),
                    range: Double(
                        KeyboardOneHandLayoutPolicy.widthPercentRange.lowerBound)...Double(
                            KeyboardOneHandLayoutPolicy.widthPercentRange.upperBound),
                    step: Double(KeyboardOneHandLayoutPolicy.widthPercentStep),
                    isDefault: Int(width) == KeyboardOneHandLayoutPolicy.defaultWidthPercent,
                    identifier: "inputOptions.oneHandWidth",
                    commit: {
                        oneHandWidthValue = KeyboardOneHandLayoutPolicy.clampedWidthPercent(Int($0.rounded()))
                        oneHandWidthDraft = nil
                    },
                    reset: {
                        oneHandWidthValue = KeyboardOneHandLayoutPolicy.defaultWidthPercent
                        oneHandWidthDraft = nil
                    })
            }
        } header: {
            Text("单手模式")
        } footer: {
            Text("适用于 iPhone 竖屏，下次打开键盘时生效。")
        }
    }

    private var keyboardHeightSection: some View {
        Section {
            DraggableKeyboardHeightControl(storedValue: $heightPresetValue)
        } header: {
            Text("键盘高度")
        } footer: {
            Text("也可以在键盘的「键盘设置」里直接拖动键盘调整高度；横屏保持紧凑高度。")
        }
    }

    private var readingPlacementSection: some View {
        Section {
            Picker(
                String(localized: "读音位置"),
                selection: Binding(
                    get: { ReadingPlacement.resolve(readingPlacementValue) },
                    set: { readingPlacementValue = $0.rawValue }
                )
            ) {
                Text("候选栏上方单独一行").tag(ReadingPlacement.row)
                Text("候选栏最左").tag(ReadingPlacement.candidateBar)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .accessibilityIdentifier("inputOptions.readingPlacement")
        } header: {
            Text("14 键 / 18 键读音")
        } footer: {
            Text("放在候选栏最左时，读音单独滚动，键盘不会变高。下次打开键盘时生效。")
        }
    }

    private static let wideDockLayouts: [KeyboardLayoutKind] = [.phone9, .merged14, .merged18]

    private var wideDockSection: some View {
        Section {
            ForEach(Self.wideDockLayouts, id: \.rawValue) { layout in
                if layout == .phone9 {
                    nineKeyWidePicker
                } else {
                    Picker(
                        UserTerminology.layoutName(layout),
                        selection: Binding(
                            get: { (wideDockValues[layout.rawValue] ?? .center).rawValue },
                            set: { value in
                                let dock = KeyboardContentDock.resolve(value)
                                wideDockValues[layout.rawValue] = dock
                                KeyboardContentDockPreferences.set(dock, for: layout)
                            }
                        )
                    ) {
                        Text("靠左").tag(KeyboardContentDock.left.rawValue)
                        Text("居中").tag(KeyboardContentDock.center.rawValue)
                        Text("靠右").tag(KeyboardContentDock.right.rawValue)
                    }
                    .accessibilityIdentifier("inputOptions.wideDock.\(layout.rawValue)")
                }
            }
        } header: {
            Text("宽屏键盘位置")
        } footer: {
            Text("候选区在左或右时，屏幕够宽就在 9 键旁展开候选，放不下时居中。下次打开键盘时生效。")
        }
    }

    /// One choice for the 9-key keyboard on a wide screen: the candidates beside it (the keys
    /// then take the other side), or no candidate column and the keys where the dock puts them.
    private var nineKeyWidePicker: some View {
        Picker(
            UserTerminology.layoutName(.phone9),
            selection: Binding(
                get: {
                    let side = NineKeyCandidateSide.resolve(nineKeyCandidateSide)
                    if side != .off { return "candidates." + side.rawValue }
                    return (wideDockValues[KeyboardLayoutKind.phone9.rawValue] ?? .center).rawValue
                },
                set: { value in
                    if value.hasPrefix("candidates.") {
                        nineKeyCandidateSide = String(value.dropFirst("candidates.".count))
                        return
                    }
                    nineKeyCandidateSide = NineKeyCandidateSide.off.rawValue
                    let dock = KeyboardContentDock.resolve(value)
                    wideDockValues[KeyboardLayoutKind.phone9.rawValue] = dock
                    KeyboardContentDockPreferences.set(dock, for: .phone9)
                }
            )
        ) {
            Text("候选区在左").tag("candidates." + NineKeyCandidateSide.left.rawValue)
            Text("候选区在右").tag("candidates." + NineKeyCandidateSide.right.rawValue)
            Text("靠左").tag(KeyboardContentDock.left.rawValue)
            Text("居中").tag(KeyboardContentDock.center.rawValue)
            Text("靠右").tag(KeyboardContentDock.right.rawValue)
        }
        .accessibilityIdentifier("inputOptions.wideDock.phone9")
    }

    private var keyboardWidthSection: some View {
        Section {
            Picker(String(localized: "拆分键盘"), selection: $splitModeDraft) {
                Text("跟随键盘布局").tag(KeyboardSplitMode.layout)
                Text("大屏上拆分").tag(KeyboardSplitMode.on)
                Text("不拆分").tag(KeyboardSplitMode.off)
            }
            .onChange(of: splitModeDraft) { _, mode in KeyboardWidthPreferences.set(splitMode: mode) }
            .accessibilityIdentifier("inputOptions.splitMode")
            DisclosureGroup(String(localized: "大屏布局"), isExpanded: $largeScreenLayoutExpanded) {
                widthRow(
                    title: String(localized: "拆分判定宽度"),
                    subtitle: String(localized: "键盘宽度超过 \(Int(splitWidthDraft)) pt 时自动拆分"),
                    value: $splitWidthDraft,
                    range: Double(
                        KeyboardWidthSettings.splitWidthRange.lowerBound)...Double(
                            KeyboardWidthSettings.splitWidthRange.upperBound),
                    step: Double(KeyboardWidthSettings.splitWidthStep),
                    isDefault: Int(splitWidthDraft) == KeyboardWidthSettings.defaultSplitWidth,
                    identifier: "inputOptions.splitWidth",
                    commit: { KeyboardWidthPreferences.set(splitWidth: Int($0)) },
                    reset: {
                        splitWidthDraft = Double(KeyboardWidthSettings.defaultSplitWidth)
                        KeyboardWidthPreferences.set(splitWidth: KeyboardWidthSettings.defaultSplitWidth)
                    })
                widthRow(
                    title: String(localized: "留白判定宽度"),
                    subtitle: String(localized: "键盘宽度超过 \(Int(marginWidthDraft)) pt 时两侧留白"),
                    value: $marginWidthDraft,
                    range: Double(
                        KeyboardWidthSettings.splitWidthRange.lowerBound)...Double(
                            KeyboardWidthSettings.splitWidthRange.upperBound),
                    step: Double(KeyboardWidthSettings.splitWidthStep),
                    isDefault: Int(marginWidthDraft) == KeyboardWidthSettings.defaultSplitWidth,
                    identifier: "inputOptions.marginWidth",
                    commit: { KeyboardWidthPreferences.set(marginWidth: Int($0)) },
                    reset: {
                        marginWidthDraft = Double(KeyboardWidthSettings.defaultSplitWidth)
                        KeyboardWidthPreferences.set(marginWidth: KeyboardWidthSettings.defaultSplitWidth)
                    })
                widthRow(
                    title: String(localized: "宽屏中间间距"),
                    subtitle: String(
                        localized: "键盘宽 1000 pt 时约 \(Int(middleGapDraft * 10)) pt，越宽越大"),
                    value: $middleGapDraft,
                    range: Double(WideMiddleGap.percentRange.lowerBound)...Double(
                        WideMiddleGap.percentRange.upperBound),
                    step: Double(WideMiddleGap.percentStep),
                    isDefault: Int(middleGapDraft) == WideMiddleGap.defaultPercent,
                    identifier: "inputOptions.middleGap",
                    commit: { KeyboardWidthPreferences.set(middleGapPercent: Int($0)) },
                    reset: {
                        middleGapDraft = Double(WideMiddleGap.defaultPercent)
                        KeyboardWidthPreferences.set(middleGapPercent: WideMiddleGap.defaultPercent)
                    })
                widthRow(
                    title: String(localized: "大屏两侧留白"),
                    subtitle: sideMarginPercentDraft == 0
                        ? String(localized: "无")
                        : String(
                            localized:
                                "宽度的 \(sideMarginPercentDraft.formatted(.number.precision(.fractionLength(0...1))))%"),
                    value: $sideMarginPercentDraft,
                    range: KeyboardWidthSettings.sideMarginPercentRange,
                    step: KeyboardWidthSettings.sideMarginPercentStep,
                    isDefault: sideMarginPercentDraft == KeyboardWidthSettings.defaultSideMarginPercent,
                    identifier: "inputOptions.sideMargin",
                    commit: { KeyboardWidthPreferences.set(sideMarginPercent: $0) },
                    reset: {
                        sideMarginPercentDraft = KeyboardWidthSettings.defaultSideMarginPercent
                        KeyboardWidthPreferences.resetSideMargin()
                    })
            }
            .accessibilityIdentifier("inputOptions.largeScreenLayout")
        } footer: {
            Text("下次打开键盘时生效。")
        }
    }

    private func widthRow(
        title: String, subtitle: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
        isDefault: Bool, identifier: String, commit: @escaping (Double) -> Void, reset: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !isDefault {
                    Button(String(localized: "恢复默认"), action: reset)
                        .font(.footnote)
                        .buttonStyle(.borderless)
                }
            }
            Slider(value: value, in: range, step: step) { editing in
                if !editing { commit(value.wrappedValue) }
            }
            .accessibilityLabel(title)
            .accessibilityValue(subtitle)
            .accessibilityIdentifier(identifier)
        }
    }

    private func reloadWidthSettings() {
        let stored = KeyboardWidthPreferences.read(from: KeyboardWidthPreferences.defaults)
        splitWidthDraft = Double(stored.splitWidth)
        marginWidthDraft = Double(stored.marginWidth)
        sideMarginPercentDraft = stored.sideMarginPercent
        middleGapDraft = Double(stored.middleGapPercent)
        splitModeDraft = stored.splitMode
    }

    private func reloadWideDocks() {
        for layout in Self.wideDockLayouts {
            wideDockValues[layout.rawValue] = KeyboardContentDockPreferences.dock(for: layout)
        }
    }

    // MARK: - Input display (shares one switch with the keyboard; shared definition)

    private var inlineCompositionSection: some View {
        Section {
            Toggle(isOn: $inlineEnabled) {
                Text("在输入框中显示拼写")
            }
            .accessibilityIdentifier("inputOptions.inlineSpelling")
            .accessibilityValue(inlineEnabled ? String(localized: "已开启") : String(localized: "已关闭"))
        } header: {
            Text("输入显示")
        } footer: {
            Text("在支持的输入框中直接显示拼写。")
        }
    }

    // MARK: - Typo correction (written by the normal install flow and proven by engine read-back; display trusts only the config the keyboard actually uses)

    // MARK: - Key feedback (sound/haptics with a strength level)

    private var feedbackSection: some View {
        Section {
            Toggle(isOn: $keySoundEnabled) {
                Text("按键声音")
            }
            .accessibilityIdentifier("inputOptions.keySound")
            .accessibilityValue(keySoundEnabled ? String(localized: "已开启") : String(localized: "已关闭"))
            if keySoundEnabled {
                if dynamicTypeSize.isAccessibilitySize {
                    keySoundLevelPicker.pickerStyle(.inline)
                } else {
                    keySoundLevelPicker.pickerStyle(.segmented)
                }
            }
            Toggle(isOn: $keyHapticEnabled) {
                Text("按键触感")
            }
            .accessibilityIdentifier("inputOptions.keyHaptic")
            .accessibilityValue(keyHapticEnabled ? String(localized: "已开启") : String(localized: "已关闭"))
            if keyHapticEnabled {
                if dynamicTypeSize.isAccessibilitySize {
                    keyHapticLevelPicker.pickerStyle(.inline)
                } else {
                    keyHapticLevelPicker.pickerStyle(.segmented)
                }
            }
        } header: {
            Text("按键反馈")
        } footer: {
            Text("需要开启「允许完全访问」。")
        }
    }

    // MARK: - Key feel (long-press delay, flick)

    private var keyFeelSection: some View {
        Section {
            Picker(
                String(localized: "滑动输入角上的字符"),
                selection: Binding(
                    get: { keyFlick },
                    set: {
                        keyFlick = $0
                        KeyboardKeyFeelPreferences.setFlick($0)
                    }
                )
            ) {
                Text("关闭").tag(KeyFlick.Setting.off)
                Text("上滑").tag(KeyFlick.Setting.up)
                Text("下滑").tag(KeyFlick.Setting.down)
            }
            .accessibilityIdentifier("inputOptions.keyFlick")
            Picker(
                String(localized: "长按延迟"),
                selection: Binding(
                    get: { LongPressDelaySetting.resolve(longPressDelayValue) ?? 0 },
                    set: { longPressDelayValue = $0 }
                )
            ) {
                Text("跟随键盘布局").tag(0)
                ForEach(LongPressDelaySetting.choices, id: \.self) { milliseconds in
                    Text("\(milliseconds) 毫秒").tag(milliseconds)
                }
            }
            .accessibilityIdentifier("inputOptions.longPressDelay")
            if showKanaFlickOnly {
                Toggle(isOn: $kanaFlickOnly) {
                    Text(Kana12Wording.flickOnlyTitle)
                }
                .accessibilityIdentifier("inputOptions.kanaFlickOnly")
            }
        } header: {
            Text("按键手感")
        } footer: {
            Text("按键右上角的小字，滑一下就能输入。下次打开键盘时生效。")
        }
    }

    private var keySoundLevelPicker: some View {
        Picker(String(localized: "声音强度"), selection: keySoundLevelBinding) {
            ForEach(KeyboardFeedbackLevel.allCases, id: \.self) { level in
                Text(level.displayName).tag(level.rawValue)
            }
        }
        .accessibilityIdentifier("inputOptions.keySoundLevel")
    }

    private var keyHapticLevelPicker: some View {
        Picker(String(localized: "触感强度"), selection: keyHapticLevelBinding) {
            ForEach(KeyboardFeedbackLevel.allCases, id: \.self) { level in
                Text(level.displayName).tag(level.rawValue)
            }
        }
        .accessibilityIdentifier("inputOptions.keyHapticLevel")
    }

    /// Writes through the service so its cache and audio/haptic warm-up stay in step.
    private var keySoundLevelBinding: Binding<String> {
        Binding(
            get: { keySoundLevelValue },
            set: { newValue in
                guard let level = KeyboardFeedbackLevel(rawValue: newValue) else { return }
                KeyboardFeedbackService.shared.setSoundLevel(level)
                keySoundLevelValue = KeyboardFeedbackPreferences.soundLevel.rawValue
                KeyboardFeedbackService.shared.previewKeyFeedback(sound: true, haptic: false, level: level)
            })
    }

    private var keyHapticLevelBinding: Binding<String> {
        Binding(
            get: { keyHapticLevelValue },
            set: { newValue in
                guard let level = KeyboardFeedbackLevel(rawValue: newValue) else { return }
                KeyboardFeedbackService.shared.setHapticLevel(level)
                keyHapticLevelValue = KeyboardFeedbackPreferences.hapticLevel.rawValue
                KeyboardFeedbackService.shared.previewKeyFeedback(sound: false, haptic: true, level: level)
            })
    }

    // MARK: - Options of the current input method

    private var optionSection: some View {
        Section {
            if let loadError {
                failureRow(String(localized: "无法读取选项"), detail: loadError)
                Button(String(localized: "重新读取")) { Task { await reload() } }
            } else if rows.isEmpty {
                Text(hasActiveScheme ? "暂无可以调整的选项。" : "未选择输入方案。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(
                    rows.filter {
                        $0.descriptor.choiceGroup.isEmpty || $0.descriptor.choiceGroup.first == $0.descriptor.name
                    }
                ) { row in
                    if row.descriptor.choiceGroup.isEmpty {
                        optionRow(row)
                    } else {
                        choiceRow(row)
                    }
                }
            }
        } header: {
            Text("输入方式选项")
        } footer: {
            Text("下次打开键盘时生效。")
        }
    }

    private func choiceRow(_ representative: OptionRow) -> some View {
        let members = rows.filter { $0.descriptor.choiceGroup == representative.descriptor.choiceGroup }
        return VStack(alignment: .leading, spacing: 6) {
            Picker(
                representative.descriptor.title,
                selection: Binding(
                    get: { members.first(where: { $0.state.value })?.descriptor.name ?? "" },
                    set: { name in
                        if let selected = members.first(where: { $0.descriptor.name == name }) {
                            binding(for: selected).wrappedValue = true
                        }
                    }
                )
            ) {
                if !members.contains(where: { $0.state.value }) { Text("选择").tag("") }
                ForEach(members) { row in
                    // The bundled scheme's four states are worded by the catalog; every other group
                    // keeps the labels its author wrote in the schema.
                    Text(
                        row.descriptor.knownScriptState.map { ScriptStateLabels.label(for: $0) }
                            ?? row.descriptor.choiceLabel ?? row.descriptor.enabledLabel
                    ).tag(row.descriptor.name)
                }
            }
            .disabled(members.contains { saveRequests[$0.id] != nil })
            .accessibilityIdentifier("inputOptions.engine.\(representative.descriptor.name)")
            if members.contains(where: { saveRequests[$0.id] != nil }) {
                ProgressView(String(localized: "正在保存…")).font(.caption)
            }
            if let error = members.compactMap({ saveErrors[$0.id] }).first {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func optionRow(_ row: OptionRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: binding(for: row)) {
                Text(row.descriptor.title)
            }
            .disabled(saveRequests[row.id] != nil)
            .accessibilityIdentifier("inputOptions.engine.\(row.descriptor.name)")
            .accessibilityValue(row.state.value ? row.descriptor.enabledLabel : row.descriptor.disabledLabel)
            if saveRequests[row.id] != nil {
                ProgressView(String(localized: "正在保存…")).font(.caption)
            }
            if let error = saveErrors[row.id] {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func binding(for row: OptionRow) -> Binding<Bool> {
        Binding(
            get: { row.state.value },
            set: { newValue in
                let request = UUID()
                let scope = viewRevision
                saveRequests[row.id] = request
                saveErrors[row.id] = nil
                loadRequest = UUID()  // An older read cannot undo this touch.
                let saving = OptionPersistenceIO.enqueue {
                    try OptionStore(directory: RimePaths.optionPreferencesDirectory())
                        .save(newValue, for: row.descriptor)
                }
                Task { @MainActor in
                    let result = await saving.result
                    guard viewRevision == scope, saveRequests[row.id] == request else { return }
                    saveRequests[row.id] = nil
                    guard let index = rows.firstIndex(where: { $0.id == row.id }) else { return }
                    switch result {
                    case .success:
                        if !row.descriptor.choiceGroup.isEmpty, newValue {
                            for member in rows.indices
                            where rows[member].descriptor.choiceGroup == row.descriptor.choiceGroup {
                                let descriptor = rows[member].descriptor
                                rows[member] = OptionRow(
                                    state: EngineOptionState(
                                        descriptor: descriptor, value: descriptor.name == row.descriptor.name),
                                    descriptor: descriptor)
                            }
                        } else {
                            rows[index] = OptionRow(
                                state: EngineOptionState(descriptor: row.descriptor, value: newValue),
                                descriptor: row.descriptor)
                        }
                        saveErrors[row.id] = nil
                    case .failure(let error):
                        HostLog.append("input option save failed: \(error.localizedDescription)")
                        saveErrors[row.id] = String(localized: "保存失败，请重试。")
                    }
                }
            })
    }

    private func failureRow(_ title: String, detail message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red).font(.subheadline.bold())
            Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Data source (same as the keyboard extension)

    private struct ReloadSource: Sendable {
        let isSongyanPinyin: Bool
        let entries: [(EngineOptionDescriptor, Bool)]
        let keyboards: [PublishedKeyboard]
        let schemaIDs: [String]
        let schemas: [KeyboardSchemaDescriptor]
    }

    /// Resource metadata uses the read queue; preferences share the save FIFO.
    private func reload() async {
        let request = UUID()
        loadRequest = request
        let scope = viewRevision
        loadError = nil
        do {
            let source = try await KeyboardResourceReadQueue.async { () throws -> ReloadSource? in
                guard let snapshot = try KeyboardRecipeStore.snapshot(selectedOnly: true) else { return nil }
                let activation = snapshot.activation
                var enabledKeyboards = activation.keyboards
                if let selected = activation.selectedKeyboard,
                    !enabledKeyboards.contains(where: { $0.id == selected.id })
                {
                    enabledKeyboards.append(selected)
                }
                var enabledSchemaIDs = enabledKeyboards.map(\.schemaID)
                if let selectedSchemaID = activation.selectedSchemaID,
                    !enabledSchemaIDs.contains(selectedSchemaID)
                {
                    enabledSchemaIDs.append(selectedSchemaID)
                }
                let schemas = activation.schemas ?? []
                let activeSchemas = Set(
                    activation.requiredSchemaIDs + (activation.selectedSchemaID.map { [$0] } ?? []))
                if SongyanPinyinScheme.isSongyanPinyin(schemaIDs: Array(activeSchemas)) {
                    return ReloadSource(
                        isSongyanPinyin: true,
                        entries: [],
                        keyboards: enabledKeyboards,
                        schemaIDs: enabledSchemaIDs,
                        schemas: schemas)
                }
                // Only read capabilities of the selected schema; without a selection, the first required schema
                // (same order as runtime selectSchema).
                guard let schemaID = activation.selectedSchemaID ?? activation.requiredSchemaIDs.first else {
                    return ReloadSource(
                        isSongyanPinyin: false,
                        entries: [],
                        keyboards: enabledKeyboards,
                        schemaIDs: enabledSchemaIDs,
                        schemas: schemas)
                }
                let descriptors = Self.readDescriptors(
                    resourceID: activation.resourceID,
                    buildDirectory: snapshot.build,
                    sharedDirectory: snapshot.resources,
                    schemaID: schemaID)
                let entries = descriptors.map { descriptor in
                    (
                        descriptor,
                        SchemaOptionCapabilities.defaultValue(
                            for: descriptor,
                            compiledDirectory: snapshot.build)
                    )
                }
                return ReloadSource(
                    isSongyanPinyin: false,
                    entries: entries,
                    keyboards: enabledKeyboards,
                    schemaIDs: enabledSchemaIDs,
                    schemas: schemas)
            }
            guard viewRevision == scope, loadRequest == request, !Task.isCancelled else { return }
            let loaded = try await OptionPersistenceIO.enqueue { () throws -> [OptionRow]? in
                guard let source else { return nil }
                guard !source.isSongyanPinyin else { return [] }
                let store = OptionStore(directory: RimePaths.optionPreferencesDirectory())
                return try source.entries.map { descriptor, engineDefault in
                    let saved = try store.value(for: descriptor)
                    return OptionRow(
                        state: EngineOptionState(
                            descriptor: descriptor,
                            value: saved ?? engineDefault),
                        descriptor: descriptor)
                }
            }.value
            guard viewRevision == scope, loadRequest == request, !Task.isCancelled else { return }
            isSongyanPinyinActive = source?.isSongyanPinyin == true
            publishedKeyboards = source?.keyboards ?? []
            activeSchemaIDs = source?.schemaIDs ?? []
            activeSchemas = source?.schemas ?? []
            hasActiveScheme = loaded != nil
            rows = loaded ?? []
        } catch {
            guard viewRevision == scope, loadRequest == request, !Task.isCancelled else { return }
            HostLog.append("input options reload failed: \(error.localizedDescription)")
            loadError = String(localized: "无法读取选项，请重试。")
        }
    }

    /// Resolves capabilities from the deployed build directory with the same conservative reader (single schema; same-named options are not merged).
    nonisolated private static func readDescriptors(
        resourceID: String, buildDirectory: URL, sharedDirectory: URL,
        schemaID: String
    ) -> [EngineOptionDescriptor] {
        SchemaOptionCapabilities.read(
            resourceID: resourceID,
            schemaID: schemaID,
            compiledDirectory: buildDirectory,
            sharedDirectory: sharedDirectory)
    }

}
