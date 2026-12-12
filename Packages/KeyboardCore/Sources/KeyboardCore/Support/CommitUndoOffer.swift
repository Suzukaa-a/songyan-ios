import Foundation

/// A short-lived offer to undo the most recent committed Chinese composition and restore its
/// original typed keys back into the engine so the user can pick another candidate.
public struct CommitUndoOffer: Equatable, Sendable {
    public let committedText: String
    public let rawInput: String
    public let expiresAt: TimeInterval

    public init(committedText: String, rawInput: String, expiresAt: TimeInterval) {
        self.committedText = committedText
        self.rawInput = rawInput
        self.expiresAt = expiresAt
    }

    /// Compact label for the undo pill: collapses whitespace and caps visible characters.
    public func label(maxChars: Int = 8) -> String {
        let trimmed = committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars, maxChars > 1 else { return trimmed }
        return String(trimmed.prefix(maxChars - 1)) + "…"
    }

    public func isExpired(at now: TimeInterval) -> Bool {
        now >= expiresAt
    }
}

public enum CommitUndoPolicy {
    /// Window during which a post-commit undo pill stays available.
    public static let ttl: TimeInterval = 8.0
    public static let minCommittedChars = 2
    public static let minRawInputChars = 2
    public static let maxRawInputChars = 48

    /// Returns a `CommitUndoOffer` when a completed Chinese composition commit is eligible for
    /// safe one-tap undo, or `nil` otherwise (private/English/partial/single-char/non-replayable).
    public static func offer(
        committedText: String,
        rawInput: String,
        wasComposing: Bool,
        nowComposing: Bool,
        isEnglish: Bool,
        isPrivate: Bool,
        now: TimeInterval
    ) -> CommitUndoOffer? {
        guard wasComposing, !nowComposing, !isEnglish, !isPrivate else { return nil }
        guard committedText.count >= minCommittedChars else { return nil }
        guard committedText != rawInput else { return nil }
        guard rawInput.count >= minRawInputChars, rawInput.count <= maxRawInputChars else { return nil }
        guard rawInput.allSatisfy(isReplayableCodeChar) else { return nil }
        return CommitUndoOffer(committedText: committedText, rawInput: rawInput, expiresAt: now + ttl)
    }

    private static func isReplayableCodeChar(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (ascii >= 97 && ascii <= 122)  // a-z
            || (ascii >= 48 && ascii <= 57)  // 0-9 (9-key)
            || ascii == 59  // ';' (Microsoft Double Pinyin `ing`)
            || ascii == 39  // '\'' (syllable delimiter)
    }
}
