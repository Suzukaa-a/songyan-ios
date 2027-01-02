import SwiftUI
import ToolKit
import UIKit

/// What the tool panel needs from its host. The host adapter (extension wiring, added separately)
/// delegates to the one ToolKit session and the one document gateway; the panel never keeps a copy
/// of that state machine.
@MainActor
protocol ToolPanelDriving: AnyObject {
    /// Every addon the host can list here: built-in tool, user script or installed extension.
    var entries: [ToolPanelEntry] { get }
    var phase: ToolPhase { get }
    var preview: ToolPreview? { get }
    var writeBlock: ToolWriteBlock? { get }
    var undoWindow: Double? { get }
    /// Title of the addon the panel is currently about (running, writing, wrote or failed).
    var lastToolTitle: String? { get }
    var hasFullAccess: Bool { get }

    func run(_ identity: ToolIdentity)
    func chooseResult(_ index: Int)
    func retry()
    func cancel()
    func copy() -> String?
    func replace()
    func insert()
    func undo()
    func dismiss() -> ToolDismissOutcome
}

/// Thin observable bridge: forwards intents to the host adapter and republishes when the adapter
/// reports a change. It owns no phase of its own.
@MainActor
final class ToolPanelModel: ObservableObject {
    private let driver: any ToolPanelDriving
    private let clock: () -> Double

    init(
        driver: any ToolPanelDriving,
        clock: @escaping () -> Double = { Date.timeIntervalSinceReferenceDate }
    ) {
        self.driver = driver
        self.clock = clock
    }

    var entries: [ToolPanelEntry] { driver.entries }
    var hasFullAccess: Bool { driver.hasFullAccess }

    var presentation: ToolPanelPresentation {
        ToolPanelPresentation.make(
            phase: driver.phase, preview: driver.preview, writeBlock: driver.writeBlock,
            now: clock(), undoWindow: driver.undoWindow, lastToolTitle: driver.lastToolTitle,
            canCopy: driver.hasFullAccess)
    }

    /// Called by the host adapter when a run, write or undo moves the session forward.
    func refresh() { objectWillChange.send() }

    func run(_ identity: ToolIdentity) {
        driver.run(identity)
        refresh()
    }

    func chooseResult(_ index: Int) {
        driver.chooseResult(index)
        refresh()
    }

    func retry() {
        driver.retry()
        refresh()
    }

    func cancel() {
        driver.cancel()
        refresh()
    }

    func copy() -> String? {
        guard hasFullAccess else { return nil }
        let text = driver.copy()
        refresh()
        return text
    }

    func replace() {
        driver.replace()
        refresh()
    }

    func insert() {
        driver.insert()
        refresh()
    }

    func undo() {
        driver.undo()
        refresh()
    }

    func dismiss() {
        _ = driver.dismiss()
        refresh()
    }
}

/// The tool panel: addon list, running state, result preview and the copy/replace/insert/undo
/// actions. It draws with the keyboard's existing tools visuals and returns through the same
/// title-bar dismiss a user already knows from keyboard settings.
struct ToolPanelView: View {
    @ObservedObject var model: ToolPanelModel
    @Environment(\.keyboardAppearance) private var appearance
    let dismiss: () -> Void
    @State private var copied = false
    /// The result the user chose to write. The session drops its preview after a write, so the
    /// panel keeps this only to offer "copy result" once the undo window has closed.
    @State private var lastWrittenResult: String?

    var body: some View {
        VStack(spacing: 0) {
            KeyboardToolsTitleBar {
                // While a run is in flight the title names the script, so a failure or a result
                // can be attributed without reopening the panel.
                KeyboardToolsTitle(text: model.presentation.toolTitle ?? String(localized: "脚本"))
            } trailing: {
                KeyboardToolsDismissButton(
                    title: String(localized: "完成"),
                    accessibilityHint: String(localized: "返回键盘")
                ) { dismiss() }
            }
            .frame(minHeight: 44)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if copied {
                        messageLine(String(localized: "已复制到剪贴板"), icon: "checkmark.circle")
                    }
                    content
                }
                .padding(.bottom, 24)
            }
            .sharpCandidateScrollEdges()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dynamicTypeSize(.small ... .accessibility3)
        .onChange(of: copied) { _, isCopied in
            guard isCopied else { return }
            Task {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { dismiss() }
    }

    @ViewBuilder
    private var content: some View {
        let presentation = model.presentation
        switch presentation.status {
        case .tools:
            // The title bar already says 脚本; a second section header would waste a row of the
            // short keyboard panel. The card alone keeps the list visually grouped.
            KeyboardToolsCard {
                if model.entries.isEmpty {
                    // Reuses the Host app's existing "add and run a script" wording: no new
                    // localization key, but the empty panel says what to do next.
                    KeyboardToolsRow(
                        title: String(localized: "还没有可用的脚本"),
                        detail: String(localized: "添加并运行你写的脚本")
                    ) {}
                    .disabled(true)
                } else {
                    ForEach(Array(model.entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { KeyboardToolsSeparator() }
                        KeyboardToolsRow(
                            icon: "wand.and.stars",
                            title: entry.identity.title,
                            detail: entry.unavailableText,
                            accessibilityValue: entry.unavailableText,
                            action: { model.run(entry.identity) }
                        )
                        .disabled(!entry.isAvailable)
                        .accessibilityIdentifier("keyboard.tool." + entry.id)
                    }
                }
            }
            .padding(.top, KeyboardToolsStyle.sectionTopPadding)
        case .preview:
            if let message = presentation.message {
                messageLine(message.text, icon: "info.circle")
            }
            KeyboardToolsSection(title: String(localized: "结果")) {
                ForEach(presentation.resultRows) { row in
                    ToolResultRowView(row: row) { model.chooseResult(row.index) }
                }
            }
            actionSection(presentation.actions, presentation: presentation)
        case .wrote:
            if let message = presentation.message {
                messageLine(message.text, icon: "info.circle")
            }
            // Until the undo window closes the session offers undo; afterwards the panel keeps
            // the written result copyable so an expired undo is not a dead end. The title bar's
            // 完成 is always the way out.
            actionSection(
                presentation.actions
                    + (lastWrittenResult != nil && !presentation.actions.contains(.copy)
                        ? [.copy] : []),
                presentation: presentation)
        case .failed:
            if let message = presentation.message {
                messageLine(message.text, icon: "info.circle")
            }
            actionSection(presentation.actions, presentation: presentation)
        case .running, .writing, .undoing:
            KeyboardToolsSection(title: String(localized: "状态")) {
                busyRow(presentation.status)
            }
            actionSection(presentation.actions, presentation: presentation)
        }
    }

    @ViewBuilder
    private func actionSection(
        _ actions: [ToolPanelAction], presentation: ToolPanelPresentation
    ) -> some View {
        let rows = actions.compactMap { actionRow($0, presentation: presentation) }
        if !rows.isEmpty {
            KeyboardToolsSection(title: String(localized: "操作")) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { KeyboardToolsSeparator() }
                    KeyboardToolsRow(
                        icon: row.icon,
                        title: row.title,
                        detail: row.detail,
                        detailLineLimit: 2,
                        accessibilityValue: row.detail,
                        action: row.action
                    )
                    .disabled(!row.isEnabled)
                }
            }
        }
    }

    /// Captures the chosen result before the session leaves preview; undo-expired copy uses it.
    private func rememberSelectedResult() {
        let rows = model.presentation.resultRows
        lastWrittenResult = rows.first(where: \.isSelected)?.text ?? rows.first?.text
    }

    private struct ActionRow {
        let icon: String
        let title: String
        let detail: String?
        let isEnabled: Bool
        let action: () -> Void

        init(
            icon: String,
            title: String,
            detail: String? = nil,
            isEnabled: Bool = true,
            action: @escaping () -> Void
        ) {
            self.icon = icon
            self.title = title
            self.detail = detail
            self.isEnabled = isEnabled
            self.action = action
        }
    }

    private func actionRow(
        _ action: ToolPanelAction, presentation: ToolPanelPresentation
    ) -> ActionRow? {
        switch action {
        case .chooseResult:
            return nil
        case .copy:
            let canCopy = presentation.canCopy && model.hasFullAccess
            return ActionRow(
                icon: "doc.on.doc",
                title: String(localized: "复制"),
                detail: canCopy ? nil : presentation.copyUnavailableText,
                isEnabled: canCopy
            ) {
                guard model.hasFullAccess else { return }
                // A copy during preview consumes the result; after a write the session has no
                // preview left, so fall back to the text the panel remembered when it wrote.
                if let text = model.copy() ?? lastWrittenResult {
                    UIPasteboard.general.string = text
                    copied = true
                    UIAccessibility.post(
                        notification: .announcement,
                        argument: String(localized: "已复制到剪贴板"))
                }
            }
        case .replace:
            return ActionRow(icon: "arrow.left.arrow.right", title: String(localized: "替换")) {
                rememberSelectedResult()
                model.replace()
            }
        case .insert:
            return ActionRow(icon: "text.insert", title: String(localized: "插入")) {
                rememberSelectedResult()
                model.insert()
            }
        case .undo:
            return ActionRow(icon: "arrow.uturn.backward", title: String(localized: "撤销")) {
                model.undo()
            }
        case .cancel:
            return ActionRow(icon: "xmark.circle", title: String(localized: "取消")) {
                model.cancel()
            }
        case .retry:
            return ActionRow(icon: "arrow.clockwise", title: String(localized: "重试")) {
                model.retry()
            }
        }
    }

    @ViewBuilder
    private func busyRow(_ status: ToolPanelStatus) -> some View {
        let title: String =
            switch status {
            case .running: String(localized: "正在运行")
            case .writing: String(localized: "正在写入")
            case .undoing: String(localized: "正在撤销")
            default: String(localized: "正在处理")
            }
        HStack(spacing: 8) {
            ProgressView()
                .tint(appearance.accentForeground)
                .accessibilityHidden(true)
            Text(title)
                .font(.body)
                .foregroundStyle(Color(uiColor: appearance.text(on: "key")))
            if status == .running {
                // A few seconds in, the elapsed time shows a slow model is being waited on.
                ToolRunElapsedText(color: Color(uiColor: appearance.text(on: "key", secondary: true)))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset)
        .frame(maxWidth: .infinity, minHeight: KeyboardToolsStyle.rowMinHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func messageLine(_ text: String, icon: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color(uiColor: appearance.text(on: "surface", secondary: true)))
        .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset)
        .padding(.top, KeyboardToolsStyle.sectionTopPadding)
    }
}

/// One result in the preview. The text shows six lines; a longer result gets a 展开/收起 button so
/// the rest can be read before anything is written. Selecting the result and expanding it are two
/// separate buttons.
private struct ToolResultRowView: View {
    private static let collapsedLineLimit = 6

    @Environment(\.keyboardAppearance) private var appearance
    let row: ToolPanelResultRow
    let select: () -> Void
    @State private var expanded = false
    @State private var collapsedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    private var overflows: Bool { fullHeight > collapsedHeight + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: select) {
                HStack(spacing: KeyboardToolsStyle.iconTitleSpacing) {
                    Color.clear.frame(width: KeyboardToolsStyle.iconColumnWidth, height: 1)
                    Text(row.text)
                        .font(.body)
                        .foregroundStyle(Color(uiColor: appearance.text(on: "key")))
                        .lineLimit(expanded ? nil : Self.collapsedLineLimit)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(alignment: .topLeading) { measure }
                    if row.isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(appearance.accentForeground)
                            .frame(width: 20)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset)
                .padding(.vertical, 4)
                .frame(
                    maxWidth: .infinity, minHeight: KeyboardToolsStyle.rowMinHeight,
                    alignment: .leading
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(KeyboardToolsRowButtonStyle())
            .accessibilityLabel(row.text)
            .accessibilityAddTraits(row.isSelected ? .isSelected : [])
            if overflows {
                Button {
                    expanded.toggle()
                } label: {
                    Text(expanded ? String(localized: "收起") : String(localized: "展开"))
                        .font(.footnote.weight(.semibold))
                        .padding(
                            .leading,
                            KeyboardToolsStyle.contentHorizontalInset
                                + KeyboardToolsStyle.iconColumnWidth + KeyboardToolsStyle.iconTitleSpacing
                        )
                        .padding(.trailing, KeyboardToolsStyle.contentHorizontalInset)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(KeyboardToolsTextButtonStyle())
                // Inside a key-coloured card, not on the system surface.
                .environment(\.keyboardAppearance, appearance.onPanel)
                .accessibilityLabel(
                    expanded ? String(localized: "收起这条结果") : String(localized: "展开这条结果"))
            }
        }
    }

    /// Two invisible copies of the text in the row's own width: one capped at six lines, one
    /// unlimited. When the unlimited one is taller the visible text is cut off.
    private var measure: some View {
        VStack(spacing: 0) {
            Text(row.text).font(.body)
                .lineLimit(Self.collapsedLineLimit)
                .fixedSize(horizontal: false, vertical: true)
                .background(HeightReader { collapsedHeight = $0 })
            Text(row.text).font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .background(HeightReader { fullHeight = $0 })
        }
        .hidden()
        .accessibilityHidden(true)
    }
}

private struct HeightReader: View {
    let onChange: (CGFloat) -> Void

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { onChange(proxy.size.height) }
                .onChange(of: proxy.size.height) { _, height in onChange(height) }
        }
    }
}

/// Minutes and seconds since the running row appeared; hidden for the first few seconds so a quick
/// run never flashes a counter. The row is rebuilt for each run, so the start resets with it.
private struct ToolRunElapsedText: View {
    let color: Color
    @State private var start = Date()

    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            let seconds = Int(context.date.timeIntervalSince(start))
            if seconds >= 3 {
                Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                    .font(.body.monospacedDigit())
                    .foregroundStyle(color)
            }
        }
    }
}
