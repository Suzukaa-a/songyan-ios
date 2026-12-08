import Foundation

/// The English word a glide just wrote, kept until the next input decides what happens to it.
///
/// - A single Backspace deletes `inserted` whole and the word is forgotten, never learned.
/// - Tapping one of `alternates` swaps it in place; the alternate becomes `word`.
/// - Any other next input confirms `word`: it is learned, with the pair (`previousWord`, `word`).
///
/// Until then the word is followed by a pending space: a letter or digit typed next gets that space
/// first (`startsNewWord`), so "hello" then "w" reads "hello w". Punctuation attaches to the word.
public struct LastGlideEnglishCommit: Equatable, Sendable {
    /// Exact text written into the editor (including any automatic leading space).
    public let inserted: String
    /// Whether `inserted` started with an automatic leading space.
    public let hadLeadingSpace: Bool
    /// Alternate decoded words offered in the suggestion bar for one-tap replacement.
    public let alternates: [String]
    /// The word as written, learned once confirmed.
    public let word: String
    /// The finished word before it, for the learned pair; nil when unknown.
    public let previousWord: String?
    /// Learning was allowed in the field the word was written in.
    public let learns: Bool

    public init(
        inserted: String, hadLeadingSpace: Bool, alternates: [String], word: String,
        previousWord: String?, learns: Bool
    ) {
        self.inserted = inserted
        self.hadLeadingSpace = hadLeadingSpace
        self.alternates = alternates
        self.word = word
        self.previousWord = previousWord
        self.learns = learns
    }

    /// The record after `chosen` replaced the word in the editor.
    public func replacedBy(_ chosen: String) -> LastGlideEnglishCommit {
        LastGlideEnglishCommit(
            inserted: hadLeadingSpace ? " \(chosen)" : chosen, hadLeadingSpace: hadLeadingSpace,
            alternates: alternates, word: chosen, previousWord: previousWord, learns: learns)
    }

    /// Learns the confirmed word and its pair with the word before it; true when the model changed.
    @discardableResult
    public func learnInto(_ model: inout EnglishNextWordModel) -> Bool {
        guard learns else { return false }
        var changed = model.learnWord(word)
        if let previousWord {
            model.learn(previousWord, word)
            changed = true
        }
        return changed
    }

    /// Whether typing `text` right after a glided word starts a new word, which needs the pending space.
    public static func startsNewWord(_ text: String) -> Bool {
        text.first.map { $0.isLetter || $0.isNumber } ?? false
    }

    /// Whether the pending space is typed before `text`: only in English input, only for a new word, and only
    /// while the text before the cursor still ends with the glided text.
    public func typesPendingSpace(before text: String, isEnglishInput: Bool, contextBeforeCursor: String?) -> Bool {
        guard isEnglishInput, Self.startsNewWord(text), let contextBeforeCursor else { return false }
        return contextBeforeCursor.hasSuffix(inserted)
    }
}
