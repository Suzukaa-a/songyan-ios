import Foundation

/// Detection gate and schema inventory for the dedicated `songyan-pinyin` scheme package
/// (Schema Settings Contract v1).
///
/// Non-`songyan-pinyin` packages (built-in `songyan_quanpin`, `rime-ice`, `rime-frost`, `wanxiang`,
/// etc.) must never match this gate so their existing UI and deployment remain unchanged.
public enum SongyanPinyinScheme {
    public static let packageID = "songyan-pinyin"
    public static let primarySchemaID = "songyan_pinyin"
    public static let primarySchemaFile = "songyan_pinyin.schema.yaml"
    public static let manifestFile = "manifest.yaml"
    public static let settingsFileName = "songyan_app_settings.yaml"
    static let spellingIndex = "dicts/songyan_spelling.syki"
    public static let contractVersion = 1

    /// Canonical input methods in `songyan-pinyin` (9-key & 14-key fold natively via CompactSchemaAdapter).
    public static let allSchemaIDs: [String] = [
        "songyan_pinyin",
        "songyan_flypy",
        "songyan_double_pinyin",
        "songyan_mspy",
        "songyan_jyutping",
    ]

    /// Schemas whose key layout supports broken-input neighbor typo repair inside `songyan_lm_filter`
    /// even without a `.sylm` model loaded.
    public static let typoRepairSchemaIDs: Set<String> = Set(allSchemaIDs)

    private static let allSchemaSet = Set(allSchemaIDs)

    /// True only when the scheme package explicitly includes the `songyan_pinyin` primary schema.
    public static func isSongyanPinyin(schemaIDs: some Collection<String>) -> Bool {
        schemaIDs.contains(primarySchemaID)
    }

    /// Source-tree detection for packages inspected before deployment: requires
    /// `songyan_pinyin.schema.yaml` declaring `schema/schema_id: songyan_pinyin`, and if
    /// `manifest.yaml` is present, requires `id: songyan-pinyin` and `schemaSettingsContractVersion: 1`.
    public static func isSongyanPinyin(sourceFiles: [String: Data]) -> Bool {
        guard let raw = sourceFiles[primarySchemaFile],
            raw.count <= RecipeResourceBudget.sourceFile,
            let text = String(data: raw, encoding: .utf8),
            let root = (try? BoundedYAML.load(yaml: text)) as? [String: Any],
            let schema = root["schema"] as? [String: Any],
            schema["schema_id"] as? String == primarySchemaID
        else { return false }

        guard let manifestRaw = sourceFiles[manifestFile] else { return true }
        guard manifestRaw.count <= RecipeResourceBudget.sourceFile,
            let manifestText = String(data: manifestRaw, encoding: .utf8),
            let manifest = (try? BoundedYAML.load(yaml: manifestText)) as? [String: Any],
            manifest["id"] as? String == packageID,
            manifest["schemaSettingsContractVersion"] as? Int == contractVersion
        else { return false }
        return true
    }

    /// Returns the canonical `songyan-pinyin` schemas present in `schemaIDs`,
    /// or an empty list when the package is not `songyan-pinyin`.
    public static func targetSchemaIDs(in schemaIDs: some Collection<String>) -> [String] {
        guard isSongyanPinyin(schemaIDs: schemaIDs) else { return [] }
        let present = Set(schemaIDs)
        return allSchemaIDs.filter { present.contains($0) }
    }

    public static func isKnownSchema(_ schemaID: String) -> Bool {
        allSchemaSet.contains(schemaID)
    }
}

/// Frozen keys and values of `songyan_app_settings.yaml` (Schema Settings Contract v1).
///
/// `librime` resolves `<user_data_dir>/songyan_app_settings.yaml` before the package default
/// via sub-node `__include` in `*.schema.yaml`, and THEN applies `<user_data_dir>/<schema_id>.custom.yaml`
/// on top — so the app writes ONLY `songyan_app_settings.yaml` and never modifies any `.custom.yaml`.
public enum SongyanPinyinPatchContract {
    public static let recipeName = "songyan-pinyin-settings"
    public static let settingsVersion = 1

    public static let keyVersion = "schema_settings_version"
    public static let keyScriptReset = "script_reset"
    public static let keyZhTwOpenCC = "zh_tw_opencc_config"
    public static let keyFullShapeReset = "full_shape_reset"
    public static let keyASCIIPunctReset = "ascii_punct_reset"
    public static let keyPunctHalfShape = "punct_half_shape"
    public static let keyEmojiReset = "emoji_reset"
    public static let keyEnTag = "en_tag"
    public static let keyEnInitialQuality = "en_initial_quality"
    public static let keyDateEnabled = "date_enabled"
    public static let keyFuzzyAlgebra = "fuzzy_algebra"
    public static let keyTranslatorPatch = "translator_patch"
    public static let keyDictionary = "dictionary"

    public static let dictionaryDefault = "songyan_pinyin"
    public static let dictionaryCantonese = "songyan_pinyin_yue"

    public static let openCCTWStandard = "s2tw.json"
    public static let openCCTWPhrases = "s2twp.json"

    public static let enTagEnabled = "abc"
    public static let enTagDisabled = "songyan_en_disabled"
    public static let enInitialQualityDefault = 1.2

    public static let fuzzyEmptyInclude = "songyan_algebra:/fuzzy_empty"

    public static let grammarEdgePenalty = -8.0
    public static let grammarNoModelEdgePenalty = -5.0
    public static let grammarMaxHomophones = 8
    public static let lmSentencePriorWeight = 0.25
}

/// User-configurable `songyan-pinyin` preferences serialized to `<user_data_dir>/songyan_app_settings.yaml`.
/// Never touches `<schema_id>.custom.yaml`.
public struct SongyanPinyinSettings: Equatable, Hashable, Codable, Sendable {
    public var scriptMode: ScriptMode
    public var taiwanPhrases: Bool
    public var fullShape: Bool
    public var englishMixed: Bool
    /// Default off (0) to keep zero OpenCC emoji overhead on the hot path until enabled.
    public var emojiEnabled: Bool
    public var punctuationMode: PunctuationMode
    public var pairedPunctuationStyle: PairedPunctuationStyle
    public var quickDateTime: Bool
    /// Three-tier on-device grammar + neural LM performance preset (iOS omits desktop/Android `aggressive`
    /// to stay safely under iOS keyboard extension Jetsam memory limits).
    public var performanceTier: PerformanceTier
    /// Whether next-word prediction from the neural LM is enabled when a model tier is active.
    public var neuralPrediction: Bool
    /// Optional Cantonese lexicon expansion (`dicts/songyan_yue.dict.yaml`) via `songyan_pinyin_yue`.
    public var cantoneseLexicon: Bool

    public static let `default` = SongyanPinyinSettings()

    public init(
        scriptMode: ScriptMode = .simplified,
        taiwanPhrases: Bool = false,
        fullShape: Bool = false,
        englishMixed: Bool = true,
        emojiEnabled: Bool = false,
        punctuationMode: PunctuationMode = .chineseFull,
        pairedPunctuationStyle: PairedPunctuationStyle = .paired,
        quickDateTime: Bool = true,
        performanceTier: PerformanceTier = .off,
        neuralPrediction: Bool = true,
        cantoneseLexicon: Bool = false
    ) {
        self.scriptMode = scriptMode
        self.taiwanPhrases = taiwanPhrases
        self.fullShape = fullShape
        self.englishMixed = englishMixed
        self.emojiEnabled = emojiEnabled
        self.punctuationMode = punctuationMode
        self.pairedPunctuationStyle = pairedPunctuationStyle
        self.quickDateTime = quickDateTime
        self.performanceTier = performanceTier
        self.neuralPrediction = neuralPrediction
        self.cantoneseLexicon = cantoneseLexicon
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scriptMode = try c.decodeIfPresent(ScriptMode.self, forKey: .scriptMode) ?? .simplified
        taiwanPhrases = try c.decodeIfPresent(Bool.self, forKey: .taiwanPhrases) ?? false
        fullShape = try c.decodeIfPresent(Bool.self, forKey: .fullShape) ?? false
        englishMixed = try c.decodeIfPresent(Bool.self, forKey: .englishMixed) ?? true
        emojiEnabled = try c.decodeIfPresent(Bool.self, forKey: .emojiEnabled) ?? false
        punctuationMode = try c.decodeIfPresent(PunctuationMode.self, forKey: .punctuationMode) ?? .chineseFull
        pairedPunctuationStyle =
            try c.decodeIfPresent(PairedPunctuationStyle.self, forKey: .pairedPunctuationStyle) ?? .paired
        quickDateTime = try c.decodeIfPresent(Bool.self, forKey: .quickDateTime) ?? true
        performanceTier = try c.decodeIfPresent(PerformanceTier.self, forKey: .performanceTier) ?? .off
        neuralPrediction = try c.decodeIfPresent(Bool.self, forKey: .neuralPrediction) ?? true
        cantoneseLexicon = try c.decodeIfPresent(Bool.self, forKey: .cantoneseLexicon) ?? false
    }

    /// iOS performance tiers for `songyan-pinyin`: `off` / `light` / `balance`.
    /// `light` and `balance` share `songyan_gram_12m.sygr` so switching between them never re-downloads it.
    public enum PerformanceTier: String, CaseIterable, Equatable, Hashable, Codable, Sendable, Identifiable {
        case off = "off"
        case light = "light"
        case balance = "balance"

        public struct RequiredModelFile: Equatable, Hashable, Sendable, Identifiable {
            public enum Kind: String, Equatable, Hashable, Sendable {
                case grammar
                case languageModel
                case languagePack
            }

            public let fileName: String
            public let kind: Kind
            public let url: URL
            public let approxBytes: Int64

            public var id: String { fileName }

            public init(fileName: String, kind: Kind, url: URL, approxBytes: Int64) {
                self.fileName = fileName
                self.kind = kind
                self.url = url
                self.approxBytes = approxBytes
            }
        }

        public static let modelBaseURL = URL(
            string: "https://huggingface.co/Suzukaa-a/songyan-lm/resolve/main/models/")!
        public static let grammar12mFileName = "songyan_gram_12m.sygr"
        public static let lm18mFileName = "songyan_lm_18m_q4.sylm"
        public static let lm30mFileName = "songyan_lm_30m_q4.sylm"
        public static let lm50mFileName = "songyan_lm_50m_q4.sylm"

        /// Historical v9 managed language model filenames so upgrading to v10 `.sybase`
        /// automatically recognizes and reclaims superseded managed files without touching
        /// user-imported custom models.
        public static let legacyManagedNeuralFileNames: Set<String> = [
            lm18mFileName.lowercased(),
            lm30mFileName.lowercased(),
            lm50mFileName.lowercased(),
        ]

        /// All known managed grammar model filenames (current and legacy).
        public static let knownManagedGrammarFileNames: Set<String> = {
            var names: Set<String> = [
                grammar12mFileName.lowercased(),
                "songyan_gram_6m.sygr",
                "songyan_gram_2m.sygr",
            ]
            for tier in allCases {
                for file in tier.requiredFiles where file.kind == .grammar {
                    names.insert(file.fileName.lowercased())
                }
            }
            return names
        }()

        /// All known managed base language model filenames (current tiers plus legacy v9 `.sylm`).
        public static let knownManagedNeuralFileNames: Set<String> = {
            var names = legacyManagedNeuralFileNames
            for tier in allCases {
                for file in tier.requiredFiles where file.kind == .languageModel {
                    names.insert(file.fileName.lowercased())
                }
            }
            return names
        }()

        /// All known managed language pack filenames (`.sypack`).
        public static let knownManagedPackFileNames: Set<String> = {
            var names = Set<String>()
            for tier in allCases {
                for file in tier.requiredFiles where file.kind == .languagePack {
                    names.insert(file.fileName.lowercased())
                }
            }
            return names
        }()

        /// Union of every managed grammar, language model, and language pack filename.
        public static let allKnownManagedFileNames: Set<String> =
            knownManagedGrammarFileNames
            .union(knownManagedNeuralFileNames)
            .union(knownManagedPackFileNames)

        public static func isManagedGrammarFileName(_ fileName: String) -> Bool {
            knownManagedGrammarFileNames.contains(fileName.lowercased())
        }

        public static func isManagedNeuralFileName(_ fileName: String) -> Bool {
            knownManagedNeuralFileNames.contains(fileName.lowercased())
        }

        public static func isManagedPackFileName(_ fileName: String) -> Bool {
            knownManagedPackFileNames.contains(fileName.lowercased())
        }

        public static func isManagedFileName(_ fileName: String) -> Bool {
            allKnownManagedFileNames.contains(fileName.lowercased())
        }

        public static let grammar12m = RequiredModelFile(
            fileName: grammar12mFileName,
            kind: .grammar,
            url: modelBaseURL.appendingPathComponent(grammar12mFileName),
            approxBytes: 187_000_000)

        public static let lm18m = RequiredModelFile(
            fileName: lm18mFileName,
            kind: .languageModel,
            url: modelBaseURL.appendingPathComponent(lm18mFileName),
            approxBytes: 11_000_000)

        public static let lm30m = RequiredModelFile(
            fileName: lm30mFileName,
            kind: .languageModel,
            url: modelBaseURL.appendingPathComponent(lm30mFileName),
            approxBytes: 18_000_000)

        public var id: String { rawValue }

        public var sliderIndex: Int {
            switch self {
            case .off: return 0
            case .light: return 1
            case .balance: return 2
            }
        }

        public static func fromSliderIndex(_ index: Int) -> PerformanceTier {
            switch index {
            case ..<1: return .off
            case 1: return .light
            default: return .balance
            }
        }

        public var grammarModelFileName: String? {
            switch self {
            case .off: return nil
            case .light, .balance: return Self.grammar12mFileName
            }
        }

        public var lmModelFileName: String? {
            switch self {
            case .off: return nil
            case .light: return Self.lm18mFileName
            case .balance: return Self.lm30mFileName
            }
        }

        public var tier3Enabled: Bool { self != .off }
        // Synchronous confidence-gated surgical Tier-3 (Mode 5a/5b, ~1.8 ms on 18M / ~3.1 ms on 30M):
        // candidates settle before display so top-1 never mutates under the user's thumb.
        public var tier3OnDemand: Bool { false }

        public var requiredFiles: [RequiredModelFile] {
            switch self {
            case .off: return []
            case .light: return [Self.grammar12m, Self.lm18m]
            case .balance: return [Self.grammar12m, Self.lm30m]
            }
        }

        public var packFileNames: [String] {
            requiredFiles.filter { $0.kind == .languagePack }.map(\.fileName)
        }

        public func requiredFileNames(for kind: RequiredModelFile.Kind) -> Set<String> {
            Set(requiredFiles.filter { $0.kind == kind }.map { $0.fileName.lowercased() })
        }

        /// Managed neural model filenames that are not required by this tier and may be reclaimed.
        public var supersededManagedNeuralFileNames: Set<String> {
            Self.knownManagedNeuralFileNames.subtracting(requiredFileNames(for: .languageModel))
        }

        /// True when a user on a non-`.off` tier is still running a superseded managed file
        /// (for example, a legacy v9 `.sylm` after the tier switched to a v10 `.sybase`) or
        /// is missing a managed language pack required by this tier.
        public func hasManagedUpgradePending(
            activeModelName: String?,
            installedPackNames: some Collection<String> = []
        ) -> Bool {
            guard self != .off else { return false }
            return Self.hasManagedUpgradePending(
                activeModelName: activeModelName,
                targetModelFileName: lmModelFileName,
                requiredPackFileNames: packFileNames,
                installedPackNames: installedPackNames)
        }

        public static func hasManagedUpgradePending(
            activeModelName: String?,
            targetModelFileName: String?,
            requiredPackFileNames: [String],
            installedPackNames: some Collection<String>
        ) -> Bool {
            if let target = targetModelFileName {
                let targetLower = target.lowercased()
                if let active = activeModelName?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !active.isEmpty
                {
                    let activeLower = active.lowercased()
                    if activeLower != targetLower && isManagedNeuralFileName(activeLower) {
                        return true
                    }
                } else {
                    return true
                }
            }
            if !requiredPackFileNames.isEmpty {
                let installedLower = Set(installedPackNames.map { $0.lowercased() })
                if requiredPackFileNames.contains(where: { !installedLower.contains($0.lowercased()) }) {
                    return true
                }
            }
            return false
        }
    }

    /// Output script conversion mode matching `script_reset` (0/1/2/3) in Contract v1.
    public enum ScriptMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable, Identifiable {
        case simplified = "simplified"
        case traditional = "traditional"
        case traditionalTW = "traditional_tw"
        case traditionalHK = "traditional_hk"

        public var id: String { rawValue }

        public var resetValue: Int {
            switch self {
            case .simplified: return 0
            case .traditional: return 1
            case .traditionalTW: return 2
            case .traditionalHK: return 3
            }
        }

        public static func fromResetValue(_ value: Int?) -> ScriptMode? {
            allCases.first { $0.resetValue == value }
        }
    }

    public enum PunctuationMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable, Identifiable {
        case chineseFull = "chinese_full"
        case englishHalf = "english_half"

        public var id: String { rawValue }

        public var asciiPunctReset: Int {
            self == .chineseFull ? 0 : 1
        }

        public static func fromResetValue(_ value: Int?) -> PunctuationMode? {
            allCases.first { $0.asciiPunctReset == value }
        }
    }

    /// Half-shape paired punctuation preset (`punct_half_shape/__include`).
    public enum PairedPunctuationStyle: String, CaseIterable, Equatable, Hashable, Codable, Sendable, Identifiable {
        case paired = "paired"
        case corner = "corner"
        case standard = "standard"

        public var id: String { rawValue }

        public var includeRef: String {
            switch self {
            case .paired: return "songyan_symbols:/half_shape_paired"
            case .corner: return "songyan_symbols:/half_shape_corner"
            case .standard: return "songyan_symbols:/half_shape_standard"
            }
        }

        public static func fromIncludeRef(_ ref: String?) -> PairedPunctuationStyle? {
            allCases.first { $0.includeRef == ref }
        }
    }

    /// Independent feature groups for read-only `.custom.yaml` override awareness in the UI.
    public enum FeatureGroup: String, CaseIterable, Equatable, Hashable, Sendable {
        case scriptMode
        case englishMixed
        case emoji
        case punctuation
        case quickTriggers
        case cantoneseLexicon
    }

    public var zhTwOpenCCConfig: String {
        taiwanPhrases ? SongyanPinyinPatchContract.openCCTWPhrases : SongyanPinyinPatchContract.openCCTWStandard
    }

    public func normalized() -> SongyanPinyinSettings {
        self
    }

    public var isDefault: Bool {
        normalized() == .default
    }
}

/// Renders and parses `<user_data_dir>/songyan_app_settings.yaml` (Contract v1) and inspects
/// `<schema_id>.custom.yaml` read-only for UI override awareness.
///
/// Non-destructive guarantees:
/// 1. The app NEVER writes to, reformats, or modifies `<schema_id>.custom.yaml`.
/// 2. The generated `DeclarativeRecipe` installs ONLY `songyan_app_settings.yaml` with no `patch_files`,
///    so `librime` compiles `package defaults -> songyan_app_settings.yaml -> <schema_id>.custom.yaml`.
public enum SongyanPinyinPatch {
    /// Read-only inspection of a user's `<schema_id>.custom.yaml` to detect which feature groups
    /// the user explicitly overrides. Because `librime` always applies `.custom.yaml` after
    /// `songyan_app_settings.yaml`, the UI informs the user rather than claiming to override it.
    public static func userOwnedFeatures(
        customYAML: Data?
    ) -> Set<SongyanPinyinSettings.FeatureGroup> {
        guard let customYAML else { return [] }
        guard let text = String(data: customYAML, encoding: .utf8) else {
            return Set(SongyanPinyinSettings.FeatureGroup.allCases)
        }
        var owned = Set<SongyanPinyinSettings.FeatureGroup>()
        for line in text.components(separatedBy: "\n") {
            let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            classifyUserOwnedLine(content, into: &owned)
        }
        return owned
    }

    private static func classifyUserOwnedLine(
        _ content: some StringProtocol,
        into out: inout Set<SongyanPinyinSettings.FeatureGroup>
    ) {
        guard let key = extractYAMLKey(content) else { return }
        if key == SongyanPinyinPatchContract.keyScriptReset
            || key == SongyanPinyinPatchContract.keyZhTwOpenCC
            || key == "switches/@0/reset"
            || key == "zht" || key.hasPrefix("zht/")
            || key == "zh_tw" || key.hasPrefix("zh_tw/")
            || key == "zh_hk" || key.hasPrefix("zh_hk/")
            || key == "simplification" || key.hasPrefix("simplification/")
            || key == "traditionalization" || key.hasPrefix("traditionalization/")
        {
            out.insert(.scriptMode)
        } else if key == SongyanPinyinPatchContract.keyEnTag
            || key == SongyanPinyinPatchContract.keyEnInitialQuality
            || key == "songyan_en" || key.hasPrefix("songyan_en/")
        {
            out.insert(.englishMixed)
        } else if key == SongyanPinyinPatchContract.keyEmojiReset
            || key == "emoji" || key.hasPrefix("emoji/")
            || key == "songyan_emoji" || key.hasPrefix("songyan_emoji/")
        {
            out.insert(.emoji)
        } else if key == SongyanPinyinPatchContract.keyFullShapeReset
            || key == SongyanPinyinPatchContract.keyASCIIPunctReset
            || key == SongyanPinyinPatchContract.keyPunctHalfShape
            || key.hasPrefix("\(SongyanPinyinPatchContract.keyPunctHalfShape)/")
            || key == "punctuator" || key.hasPrefix("punctuator/")
        {
            out.insert(.punctuation)
        } else if key == SongyanPinyinPatchContract.keyDateEnabled
            || key == "songyan_date" || key.hasPrefix("songyan_date/")
        {
            out.insert(.quickTriggers)
        } else if key == SongyanPinyinPatchContract.keyTranslatorPatch
            || key.hasPrefix("\(SongyanPinyinPatchContract.keyTranslatorPatch)/")
            || key == "translator/dictionary"
        {
            out.insert(.cantoneseLexicon)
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

    /// Builds a declarative recipe that installs `songyan_app_settings.yaml` (and optionally a
    /// verified `.sygr` grammar model file) without modifying any `<schema_id>.custom.yaml` file.
    /// Returns `nil` when `schemaIDs` is not `songyan-pinyin`.
    public static func makeRecipe(
        schemaIDs: some Collection<String>,
        installGrammarFileName: String? = nil
    ) throws -> DeclarativeRecipe? {
        guard SongyanPinyinScheme.isSongyanPinyin(schemaIDs: schemaIDs) else { return nil }
        var lines = [
            "recipe:",
            "  Rx: \(SongyanPinyinPatchContract.recipeName)",
            "  description: Songyan Pinyin settings",
            "install_files:",
            "  - \(SongyanPinyinScheme.settingsFileName)",
        ]
        if let grammarFile = installGrammarFileName {
            guard GrammarModelRecipe.validModelPath(grammarFile), grammarFile.hasSuffix(".sygr") else {
                throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.pathUnsupported"))
            }
            lines.append("  - \(grammarFile)")
        }
        return try DeclarativeRecipe(
            path: SongyanPinyinPatchContract.recipeName + ".recipe.yaml",
            source: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// Wires `songyan_lm_filter` into `songyan_pinyin.custom.yaml` and `songyan_flypy.custom.yaml`
    /// on import using the same managed `# Rx:` block that `NeuralLanguageModelRecipe` owns, so
    /// broken-input typo repair works out of the box even before a `.sylm` tier is enabled.
    public static func wiringDefaultTypoRepairFilter(
        in prepared: PreparedSchemeImport
    ) throws -> PreparedSchemeImport {
        guard SongyanPinyinScheme.isSongyanPinyin(schemaIDs: prepared.schemaIDs) else { return prepared }
        let targets = prepared.schemaIDs.filter { SongyanPinyinScheme.typoRepairSchemaIDs.contains($0) }.sorted()
        guard !targets.isEmpty else { return prepared }
        let rx = "\(prepared.declaration.id):\(NeuralLanguageModelRecipe.recipeName):"
        let body =
            "  - patch/+:\n"
            + "      engine/filters/@after last: songyan_lm_filter\n"
            + "      songyan_lm/prediction: false\n"
        var patched: [String: Data] = [:]
        for schemaID in targets {
            let customPath = "\(schemaID).custom.yaml"
            let existing = prepared.preparedBytes(for: customPath).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if existing.contains("# Rx: \(rx)") || existing.contains("songyan_lm_filter") {
                continue
            }
            let merged = try RecipePlanSupport.patch(existing, body: body, rx: rx)
            patched[customPath] = Data(merged.utf8)
        }
        guard !patched.isEmpty else { return prepared }
        return try prepared.carryingFiles(patched)
    }

    /// Renders `<user_data_dir>/songyan_app_settings.yaml` matching Schema Settings Contract v1 verbatim.
    public static func renderSettingsYAML(_ settings: SongyanPinyinSettings) -> String {
        let n = settings.normalized()
        let enTag =
            n.englishMixed
            ? SongyanPinyinPatchContract.enTagEnabled
            : SongyanPinyinPatchContract.enTagDisabled
        var lines = [
            "# Songyan Pinyin App-Managed Settings — Schema Settings Contract v1",
            "# Managed by Songyan app. Hand-edited <schema_id>.custom.yaml files are never modified.",
            "\(SongyanPinyinPatchContract.keyVersion): \(SongyanPinyinPatchContract.settingsVersion)",
            "\(SongyanPinyinPatchContract.keyScriptReset): \(n.scriptMode.resetValue)",
            "\(SongyanPinyinPatchContract.keyZhTwOpenCC): \(n.zhTwOpenCCConfig)",
            "\(SongyanPinyinPatchContract.keyFullShapeReset): \(n.fullShape ? 1 : 0)",
            "\(SongyanPinyinPatchContract.keyASCIIPunctReset): \(n.punctuationMode.asciiPunctReset)",
            "\(SongyanPinyinPatchContract.keyPunctHalfShape):",
            "  __include: \(n.pairedPunctuationStyle.includeRef)",
            "\(SongyanPinyinPatchContract.keyEmojiReset): \(n.emojiEnabled ? 1 : 0)",
            "\(SongyanPinyinPatchContract.keyEnTag): \(enTag)",
            "\(SongyanPinyinPatchContract.keyEnInitialQuality): \(SongyanPinyinPatchContract.enInitialQualityDefault)",
            "\(SongyanPinyinPatchContract.keyDateEnabled): \(n.quickDateTime ? "true" : "false")",
            "\(SongyanPinyinPatchContract.keyFuzzyAlgebra):",
            "  __include: \(SongyanPinyinPatchContract.fuzzyEmptyInclude)",
            "  __patch: []",
        ]
        let tier = n.performanceTier
        let grammarModelValue = tier.grammarModelFileName ?? "\"\""
        let lmModelValue = tier.lmModelFileName ?? "\"\""
        lines += [
            "songyan_grammar:",
            "  model: \(grammarModelValue)",
            "  edge_penalty: \(SongyanPinyinPatchContract.grammarEdgePenalty)",
            "  no_model_edge_penalty: \(SongyanPinyinPatchContract.grammarNoModelEdgePenalty)",
            "  max_homophones: \(SongyanPinyinPatchContract.grammarMaxHomophones)",
            "songyan_lm:",
            "  model: \(lmModelValue)",
            "  sentence_prior_weight: \(SongyanPinyinPatchContract.lmSentencePriorWeight)",
            "  tier3: \(tier.tier3Enabled ? "true" : "false")",
            "  tier3_on_demand: \(tier.tier3OnDemand ? "true" : "false")",
        ]
        if n.cantoneseLexicon {
            lines += [
                "\(SongyanPinyinPatchContract.keyTranslatorPatch):",
                "  \(SongyanPinyinPatchContract.keyDictionary): \(SongyanPinyinPatchContract.dictionaryCantonese)",
            ]
        } else {
            lines.append("\(SongyanPinyinPatchContract.keyTranslatorPatch): {}")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Parses a Contract v1 `songyan_app_settings.yaml` document back into `SongyanPinyinSettings`.
    public static func parseSettingsYAML(_ text: String) -> SongyanPinyinSettings? {
        guard let root = (try? BoundedYAML.load(yaml: text)) as? [String: Any],
            let version = root[SongyanPinyinPatchContract.keyVersion] as? Int,
            version == SongyanPinyinPatchContract.settingsVersion
        else { return nil }
        let scriptMode =
            SongyanPinyinSettings.ScriptMode.fromResetValue(root[SongyanPinyinPatchContract.keyScriptReset] as? Int)
            ?? .simplified
        let taiwanPhrases =
            (root[SongyanPinyinPatchContract.keyZhTwOpenCC] as? String) == SongyanPinyinPatchContract.openCCTWPhrases
        let fullShape = (root[SongyanPinyinPatchContract.keyFullShapeReset] as? Int ?? 0) != 0
        let punctuationMode =
            SongyanPinyinSettings.PunctuationMode.fromResetValue(
                root[SongyanPinyinPatchContract.keyASCIIPunctReset] as? Int)
            ?? .chineseFull
        let punctInclude =
            (root[SongyanPinyinPatchContract.keyPunctHalfShape] as? [String: Any])?["__include"] as? String
        let pairedStyle =
            SongyanPinyinSettings.PairedPunctuationStyle.fromIncludeRef(punctInclude)
            ?? .paired
        let emojiEnabled = (root[SongyanPinyinPatchContract.keyEmojiReset] as? Int ?? 0) != 0
        let englishMixed =
            (root[SongyanPinyinPatchContract.keyEnTag] as? String) != SongyanPinyinPatchContract.enTagDisabled
        let quickDateTime = root[SongyanPinyinPatchContract.keyDateEnabled] as? Bool ?? true
        let grammarMap = root["songyan_grammar"] as? [String: Any]
        let lmMap = root["songyan_lm"] as? [String: Any]
        let grammarModel = (grammarMap?["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lmModel = (lmMap?["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tier3 = lmMap?["tier3"] as? Bool ?? false
        let performanceTier: SongyanPinyinSettings.PerformanceTier
        if lmModel == SongyanPinyinSettings.PerformanceTier.lm30mFileName {
            performanceTier = .balance
        } else if lmModel == SongyanPinyinSettings.PerformanceTier.lm18mFileName {
            performanceTier = .light
        } else if tier3 {
            performanceTier = .balance
        } else if !lmModel.isEmpty || !grammarModel.isEmpty {
            performanceTier = .light
        } else {
            performanceTier = .off
        }
        let translatorPatch = root[SongyanPinyinPatchContract.keyTranslatorPatch] as? [String: Any]
        let cantoneseLexicon =
            (translatorPatch?[SongyanPinyinPatchContract.keyDictionary] as? String)
            == SongyanPinyinPatchContract.dictionaryCantonese
        return SongyanPinyinSettings(
            scriptMode: scriptMode,
            taiwanPhrases: taiwanPhrases,
            fullShape: fullShape,
            englishMixed: englishMixed,
            emojiEnabled: emojiEnabled,
            punctuationMode: punctuationMode,
            pairedPunctuationStyle: pairedStyle,
            quickDateTime: quickDateTime,
            performanceTier: performanceTier,
            cantoneseLexicon: cantoneseLexicon
        ).normalized()
    }
}
