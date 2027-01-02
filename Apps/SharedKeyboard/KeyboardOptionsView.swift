import KeyboardCore
import SwiftUI

/// Inline panel content for KeyboardPanelHost/KeyboardPanelView.additionalTools.
/// Compact inline rows: one option per row, title + switch (reflecting the engine's real current state); tap the whole row to toggle.
/// Shows only options the engine really provides (e.g. Simplified/Traditional); nonexistent options are not faked.
/// The key-feedback rows (sound/haptics switches + a strength row per channel)
/// share the same App Group keys (`KeyboardFeedbackPreferences`) as the
/// host app's input options, so a change in one place applies to both.
///
/// Visuals come from `KeyboardToolsStyle`: group title + single-layer card + uniform rows;
/// this view does not build its own header/padding.
public struct KeyboardOptionsView: View {
    @ObservedObject private var controller: KeyboardController
    @Environment(\.keyboardAppearance) private var appearance
    @State private var feedbackAvailable = KeyboardFeedbackService.shared.feedbackAvailableInProcess
    @State private var settingsOpenFailed = false
    @State private var soundEnabled = KeyboardFeedbackPreferences.soundEnabled
    @State private var hapticEnabled = KeyboardFeedbackPreferences.hapticEnabled
    @State private var soundLevel = KeyboardFeedbackPreferences.soundLevel
    @State private var hapticLevel = KeyboardFeedbackPreferences.hapticLevel
    private let openSettings: (@MainActor (@escaping @MainActor (Bool) -> Void) -> Void)?

    public init(
        controller: KeyboardController,
        openSettings: (@MainActor (@escaping @MainActor (Bool) -> Void) -> Void)? = nil
    ) {
        self.controller = controller
        self.openSettings = openSettings
    }

    public var body: some View {
        let disabledHint = feedbackAvailable ? nil : String(localized: "需要开启「允许完全访问」。")
        VStack(alignment: .leading, spacing: 0) {
            KeyboardToolsSection(title: String(localized: "按键反馈")) {
                KeyboardToolsRow(
                    icon: "speaker.wave.2",
                    title: String(localized: "按键声音"),
                    mark: .toggle(soundEnabled),
                    accessibilityLabel: String(localized: "按键声音"),
                    accessibilityValue: soundEnabled ? String(localized: "开启") : String(localized: "关闭"),
                    accessibilityHint: disabledHint
                ) {
                    toggleFeedback(sound: true)
                }
                .disabled(!feedbackAvailable)
                if soundEnabled {
                    KeyboardToolsSeparator()
                    KeyboardToolsRow(
                        icon: "speaker.wave.2",
                        title: String(localized: "声音强度"),
                        trailingText: soundLevel.displayName,
                        accessibilityLabel: String(localized: "声音强度"),
                        accessibilityValue: soundLevel.displayName,
                        accessibilityHint: disabledHint
                    ) {
                        cycleSoundLevel()
                    }
                    .disabled(!feedbackAvailable)
                }
                KeyboardToolsSeparator()
                KeyboardToolsRow(
                    icon: "iphone.radiowaves.left.and.right",
                    title: String(localized: "按键触感"),
                    mark: .toggle(hapticEnabled),
                    accessibilityLabel: String(localized: "按键触感"),
                    accessibilityValue: hapticEnabled ? String(localized: "开启") : String(localized: "关闭"),
                    accessibilityHint: disabledHint
                ) {
                    toggleFeedback(sound: false)
                }
                .disabled(!feedbackAvailable)
                if hapticEnabled {
                    KeyboardToolsSeparator()
                    KeyboardToolsRow(
                        icon: "iphone.radiowaves.left.and.right",
                        title: String(localized: "触感强度"),
                        trailingText: hapticLevel.displayName,
                        accessibilityLabel: String(localized: "触感强度"),
                        accessibilityValue: hapticLevel.displayName,
                        accessibilityHint: disabledHint
                    ) {
                        cycleHapticLevel()
                    }
                    .disabled(!feedbackAvailable)
                }
                if !feedbackAvailable {
                    KeyboardToolsSeparator()
                    if let openSettings {
                        KeyboardToolsRow(
                            icon: settingsOpenFailed ? "exclamationmark.circle" : "gearshape",
                            iconTint: appearance.accentForeground,
                            title: String(localized: "前往系统设置开启完全访问"),
                            titleLineLimit: 2,
                            detail: settingsOpenFailed
                                ? String(localized: "没能打开，请前往系统「设置」>「通用」>「键盘」开启「允许完全访问」。")
                                : String(localized: "开启「允许完全访问」后即可使用按键声音与触感反馈"),
                            detailLineLimit: 2,
                            showsChevron: true,
                            accessibilityHint: String(localized: "打开系统设置开启完全访问")
                        ) {
                            settingsOpenFailed = false
                            openSettings { accepted in
                                settingsOpenFailed = !accepted
                            }
                        }
                        .accessibilityIdentifier("keyboard.openSettingsForFullAccess")
                    } else {
                        Text("使用按键声音与触感反馈需在系统设置中开启「允许完全访问」。")
                            .font(.footnote)
                            .foregroundStyle(Color(uiColor: appearance.text(on: "key", secondary: true)))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset)
                            .padding(.vertical, 10)
                    }
                }
            }
            if !controller.options.isEmpty {
                KeyboardToolsSection(title: String(localized: "输入方式选项")) {
                    ForEach(Array(optionRows.enumerated()), id: \.element.id) { index, state in
                        if index > 0 { KeyboardToolsSeparator() }
                        if state.descriptor.choiceGroup.isEmpty {
                            optionRow(state)
                        } else {
                            choiceRows(state)
                        }
                    }
                }
            }
            if let error = controller.optionError {
                KeyboardToolsSection(title: String(localized: "输入方式选项")) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(Color(uiColor: appearance.text(on: "key", secondary: true)))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset)
                        .padding(.vertical, 10)
                    KeyboardToolsSeparator()
                    KeyboardToolsRow(
                        icon: "arrow.clockwise",
                        title: String(localized: "重新读取")
                    ) {
                        controller.reloadOptions()
                    }
                }
            }
        }
        .onAppear { controller.reloadOptions() }
        .onAppear {
            feedbackAvailable = KeyboardFeedbackService.shared.feedbackAvailableInProcess
            settingsOpenFailed = false
            soundEnabled = KeyboardFeedbackPreferences.soundEnabled
            hapticEnabled = KeyboardFeedbackPreferences.hapticEnabled
            soundLevel = KeyboardFeedbackPreferences.soundLevel
            hapticLevel = KeyboardFeedbackPreferences.hapticLevel
        }
    }

    // MARK: Key feedback (same source as the host app settings; a tap fires one selection feedback via the shared service)

    // MARK: - Key feedback gating

    /// Persists a key-feedback toggle only when the process can emit key feedback.
    /// Returns the new value when persisted, or `nil` when Full Access is unavailable.
    static func applyFeedbackToggle(
        sound: Bool,
        current: Bool,
        feedbackAvailable: Bool
    ) -> Bool? {
        guard feedbackAvailable else { return nil }
        let value = !current
        if sound {
            KeyboardFeedbackPreferences.soundEnabled = value
        } else {
            KeyboardFeedbackPreferences.hapticEnabled = value
        }
        return value
    }

    /// Persists the next strength level only when the process can emit key feedback.
    /// Returns the new level when persisted, or `nil` when Full Access is unavailable.
    static func applyFeedbackLevelCycle(
        sound: Bool,
        current: KeyboardFeedbackLevel,
        feedbackAvailable: Bool
    ) -> KeyboardFeedbackLevel? {
        guard feedbackAvailable else { return nil }
        let next = current.next
        if sound {
            KeyboardFeedbackPreferences.soundLevel = next
        } else {
            KeyboardFeedbackPreferences.hapticLevel = next
        }
        return next
    }

    // MARK: - Key feedback actions

    /// Writes the switch: persists the shared preference first, then updates the local mirror,
    /// and finally fires one selection feedback via the shared service (naturally silent when turned off).
    private func toggleFeedback(sound: Bool) {
        guard
            let value = Self.applyFeedbackToggle(
                sound: sound,
                current: sound ? soundEnabled : hapticEnabled,
                feedbackAvailable: KeyboardFeedbackService.shared.feedbackAvailableInProcess
            )
        else {
            feedbackAvailable = false
            return
        }
        if sound {
            soundEnabled = value
        } else {
            hapticEnabled = value
        }
        KeyboardFeedbackService.shared.refreshPreferences()
        if value { KeyboardFeedbackService.shared.prepare() }
        KeyboardFeedbackService.shared.selectionChanged(coalescing: false)
    }

    /// Strength rows persist through the service (which also updates its cache) and play
    /// one preview at the new level.
    private func cycleSoundLevel() {
        guard
            let newLevel = Self.applyFeedbackLevelCycle(
                sound: true,
                current: soundLevel,
                feedbackAvailable: KeyboardFeedbackService.shared.feedbackAvailableInProcess
            )
        else {
            feedbackAvailable = false
            return
        }
        KeyboardFeedbackService.shared.setSoundLevel(newLevel)
        soundLevel = newLevel
        KeyboardFeedbackService.shared.previewKeyFeedback(sound: true, haptic: false, level: newLevel)
    }

    private func cycleHapticLevel() {
        guard
            let newLevel = Self.applyFeedbackLevelCycle(
                sound: false,
                current: hapticLevel,
                feedbackAvailable: KeyboardFeedbackService.shared.feedbackAvailableInProcess
            )
        else {
            feedbackAvailable = false
            return
        }
        KeyboardFeedbackService.shared.setHapticLevel(newLevel)
        hapticLevel = newLevel
        KeyboardFeedbackService.shared.previewKeyFeedback(sound: false, haptic: true, level: newLevel)
    }

    private var optionRows: [EngineOptionState] {
        controller.options.filter { state in
            state.descriptor.choiceGroup.isEmpty || state.descriptor.choiceGroup.first == state.descriptor.name
        }
    }

    private func choiceRows(_ representative: EngineOptionState) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(representative.descriptor.title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color(uiColor: appearance.text(on: "key", secondary: true)))
                .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset)
                .padding(.vertical, 10)
            ForEach(controller.options.filter { $0.descriptor.choiceGroup == representative.descriptor.choiceGroup }) {
                state in
                // The bundled scheme's four states are worded by the catalog; every other group
                // keeps the labels its author wrote in the schema.
                let label =
                    state.descriptor.knownScriptState.map { ScriptStateLabels.label(for: $0) }
                    ?? state.descriptor.choiceLabel ?? state.descriptor.enabledLabel
                KeyboardToolsRow(
                    icon: "character",
                    title: label,
                    mark: .check(state.value),
                    accessibilityLabel: label,
                    accessibilityValue: state.value ? String(localized: "已选择") : String(localized: "未选择")
                ) {
                    controller.setOption(state.descriptor.name, value: true)
                }
            }
        }
    }

    private func optionRow(_ state: EngineOptionState) -> some View {
        let currentLabel = state.value ? state.descriptor.enabledLabel : state.descriptor.disabledLabel
        // The switch already expresses on/off; only a current-state name from the schema (e.g. 繁體) that differs from the title is shown as a subtitle.
        let detail = currentLabel == state.descriptor.title ? nil : currentLabel
        return KeyboardToolsRow(
            icon: Self.icon(forOption: state.descriptor.name),
            title: state.descriptor.title,
            detail: detail,
            mark: .toggle(state.value),
            accessibilityLabel: state.descriptor.title,
            accessibilityValue: currentLabel
        ) {
            controller.setOption(state.descriptor.name, value: !state.value)
        }
    }

    /// Icons for common Rime switch names; unknown switches get a generic icon, with no semantic guessing from the title.
    static func icon(forOption name: String) -> String {
        let name = name.lowercased()
        if name.contains("simplif") || name.contains("tradition") || name.contains("zh_hant")
            || name.contains("zh_hans") || name.contains("zh_tw") || name.contains("zh_hk")
        {
            return "character.book.closed"
        }
        if name.contains("emoji") { return "face.smiling" }
        if name.contains("full_shape") { return "textformat.size" }
        if name.contains("ascii_punct") { return "ellipsis.bubble" }
        if name.contains("ascii") { return "textformat.abc" }
        if name.contains("unicode") || name.contains("charset") { return "character" }
        return "switch.2"
    }
}
