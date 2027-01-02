import Foundation
import KeyboardCore

// MARK: - Errors

public struct CandidateBarError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - Candidate area config (v1, frozen minimal schema)

/// Candidate area presentation config. It only describes "how to draw", never "which candidates to draw":
/// candidate data always comes from EngineSnapshot, and the renderer forwards `candidate.index` as-is.
///
/// Defaults are the cleanest current UX:
///   - no composition row without input (no placeholder, no schema technical info, no large raw-text confirm button);
///   - collapsed = a single horizontal row, paging at both ends and expand on the right;
///   - expanded current page = adaptive flow (laid out left to right by actual candidate text width, wrapping when full;
///     long words/comments take their own row to stay readable), not a fixed two-column grid.
public struct CandidateBarDefinition: Codable, Equatable, Identifiable, Sendable {
    public var formatVersion = 1
    public var id: String
    public var name: String
    public var author: String?
    public var compositionRow = CompositionRow()
    public var collapsed = Collapsed()
    public var expanded = Expanded()
    public var controls = Controls()

    private enum CodingKeys: String, CodingKey {
        case formatVersion, id, name, author, compositionRow, collapsed, expanded, controls
    }

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public init(from decoder: Decoder) throws {
        let rawContainer: KeyedDecodingContainer<CandidateBarAnyCodingKey>
        do {
            rawContainer = try decoder.container(keyedBy: CandidateBarAnyCodingKey.self)
        } catch is DecodingError {
            throw CandidateBarError(String(localized: "candidate.error.notAnObject", bundle: .module))
        }
        try Self.rejectUnknownKeys(in: rawContainer, allowed: Self.topLevelFields, codingPath: decoder.codingPath)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let declared: Int
        do {
            guard let value = try container.decodeIfPresent(Int.self, forKey: .formatVersion),
                (1...2).contains(value)
            else {
                throw CandidateBarError(String(localized: "candidate.error.unsupportedVersion", bundle: .module))
            }
            declared = value
        } catch is DecodingError {
            throw CandidateBarError(String(localized: "candidate.error.unsupportedVersion", bundle: .module))
        }
        self.formatVersion = declared
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.author = try container.decodeIfPresent(String.self, forKey: .author)
        self.compositionRow =
            container.contains(.compositionRow)
            ? try container.decode(CompositionRow.self, forKey: .compositionRow) : CompositionRow()
        self.collapsed =
            container.contains(.collapsed) ? try container.decode(Collapsed.self, forKey: .collapsed) : Collapsed()
        self.expanded =
            container.contains(.expanded) ? try container.decode(Expanded.self, forKey: .expanded) : Expanded()
        self.controls =
            container.contains(.controls) ? try container.decode(Controls.self, forKey: .controls) : Controls()
        try validate()
    }

    fileprivate static func jsonPath(from codingPath: [any CodingKey], appending key: String? = nil) -> String {
        var parts = codingPath.map(\.stringValue)
        if let key { parts.append(key) }
        return parts.isEmpty ? "$" : "$." + parts.joined(separator: ".")
    }

    fileprivate static func rejectUnknownKeys(
        in container: KeyedDecodingContainer<CandidateBarAnyCodingKey>,
        allowed: Set<String>,
        codingPath: [any CodingKey]
    ) throws {
        for key in container.allKeys where !allowed.contains(key.stringValue) {
            throw CandidateBarError(
                String(
                    format: String(localized: "candidate.error.unknownField", bundle: .module),
                    key.stringValue, jsonPath(from: codingPath, appending: key.stringValue)))
        }
    }

    public static let systemDefaultID = "system-default"

    /// The name to show in the interface. The stored `name` keeps the record's own value (it is
    /// written into saved files), so changing the system language never rewrites a saved record.
    public var displayName: String {
        id == Self.systemDefaultID
            ? String(localized: "candidate.name.systemDefault", bundle: .module) : name
    }

    /// The built-in system default: a 40pt collapsed strip. The text block of the 21pt default primary candidate
    /// is about 30pt, and 40pt already leaves about 5pt of touch margin above and below; the 44pt version leaves about
    /// 7pt each side, which on 14-key (which also has a reading row) adds up to a large empty top margin.
    public static let systemDefault: CandidateBarDefinition = {
        var bar = CandidateBarDefinition(id: systemDefaultID, name: "系统默认")
        bar.collapsed.height = 40
        bar.collapsed.cellPaddingX = 7
        // 5 pt between candidates, so two neighbours read as two words.
        bar.collapsed.cellSpacing = 5
        bar.collapsed.fillsAvailableWidth = false
        bar.expanded.rowSpacing = 0
        bar.expanded.columnSpacing = 5
        return bar
    }()

    // MARK: Composition row (preedit + raw code)

    /// Visibility rule of the composition row. Default `composingOnly`: the whole row is hidden without input (no placeholder text).
    public struct CompositionRow: Codable, Equatable, Sendable {
        public enum Visibility: String, Codable, CaseIterable, Sendable {
            /// Shown only while composing (default, the cleanest UX).
            case composingOnly
            /// Shown while composing; when the composition is empty, shows a faded raw-code row (optional for advanced users).
            case composingWithIdleRaw
            /// Never shown (compact).
            case hidden
        }
        public var visible = Visibility.composingOnly
        public init() {}

        private enum CodingKeys: String, CodingKey { case visible }

        public init(from decoder: Decoder) throws {
            let raw = try decoder.container(keyedBy: CandidateBarAnyCodingKey.self)
            try CandidateBarDefinition.rejectUnknownKeys(
                in: raw, allowed: CandidateBarDefinition.compositionRowFields, codingPath: decoder.codingPath)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.visible =
                container.contains(.visible) ? try container.decode(Visibility.self, forKey: .visible) : .composingOnly
        }
    }

    // MARK: Collapsed strip

    /// Parameters of the collapsed candidate strip. The height is the "full touch budget" and does not shrink with visual insets.
    public struct Collapsed: Codable, Equatable, Sendable {
        /// Strip height (pt). 36...56; the struct default is 44, while the built-in `systemDefault` uses 40.
        public var height: Double = 44
        /// Horizontal padding of a candidate cell (pt). 4...24; default 12.
        public var cellPaddingX: Double = 12
        /// Spacing between adjacent candidates (pt). 0...16; default 4.
        public var cellSpacing: Double = 4
        /// nil is the legacy config's even-split strategy; false uses natural text width. Preserved through copy/save.
        public var fillsAvailableWidth: Bool? = nil
        public init() {}

        private enum CodingKeys: String, CodingKey {
            case height, cellPaddingX, cellSpacing, fillsAvailableWidth
        }

        public init(from decoder: Decoder) throws {
            let raw = try decoder.container(keyedBy: CandidateBarAnyCodingKey.self)
            try CandidateBarDefinition.rejectUnknownKeys(
                in: raw, allowed: CandidateBarDefinition.collapsedFields, codingPath: decoder.codingPath)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // V1 imports that omit height retain their original 44pt default.
            self.height = container.contains(.height) ? try container.decode(Double.self, forKey: .height) : 44
            self.cellPaddingX =
                container.contains(.cellPaddingX) ? try container.decode(Double.self, forKey: .cellPaddingX) : 12
            self.cellSpacing =
                container.contains(.cellSpacing) ? try container.decode(Double.self, forKey: .cellSpacing) : 4
            self.fillsAvailableWidth = try container.decodeIfPresent(Bool.self, forKey: .fillsAvailableWidth)
        }
    }

    // MARK: Expanded list / grid

    /// Parameters of the "expand current page candidates" area. The expanded area replaces the main key row area (as today).
    public struct Expanded: Codable, Equatable, Sendable {
        public enum Mode: String, Codable, CaseIterable, Sendable {
            /// Adaptive flow (default): lays candidates out left to right by actual text width, wrapping when a row is full;
            /// overly long candidates/comments take their own row. Short candidates are not spread out by fixed column widths.
            case adaptive
            /// One-column compact list (left-aligned, comments follow).
            case list
            /// Fixed column-count grid (respects an explicitly configured column count).
            case grid
        }
        /// Expanded layout mode. Default `adaptive` (flows by actual text width).
        public var mode = Mode.adaptive
        /// Grid column count 1...4 (used only by `grid`: `list` is always 1, `adaptive` ignores it). Default 2.
        public var columns: Int = 2
        /// Row spacing (pt). 0...16; default 4.
        public var rowSpacing: Double = 4
        /// Column spacing (pt). 0...16; default 4.
        public var columnSpacing: Double = 4
        /// A candidate whose text length exceeds this threshold (or whose comment exceeds 3x) takes its own row so long phrases stay readable;
        /// under `adaptive`, a candidate whose estimated width exceeds the available width also takes its own row. 1...40; default 8.
        public var fullRowTextLength: Int = 8
        public init() {}

        private enum CodingKeys: String, CodingKey {
            case mode, columns, rowSpacing, columnSpacing, fullRowTextLength
        }

        public init(from decoder: Decoder) throws {
            let raw = try decoder.container(keyedBy: CandidateBarAnyCodingKey.self)
            try CandidateBarDefinition.rejectUnknownKeys(
                in: raw, allowed: CandidateBarDefinition.expandedFields, codingPath: decoder.codingPath)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.mode = container.contains(.mode) ? try container.decode(Mode.self, forKey: .mode) : .adaptive
            self.columns = container.contains(.columns) ? try container.decode(Int.self, forKey: .columns) : 2
            self.rowSpacing =
                container.contains(.rowSpacing) ? try container.decode(Double.self, forKey: .rowSpacing) : 4
            self.columnSpacing =
                container.contains(.columnSpacing) ? try container.decode(Double.self, forKey: .columnSpacing) : 4
            self.fullRowTextLength =
                container.contains(.fullRowTextLength)
                ? try container.decode(Int.self, forKey: .fullRowTextLength) : 8
        }

        /// Whether the expanded layout adapts to text width (not a fixed column count).
        public var isAdaptive: Bool { mode == .adaptive }

        var effectiveColumns: Int { mode == .list ? 1 : columns }
    }

    // MARK: Paging / expand controls

    /// Placement rule for the paging and expand controls. The degradation order when space is short is
    /// decided by the default renderer; the config only expresses intent.
    public struct Controls: Codable, Equatable, Sendable {
        public enum PagePosition: String, Codable, CaseIterable, Sendable {
            /// Previous on the left, next on the right (default, symmetric at both ends).
            case both
            /// Only "previous/next page" on the right.
            case trailing
            /// Left side only.
            case leading
        }
        public var pagePosition = PagePosition.both
        /// Whether to show the "expand/collapse current page candidates" button. Default true.
        public var showsExpand = true
        public init() {}

        private enum CodingKeys: String, CodingKey { case pagePosition, showsExpand }

        public init(from decoder: Decoder) throws {
            let raw = try decoder.container(keyedBy: CandidateBarAnyCodingKey.self)
            try CandidateBarDefinition.rejectUnknownKeys(
                in: raw, allowed: CandidateBarDefinition.controlsFields, codingPath: decoder.codingPath)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.pagePosition =
                container.contains(.pagePosition)
                ? try container.decode(PagePosition.self, forKey: .pagePosition) : .both
            self.showsExpand =
                container.contains(.showsExpand) ? try container.decode(Bool.self, forKey: .showsExpand) : true
        }
    }

    // MARK: Derived (render budget)

    /// Layout budget of the collapsed strip (consumed by the renderer; invalid values are already rejected by
    /// decode/validate, this clamps once more as a guard against runtime writes). Shares its **source** with the
    /// surface/reported height (`effectiveHeight`), so configs of 36...43 cannot diverge across the three.
    public var collapsedHeightBudget: Double {
        Collapsed.effectiveHeight(collapsed.height)
    }

    /// The height when the expanded area replaces the main key area is decided by the host geometry; only content spacing is given here.
    public var expandedRowSpacing: Double { min(max(expanded.rowSpacing, 0), 16) }
    public var expandedColumnSpacing: Double { min(max(expanded.columnSpacing, 0), 16) }
    public var expandedEffectiveColumns: Int { min(max(expanded.effectiveColumns, 1), 4) }

    public func copy() -> Self {
        var copy = self
        copy.id = UUID().uuidString.lowercased()
        copy.name = String(
            format: String(localized: "candidate.name.copySuffix", bundle: .module), copy.name)
        return copy
    }

    // MARK: Coding (strict fields + default filling, same discipline as SkinKit)

    private static let topLevelFields: Set<String> = [
        "formatVersion", "id", "name", "author", "compositionRow", "collapsed", "expanded", "controls",
    ]
    private static let compositionRowFields: Set<String> = ["visible"]
    private static let collapsedFields: Set<String> = ["height", "cellPaddingX", "cellSpacing", "fillsAvailableWidth"]
    private static let expandedFields: Set<String> = [
        "mode", "columns", "rowSpacing", "columnSpacing", "fullRowTextLength",
    ]
    private static let controlsFields: Set<String> = ["pagePosition", "showsExpand"]

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 128 * 1024 else {
            throw CandidateBarError(String(localized: "candidate.error.fileTooLarge", bundle: .module))
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    public func validate() throws {
        func require(_ test: Bool, _ path: String) throws {
            if !test {
                throw CandidateBarError(
                    String(
                        format: String(localized: "candidate.error.invalidValue", bundle: .module), path))
            }
        }
        // Version 2 adds nothing to this part; it only tracks the appearance document it belongs to.
        try require((1...2).contains(formatVersion), "$.formatVersion")
        try require(
            !id.isEmpty
                && id.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
                }, "$.id")
        try require(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "$.name")
        try require(collapsed.height.isFinite && (36...56).contains(collapsed.height), "$.collapsed.height")
        try require(
            collapsed.cellPaddingX.isFinite && (4...24).contains(collapsed.cellPaddingX), "$.collapsed.cellPaddingX")
        try require(
            collapsed.cellSpacing.isFinite && (0...16).contains(collapsed.cellSpacing), "$.collapsed.cellSpacing")
        try require(expanded.columns >= 1 && expanded.columns <= 4, "$.expanded.columns")
        try require(expanded.rowSpacing.isFinite && (0...16).contains(expanded.rowSpacing), "$.expanded.rowSpacing")
        try require(
            expanded.columnSpacing.isFinite && (0...16).contains(expanded.columnSpacing), "$.expanded.columnSpacing")
        try require(expanded.fullRowTextLength >= 1 && expanded.fullRowTextLength <= 40, "$.expanded.fullRowTextLength")
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 128 * 1024 else {
            throw CandidateBarError(String(localized: "candidate.error.fileTooLarge", bundle: .module))
        }
        return data
    }
}

extension CandidateBarDefinition.Collapsed {
    /// Render-time height clamp (a safety net after validate, not used to rewrite config).
    /// This is the legal range of the **config value** (36...56); it is not yet a usable surface height,
    /// see `effectiveHeight(_:)`.
    public static func clampedHeight(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 36), 56) : 36
    }

    /// The candidate top bar's base height is 36pt; larger primary candidate font sizes top up the budget by text line height.
    public static let minimumSurfaceHeight: Double = 36

    /// The configured range is then topped up for the primary candidate font size: candidate text line (1.25x font size) + underline and spacing.
    /// An explicit 44...56 config is unchanged while the font size needs no more than the configured value; larger font sizes may exceed 56.
    public static func effectiveHeight(_ value: Double, candidateSize: Double = 17) -> Double {
        let safeCandidateSize = candidateSize.isFinite ? max(0, candidateSize) : 17
        return max(clampedHeight(value), max(ceil(safeCandidateSize * 1.25 + 3), minimumSurfaceHeight))
    }
}

private struct CandidateBarAnyCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
