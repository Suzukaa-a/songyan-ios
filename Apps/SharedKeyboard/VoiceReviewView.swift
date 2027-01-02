import SwiftUI
import UIKit
import VoiceKit

/// Checks a dictated sentence before it is inserted. A keyboard panel like the settings and quick
/// content: their title bar, the row of choices for the chosen word, and the words as keycaps.
struct VoiceReviewView: View {
    private static let insertionFailedMessage = String(localized: "输入操作未完成，请重试。")

    @Environment(\.keyboardAppearance) private var appearance
    @State private var draft: VoiceReview.Draft
    @State private var selection: VoiceReview.Word.ID?
    @State private var recording = false
    @State private var insertionFailed = false
    @State private var result: (window: VoiceReview.Window, choices: [VoiceReview.Suggestion])?

    private let destination: VoiceTarget.Destination?
    private let onLookup: @MainActor (VoiceReview.Window) async -> [VoiceReview.Choice]
    private let onInsert: (String) -> Bool
    private let onCancel: () -> Void

    init(
        review: VoiceReview, destination: VoiceTarget.Destination? = nil,
        onLookup: @escaping @MainActor (VoiceReview.Window) async -> [VoiceReview.Choice],
        onInsert: @escaping (String) -> Bool, onCancel: @escaping () -> Void
    ) {
        self.destination = destination
        self.onLookup = onLookup
        _draft = State(initialValue: VoiceReview.Draft(review))
        self.onInsert = onInsert
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
                .disabled(recording)
            wordBar
                .frame(height: 44)
            transcript
                .disabled(recording)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, onCancel)
        .accessibilityIdentifier("keyboard.voice.review")
        .task(id: window) {
            guard let window else {
                result = nil
                return
            }
            let choices = await onLookup(window)
            guard !Task.isCancelled, window == self.window else { return }
            result = (window, window.suggestions(from: choices))
        }
    }

    private var titleBar: some View {
        KeyboardToolsTitleBar {
            // A narrow one-handed board keeps the actions rather than the title.
            ViewThatFits(in: .horizontal) {
                KeyboardToolsTitle(text: String(localized: "校对")).fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
        } trailing: {
            Button {
                selection = draft.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(appearance.font(appearance.controlIconSize))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(KeyboardToolsTextButtonStyle())
            .accessibilityLabel(String(localized: "撤销"))
            .accessibilityIdentifier("keyboard.voice.review.undo")
            .disabled(!draft.canUndo)
            KeyboardToolsDismissButton(title: String(localized: "取消"), weight: .regular, action: onCancel)
                .accessibilityIdentifier("keyboard.voice.review.cancel")
            KeyboardToolsDismissButton(title: String(localized: "上屏")) {
                insertionFailed = !onInsert(draft.text)
                if insertionFailed {
                    selection = nil
                    if UIAccessibility.isVoiceOverRunning {
                        UIAccessibility.post(notification: .announcement, argument: Self.insertionFailedMessage)
                    }
                }
            }
            .disabled(draft.words.allSatisfy(\.isDeleted))
            .accessibilityIdentifier("keyboard.voice.review.confirm")
        }
        // Three actions share the bar, so its text stops growing where they would no longer fit.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    /// What can be done with the chosen word. Always there, so choosing one never moves the words.
    @ViewBuilder private var wordBar: some View {
        if let selection, let word = draft.words.first(where: { $0.id == selection }) {
            HStack(spacing: 0) {
                if !recording { choices(for: word).id(selection) }
                VoiceToolbarButton(
                    target: .preview(during: destination) { text in
                        if !text.isEmpty { draft.replace(selection, with: text) }
                    },
                    tint: appearance.text(on: "panel", secondary: true),
                    surface: appearance.uiColor("key").withAlphaComponent(0.83),
                    ink: appearance.text(on: "key"),
                    accent: appearance.uiAccentOnKey,
                    replacingWord: true, onExpanded: { recording = $0 }
                )
                .frame(minWidth: 44, maxWidth: recording ? .infinity : 44, maxHeight: .infinity)
                .accessibilityIdentifier("keyboard.voice.review.repeat")
                if !recording {
                    Button {
                        draft.delete(word.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 18))
                            .foregroundStyle(Color(uiColor: appearance.text(on: "panel", secondary: true)))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPressStyle())
                    .accessibilityLabel(String(localized: "删除"))
                    .disabled(word.isDeleted)
                }
            }
            .padding(.horizontal, recording ? 8 : 0)
        } else {
            HStack(spacing: 6) {
                if insertionFailed {
                    Image(systemName: "exclamationmark.circle")
                        .font(.footnote)
                        .accessibilityHidden(true)
                }
                Text(insertionFailed ? Self.insertionFailedMessage : String(localized: "轻点词语即可修改"))
                    .font(.footnote)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .accessibilityAddTraits(.isStaticText)
            }
            .foregroundStyle(
                insertionFailed
                    ? appearance.accentForeground : Color(uiColor: appearance.text(on: "panel", secondary: true))
            )
            .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                WordFlow {
                    ForEach(draft.words) { word in
                        token(word)
                            .id(word.id)
                    }
                }
                .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset - 4)
                .padding(.bottom, 8)
            }
            .sharpCandidateScrollEdges()
            .onChange(of: selection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func token(_ word: VoiceReview.Word) -> some View {
        let selected = selection == word.id
        let highlighted = word.isHighlighted
        let hasChoices =
            highlighted
            || (selected && !word.isDeleted
                && (!word.alternatives.isEmpty || !draft.phrases(for: word.id).isEmpty || !suggestions.isEmpty))
        let title = word.isDeleted ? word.original : word.text
        let role = selected ? "accent" : "key"
        return Button {
            selection = selected ? nil : word.id
            insertionFailed = false
        } label: {
            Text(verbatim: title)
                .font(.body)
                .strikethrough(word.isDeleted)
                .foregroundStyle(Color(uiColor: appearance.text(on: role, secondary: word.isDeleted)))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(minWidth: 40, minHeight: 44)
                .background(SkinKeyBackground(role: role))
                .overlay(alignment: .bottom) {
                    if highlighted {
                        Capsule()
                            .fill(selected ? Color(uiColor: appearance.text(on: role)) : appearance.accentForeground)
                            .frame(width: 12, height: 2.5).padding(.bottom, 6)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(SymbolPanelPressStyle())
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(
            word.isDeleted
                ? String(localized: "已删除") : (hasChoices ? String(localized: "有备选词") : "")
        )
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choices(for word: VoiceReview.Word) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                let phrases = draft.phrases(for: word.id)
                // Keep the first alternative in view on a narrow board.
                if word.isModified || (word.alternatives.isEmpty && phrases.isEmpty && suggestions.isEmpty) {
                    choice {
                        draft.restore(word.id)
                    } label: {
                        Image(systemName: word.isModified ? "arrow.uturn.backward" : "checkmark")
                        Text(verbatim: word.original)
                    }
                    .accessibilityHint(String(localized: "恢复原词"))
                    .disabled(!word.isModified)
                }
                ForEach(word.alternatives, id: \.self) { candidate in
                    choice {
                        draft.replace(word.id, with: candidate)
                    } label: {
                        Text(verbatim: candidate)
                    }
                    .disabled(candidate == word.text)
                }
                ForEach(phrases, id: \.self) { phrase in
                    phraseChoice(phrase, for: word)
                }
                ForEach(suggestions, id: \.self) { suggestion in
                    switch suggestion {
                    case .word(let value, let label):
                        choice {
                            draft.replace(word.id, with: value)
                        } label: {
                            Text(verbatim: label ?? value)
                        }
                    case .phrase(let phrase):
                        phraseChoice(phrase, for: word)
                    }
                }
            }
            .padding(.leading, KeyboardToolsStyle.contentHorizontalInset)
            .padding(.trailing, 8)
        }
        .sharpCandidateScrollEdges()
    }

    private func choice<Label: View>(
        action: @escaping () -> Void, @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5, content: label)
                .font(.callout)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(KeyboardToolsKeyButtonStyle())
    }

    private func phraseChoice(_ phrase: VoiceReview.Phrase, for word: VoiceReview.Word) -> some View {
        choice {
            selection = draft.apply(phrase, from: word.id)
        } label: {
            Text(verbatim: phrase.original)
            Image(systemName: "arrow.right")
            Text(verbatim: phrase.replacement)
        }
    }

    private var window: VoiceReview.Window? {
        guard let selection, !recording else { return nil }
        return draft.window(for: selection)
    }

    private var suggestions: [VoiceReview.Suggestion] {
        guard let result, result.window == window else { return [] }
        return result.choices
    }
}

private struct WordFlow: Layout {
    // The keycap backgrounds already leave a gap around each word.
    private let spacing: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity) { _, _ in }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(subviews, width: bounds.width) { view, rect in
            view.place(
                at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat, place: (LayoutSubview, CGRect) -> Void) -> CGSize {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var size = CGSize.zero
        for view in subviews {
            let word = view.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
            if x > 0 && x + word.width > width {
                x = 0
                y = size.height + spacing
            }
            let rect = CGRect(origin: CGPoint(x: x, y: y), size: word)
            place(view, rect)
            size.width = max(size.width, rect.maxX)
            size.height = max(size.height, rect.maxY)
            x = rect.maxX + spacing
        }
        if width.isFinite { size.width = width }
        return size
    }
}
