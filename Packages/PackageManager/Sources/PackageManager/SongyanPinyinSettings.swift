import Foundation

/// Detection gate and schema inventory for the dedicated `songyan-pinyin` scheme package.
///
/// Non-`songyan-pinyin` packages (built-in `songyan_quanpin`, `rime-ice`, `rime-frost`, `wanxiang`,
/// etc.) must never match this gate so their existing UI and deployment remain unchanged.
public enum SongyanPinyinScheme {
    public static let primarySchemaID = "songyan_pinyin"
    public static let primarySchemaFile = "songyan_pinyin.schema.yaml"
    public static let settingsFileName = "songyan_app_settings.yaml"

    /// Full-pinyin and double-pinyin input methods that share `songyan_pinyin.dict.yaml`
    /// and accept alphabetic fuzzy pinyin rules.
    public static let alphabeticSchemaIDs: [String] = [
        "songyan_pinyin",
        "songyan_flypy",
        "songyan_double_pinyin",
        "songyan_mspy",
        "songyan_sogou",
        "songyan_abc",
        "songyan_ziguang",
    ]

    public static let t9SchemaID = "songyan_t9"

    /// Every canonical input method ID in the `songyan-pinyin` package.
    public static let allSchemaIDs: [String] = alphabeticSchemaIDs + [t9SchemaID]

    private static let allSchemaSet = Set(allSchemaIDs)
    private static let alphabeticSchemaSet = Set(alphabeticSchemaIDs)

    /// True only when the scheme package explicitly includes the `songyan_pinyin` primary schema.
    public static func isSongyanPinyin(schemaIDs: some Collection<String>) -> Bool {
        schemaIDs.contains(primarySchemaID)
    }

    /// Source-tree detection for packages inspected before deployment: requires
    /// `songyan_pinyin.schema.yaml` whose declared `schema/schema_id` is literally `songyan_pinyin`.
    public static func isSongyanPinyin(sourceFiles: [String: Data]) -> Bool {
        guard let raw = sourceFiles[primarySchemaFile],
            raw.count <= RecipeResourceBudget.sourceFile,
            let text = String(data: raw, encoding: .utf8),
            let root = (try? BoundedYAML.load(yaml: text)) as? [String: Any],
            let schema = root["schema"] as? [String: Any]
        else { return false }
        return schema["schema_id"] as? String == primarySchemaID
    }

    /// Returns the canonical `songyan-pinyin` schemas present in `schemaIDs`,
    /// or an empty list when the package is not `songyan-pinyin`.
    public static func targetSchemaIDs(in schemaIDs: some Collection<String>) -> [String] {
        guard isSongyanPinyin(schemaIDs: schemaIDs) else { return [] }
        let present = Set(schemaIDs)
        return allSchemaIDs.filter { present.contains($0) }
    }

    public static func supportsAlphabeticFuzzy(_ schemaID: String) -> Bool {
        alphabeticSchemaSet.contains(schemaID)
    }

    public static func isKnownSchema(_ schemaID: String) -> Bool {
        allSchemaSet.contains(schemaID)
    }
}

/// Centralized Rime YAML patch paths for `songyan-pinyin` App-managed settings.
///
/// Keeping every schema key here ensures that any schema contract path adjustment is a single-file update.
public enum SongyanPinyinPatchContract {
    public static let recipeName = "songyan-pinyin-settings"
    public static let settingsVersion = 1

    public static let fuzzyAlgebraKey = "speller/algebra"
    public static let fuzzyInsertPrefix = "speller/algebra/@before "

    public static let scriptSwitchResetKey = "switches/@traditionalization/reset"
    public static let scriptOpenCCConfigKey = "traditionalization/opencc_config"
    public static let openCCS2T = "s2t.json"
    public static let openCCS2HK = "s2hk.json"
    public static let openCCS2TW = "s2tw.json"

    public static let englishMixedKey = "switches/@songyan_en/reset"
    public static let emojiEnabledKey = "switches/@emoji/reset"
    public static let punctuationASCIIKey = "switches/@ascii_punct/reset"
    public static let pairedPunctuationKey = "songyan_punct/paired_symbols"
    public static let quickDateTimeKey = "songyan_quick_triggers/date_time"

    public static func fuzzyInsertKey(_ index: Int) -> String {
        fuzzyInsertPrefix + (index < 10 ? "0" : "") + String(index)
    }
}

/// User-configurable `songyan-pinyin` preferences managed by the app without overwriting
/// hand-written rules in `<schema>.custom.yaml`.
public struct SongyanPinyinSettings: Equatable, Hashable, Codable, Sendable {
    public var fuzzyPairs: [String]
    public var scriptMode: ScriptMode
    public var englishMixed: Bool
    public var emojiEnabled: Bool
    public var punctuationMode: PunctuationMode
    public var smartPairedPunctuation: Bool
    public var quickDateTime: Bool

    public static let `default` = SongyanPinyinSettings()

    public init(
        fuzzyPairs: [String] = [],
        scriptMode: ScriptMode = .simplified,
        englishMixed: Bool = true,
        emojiEnabled: Bool = true,
        punctuationMode: PunctuationMode = .chineseFull,
        smartPairedPunctuation: Bool = true,
        quickDateTime: Bool = true
    ) {
        self.fuzzyPairs = fuzzyPairs
        self.scriptMode = scriptMode
        self.englishMixed = englishMixed
        self.emojiEnabled = emojiEnabled
        self.punctuationMode = punctuationMode
        self.smartPairedPunctuation = smartPairedPunctuation
        self.quickDateTime = quickDateTime
    }

    public enum ScriptMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable, Identifiable {
        case simplified = "simplified"
        case traditional = "traditional"
        case traditionalHK = "traditional_hk"
        case traditionalTW = "traditional_tw"

        public var id: String { rawValue }

        public var resetValue: Int {
            self == .simplified ? 0 : 1
        }

        public var openCCConfig: String {
            switch self {
            case .simplified, .traditional: return SongyanPinyinPatchContract.openCCS2T
            case .traditionalHK: return SongyanPinyinPatchContract.openCCS2HK
            case .traditionalTW: return SongyanPinyinPatchContract.openCCS2TW
            }
        }
    }

    public enum PunctuationMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable, Identifiable {
        case chineseFull = "chinese_full"
        case englishHalf = "english_half"

        public var id: String { rawValue }

        public var asciiPunctReset: Int {
            self == .chineseFull ? 0 : 1
        }
    }

    /// Independent feature groups for fine-grained hand-edited `.custom.yaml` conflict detection.
    public enum FeatureGroup: String, CaseIterable, Equatable, Hashable, Sendable {
        case fuzzyPinyin
        case scriptMode
        case englishMixed
        case emoji
        case punctuation
        case quickTriggers
    }

    /// Bounded bidirectional fuzzy-pinyin confusion pair using Rime's native `fuzz` calculus.
    public struct FuzzyPair: Equatable, Hashable, Sendable, Identifiable, CaseIterable {
        public static let zZh = FuzzyPair(
            id: "z-zh", label: "z／zh", isInitial: true,
            rules: ["fuzz/^zh/z/", "fuzz/^z(?!h)/zh/"])
        public static let cCh = FuzzyPair(
            id: "c-ch", label: "c／ch", isInitial: true,
            rules: ["fuzz/^ch/c/", "fuzz/^c(?!h)/ch/"])
        public static let sSh = FuzzyPair(
            id: "s-sh", label: "s／sh", isInitial: true,
            rules: ["fuzz/^sh/s/", "fuzz/^s(?!h)/sh/"])
        public static let nL = FuzzyPair(
            id: "n-l", label: "n／l", isInitial: true,
            rules: ["fuzz/^n/l/", "fuzz/^l/n/"])
        public static let rL = FuzzyPair(
            id: "r-l", label: "r／l", isInitial: true,
            rules: ["fuzz/^r/l/", "fuzz/^l/r/"])
        public static let fH = FuzzyPair(
            id: "f-h", label: "f／h", isInitial: true,
            rules: ["fuzz/^f/h/", "fuzz/^h/f/"])
        public static let anAng = FuzzyPair(
            id: "an-ang", label: "an／ang", isInitial: false,
            rules: ["fuzz/an(?!g)/ang/", "fuzz/ang/an/"])
        public static let enEng = FuzzyPair(
            id: "en-eng", label: "en／eng", isInitial: false,
            rules: ["fuzz/en(?!g)/eng/", "fuzz/eng/en/"])
        public static let inIng = FuzzyPair(
            id: "in-ing", label: "in／ing", isInitial: false,
            rules: ["fuzz/in(?!g)/ing/", "fuzz/ing/in/"])
        public static let ianIang = FuzzyPair(
            id: "ian-iang", label: "ian／iang", isInitial: false,
            rules: ["fuzz/ian(?!g)/iang/", "fuzz/iang/ian/"])
        public static let uanUang = FuzzyPair(
            id: "uan-uang", label: "uan／uang", isInitial: false,
            rules: ["fuzz/uan(?!g)/uang/", "fuzz/uang/uan/"])

        public let id: String
        public let label: String
        public let isInitial: Bool
        public let rules: [String]

        public static var allCases: [FuzzyPair] {
            [.zZh, .cCh, .sSh, .nL, .rL, .fH, .anAng, .enEng, .inIng, .ianIang, .uanUang]
        }

        public static let commonIDs: Set<String> = ["z-zh", "c-ch", "s-sh", "an-ang", "en-eng", "in-ing"]

        public static func byID(_ id: String) -> FuzzyPair? {
            allCases.first { $0.id == id }
        }
    }

    public func normalized() -> SongyanPinyinSettings {
        let valid = Set(fuzzyPairs)
        let ordered = FuzzyPair.allCases.map(\.id).filter { valid.contains($0) }
        guard ordered != fuzzyPairs else { return self }
        var copy = self
        copy.fuzzyPairs = ordered
        return copy
    }

    public var normalizedFuzzyPairs: Set<String> {
        Set(fuzzyPairs.filter { FuzzyPair.byID($0) != nil })
    }

    public var isDefault: Bool {
        normalized() == .default
    }
}

/// Generates and inspects strictly isolated app-managed patches for `songyan-pinyin`.
///
/// Non-destructive guarantees:
/// 1. User-written YAML in `<schema>.custom.yaml` (comments, `patch:`, foreign `# Rx:` blocks) is
///    never overwritten, reformatted, or removed.
/// 2. Each feature group checks whether anything outside our own `# Rx: <ref>:songyan-pinyin-settings:`
///    block already assigns its keys; if so, our managed block omits those keys so user rules win.
/// 3. App-managed settings are also rendered to `songyan_app_settings.yaml` as a standalone
///    declarative artifact that installs alongside the managed blocks.
public enum SongyanPinyinPatch {
    public static func rx(packageReference: String) -> String {
        packageReference + ":" + SongyanPinyinPatchContract.recipeName + ":"
    }

    /// Ordered native `fuzz/.../` rules for `pairIDs`; unknown IDs are ignored.
    public static func fuzzyRules(pairIDs: some Collection<String>) -> [String] {
        let chosen = Set(pairIDs)
        return SongyanPinyinSettings.FuzzyPair.allCases
            .filter { chosen.contains($0.id) }
            .flatMap(\.rules)
    }

    /// Feature groups explicitly configured outside our own managed block in `customYAML`.
    ///
    /// An unclosed managed block fails closed by treating every group as user-owned so a damaged
    /// file is never silently rewritten.
    public static func userOwnedFeatures(
        customYAML: Data?,
        packageReference: String
    ) -> Set<SongyanPinyinSettings.FeatureGroup> {
        guard let customYAML else { return [] }
        guard let text = String(data: customYAML, encoding: .utf8) else {
            return Set(SongyanPinyinSettings.FeatureGroup.allCases)
        }
        let marker = "# Rx: \(rx(packageReference: packageReference)) {"
        var owned = Set<SongyanPinyinSettings.FeatureGroup>()
        var inOurs = false
        for line in text.components(separatedBy: "\n") {
            if inOurs {
                if line == "# }" {
                    inOurs = false
                } else if line.hasPrefix("# Rx: ") {
                    return Set(SongyanPinyinSettings.FeatureGroup.allCases)
                }
                continue
            }
            if line == marker {
                inOurs = true
                continue
            }
            let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            classifyUserOwnedLine(content, into: &owned)
        }
        if inOurs { return Set(SongyanPinyinSettings.FeatureGroup.allCases) }
        return owned
    }

    private static func classifyUserOwnedLine(
        _ content: some StringProtocol,
        into out: inout Set<SongyanPinyinSettings.FeatureGroup>
    ) {
        if FuzzyPinyin.touchesAlgebraKey(content) {
            out.insert(.fuzzyPinyin)
        }
        guard let key = extractYAMLKey(content) else { return }
        if key == SongyanPinyinPatchContract.scriptSwitchResetKey
            || key == SongyanPinyinPatchContract.scriptOpenCCConfigKey
            || key == "traditionalization"
            || key.hasPrefix("traditionalization/")
        {
            out.insert(.scriptMode)
        } else if key == SongyanPinyinPatchContract.englishMixedKey
            || key == "songyan_en"
            || key.hasPrefix("songyan_en/")
        {
            out.insert(.englishMixed)
        } else if key == SongyanPinyinPatchContract.emojiEnabledKey
            || key == "emoji"
            || key.hasPrefix("emoji/")
        {
            out.insert(.emoji)
        } else if key == SongyanPinyinPatchContract.punctuationASCIIKey
            || key == SongyanPinyinPatchContract.pairedPunctuationKey
            || key == "songyan_punct"
            || key.hasPrefix("songyan_punct/")
        {
            out.insert(.punctuation)
        } else if key == SongyanPinyinPatchContract.quickDateTimeKey
            || key == "songyan_quick_triggers"
            || key.hasPrefix("songyan_quick_triggers/")
        {
            out.insert(.quickTriggers)
        }
    }

    private static func extractYAMLKey(_ content: some StringProtocol) -> String? {
        var trimmed = content.trimmingCharacters(in: .whitespaces)
        while trimmed.hasPrefix("- ") {
            trimmed = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
        }
        guard !trimmed.isEmpty else { return nil }
        let raw: String
        if let quote = trimmed.first, quote == "\"" || quote == "'" {
            let body = trimmed.dropFirst()
            guard let close = body.firstIndex(of: quote) else { return nil }
            let rest = body[body.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix(":") else { return nil }
            raw = String(body[..<close])
        } else {
            guard let colon = trimmed.firstIndex(of: ":"), colon > trimmed.startIndex else { return nil }
            raw = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
        }
        var normalized = raw
        if normalized.hasPrefix("patch/") { normalized = String(normalized.dropFirst("patch/".count)) }
        if normalized.hasSuffix("/+") { normalized = String(normalized.dropLast(2)) }
        return normalized
    }

    /// Builds the declarative recipe patching every present `songyan-pinyin` schema in `schemaIDs`
    /// and installing `songyan_app_settings.yaml`. Returns `nil` when `schemaIDs` is not a
    /// `songyan-pinyin` package.
    public static func makeRecipe(
        settings: SongyanPinyinSettings,
        schemaIDs: some Collection<String>,
        customFiles: [String: Data] = [:],
        packageReference: String,
        includeSettingsFile: Bool = true
    ) throws -> DeclarativeRecipe? {
        let targets = SongyanPinyinScheme.targetSchemaIDs(in: schemaIDs)
        guard !targets.isEmpty else { return nil }
        let normalized = settings.normalized()
        var lines = [
            "recipe:",
            "  Rx: \(SongyanPinyinPatchContract.recipeName)",
            "  description: Songyan Pinyin settings",
        ]
        if includeSettingsFile {
            lines.append("install_files:")
            lines.append("  - \(SongyanPinyinScheme.settingsFileName)")
        }
        lines.append("patch_files:")
        for schemaID in targets {
            let owned = userOwnedFeatures(
                customYAML: customFiles["\(schemaID).custom.yaml"],
                packageReference: packageReference)
            let entries = patchEntries(for: normalized, schemaID: schemaID, owned: owned)
            lines.append("  \(schemaID).custom.yaml:")
            if entries.isEmpty {
                lines.append("    - patch/+: {}")
            } else {
                lines.append("    - patch/+:")
                for (key, value) in entries {
                    lines.append("        \(FuzzyPinyin.quoted(key)): \(value)")
                }
            }
        }
        return try DeclarativeRecipe(
            path: SongyanPinyinPatchContract.recipeName + ".recipe.yaml",
            source: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// Renders the standalone `songyan_app_settings.yaml` file deterministically.
    public static func renderSettingsYAML(_ settings: SongyanPinyinSettings) -> String {
        let n = settings.normalized()
        var lines = [
            "# Managed by Songyan app. User rules belong in <schema>.custom.yaml.",
            "songyan_app_settings_version: \(SongyanPinyinPatchContract.settingsVersion)",
            "songyan_app_settings:",
            "  script_mode: \(n.scriptMode.rawValue)",
            "  english_mixed: \(n.englishMixed)",
            "  emoji_enabled: \(n.emojiEnabled)",
            "  punctuation_mode: \(n.punctuationMode.rawValue)",
            "  smart_paired_punctuation: \(n.smartPairedPunctuation)",
            "  quick_date_time: \(n.quickDateTime)",
        ]
        if n.fuzzyPairs.isEmpty {
            lines.append("  fuzzy_pairs: []")
        } else {
            lines.append("  fuzzy_pairs:")
            for pair in n.fuzzyPairs {
                lines.append("    - \(pair)")
            }
        }
        lines.append("common_patch:")
        for (key, value) in commonPatchEntries(for: n, owned: []) {
            lines.append("  \(FuzzyPinyin.quoted(key)): \(value)")
        }
        let fuzzy = fuzzyPatchEntries(for: n)
        if fuzzy.isEmpty {
            lines.append("fuzzy_patch: {}")
        } else {
            lines.append("fuzzy_patch:")
            for (key, value) in fuzzy {
                lines.append("  \(FuzzyPinyin.quoted(key)): \(value)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Parses a `songyan_app_settings.yaml` document back into `SongyanPinyinSettings`, or `nil` when invalid.
    public static func parseSettingsYAML(_ text: String) -> SongyanPinyinSettings? {
        guard let root = (try? BoundedYAML.load(yaml: text)) as? [String: Any],
            let section = root["songyan_app_settings"] as? [String: Any]
        else { return nil }
        let scriptMode =
            (section["script_mode"] as? String).flatMap(SongyanPinyinSettings.ScriptMode.init(rawValue:))
            ?? .simplified
        let englishMixed = section["english_mixed"] as? Bool ?? true
        let emojiEnabled = section["emoji_enabled"] as? Bool ?? true
        let punctuationMode =
            (section["punctuation_mode"] as? String).flatMap(SongyanPinyinSettings.PunctuationMode.init(rawValue:))
            ?? .chineseFull
        let smartPaired = section["smart_paired_punctuation"] as? Bool ?? true
        let quickDateTime = section["quick_date_time"] as? Bool ?? true
        let fuzzyPairs = section["fuzzy_pairs"] as? [String] ?? []
        return SongyanPinyinSettings(
            fuzzyPairs: fuzzyPairs,
            scriptMode: scriptMode,
            englishMixed: englishMixed,
            emojiEnabled: emojiEnabled,
            punctuationMode: punctuationMode,
            smartPairedPunctuation: smartPaired,
            quickDateTime: quickDateTime
        ).normalized()
    }

    private static func patchEntries(
        for settings: SongyanPinyinSettings,
        schemaID: String,
        owned: Set<SongyanPinyinSettings.FeatureGroup>
    ) -> [(String, String)] {
        var entries: [(String, String)] = []
        if SongyanPinyinScheme.supportsAlphabeticFuzzy(schemaID), !owned.contains(.fuzzyPinyin) {
            entries += fuzzyPatchEntries(for: settings)
        }
        entries += commonPatchEntries(for: settings, owned: owned)
        return entries
    }

    private static func fuzzyPatchEntries(for settings: SongyanPinyinSettings) -> [(String, String)] {
        fuzzyRules(pairIDs: settings.fuzzyPairs).enumerated().map { index, rule in
            (SongyanPinyinPatchContract.fuzzyInsertKey(index), FuzzyPinyin.quoted(rule))
        }
    }

    private static func commonPatchEntries(
        for settings: SongyanPinyinSettings,
        owned: Set<SongyanPinyinSettings.FeatureGroup>
    ) -> [(String, String)] {
        var entries: [(String, String)] = []
        if !owned.contains(.scriptMode) {
            entries.append((SongyanPinyinPatchContract.scriptSwitchResetKey, String(settings.scriptMode.resetValue)))
            entries.append(
                (SongyanPinyinPatchContract.scriptOpenCCConfigKey, FuzzyPinyin.quoted(settings.scriptMode.openCCConfig))
            )
        }
        if !owned.contains(.englishMixed) {
            entries.append((SongyanPinyinPatchContract.englishMixedKey, settings.englishMixed ? "1" : "0"))
        }
        if !owned.contains(.emoji) {
            entries.append((SongyanPinyinPatchContract.emojiEnabledKey, settings.emojiEnabled ? "1" : "0"))
        }
        if !owned.contains(.punctuation) {
            entries.append(
                (SongyanPinyinPatchContract.punctuationASCIIKey, String(settings.punctuationMode.asciiPunctReset)))
            entries.append(
                (SongyanPinyinPatchContract.pairedPunctuationKey, settings.smartPairedPunctuation ? "true" : "false"))
        }
        if !owned.contains(.quickTriggers) {
            entries.append((SongyanPinyinPatchContract.quickDateTimeKey, settings.quickDateTime ? "true" : "false"))
        }
        return entries
    }
}
