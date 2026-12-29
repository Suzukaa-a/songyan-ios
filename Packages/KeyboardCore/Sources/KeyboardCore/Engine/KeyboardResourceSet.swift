import Foundation

// MARK: - Keyboard resource set (directories + exact layout-to-schema mapping)
//
// A Rime engine resource = shared directory (schemes/dictionaries, read-only) + user
// directory (build/userdb, writable) + an independent schema selection and optional
// logical-code association. The physical layout is not decided by the resource brand;
// compact keyboards report their specific encoding needs via incompatibilityReason and
// the scheme's algebra is never rewritten automatically.

/// Declares a resource set: the available layouts and the exact schemaID for each layout.
public struct KeyboardResourceSet: Equatable, Sendable {
    /// A runnable pair in this resource source. schemaID is the user-visible enabled schema;
    /// engineSchemaID can be its explicitly installed, validated encoding companion.
    public struct Combination: Equatable, Sendable, Identifiable {
        public let schemaID: String
        public let engineSchemaID: String
        public let layout: KeyboardLayoutKind
        public let name: String
        public var id: String { schemaID + ":" + layout.rawValue }
        public init(schemaID: String, engineSchemaID: String, layout: KeyboardLayoutKind, name: String) {
            self.schemaID = schemaID
            self.engineSchemaID = engineSchemaID
            self.layout = layout
            self.name = name
        }
    }
    public var availableCombinations: [Combination] {
        var result: [Combination] = []
        let auxiliarySchemaIDs = Set(englishCandidateRoutes.map(\.candidateSchemaID))
        var seenSources = Set<String>()
        let enabled =
            (schemas.isEmpty
            ? layoutEntries.map(\.schemaID).filter { seenSources.insert($0).inserted } : schemas.map(\.id))
            .filter { !auxiliarySchemaIDs.contains($0) }
        for source in enabled {
            // The user-visible name accepts only the human name declared by the resource; an
            // empty name or `name == id` stays empty so the upper layer falls back to the
            // layout name and never shows an arbitrary schema/source ID as display copy.
            // The bundled built-in set carries no descriptors; its schemes still have product names.
            let sourceName =
                schemas.first { $0.id == source }?.humanReadableName
                ?? BuiltinTemplateSchemas.localizedName(for: source) ?? ""
            let family = family(ofSource: source)
            for layout in KeyboardLayoutKind.allCases {
                // A folded shape only runs schemes that keep today's behaviour; an author declaration,
                // generated adapter or published entry never overrides the family rule.
                guard InputLayoutPolicy.allows(kind: layout, family: family) else { continue }
                // Only a scheme spelled syllable by syllable folds; a shape code folded into keys
                // means nothing to its speller.
                if layout != .qwerty26, schemas.first(where: { $0.id == source })?.profile?.allowsFolding == false {
                    continue
                }
                // When non-nil, only combinations explicitly added in the manifest are visible,
                // and only structurally runnable ones appear (a compact layout must have a
                // generated adapter or an author binding; never fall back to the source's 26-key).
                // Implicit alphabet inference for 26-key is also turned off (not added = not offered).
                guard
                    let route = Self.engineRoute(
                        source: source, layout: layout, adapters: encodingAdapters, bindings: layoutEntries,
                        folds: folds) ?? publishedOwnGrouping(source: source, layout: layout)
                else { continue }
                if let published = publishedKeyboards {
                    guard published.contains(where: { $0.schemaID == source && $0.layout == layout }) else { continue }
                    // A published item represents the source input method; the generated
                    // adapter's internal schema name is not a second user-facing input method
                    // name. Always use the source's human name (may be empty).
                    result.append(
                        .init(
                            schemaID: source, engineSchemaID: route.schemaID(source: source), layout: layout,
                            name: sourceName))
                    continue
                }
                switch route {
                case .adapter(let adapter):
                    result.append(
                        .init(
                            schemaID: source, engineSchemaID: adapter.schemaID, layout: layout,
                            name: adapter.schemaName
                                ?? String(
                                    format: String(localized: "core.adapter.displayName", bundle: .module),
                                    sourceName, layout.userTitle)))
                case .bound:
                    result.append(.init(schemaID: source, engineSchemaID: source, layout: layout, name: sourceName))
                case .plain:
                    // Unbound 26-key is only inferred for a letter-typed source of an independent selection.
                    guard selectedSchemaID != nil || layoutEntries.isEmpty,
                        let alphabet = schemas.first(where: { $0.id == source })?.alphabet,
                        alphabet.isEmpty || !Set(alphabet).intersection(Set("abcdefghijklmnopqrstuvwxyz")).isEmpty
                    else { continue }
                    result.append(.init(schemaID: source, engineSchemaID: source, layout: layout, name: sourceName))
                }
            }
        }
        return result
    }

    /// A published keyboard whose layout groups its codes its own way, while this set does not know
    /// which layout is drawn yet (`folds` names none for `layout`): its companion still makes the
    /// keyboard listed. The keyboard sets the drawn grouping before it types (`InputSession.useFolds`).
    private func publishedOwnGrouping(source: String, layout: KeyboardLayoutKind) -> EngineRoute? {
        guard publishedKeyboards != nil, folds[layout] == nil, !folds.keys.contains(layout) else { return nil }
        return encodingAdapters.first { $0.sourceSchemaID == source && $0.layout == layout && $0.fold != nil }
            .map(EngineRoute.adapter)
    }

    /// How a (source, layout) pair reaches the engine.
    enum EngineRoute: Equatable {
        /// A generated or registered companion runs in place of the source.
        case adapter(EncodingAdapter)
        /// An author binding declares the source itself serves the layout.
        case bound
        /// 26-key runs the source as-is.
        case plain

        func schemaID(source: String) -> String {
            if case .adapter(let adapter) = self { return adapter.schemaID }
            return source
        }
    }

    static func engineRoute(
        source: String, layout: KeyboardLayoutKind, adapters: [EncodingAdapter], bindings: [LayoutEntry],
        folds: [KeyboardLayoutKind: CompactFold?] = [:]
    ) -> EngineRoute? {
        if let drawn = folds[layout] {
            // A drawn layout of its own runs only on the companion of its grouping; one that does not
            // fold runs on none. The bundled companion would read its keys as other letters.
            guard let fold = drawn else { return nil }
            let own = fold.isBuiltin ? nil : fold.id
            if let adapter = adapters.first(where: {
                $0.sourceSchemaID == source && $0.layout == layout && $0.fold == own
            }) {
                return .adapter(adapter)
            }
            if !fold.isBuiltin { return nil }
        } else if let adapter = adapters.first(where: {
            $0.sourceSchemaID == source && $0.layout == layout && $0.fold == nil
        }) {
            return .adapter(adapter)
        }
        if bindings.contains(where: { $0.schemaID == source && $0.layout == layout }) { return .bound }
        // A compact layout never runs the 26-key source: its codes would be folded letters the source cannot read.
        return layout.requiresSpellingDisplay ? nil : .plain
    }

    /// The engine schema that runs `source` on `layout`, or nil when the layout cannot run it.
    /// The one resolver for every caller; no disk I/O.
    public static func engineSchemaID(
        source: String, layout: KeyboardLayoutKind, adapters: [EncodingAdapter], bindings: [LayoutEntry]
    ) -> String? {
        engineRoute(source: source, layout: layout, adapters: adapters, bindings: bindings)?.schemaID(source: source)
    }

    /// The engine schema that runs `source` on `layout` in this resource set; see the static form.
    public func engineSchemaID(source: String, layout: KeyboardLayoutKind) -> String? {
        guard InputLayoutPolicy.allows(kind: layout, family: family(ofSource: sourceSchemaID(source))) else {
            return nil
        }
        return Self.engineRoute(
            source: source, layout: layout, adapters: encodingAdapters, bindings: layoutEntries, folds: folds
        )?.schemaID(source: source)
    }

    /// Family of an enabled source (descriptor alphabet when known, the ID only otherwise).
    func family(ofSource source: String) -> InputSchemeFamily {
        familyBySource[source] ?? InputLayoutPolicy.family(schemaID: source)
    }

    /// Whether a published keyboard is actually runnable in this snapshot: the structured
    /// engine schema exists and its compiled output really exists in the build directory.
    /// For one-shot filtering only (`restricted`), not the `body` hot path.
    func isPublishedKeyboardRunnable(_ keyboard: PublishedKeyboard, build: URL) -> Bool {
        let enabled = schemas.isEmpty ? Set(layoutEntries.map(\.schemaID)) : Set(schemas.map(\.id))
        guard enabled.contains(keyboard.schemaID),
            let engine = engineSchemaID(source: keyboard.schemaID, layout: keyboard.layout)
                ?? publishedOwnGrouping(source: keyboard.schemaID, layout: keyboard.layout)?.schemaID(
                    source: keyboard.schemaID)
        else {
            return false
        }
        return FileManager.default.fileExists(atPath: build.appendingPathComponent(engine + ".schema.yaml").path)
    }

    /// Returns only routes whose owner is in this published roster and whose auxiliary
    /// schema is independently enabled and compiled in the same immutable generation.
    public func runnableEnglishCandidateRoutes(forPublished published: [PublishedKeyboard]) -> [EnglishCandidateRoute] {
        guard publicationGeneration?.isEmpty == false else { return [] }
        guard let build = prebuiltDirectory, let roster = publishedKeyboards else { return [] }
        let storedOwners = Set(roster)
        let requestedOwners = Set(published).intersection(storedOwners)
        // An owner with two different targets is ambiguous: only that owner fails closed.
        var routeCounts: [PublishedKeyboard: Int] = [:]
        for route in englishCandidateRoutes { routeCounts[route.owner, default: 0] += 1 }
        let enabled = Set(schemas.map(\.id))
        return englishCandidateRoutes.filter { route in
            let target = route.candidateSchemaID
            guard routeCounts[route.owner] == 1,
                route.owner.schemaID != target,
                selectedSchemaID != target,
                !roster.contains(where: { $0.schemaID == target }),
                requestedOwners.contains(route.owner),
                isPublishedKeyboardRunnable(route.owner, build: build),
                enabled.contains(target),
                !target.isEmpty,
                !target.contains("/"),
                target != ".",
                !target.contains("..")
            else { return false }
            let targetFile = build.appendingPathComponent(target + ".schema.yaml")
            return FileManager.default.fileExists(
                atPath: targetFile.path)
        }
    }

    public func combination(layout: KeyboardLayoutKind, preferredSchemaID: String? = nil) -> Combination? {
        let pairs = availableCombinations.filter { $0.layout == layout }
        return pairs.first { $0.schemaID == (preferredSchemaID ?? selectedSchemaID) } ?? pairs.first
    }
    public struct EncodingAdapter: Codable, Equatable, Sendable {
        public let sourceSchemaID: String
        public let schemaID: String
        public let layout: KeyboardLayoutKind
        public let schemaName: String?
        /// The `CompactFold.id` of a layout's own grouping; nil for the bundled fold of `layout`.
        public let fold: String?
        /// That grouping's mapping (`CompactFold.encoded`), so a later rebuild makes the same companion.
        public let foldMap: String?
        public init(
            sourceSchemaID: String, schemaID: String, layout: KeyboardLayoutKind, schemaName: String? = nil,
            fold: CompactFold? = nil
        ) {
            self.sourceSchemaID = sourceSchemaID
            self.schemaID = schemaID
            self.layout = layout
            self.schemaName = schemaName
            let own = fold.flatMap { $0.isBuiltin ? nil : $0 }
            self.fold = own?.id
            self.foldMap = own?.encoded
        }

        /// The fold this companion was made for; nil when its own grouping no longer reads back.
        public var compactFold: CompactFold? {
            guard fold != nil else { return layout.compactFold }
            return foldMap.flatMap { CompactFold.decode(kind: layout, encoded: $0) }.flatMap {
                $0.id == fold ? $0 : nil
            }
        }
    }
    public let encodingAdapters: [EncodingAdapter]
    /// The folds of the layouts the keyboard draws, by layout, where the drawn layout is not the
    /// bundled one. Such a layout runs only on the companion generated for its own grouping, never on
    /// the bundled one, whose keys would mean other letters; a nil fold is a drawn layout whose codes
    /// do not fold cleanly, which runs on no companion at all. Set by the keyboard, which reads the
    /// layouts; derived sets keep it.
    public private(set) var folds: [KeyboardLayoutKind: CompactFold?] = [:]

    /// The fold `layout` types with here: its drawn layout's own, else the bundled one.
    public func foldFor(_ layout: KeyboardLayoutKind) -> CompactFold? {
        if let drawn = folds[layout] { return drawn }
        return layout.compactFold
    }

    /// This set with the keyboard's drawn layouts running on `folds`.
    public func withFolds(_ folds: [KeyboardLayoutKind: CompactFold?]) -> KeyboardResourceSet {
        var copy = self
        copy.folds = folds
        return copy
    }
    /// Source schemes appear once. Generated keyboard companions remain diagnostics.
    public var inputSchemeChoices: [KeyboardSchemaDescriptor] {
        let companionIDs = Set(encodingAdapters.filter { $0.schemaID != $0.sourceSchemaID }.map(\.schemaID))
            .union(englishCandidateRoutes.map(\.candidateSchemaID))
        return schemas.filter { !companionIDs.contains($0.id) }
    }
    public func keyboardChoices(for schemaID: String) -> [Combination] {
        availableCombinations.filter { $0.schemaID == sourceSchemaID(schemaID) }
    }
    /// Registry of generated companions, written beside the compiled schemas in a build directory.
    public static let adapterRegistryFileName = "keyboard-adapters.json"
    public static func readEncodingAdapters(build: URL) -> [EncodingAdapter] {
        guard let data = try? Data(contentsOf: build.appendingPathComponent(adapterRegistryFileName)),
            data.count < 1_000_000
        else { return [] }
        return (try? JSONDecoder().decode([EncodingAdapter].self, from: data)) ?? []
    }
    public func sourceSchemaID(_ engineID: String) -> String {
        encodingAdapters.first { $0.schemaID == engineID }?.sourceSchemaID ?? engineID
    }
    public struct LayoutEntry: Codable, Equatable, Sendable, Identifiable {
        /// Physical keyboard layout.
        public let layout: KeyboardLayoutKind
        /// The engine schema id this layout maps to in this resource set (exact value, e.g. "rime_ice").
        public let schemaID: String

        public var id: String { schemaID + ":" + layout.rawValue }

        public init(layout: KeyboardLayoutKind, schemaID: String) {
            self.layout = layout
            self.schemaID = schemaID
        }
    }

    /// Stable resource set identifier (e.g. "builtin", "user-pinyin", an installed package id).
    public let id: String
    /// Display name (for the UI; not a unique key).
    public let name: String
    /// Rime shared directory (default.yaml, *.schema.yaml, dictionaries; read-only for the engine).
    public let sharedDirectory: URL
    /// Writable user directory (build/, *.userdb/, sync/).
    public let userDirectory: URL
    /// Read-only compiled resource directory (the AppGroup shared recipe's published output).
    /// Non-nil = prebuilt launch: skips deploy/maintenance, and a schema or version mismatch
    /// fails the launch explicitly, never falling back to a full deploy;
    /// learning data is still written to `userDirectory`. nil = normal launch (first-time dictionary deploy).
    public let prebuiltDirectory: URL?
    /// Available layouts and exact schemaIDs (order is the suggested UI display order).
    public let layoutEntries: [LayoutEntry]
    public let schemas: [KeyboardSchemaDescriptor]
    public let selectedSchemaID: String?
    public let preferredLayout: KeyboardLayoutKind?
    /// The physical board the selected keyboard types on (see `PublishedKeyboard.board`); nil = from the pairing.
    public let preferredBoard: String?
    /// Used for the "same source, same revision" check when the Host overlays a publication selection; nil never passes by default.
    public let sourceRevision: String?
    /// App Group publication generation carried by the authoritative Snapshot.
    /// Nil means this resource is builtin/unpublished; callers must never infer it
    /// from a filesystem path spelling.
    public let publicationGeneration: String?
    /// Added keyboard manifest (publication unit = input method x layout). nil = unrestricted
    /// (built-in / typing-trial path, keeping the historical capability inference); an
    /// empty array = explicitly no keyboards added (the extension offers no combinations).
    public let publishedKeyboards: [PublishedKeyboard]?
    /// Declared auxiliary routes; dispatch must use the generation-validated route accessor below.
    public let englishCandidateRoutes: [EnglishCandidateRoute]
    /// Scheme family per enabled source, resolved once when the snapshot is built (the descriptor
    /// alphabet when known, the ID only otherwise). Never resolved on the key path.
    private let familyBySource: [String: InputSchemeFamily]
    public var usesIndependentSelection: Bool {
        selectedSchemaID != nil || !schemas.isEmpty || !encodingAdapters.isEmpty
    }

    public init(
        id: String, name: String, sharedDirectory: URL, userDirectory: URL,
        layoutEntries: [LayoutEntry], prebuiltDirectory: URL? = nil,
        schemas: [KeyboardSchemaDescriptor] = [], selectedSchemaID: String? = nil,
        preferredLayout: KeyboardLayoutKind? = nil, preferredBoard: String? = nil,
        sourceRevision: String? = nil,
        publicationGeneration: String? = nil, publishedKeyboards: [PublishedKeyboard]? = nil,
        englishCandidateRoutes: [EnglishCandidateRoute] = []
    ) {
        self.init(
            id: id, name: name, sharedDirectory: sharedDirectory, userDirectory: userDirectory,
            layoutEntries: layoutEntries, prebuiltDirectory: prebuiltDirectory, schemas: schemas,
            selectedSchemaID: selectedSchemaID, preferredLayout: preferredLayout,
            preferredBoard: preferredBoard,
            sourceRevision: sourceRevision, publicationGeneration: publicationGeneration,
            publishedKeyboards: publishedKeyboards,
            englishCandidateRoutes: englishCandidateRoutes,
            encodingAdapters: Self.readEncodingAdapters(
                build: prebuiltDirectory ?? userDirectory.appendingPathComponent("build")))
    }

    /// I/O-free internal snapshot construction: keeps the caller's already-resolved
    /// `encodingAdapters`. Derived resource sets (`selecting` / session schema reconciliation)
    /// must go through here and never re-read disk adapters because a schema/layout was replaced.
    init(
        id: String, name: String, sharedDirectory: URL, userDirectory: URL,
        layoutEntries: [LayoutEntry], prebuiltDirectory: URL?,
        schemas: [KeyboardSchemaDescriptor], selectedSchemaID: String?,
        preferredLayout: KeyboardLayoutKind?, preferredBoard: String?, sourceRevision: String?,
        publicationGeneration: String?, publishedKeyboards: [PublishedKeyboard]?,
        englishCandidateRoutes: [EnglishCandidateRoute],
        encodingAdapters: [EncodingAdapter]
    ) {
        self.id = id
        self.name = name
        self.sharedDirectory = sharedDirectory
        self.userDirectory = userDirectory
        // Keep the first of duplicate pairs to stay Identifiable-unique.
        var seenEntries = Set<String>()
        self.layoutEntries =
            layoutEntries
            .map { LayoutEntry(layout: $0.layout, schemaID: $0.schemaID) }
            .filter { seenEntries.insert($0.id).inserted }
        self.prebuiltDirectory = prebuiltDirectory
        self.schemas = schemas
        self.selectedSchemaID = selectedSchemaID
        self.preferredLayout = preferredLayout
        self.preferredBoard = preferredBoard
        self.sourceRevision = sourceRevision
        self.publicationGeneration = publicationGeneration
        self.publishedKeyboards = publishedKeyboards.map {
            PublishedKeyboard.resolve(published: $0)
        }
        // Owners are already standardized, so the same collapse can repeat a route verbatim.
        var seenRoutes = Set<EnglishCandidateRoute>()
        self.englishCandidateRoutes = englishCandidateRoutes.filter { seenRoutes.insert($0).inserted }
        self.encodingAdapters = encodingAdapters
        var families: [String: InputSchemeFamily] = [:]
        for schema in schemas {
            families[schema.id] = InputLayoutPolicy.family(schemaID: schema.id, alphabet: schema.alphabet)
        }
        for source in layoutEntries.map(\.schemaID) where families[source] == nil {
            families[source] = InputLayoutPolicy.family(schemaID: source)
        }
        for keyboard in publishedKeyboards ?? [] where families[keyboard.schemaID] == nil {
            families[keyboard.schemaID] = InputLayoutPolicy.family(schemaID: keyboard.schemaID)
        }
        self.familyBySource = families
    }

    /// Independent selection of a resource shows all physical layouts and checks the specific encoding compatibility reason before selection.
    public var availableLayouts: [KeyboardLayoutKind] {
        KeyboardLayoutKind.allCases.filter { layout in availableCombinations.contains { $0.layout == layout } }
    }

    public func supports(_ layout: KeyboardLayoutKind) -> Bool {
        availableLayouts.contains(layout)
    }

    /// The exact schemaID for a layout; nil when the layout is not in this resource set (never fall back to a guess).
    public func schemaID(for layout: KeyboardLayoutKind) -> String? {
        combination(layout: layout)?.engineSchemaID
    }

    /// The layouts the keyboard can switch to while `schemaID` runs `running`: the running one, and
    /// every layout that schema has a combination for. The same pairing rule `select(layout:)` applies,
    /// so a layout it would refuse is not offered.
    public static func reachableLayouts(
        in combinations: [Combination], schemaID: String, running: KeyboardLayoutKind
    ) -> Set<KeyboardLayoutKind> {
        var layouts: Set<KeyboardLayoutKind> = [running]
        for combination in combinations where combination.schemaID == schemaID { layouts.insert(combination.layout) }
        return layouts
    }

    public func incompatibilityReason(layout: KeyboardLayoutKind, schemaID: String) -> String? {
        let source = sourceSchemaID(schemaID)
        if availableCombinations.contains(where: { $0.schemaID == source && $0.layout == layout }) { return nil }
        return UserTerminology.layoutUnavailableReason(layout)
    }

    /// Returns a copy of the resource set carrying an explicit publication selection (the
    /// schema / physical layout currently applied for that source). General source typing
    /// trials use it to reflect the current selection without rewriting the resource
    /// identity; trials that name a schema explicitly do not call this, so their named identity is kept.
    ///
    /// - `schemaID` must be a source scheme within this snapshot's *enabled manifest*: when
    ///   `schemas` is non-empty the manifest is authoritative (disabled schemas in
    ///   `layoutEntries` are not accepted); only a layout mapping without metadata falls
    ///   back to `layoutEntries`/combination enumeration. An unknown schema is returned
    ///   unchanged, never invented across sources.
    /// - `layout` must be a combination that really exists under that source; otherwise the
    ///   layout preference is dropped (constraining only the schema) and never inserted as a legitimate selection.
    /// - Derivation reads no disk (keeps this snapshot's already-resolved `encodingAdapters`).
    public func selecting(
        schemaID: String, layout: KeyboardLayoutKind? = nil, board: String? = nil
    ) -> KeyboardResourceSet {
        guard !englishCandidateRoutes.contains(where: { $0.candidateSchemaID == schemaID }) else { return self }
        let enabled: Bool
        if !schemas.isEmpty {
            enabled = schemas.contains { $0.id == schemaID }
        } else if !layoutEntries.isEmpty {
            enabled = layoutEntries.contains { $0.schemaID == schemaID }
        } else {
            enabled = availableCombinations.contains { $0.schemaID == schemaID }
        }
        guard enabled else { return self }
        let validLayout = layout.flatMap { candidate in
            availableCombinations.contains { $0.schemaID == schemaID && $0.layout == candidate }
                ? candidate : nil
        }
        return KeyboardResourceSet(
            id: id, name: name, sharedDirectory: sharedDirectory,
            userDirectory: userDirectory, layoutEntries: layoutEntries,
            prebuiltDirectory: prebuiltDirectory, schemas: schemas,
            selectedSchemaID: schemaID, preferredLayout: validLayout,
            preferredBoard: validLayout == nil ? nil : board,
            sourceRevision: sourceRevision, publicationGeneration: publicationGeneration,
            publishedKeyboards: publishedKeyboards,
            englishCandidateRoutes: englishCandidateRoutes,
            encodingAdapters: encodingAdapters
        ).withFolds(folds)
    }

    /// Picks a launchable (physical layout, engine schema) from candidate layouts. When
    /// `restrictedToSource` is non-nil, only combinations under that source schema are
    /// allowed and there is never a cross-source fallback (the launch identity of an
    /// explicit/published source must not drift to another source's layout in the union);
    /// when nil, the resource-set mapping applies (built-in route).
    public func bootSelection(
        candidates: [KeyboardLayoutKind],
        restrictedToSource sourceID: String? = nil
    )
        -> (layout: KeyboardLayoutKind, schemaID: String)?
    {
        for savedCandidate in candidates {
            let candidate = savedCandidate
            if let sourceID {
                guard
                    let combo = availableCombinations.first(where: {
                        $0.schemaID == sourceID && $0.layout == candidate
                    })
                else { continue }
                guard incompatibilityReason(layout: candidate, schemaID: combo.engineSchemaID) == nil else { continue }
                return (candidate, combo.engineSchemaID)
            }
            guard supports(candidate), let schema = schemaID(for: candidate) else { continue }
            guard incompatibilityReason(layout: candidate, schemaID: schema) == nil else { continue }
            return (candidate, schema)
        }
        return nil
    }

    /// Keeps only the input method x layout combinations in the *published keyboard manifest*.
    /// This is the extension-side publication fact: an empty manifest = no keyboards added
    /// (no combinations offered, and never discovers/prepares unadded ones on its own);
    /// non-empty = only exact combinations in the manifest that are actually runnable are visible.
    ///
    /// Each published item must satisfy: the source is in the enabled manifest; a compact
    /// layout (14 / 9 key) has a structured generated adapter or author binding (never
    /// falling back to the source's 26-key); its engine schema's compiled output really
    /// exists in the build directory. Items that fail are filtered out and can be retrieved
    /// with `unrunnablePublished(_:)` for reporting (neither treated as usable nor
    /// silently swallowed). 26-key can use the source schema directly.
    ///
    /// One-shot filtering (call during route resolution / host reads), not the `body` hot path.
    public func restricted(toPublished published: [PublishedKeyboard]) -> KeyboardResourceSet {
        let build = prebuiltDirectory ?? userDirectory.appendingPathComponent("build")
        let runnable = published.filter { isPublishedKeyboardRunnable($0, build: build) }
        return KeyboardResourceSet(
            id: id, name: name, sharedDirectory: sharedDirectory,
            userDirectory: userDirectory, layoutEntries: layoutEntries, prebuiltDirectory: prebuiltDirectory,
            schemas: schemas, selectedSchemaID: selectedSchemaID, preferredLayout: preferredLayout,
            preferredBoard: preferredBoard,
            sourceRevision: sourceRevision, publicationGeneration: publicationGeneration,
            publishedKeyboards: runnable,
            englishCandidateRoutes: englishCandidateRoutes,
            encodingAdapters: encodingAdapters
        ).withFolds(folds)
    }

    /// Published-manifest items that are not runnable in this snapshot (input order kept):
    /// a compact layout lacking a structured adapter/binding, an unenabled source, or a
    /// missing compiled engine schema. Callers report from this and never treat
    /// "published but not runnable" as usable, nor silently add a source combination.
    public func unrunnablePublished(_ published: [PublishedKeyboard]) -> [PublishedKeyboard] {
        let build = prebuiltDirectory ?? userDirectory.appendingPathComponent("build")
        return published.filter { !isPublishedKeyboardRunnable($0, build: build) }
    }

    /// Combinations in the published keyboard manifest that this resource set really supports
    /// (in manifest order). Lets the UI keep real names; unmapped items do not appear. An
    /// empty manifest returns empty (not added = not offered).
    public func publishedCombinations(_ published: [PublishedKeyboard]) -> [Combination] {
        let byID = Dictionary(availableCombinations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Boards of one combination share it, so it is listed once.
        var seen = Set<String>()
        return published.compactMap { keyboard in
            seen.insert(keyboard.combinationID).inserted ? byID[keyboard.combinationID] : nil
        }
    }

    /// Human projection of the published keyboard manifest: names come from this snapshot's
    /// structured `schemas` (the currently published scheme descriptions); it is not a
    /// persisted field, so it follows source renames/updates automatically. Unrunnable items are filtered out.
    public func publishedDisplays(_ published: [PublishedKeyboard]) -> [PublishedKeyboardDisplay] {
        PublishedKeyboard.displays(
            publishedCombinations(published).map {
                PublishedKeyboard(schemaID: $0.schemaID, layout: $0.layout)
            }, in: schemas)
    }

    /// Whether the target schema belongs to this resource set's *actual enabled manifest*
    /// (the `schemas` of the install receipt / publication record). Merely being compiled as
    /// a dependency (build output exists and can be activated) does not mean enabled:
    /// whether it can be activated and whether it is authorized are separate matters, and a
    /// target outside the manifest must be rejected before confirming a combination,
    /// otherwise a split state arises where the switch happened but the publication manifest does not recognize it.
    /// A resource without metadata (the built-in templates) must rebuild from the current engine's explicit
    /// enabled list; an empty set is rejected.
    /// Publication resource metadata is rebuilt in the Snapshot from that generation's effective default.
    public func enabledMembershipReason(schemaID: String, engineSchemas: [KeyboardSchemaDescriptor] = []) -> String? {
        let allowed = schemas.isEmpty ? engineSchemas : schemas
        let sourceID = sourceSchemaID(schemaID)
        guard !allowed.contains(where: { $0.id == sourceID }) else { return nil }
        return String(
            format: String(localized: "core.status.schemeNotEnabled", bundle: .module),
            schemaID, InterfacePunctuation.list(allowed.map(\.id)))
    }
}

public extension KeyboardResourceSet {
    /// Imported dictionaries run on the built-in schemes and their shared learning; the compact
    /// layouts come from the adapters generated into `prebuiltDirectory` at install time.
    static func userDictionary(
        name: String, sharedDirectory: URL, userDirectory: URL,
        prebuiltDirectory: URL? = nil, sourceRevision: String? = nil,
        schemas: [KeyboardSchemaDescriptor] = []
    ) -> KeyboardResourceSet {
        KeyboardResourceSet(
            id: "user-pinyin", name: name, sharedDirectory: sharedDirectory,
            userDirectory: userDirectory,
            layoutEntries: BuiltinTemplateSchemas.layoutEntries, prebuiltDirectory: prebuiltDirectory, schemas: schemas,
            sourceRevision: sourceRevision)
    }

    /// The bundled schemes with their bundled compact companions, so every layout works
    /// before (or without) the app preparing anything. Identity/names come from
    /// `ProductionInputAvailability`; the package does not appear as a product scheme in Release.
    static func builtin(sharedDirectory: URL, userDirectory: URL) -> KeyboardResourceSet {
        KeyboardResourceSet(
            id: ProductionInputAvailability.builtinResourceID,
            name: ProductionInputAvailability.builtinDisplayName,
            sharedDirectory: sharedDirectory,
            userDirectory: userDirectory,
            layoutEntries: BuiltinTemplateSchemas.layoutEntries,
            prebuiltDirectory: nil, schemas: [], selectedSchemaID: nil, preferredLayout: nil,
            preferredBoard: nil, sourceRevision: nil, publicationGeneration: nil, publishedKeyboards: nil,
            englishCandidateRoutes: [],
            encodingAdapters: BuiltinTemplateSchemas.adapters
        )
    }
}
