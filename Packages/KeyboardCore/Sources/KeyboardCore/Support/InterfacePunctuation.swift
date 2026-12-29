import Foundation

/// Punctuation that joins separate pieces of interface text, in the interface language: "、" and
/// "：" in Chinese, ", " and ": " in English.
///
/// The interface language is fixed for the life of the process, so each catalog entry is read once.
public enum InterfacePunctuation: Sendable {
    private static let listSeparator = String(localized: "core.punctuation.listSeparator", bundle: .module)
    private static let clauseSeparator = String(localized: "core.punctuation.clauseSeparator", bundle: .module)
    private static let fullStop = String(localized: "core.punctuation.fullStop", bundle: .module)
    private static let labeledFormat = String(localized: "core.punctuation.labeled", bundle: .module)
    private static let noteFormat = String(localized: "core.punctuation.note", bundle: .module)
    private static let quotedFormat = String(localized: "core.punctuation.quoted", bundle: .module)
    private static let adjoinedFormat = String(localized: "core.punctuation.adjoined", bundle: .module)

    /// Items of one enumeration: "A、B" / "A, B".
    public static func list(_ items: [String]) -> String { items.joined(separator: listSeparator) }

    /// Separate facts read one after another: "A，B" / "A, B".
    public static func clauses(_ parts: [String]) -> String { parts.joined(separator: clauseSeparator) }

    /// A label and its value: "A：B" / "A: B".
    public static func labeled(_ label: String, _ value: String) -> String {
        String(format: labeledFormat, label, value)
    }

    /// Text followed by a parenthesized note: "A（B）" / "A (B)".
    public static func noted(_ text: String, _ note: String) -> String {
        String(format: noteFormat, text, note)
    }

    /// A name in quotation marks.
    public static func quoted(_ name: String) -> String { String(format: quotedFormat, name) }

    /// Two phrases or sentences side by side, spaced only where the language uses spaces.
    public static func adjoined(_ first: String, _ second: String) -> String {
        String(format: adjoinedFormat, first, second)
    }

    /// `text` as a complete sentence: a full stop is added unless it already ends with one.
    public static func sentence(_ text: String) -> String {
        text.last.map { "。！？.!?".contains($0) } ?? false ? text : text + fullStop
    }
}
