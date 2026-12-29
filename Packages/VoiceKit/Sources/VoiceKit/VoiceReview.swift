import Foundation

/// Ranges in the model output refer to the unedited transcript, in UTF-16.
public struct VoiceReview: Equatable, Sendable {
    public struct Choice: Codable, Equatable, Sendable {
        public let start: Int
        public let end: Int
        public let replacement: String
        public let secondary: Bool?
        public let label: String?

        public init(start: Int, end: Int, replacement: String, secondary: Bool? = nil, label: String? = nil) {
            self.start = start
            self.end = end
            self.replacement = replacement
            self.secondary = secondary
            self.label = label
        }
    }

    public let text: String
    public let choices: [Choice]
    /// Whether English inside Chinese text has a space on each side.
    public let spaced: Bool

    public init(text: String, choices: [Choice], spaced: Bool = false) {
        self.text = text
        self.choices = choices
        self.spaced = spaced
    }

    private enum Script {
        case han, letter, digit

        init?(_ character: Character?) {
            guard let character else { return nil }
            if character.isASCII, character.isLetter {
                self = .letter
            } else if character.isASCII, character.isNumber {
                self = .digit
            } else if character.unicodeScalars.first?.properties.isIdeographic == true {
                self = .han
            } else {
                return nil
            }
        }
    }

    public struct Phrase: Hashable, Sendable {
        public let original: String
        public let replacement: String
        fileprivate let ids: ClosedRange<Int>
    }

    public struct Word: Identifiable, Equatable, Sendable {
        fileprivate let ids: ClosedRange<Int>
        public var id: Int { ids.lowerBound }
        public let original: String
        public fileprivate(set) var alternatives: [String]
        public fileprivate(set) var text: String
        fileprivate let leading: String
        fileprivate let uncertain: Bool

        public var isDeleted: Bool { text.isEmpty }
        public var isModified: Bool { ids.lowerBound != ids.upperBound || text != original }
        public var isHighlighted: Bool { uncertain && !isModified }
    }

    /// Edits never shift the offsets or identity of later words. A deleted
    /// word stays selectable so the user can put it back.
    public struct Draft: Sendable {
        public private(set) var words: [Word] = []
        private let original: [Word]
        private var partialChoices: [Word.ID: Alternatives] = [:]
        private let phrases: [Phrase]
        private let trailing: String
        private let spaced: Bool
        private struct Edit: Sendable {
            let range: Range<Int>
            let previous: [Word]
            let selection: Word.ID
        }
        private var history: [Edit] = []
        public var canUndo: Bool { !history.isEmpty }

        public init(_ review: VoiceReview) {
            let text = review.text
            spaced = review.spaced
            var cursor = text.startIndex
            let parts = review.spans()
            phrases = parts.phrases
            for span in parts.words {
                let range = span.range
                let original = String(text[range])
                let options = Alternatives(source: text[range], changes: span.changes)
                if span.changes.contains(where: { $0.range != range }) {
                    partialChoices[words.count] = options
                }
                words.append(
                    Word(
                        ids: words.count...words.count, original: original, alternatives: options.values(),
                        text: original,
                        leading: String(text[cursor..<range.lowerBound]),
                        uncertain: span.changes.contains { $0.choice.secondary != true }))
                cursor = range.upperBound
            }
            original = words
            trailing = String(text[cursor...])
        }

        // A phrase can be offered from either word, but it must never replace an earlier manual edit.
        private func range(of phrase: Phrase) -> Range<Int>? {
            guard let start = words.firstIndex(where: { $0.id == phrase.ids.lowerBound }),
                let end = words.firstIndex(where: { $0.id == phrase.ids.upperBound }),
                !words[start...end].contains(where: \.isModified)
            else { return nil }
            return start..<(end + 1)
        }

        public func phrases(for id: Word.ID) -> [Phrase] {
            phrases.filter { $0.ids.contains(id) && range(of: $0) != nil }
        }

        /// Keep entire words at both edges. A deleted word must not join the words around it.
        public func window(for id: Word.ID) -> Window? {
            guard let index = words.firstIndex(where: { $0.id == id }),
                words[index].text.unicodeScalars.contains(where: { $0.properties.isIdeographic })
            else { return nil }
            var first = index
            var last = index
            var left = 24
            var right = 17
            while first > 0 && !words[first - 1].isDeleted {
                left -= words[first - 1].text.utf16.count + words[first].leading.utf16.count
                if left < 0 { break }
                first -= 1
            }
            while last + 1 < words.count && !words[last + 1].isDeleted {
                let next = words[last + 1]
                right -= next.leading.utf16.count + next.text.utf16.count
                if right < 0 { break }
                last += 1
            }
            return Window(words: Array(words[first...last]), selected: index - first, phrases: phrases(for: id))
        }

        private mutating func edit(_ range: Range<Int>, with replacements: [Word], from id: Word.ID) {
            history.append(
                Edit(
                    range: range.lowerBound..<(range.lowerBound + replacements.count),
                    previous: Array(words[range]), selection: id))
            words.replaceSubrange(range, with: replacements)
        }

        @discardableResult
        public mutating func apply(_ phrase: Phrase, from id: Word.ID) -> Word.ID {
            guard phrase.ids.contains(id), let range = range(of: phrase) else { return id }
            let joined = Word(
                ids: phrase.ids, original: phrase.original, alternatives: [], text: phrase.replacement,
                leading: words[range.lowerBound].leading, uncertain: false)
            edit(range, with: [joined], from: id)
            return joined.id
        }

        public mutating func replace(_ id: Word.ID, with text: String) {
            guard let index = words.firstIndex(where: { $0.id == id }), words[index].text != text else { return }
            var changed = words[index]
            changed.text = text
            if changed.ids.lowerBound == changed.ids.upperBound, let options = partialChoices[id] {
                changed.alternatives = options.values(after: text)
            }
            edit(index..<(index + 1), with: [changed], from: id)
        }

        public mutating func restore(_ id: Word.ID) {
            guard let index = words.firstIndex(where: { $0.id == id }), words[index].isModified else { return }
            edit(index..<(index + 1), with: Array(original[words[index].ids]), from: id)
        }

        public mutating func delete(_ id: Word.ID) {
            replace(id, with: "")
        }

        @discardableResult
        public mutating func undo() -> Word.ID? {
            guard let edit = history.popLast() else { return nil }
            words.replaceSubrange(edit.range, with: edit.previous)
            return edit.selection
        }

        public var text: String {
            var result = ""
            for (index, word) in words.enumerated() {
                // Remove a deleted word's separator, preserving deliberate
                // spacing, indentation and line breaks elsewhere.
                if word.leading != " " || !(word.isDeleted || (word.id > 0 && result.isEmpty)) {
                    result += separator(at: index, after: result)
                }
                result += word.text
            }
            return result + trailing
        }

        /// An edit can put English where Chinese was, or join two words that Chinese kept apart.
        private func separator(at index: Int, after text: String) -> String {
            let word = words[index]
            guard index > 0, word.leading.isEmpty || word.leading == " ",
                let left = Script(text.last), let right = Script(word.text.first),
                left != Script(words[index - 1].original.last) || right != Script(word.original.first)
            else { return word.leading }
            switch (left, right) {
            case (.han, .han), (.han, .digit), (.digit, .han): return ""
            case (.han, .letter), (.letter, .han): return spaced ? " " : ""
            default: return " "
            }
        }
    }

    public enum Suggestion: Hashable, Sendable {
        case word(String, label: String? = nil)
        case phrase(Phrase)
    }

    /// Only text inside the review is visible to the typing engine.
    public struct Window: Equatable, Sendable {
        public let text: String
        public let start: Int
        public let end: Int
        private let words: [Word]
        private let ranges: [Range<Int>]
        private let selected: Int
        private let phrases: [Phrase]

        fileprivate init(words: [Word], selected: Int, phrases: [Phrase]) {
            var text = ""
            var ranges: [Range<Int>] = []
            for (i, word) in words.enumerated() {
                if i > 0 { text += word.leading }
                let start = text.utf16.count
                text += word.text
                ranges.append(start..<text.utf16.count)
            }
            self.words = words
            self.phrases = phrases
            self.ranges = ranges
            self.text = text
            self.selected = selected
            start = ranges[selected].lowerBound
            end = ranges[selected].upperBound
        }

        public func suggestions(from replies: [Choice]) -> [Suggestion] {
            guard !replies.isEmpty else { return [] }
            var boundaries: [Int: String.Index] = [text.utf16.count: text.endIndex]
            for i in text.indices { boundaries[i.utf16Offset(in: text)] = i }
            guard let a = boundaries[start], let b = boundaries[end] else { return [] }
            // Compare the final text. The recognizer and dictionary can express the same
            // correction as a whole phrase or as a change to just one character.
            var seen = Set([text])
            for alternative in words[selected].alternatives + [words[selected].original] {
                seen.insert(text.replacingCharacters(in: a..<b, with: alternative))
            }
            for phrase in phrases {
                guard let first = words.firstIndex(where: { $0.id == phrase.ids.lowerBound }),
                    let last = words.lastIndex(where: { $0.ids.upperBound == phrase.ids.upperBound }),
                    let l = boundaries[ranges[first].lowerBound], let r = boundaries[ranges[last].upperBound]
                else { continue }
                seen.insert(text.replacingCharacters(in: l..<r, with: phrase.replacement))
            }
            var results: [Suggestion] = []
            for choice in replies {
                guard let l = boundaries[choice.start], let r = boundaries[choice.end],
                    l < r, l < b, a < r, !choice.replacement.isEmpty,
                    let first = ranges.firstIndex(where: { $0.contains(choice.start) }),
                    let last = ranges.lastIndex(where: { $0.contains(choice.end - 1) }),
                    let from = boundaries[ranges[first].lowerBound], let to = boundaries[ranges[last].upperBound],
                    first == last || !words[first...last].contains(where: \.isModified)
                else { continue }
                let replacement = choice.replacement
                // A larger match must actually change the tapped word.
                let before = text.distance(from: l, to: max(l, a))
                let overlap = text[max(l, a)..<min(r, b)]
                guard replacement.dropFirst(before).prefix(overlap.count) != overlap,
                    seen.insert(text.replacingCharacters(in: l..<r, with: replacement)).inserted
                else { continue }
                let value = String(text[from..<l]) + replacement + text[r..<to]
                if first == last {
                    results.append(.word(String(value), label: choice.label))
                } else {
                    let phrase = Phrase(
                        original: String(text[from..<to]), replacement: String(value),
                        ids: words[first].ids.lowerBound...words[last].ids.upperBound)
                    results.append(.phrase(phrase))
                }
                if results.count == 3 { break }
            }
            return results
        }
    }

    private typealias SpanRange = Range<String.Index>

    private struct Alternatives: Sendable {
        let source: Substring
        let changes: [(range: SpanRange, choice: Choice)]

        func values(after edit: String? = nil) -> [String] {
            let current = edit.map { $0[...] } ?? source
            var values: [String] = []
            for (range, choice) in changes {
                let value: String
                if range == source.startIndex..<source.endIndex {
                    value = choice.replacement
                } else if current == source {
                    value = source[..<range.lowerBound] + choice.replacement + source[range.upperBound...]
                } else {
                    // Only reapply a partial choice if its original occurrence is still unambiguous.
                    let part = source[range]
                    guard uniqueRange(of: part, in: source) != nil,
                        let match = uniqueRange(of: part, in: current),
                        current[..<match.lowerBound] == source[..<range.lowerBound]
                            || current[match.upperBound...] == source[range.upperBound...]
                    else { continue }
                    value = current[..<match.lowerBound] + choice.replacement + current[match.upperBound...]
                }
                if !values.contains(value) { values.append(value) }
            }
            return values
        }

        // Search by Character so a new combining mark or joined emoji cannot split the match.
        private func uniqueRange(of part: Substring, in word: Substring) -> SpanRange? {
            guard let match = word.firstRange(of: part),
                word[word.index(after: match.lowerBound)...].firstRange(of: part) == nil
            else { return nil }
            return match
        }
    }

    private struct Span {
        var range: SpanRange
        var changes: [(range: SpanRange, choice: Choice)] = []
    }

    private func spans() -> (words: [Span], phrases: [Phrase]) {
        var boundaries: [Int: String.Index] = [:]
        var offset = 0
        for i in text.indices {
            boundaries[offset] = i
            offset += text[i].utf16.count
        }
        boundaries[offset] = text.endIndex

        var spans: [Span] = []
        var cursor = text.startIndex
        func appendGap(until end: String.Index) {
            for i in text[cursor..<end].indices where !text[i].isWhitespace {
                spans.append(Span(range: i..<text.index(after: i)))
            }
        }
        text.enumerateSubstrings(
            in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]
        ) { _, range, _, _ in
            guard !text[range].allSatisfy(\.isWhitespace) else { return }
            appendGap(until: range.lowerBound)
            spans.append(Span(range: range))
            cursor = range.upperBound
        }
        appendGap(until: text.endIndex)

        var secondary: [(SpanRange, Choice)] = []
        for choice in choices {
            // Reject offsets inside a grapheme, including surrogate pairs,
            // combining marks and joined emoji. Never guess another occurrence.
            guard let start = boundaries[choice.start], let end = boundaries[choice.end], start < end,
                !choice.replacement.isEmpty, choice.replacement != text[start..<end]
            else { continue }
            if choice.secondary == true {
                secondary.append((start..<end, choice))
            } else {
                spans.append(Span(range: start..<end, changes: [(start..<end, choice)]))
            }
        }
        // A model alternative may cover several words or just a part of one.
        // Keep the corresponding phrase together, including unmodified letters.
        var result: [Span] = []
        for span in spans.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            if let last = result.last, last.range.overlaps(span.range) {
                let index = result.count - 1
                result[index].range = last.range.lowerBound..<max(last.range.upperBound, span.range.upperBound)
                result[index].changes += span.changes
            } else {
                result.append(span)
            }
        }
        // Keep the original buttons separate until a whole phrase is explicitly chosen.
        var phrases: [Phrase] = []
        for (range, choice) in secondary {
            guard let first = result.firstIndex(where: { $0.range.contains(range.lowerBound) }) else { continue }
            if result[first].range.upperBound >= range.upperBound {
                result[first].changes.append((range, choice))
                continue
            }
            let lastCharacter = text.index(before: range.upperBound)
            guard let last = result.lastIndex(where: { $0.range.contains(lastCharacter) }) else { continue }
            // A word can end inside the last grapheme of the choice, before its combining marks.
            let end = max(result[last].range.upperBound, range.upperBound)
            let full = result[first].range.lowerBound..<end
            let replacement =
                text[full.lowerBound..<range.lowerBound] + choice.replacement
                + text[range.upperBound..<full.upperBound]
            let phrase = Phrase(original: String(text[full]), replacement: String(replacement), ids: first...last)
            if !phrases.contains(phrase) { phrases.append(phrase) }
        }
        return (result, phrases)
    }
}
