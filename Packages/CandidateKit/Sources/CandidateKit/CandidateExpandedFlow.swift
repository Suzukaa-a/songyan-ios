import Foundation
import KeyboardCore

// MARK: - Adaptive flow layout of expanded candidates (render-agnostic, unit-testable)
//
// The default expanded area lays candidates out left to right by their actual text width and wraps
// when they do not fit. (A fixed-column grid with equal-width cells left the right half empty after
// single-character candidates and squeezed long words into half-width cells.)
//   * Widths use the `CandidateTextMetrics` estimate (CJK ~ 1em, Latin ~ 0.62em).
//   * Each candidate takes its text/comment estimated width plus side padding, raised to the minimum touch width.
//   * A candidate over the threshold (character count, or 3x for comments) or wider than the available
//     width takes its own row, capped to the available width (long words stay readable and the list still scrolls vertically).
//   * User-configured `grid` (column count) and `list` (single column) are unaffected; only the default
//     `adaptive` mode uses this path.
//
// This is pure geometry/string measurement and does not import SwiftUI/UIKit, so bounds can be asserted without a device.

/// Estimated rendered width of candidate text (a layout budget, not exact typesetting).
public enum CandidateTextMetrics {
    /// Counted per visible character: a CJK/full-width character or an emoji is 1em, anything else
    /// 0.62em; empty text or an invalid font size gives 0. An emoji is often several scalars (a
    /// variation selector, a skin tone, a flag's two letters, a ZWJ family) but draws as one glyph.
    /// Its glyph draws a little wider than a Chinese character, but it is budgeted the same: the
    /// cell padding takes the difference, and a wider budget made an emoji span two table columns
    /// among single characters.
    public static func estimatedWidth(_ text: String, fontSize: Double) -> CGFloat {
        guard !text.isEmpty, fontSize.isFinite, fontSize > 0 else { return 0 }
        let unit = CGFloat(fontSize)
        var width: CGFloat = 0
        for character in text {
            width += isWide(character) ? unit : unit * 0.62
        }
        return width
    }

    private static func isWide(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return false }
        if first.value > 0x2E80 { return true }
        // A text-default symbol (©, ❤, a digit) is an emoji only with a selector or a sequence.
        return first.properties.isEmojiPresentation
            || (first.properties.isEmoji && scalars.count > 1)
    }
}

/// Adaptive flow layout of expanded candidates.
public enum CandidateExpandedFlow {
    /// Minimum touch width of a cell (same as the collapsed strip): short candidates keep a tappable area.
    public static let minimumCellWidth: CGFloat = 44
    /// Bottom safety inset of the expanded content: breathing room between the last row and the real bottom bar so touch areas do not hug it.
    public static let bottomInset: CGFloat = 8
    /// Top inset of the expanded content (matches the 2pt left/right): the first row's press pill does not touch the top-bar divider.
    public static let topInset: CGFloat = 2

    /// Total expanded height to scroll viewport height: the single bottom inset lies outside the viewport (not stacked again inside the scroll content).
    public static func viewportHeight(totalHeight: CGFloat) -> CGFloat {
        guard totalHeight.isFinite else { return 0 }
        return max(0, totalHeight - bottomInset)
    }

    /// Height available for whole rows inside the viewport (minus the top inset).
    public static func rowAreaHeight(totalHeight: CGFloat) -> CGFloat {
        max(0, viewportHeight(totalHeight: totalHeight) - topInset)
    }

    /// Fit ordinary 44pt rows without showing a fourth row with only its glyph tops.
    /// This changes row height, not configured inter-row spacing or candidate order.
    public static func fittedRowHeight(availableHeight: CGFloat, spacing: CGFloat) -> CGFloat {
        guard availableHeight.isFinite, availableHeight >= 44, spacing.isFinite else { return 44 }
        let gap = max(0, spacing)
        let count = max(1, floor((availableHeight + gap) / (44 + gap)))
        return max(44, (availableHeight - (count - 1) * gap) / count)
    }

    /// Same, then floored to device pixels: the sum of rows never exceeds the viewport (otherwise a list
    /// that fits on one screen would become draggable/bouncy from sub-pixel slack); slack is under one pixel per row.
    public static func fittedRowHeight(
        rowAreaHeight: CGFloat, spacing: CGFloat,
        displayScale: CGFloat
    ) -> CGFloat {
        let fitted = fittedRowHeight(availableHeight: max(44, rowAreaHeight), spacing: spacing)
        guard displayScale.isFinite, displayScale > 0 else { return fitted }
        // A 1e-4 px tolerance keeps an exact pixel value (e.g. 47⅓ @3x) from flooring a whole pixel.
        return max(44, floor(fitted * displayScale + 1e-4) / displayScale)
    }

    /// The expanded list as a table of equal columns, the way the system keyboard lays out its
    /// candidates: the column is as wide as most of the first page needs (three in four fit one),
    /// a longer candidate spans as many whole columns as it needs, and the last cell of a full row
    /// takes the columns left over, so every row reaches the edge and every divider falls on the
    /// same column lines from row to row. Read from the first page only, so pages loading in as
    /// the list scrolls never move the columns. Cells are `gap` apart (the appearance's expanded
    /// column spacing); a spanning cell covers the gaps between its columns.
    public static func table(
        entries: [BrowserCandidate], typography: CandidateTypography, cellPaddingX: Double,
        availableWidth: CGFloat, gap: CGFloat = 0
    ) -> [Row] {
        guard !entries.isEmpty, availableWidth.isFinite, availableWidth > 0 else { return [] }
        let gap = gap.isFinite ? max(0, gap) : 0
        let naturals = entries.map { cellWidth(for: $0, typography: typography, cellPaddingX: cellPaddingX) }
        let sample = naturals.prefix(firstPageSample).sorted()
        let target = max(minimumCellWidth, sample[(sample.count * 3) / 4])
        let columns = max(1, Int(((availableWidth + gap) / (target + gap)).rounded(.down)))
        let unit = max(1, (availableWidth - gap * CGFloat(columns - 1)) / CGFloat(columns))
        func width(_ span: Int) -> CGFloat { CGFloat(span) * unit + CGFloat(span - 1) * gap }
        var rows: [Row] = []
        var cells: [BrowserCandidate] = []
        var spans: [Int] = []
        func flush(fill: Bool) {
            guard !cells.isEmpty else { return }
            if fill { spans[spans.count - 1] += columns - spans.reduce(0, +) }
            rows.append(Row(entries: cells, widths: spans.map(width)))
            cells = []
            spans = []
        }
        for (entry, natural) in zip(entries, naturals) {
            let span = min(columns, max(1, Int(((natural + gap) / (unit + gap) - 0.001).rounded(.up))))
            if spans.reduce(0, +) + span > columns { flush(fill: true) }
            cells.append(entry)
            spans.append(span)
        }
        flush(fill: false)
        return rows
    }

    /// How many leading candidates decide the column width.
    static let firstPageSample = 10

    /// The rows a list draws: the candidates' rows, then empty ones up to `minimumRows` so the
    /// area is ruled to its bottom. One list with one id per row: a lazy stack given two lists
    /// whose ids overlap draws an empty row in place of a real one.
    public static func gridRows(_ rows: [Row], minimumRows: Int) -> [(id: Int, row: Row?)] {
        let filled = rows.enumerated().map { (id: $0.offset, row: Optional($0.element)) }
        let blanks = (rows.count..<max(rows.count, minimumRows)).map { (id: $0, row: Row?.none) }
        return filled + blanks
    }

    /// One row: candidates correspond one-to-one with their cell widths (same order as `entries`).
    public struct Row: Equatable, Sendable {
        public let entries: [BrowserCandidate]
        public let widths: [CGFloat]
        public init(entries: [BrowserCandidate], widths: [CGFloat]) {
            self.entries = entries
            self.widths = widths
        }
    }

    /// Preferred cell width of one candidate: the larger of the text/comment estimates plus side padding, raised to the minimum touch width.
    public static func cellWidth(
        for entry: BrowserCandidate,
        typography: CandidateTypography,
        cellPaddingX: Double
    ) -> CGFloat {
        let text = CandidateTextMetrics.estimatedWidth(entry.text, fontSize: typography.candidateSize)
        let badge =
            entry.selectionBadge.map {
                CandidateTextMetrics.estimatedWidth($0, fontSize: typography.secondarySize) + 4
            } ?? 0
        let comment = CandidateTextMetrics.estimatedWidth(entry.comment, fontSize: typography.secondarySize)
        let pad = cellPaddingX.isFinite ? max(0, CGFloat(cellPaddingX)) : 0
        return max(minimumCellWidth, max(text + badge, comment) + pad * 2)
    }

    /// Whether the candidate takes its own row for readability: text length or comment length exceeds the threshold.
    public static func wantsOwnRow(_ entry: BrowserCandidate, fullRowTextLength: Int) -> Bool {
        let threshold = max(1, fullRowTextLength)
        return entry.text.count > threshold || entry.comment.count > threshold * 3
    }

    /// Greedy line breaking: fill left to right and wrap when a candidate does not fit; long or over-wide
    /// candidates take their own row, capped to the available width.
    /// `availableWidth` is the usable content width of the expanded area; when non-finite or non-positive, nothing wraps.
    public static func layout(
        entries: [BrowserCandidate],
        expanded: CandidateBarDefinition.Expanded,
        typography: CandidateTypography,
        cellPaddingX: Double,
        availableWidth: CGFloat
    ) -> [Row] {
        guard !entries.isEmpty else { return [] }
        let spacing = expanded.columnSpacing.isFinite ? max(0, CGFloat(expanded.columnSpacing)) : 0
        let available =
            availableWidth.isFinite && availableWidth > 0
            ? availableWidth : CGFloat.greatestFiniteMagnitude
        let cap = available.isFinite ? available : 0

        var rows: [Row] = []
        var currentEntries: [BrowserCandidate] = []
        var currentWidths: [CGFloat] = []
        var currentWidth: CGFloat = 0

        func flush() {
            guard !currentEntries.isEmpty else { return }
            rows.append(Row(entries: currentEntries, widths: currentWidths))
            currentEntries = []
            currentWidths = []
            currentWidth = 0
        }

        for entry in entries {
            let estimated = cellWidth(for: entry, typography: typography, cellPaddingX: cellPaddingX)
            let ownRow =
                wantsOwnRow(entry, fullRowTextLength: expanded.fullRowTextLength)
                || estimated > available + 0.5
            if ownRow {
                flush()
                rows.append(Row(entries: [entry], widths: [cap > 0 ? cap : estimated]))
                continue
            }
            let projected = currentEntries.isEmpty ? estimated : currentWidth + spacing + estimated
            if !currentEntries.isEmpty && projected > available + 0.5 {
                flush()
            }
            currentEntries.append(entry)
            currentWidths.append(estimated)
            currentWidth = currentEntries.count == 1 ? estimated : currentWidth + spacing + estimated
        }
        flush()
        return rows
    }
}

extension CandidateExpandedFlow {
    /// Incremental cache for `CandidateExpandedFlow.table`: when new entries append to the tail
    /// under an unchanged key and prefix (with at least `firstPageSample` cached entries so column
    /// widths are fixed), only the appended suffix is measured and packed from the trailing row.
    struct IncrementalCache: Sendable {
        struct Key: Equatable, Sendable {
            let generation: CandidateGeneration?
            let expandedSkips: Int
            let availableWidth: CGFloat
            let typography: CandidateTypography
            let cellPaddingX: Double
            let gap: CGFloat
            let showsComments: Bool
            let isFiltered: Bool
            let filteredLeadingEntryID: String?

            init(
                generation: CandidateGeneration?,
                expandedSkips: Int,
                availableWidth: CGFloat,
                typography: CandidateTypography,
                cellPaddingX: Double,
                gap: CGFloat = 0,
                showsComments: Bool = true,
                isFiltered: Bool = false,
                filteredLeadingEntryID: String? = nil
            ) {
                self.generation = generation
                self.expandedSkips = expandedSkips
                self.availableWidth = availableWidth
                self.typography = typography
                self.cellPaddingX = cellPaddingX.isFinite ? max(0, cellPaddingX) : 0
                self.gap = gap.isFinite ? max(0, gap) : 0
                self.showsComments = showsComments
                self.isFiltered = isFiltered
                self.filteredLeadingEntryID = filteredLeadingEntryID
            }
        }

        private struct State: Sendable {
            let key: Key
            let columns: Int
            let unit: CGFloat
            var entryCount: Int
            let firstEntry: BrowserCandidate
            var lastEntry: BrowserCandidate
            var rows: [Row]
            var trailingCells: [BrowserCandidate]
            var trailingSpans: [Int]
            var trailingSpanSum: Int
        }

        private var state: State?

        init() {}

        mutating func rows<C: RandomAccessCollection>(
            entries: C,
            key: Key
        ) -> [Row] where C.Element == BrowserCandidate {
            rows(entries: entries, key: key) { entry in
                CandidateExpandedFlow.cellWidth(
                    for: entry, typography: key.typography, cellPaddingX: key.cellPaddingX)
            }
        }

        mutating func rows<C: RandomAccessCollection>(
            entries: C,
            key: Key,
            measure: (BrowserCandidate) -> CGFloat
        ) -> [Row] where C.Element == BrowserCandidate {
            let count = entries.count
            guard count > 0, key.availableWidth.isFinite, key.availableWidth > 0 else {
                state = nil
                return []
            }
            let gap = key.gap
            let first = entries[entries.startIndex]
            let last = entries[entries.index(entries.startIndex, offsetBy: count - 1)]

            if var cached = state,
                cached.key == key,
                count >= cached.entryCount,
                cached.firstEntry == first
            {
                let boundaryIndex = entries.index(entries.startIndex, offsetBy: cached.entryCount - 1)
                if entries[boundaryIndex] == cached.lastEntry {
                    if count == cached.entryCount {
                        return cached.rows
                    }
                    if cached.entryCount >= CandidateExpandedFlow.firstPageSample {
                        state = nil
                        let columns = cached.columns
                        let unit = cached.unit
                        func width(_ span: Int) -> CGFloat {
                            CGFloat(span) * unit + CGFloat(span - 1) * gap
                        }
                        if !cached.trailingCells.isEmpty {
                            cached.rows.removeLast()
                        }
                        let suffixStart = entries.index(entries.startIndex, offsetBy: cached.entryCount)
                        for entry in entries[suffixStart..<entries.endIndex] {
                            let natural = measure(entry)
                            let span = min(
                                columns,
                                max(1, Int(((natural + gap) / (unit + gap) - 0.001).rounded(.up))))
                            if cached.trailingSpanSum + span > columns {
                                cached.trailingSpans[cached.trailingSpans.count - 1] +=
                                    columns - cached.trailingSpanSum
                                cached.rows.append(
                                    Row(
                                        entries: cached.trailingCells,
                                        widths: cached.trailingSpans.map(width)))
                                cached.trailingCells.removeAll(keepingCapacity: true)
                                cached.trailingSpans.removeAll(keepingCapacity: true)
                                cached.trailingSpanSum = 0
                            }
                            cached.trailingCells.append(entry)
                            cached.trailingSpans.append(span)
                            cached.trailingSpanSum += span
                        }
                        if !cached.trailingCells.isEmpty {
                            cached.rows.append(
                                Row(
                                    entries: cached.trailingCells,
                                    widths: cached.trailingSpans.map(width)))
                        }
                        cached.entryCount = count
                        cached.lastEntry = last
                        state = cached
                        return cached.rows
                    }
                }
            }

            var naturals: [CGFloat] = []
            naturals.reserveCapacity(count)
            for entry in entries {
                naturals.append(measure(entry))
            }
            let sample = naturals.prefix(CandidateExpandedFlow.firstPageSample).sorted()
            let target = max(CandidateExpandedFlow.minimumCellWidth, sample[(sample.count * 3) / 4])
            let columns = max(1, Int(((key.availableWidth + gap) / (target + gap)).rounded(.down)))
            let unit = max(1, (key.availableWidth - gap * CGFloat(columns - 1)) / CGFloat(columns))
            func width(_ span: Int) -> CGFloat { CGFloat(span) * unit + CGFloat(span - 1) * gap }

            var rows: [Row] = []
            var trailingCells: [BrowserCandidate] = []
            var trailingSpans: [Int] = []
            var trailingSpanSum = 0
            for (entry, natural) in zip(entries, naturals) {
                let span = min(
                    columns,
                    max(1, Int(((natural + gap) / (unit + gap) - 0.001).rounded(.up))))
                if trailingSpanSum + span > columns {
                    trailingSpans[trailingSpans.count - 1] += columns - trailingSpanSum
                    rows.append(Row(entries: trailingCells, widths: trailingSpans.map(width)))
                    trailingCells.removeAll(keepingCapacity: true)
                    trailingSpans.removeAll(keepingCapacity: true)
                    trailingSpanSum = 0
                }
                trailingCells.append(entry)
                trailingSpans.append(span)
                trailingSpanSum += span
            }
            if !trailingCells.isEmpty {
                rows.append(Row(entries: trailingCells, widths: trailingSpans.map(width)))
            }
            state = State(
                key: key, columns: columns, unit: unit,
                entryCount: count, firstEntry: first, lastEntry: last,
                rows: rows, trailingCells: trailingCells,
                trailingSpans: trailingSpans, trailingSpanSum: trailingSpanSum)
            return rows
        }
    }
}
