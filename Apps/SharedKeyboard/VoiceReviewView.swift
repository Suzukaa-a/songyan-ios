import SwiftUI
import VoiceKit

struct VoiceReviewView: View {
    @State private var draft: VoiceReview.Draft
    @State private var selection: VoiceReview.Word.ID?
    @State private var recording = false
    @State private var insertionFailed = false
    @ScaledMetric(relativeTo: .body) private var lineHeight: CGFloat = 21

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
        GeometryReader { bounds in
            VStack(spacing: 0) {
                transcript
                    .disabled(recording)
                if insertionFailed && !recording {
                    Text(String(localized: "输入操作未完成，请重试。"))
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.vertical, 2)
                }
                // At least one complete row of words must fit above the controls.
                // A wide, short panel can put both sets of actions on one row.
                let stackedHeight = 3 * max(44, lineHeight + 14) + 16
                let inline = selection != nil && bounds.size.width >= 420 && bounds.size.height < stackedHeight
                let tools = inline ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                if inline { Divider() }
                tools {
                    if let selection, let word = draft.words.first(where: { $0.id == selection }) {
                        choices(for: word)
                            .id(selection)
                            .disabled(recording)
                    }
                    Divider()
                    controls
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
            .background(Color(uiColor: .systemGroupedBackground))
            .clipped()
        }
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

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                WordFlow {
                    ForEach(draft.words) { word in
                        token(word)
                            .id(word.id)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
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
        return Button {
            selection = selected ? nil : word.id
        } label: {
            Text(verbatim: title)
                .font(.body)
                .strikethrough(word.isDeleted)
                .foregroundStyle(word.isDeleted ? Color.secondary : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(minWidth: 34, minHeight: 38)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(selected ? Color.blue.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground))
                        .strokeBorder(selected ? Color.blue : .clear, lineWidth: 1.5)
                }
                .overlay(alignment: .bottom) {
                    if highlighted {
                        Capsule().fill(Color.blue).frame(width: 10, height: 3).padding(.bottom, 3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(
            word.isDeleted
                ? String(localized: "已删除") : (hasChoices ? String(localized: "有备选词") : "")
        )
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choices(for word: VoiceReview.Word) -> some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    let phrases = draft.phrases(for: word.id)
                    // Keep the first alternative in view on a narrow board.
                    if word.isModified || (word.alternatives.isEmpty && phrases.isEmpty && suggestions.isEmpty) {
                        Button {
                            draft.restore(word.id)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: word.isModified ? "arrow.uturn.backward" : "checkmark")
                                Text(verbatim: word.original)
                            }
                        }
                        .accessibilityHint(String(localized: "恢复原词"))
                        .disabled(!word.isModified)
                    }
                    ForEach(word.alternatives, id: \.self) { candidate in
                        Button {
                            draft.replace(word.id, with: candidate)
                        } label: {
                            Text(verbatim: candidate)
                        }
                        .disabled(candidate == word.text)
                    }
                    ForEach(phrases, id: \.self) { phrase in
                        phraseButton(phrase, for: word)
                    }
                    ForEach(suggestions, id: \.self) { suggestion in
                        switch suggestion {
                        case .word(let value, let label):
                            Button {
                                draft.replace(word.id, with: value)
                            } label: {
                                Text(verbatim: label ?? value)
                            }
                        case .phrase(let phrase):
                            phraseButton(phrase, for: word)
                        }
                    }
                }
                .buttonStyle(.bordered)
                .font(.callout)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
            }
            Button(role: .destructive) {
                draft.delete(word.id)
            } label: {
                Image(systemName: "trash")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(String(localized: "删除"))
            .disabled(word.isDeleted)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var window: VoiceReview.Window? {
        guard let selection, !recording else { return nil }
        return draft.window(for: selection)
    }

    private var suggestions: [VoiceReview.Suggestion] {
        guard let result, result.window == window else { return [] }
        return result.choices
    }

    private func phraseButton(_ phrase: VoiceReview.Phrase, for word: VoiceReview.Word) -> some View {
        Button {
            selection = draft.apply(phrase, from: word.id)
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: phrase.original)
                Image(systemName: "arrow.right")
                Text(verbatim: phrase.replacement)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if !recording {
                Button(role: .cancel, action: onCancel) {
                    ViewThatFits(in: .horizontal) {
                        Text(String(localized: "取消")).fixedSize()
                        Image(systemName: "xmark").font(.system(size: 18, weight: .medium))
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(String(localized: "取消"))
                .accessibilityIdentifier("keyboard.voice.review.cancel")
                Button {
                    selection = draft.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(String(localized: "撤销"))
                .accessibilityIdentifier("keyboard.voice.review.undo")
                .disabled(!draft.canUndo)
            }
            if let selection {
                VoiceToolbarButton(
                    target: .preview(during: destination) { text in
                        if !text.isEmpty { draft.replace(selection, with: text) }
                    },
                    replacingWord: true, onExpanded: { recording = $0 }
                )
                .frame(minWidth: 44, maxWidth: .infinity)
                .frame(height: 44)
                .overlay {
                    if !recording {
                        // Only the label adapts. Keep one live control under the finger.
                        ViewThatFits(in: .horizontal) {
                            Label(String(localized: "按住重说"), systemImage: "mic.fill").fixedSize()
                            Image(systemName: "mic.fill").font(.system(size: 20))
                        }
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.blue)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(uiColor: .systemGroupedBackground))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .accessibilityIdentifier("keyboard.voice.review.repeat")
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(String(localized: "轻点词语即可修改")).fixedSize()
                    Image(systemName: "hand.tap")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, maxWidth: .infinity)
                .accessibilityLabel(String(localized: "轻点词语即可修改"))
            }
            if !recording {
                let title = insertionFailed ? String(localized: "重试") : String(localized: "确认上屏")
                Button {
                    insertionFailed = !onInsert(draft.text)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Text(title).fixedSize()
                        if !insertionFailed { Text(String(localized: "上屏")).fixedSize() }
                        Image(systemName: insertionFailed ? "arrow.clockwise" : "checkmark")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .frame(minWidth: 20, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .layoutPriority(1)
                .accessibilityLabel(title)
                .disabled(draft.words.allSatisfy(\.isDeleted))
                .accessibilityIdentifier("keyboard.voice.review.confirm")
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct WordFlow: Layout {
    private let spacing: CGFloat = 6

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
