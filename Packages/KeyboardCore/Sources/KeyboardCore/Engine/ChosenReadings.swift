import Foundation

/// Shows the readings chosen on a 9-key keyboard. Choosing one makes the engine input carry a private
/// digit code in place of the keys (`90134'68426` for `ji` and four more keys), which means nothing to
/// the reader. Display only: the engine input itself keeps the code.
public enum ChosenReadings {
    /// `snapshot` with every code of `readings` (code to reading) written as its reading, in the input
    /// and in the preedit, with the preedit's offsets moved along. A code is recognised by its digits
    /// alone: it holds a `0`, which no letter key types.
    public static func shown(_ snapshot: EngineSnapshot, readings: [String: String]) -> EngineSnapshot {
        let present = readings.filter { code, _ in
            !code.isEmpty && code.allSatisfy(\.isNumber) && snapshot.rawInput.contains(code)
        }
        guard !present.isEmpty else { return snapshot }
        func spelled(_ text: String) -> String {
            present.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
        }
        let bytes = Array(snapshot.preedit.utf8)
        func prefix(_ offset: Int) -> String? {
            guard (0...bytes.count).contains(offset) else { return nil }
            return String(bytes: bytes[..<offset], encoding: .utf8).map(spelled)
        }
        guard let start = prefix(snapshot.preeditSelStart), let end = prefix(snapshot.preeditSelEnd),
            let caret = prefix(snapshot.preeditCaretByte)
        else { return snapshot }
        var shown = snapshot
        shown.rawInput = spelled(snapshot.rawInput)
        shown.preedit = spelled(snapshot.preedit)
        shown.preeditSelStart = start.utf8.count
        shown.preeditSelEnd = end.utf8.count
        shown.preeditCaretByte = caret.utf8.count
        shown.preeditSelection = NSRange(
            location: start.utf16.count, length: max(0, end.utf16.count - start.utf16.count))
        return shown
    }
}
