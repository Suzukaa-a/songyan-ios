import Foundation

/// A visual overlay never changes a layout's input actions or custom annotations.
/// Hints are kept per letter, so one preset serves the 26-key keys and the merged
/// keys that carry several letters.
public enum ShuangpinHintOverlay {
    /// Resolves the a-z letters a key stands for when placing shuangpin hints, falling back to
    /// declared `codes` or a single-letter `.code` action so customized layouts with extra
    /// non-letter keys or edited labels still display hints on every letter key.
    public static func letterGroup(for key: LayoutKey, in definition: LayoutDefinition?) -> [Character]? {
        // Only letter-code keys (a-z) participate; numeric phone9 keys (.code("2").."9") never show shuangpin hints.
        guard key.action.type == .code,
            let value = key.action.value, value.count == 1,
            let codeChar = value.lowercased().first,
            LetterGroupLayout.alphabet.contains(codeChar)
        else { return nil }
        if let group = LetterGroupLayout.group(of: key, in: definition), !group.isEmpty {
            return group
        }
        if let explicit = key.codes, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var seen = Set<Character>()
            let letters = explicit.lowercased().filter {
                LetterGroupLayout.alphabet.contains($0) && seen.insert($0).inserted
            }
            if !letters.isEmpty { return Array(letters) }
        }
        return [codeChar]
    }

    /// True when the layout's code keys cover all 26 a-z letters regardless of extra non-letter keys.
    public static func coversAllLetters(in definition: LayoutDefinition?) -> Bool {
        guard let definition else { return false }
        var seen = Set<Character>()
        for row in definition.rows {
            for key in row.keys {
                if let group = letterGroup(for: key, in: definition) {
                    seen.formUnion(group)
                }
            }
        }
        return seen.count == LetterGroupLayout.alphabet.count
    }

    /// The letters on each encoding key, or nil when the definition's letter keys do
    /// not split a–z cleanly (phone keys, symbol pads, mislabelled keys).
    public static func letterGroups(for definition: LayoutDefinition?) -> [[Character]]? {
        LetterGroupLayout.groups(in: definition)
    }

    /// One hint per letter the key covers on `definition`; nil where the preset has no hint for
    /// that letter. Empty for keys that are not letter keys.
    public static func hints(
        for key: LayoutKey, in definition: LayoutDefinition?, labels: [String: String],
        preservingSecondaryLabel: Bool
    ) -> [String?] {
        guard let group = letterGroup(for: key, in: definition), !group.isEmpty,
            group.allSatisfy(LetterGroupLayout.alphabet.contains)
        else { return [] }
        if preservingSecondaryLabel, let existing = key.secondaryLabel, !existing.isEmpty {
            return group.map { _ in nil }
        }
        return group.map { letter in
            guard let hint = labels[String(letter)],
                !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return hint
        }
    }
}
