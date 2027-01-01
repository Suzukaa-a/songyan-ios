import Foundation
import KeyboardCore
import PackageManager
import RimeBridge

/// Runs only inside the installer engine lease. Generated schemas/prisms are deployment
/// products in user/build; original source recipes and schema_list are never rewritten.
///
/// Publish contract: the unit of publication is a "user keyboard" added in the host app, each being
/// input method (schema) x keyboard layout. So this file only generates and verifies adapter resources for combinations the host app
/// **explicitly requests**, never "all 14/9 adapters unconditionally for every enabled source". 26-key combinations need no generation
/// and use the source schema itself.
enum CompactAdapterDeployment {
    private static let generatorVersionFileName = "keyboard-adapter-generator.txt"

    /// The companions the registry in `build` was made for, each with its grouping, so a rebuild
    /// makes the same ones.
    static func registeredRequests(build: URL) throws -> [CompanionTask] {
        let url = build.appendingPathComponent(KeyboardResourceSet.adapterRegistryFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        guard data.count < 1_000_000 else {
            throw RecipeInstallError.invalidResource(String(localized: "键盘适配配置文件大小超出限制"))
        }
        let adapters = try JSONDecoder().decode([KeyboardResourceSet.EncodingAdapter].self, from: data)
        let requests = adapters.map { adapter in
            adapter.compactFold.map {
                CompanionTask(schemaID: adapter.sourceSchemaID, layout: adapter.layout, fold: $0)
            }
        }
        guard requests.allSatisfy({ $0 != nil }), Set(requests.compactMap { $0?.key }).count == requests.count,
            adapters.allSatisfy({ $0.sourceSchemaID.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil })
        else {
            throw RecipeInstallError.invalidResource(String(localized: "键盘适配配置文件格式无效"))
        }
        return requests.compactMap { $0 }
    }

    /// Whether the adapters in `build` came from the current generator. A newer generator must
    /// reach existing installs, so an older (or missing) stamp means regenerate.
    static func generatorIsCurrent(build: URL) -> Bool {
        (try? String(contentsOf: build.appendingPathComponent(generatorVersionFileName), encoding: .utf8))
            == String(CompactSchemaAdapter.displayGeneratorVersion)
    }

    /// Reuse the compiled build when it already holds exactly the requested adapters. Exact task
    /// equality also removes obsolete adapters through the normal regeneration path when a compact
    /// keyboard is deleted.
    static func canReuseBuild(
        resourceURL: URL, userDataURL: URL,
        enabledSchemas: [KeyboardSchemaDescriptor],
        requested: [PublishedKeyboard],
        folds: (PublishedKeyboard) -> [KeyboardLayoutKind: CompactFold?]
    ) throws -> Bool {
        let build = userDataURL.appendingPathComponent("build")
        let tasks = PublishedKeyboard.companionTasks(for: requested, folds: folds)
        guard KeyboardRecipeStore.builtByCurrentEngine(build), generatorIsCurrent(build: build),
            Set(try registeredRequests(build: build).map(\.key)) == Set(tasks.map(\.key))
        else { return false }
        return requested.allSatisfy { keyboard in
            guard enabledSchemas.contains(where: { $0.id == keyboard.schemaID }),
                let engineID = availableEngineSchemaID(
                    resourceURL: resourceURL, userDataURL: userDataURL,
                    enabledSchemas: enabledSchemas, requested: keyboard, folds: folds(keyboard))
            else { return false }
            return FileManager.default.fileExists(
                atPath: InstalledPackageLayout.compiledSchemaURL(build: build, id: engineID).path)
        }
    }

    /// Deploy-callback entry point.
    @discardableResult
    static func prepare(
        engine: RimeEngine, deployment: RecipeDeployment,
        requested: [CompanionTask]
    ) throws -> [KeyboardResourceSet.EncodingAdapter] {
        try prepare(
            engine: engine, resourceURL: deployment.resourceURL,
            userDataURL: deployment.userDataURL, requested: requested)
    }

    /// Generates/refreshes display-capable companions **only for the requested
    /// combinations** (input method × layout) that need a generated adapter (14 / 9).
    /// Throws on a real projection/generation failure; a source that cannot be adapted
    /// (not a foldable standard script_translator, empty or unrepresentable token domain) is
    /// skipped and keeps the native display.
    /// Generation depends only on the compiled schema's structure and the native source
    /// projection; it never samples candidates.
    @discardableResult
    static func prepare(
        engine: RimeEngine, resourceURL: URL, userDataURL: URL,
        requested: [CompanionTask]
    ) throws -> [KeyboardResourceSet.EncodingAdapter] {
        let build = userDataURL.appendingPathComponent("build")
        let fm = FileManager.default

        // The registry reflects **this generation's requested** adapters only. A keyboard
        // that is not added (or was deleted) never gets a companion here.
        var adapters: [KeyboardResourceSet.EncodingAdapter] = []

        // Group requested layouts by source so the source projection / capability is
        // computed once, then generate only the requested layout(s) for that source.
        var layoutsBySource: [String: [CompanionTask]] = [:]
        var seen = Set<String>()
        for task in requested where seen.insert(task.key).inserted {
            layoutsBySource[task.schemaID, default: []].append(task)
        }
        // A stable, schema-agnostic iteration order (source id is just the enabled key).
        let sources = layoutsBySource.keys.sorted()

        for source in sources {
            try Task.checkCancellation()
            let requestedLayouts = layoutsBySource[source] ?? []
            guard !requestedLayouts.isEmpty else { continue }
            let compiled = try Data(contentsOf: InstalledPackageLayout.compiledSchemaURL(build: build, id: source))
            switch try CompactSchemaAdapter.adaptability(compiled: compiled, sourceID: source) {
            case .unsupported:
                continue
            case .adaptable:
                break
            }
            // Only a scheme spelled syllable by syllable folds: a shape code or a stroke code would
            // fold into keys that mean nothing to its speller.
            guard SchemaKeyProfiles.compute(compiledSchema: String(decoding: compiled, as: UTF8.self)).allowsFolding
            else { continue }
            // A known scheme family never offers the folded 14 / 18 / 9 layouts (its own physical
            // layout is registered instead). The add-keyboard list already skips them; this keeps
            // a persisted or author-declared combination from decoding the source projection at all.
            let family = InputLayoutPolicy.family(
                schemaID: source, alphabet: engine.schemaValue(source, key: "speller/alphabet") ?? "")
            guard InputLayoutPolicy.allowsCompactLayouts(family: family) else { continue }
            try engine.validateSchemaForActivation(schemaID: source)
            let wasASCII = engine.option("ascii_mode")
            engine.setOption("ascii_mode", value: false)
            defer { engine.setOption("ascii_mode", value: wasASCII) }
            // The native projection MUST be available and complete. Missing or
            // undecodable projection is a real failure, never silently native.
            let projectionData = engine.sourceProjectionMap()
            if let projectionData, projectionData.count > CompactSchemaAdapter.foldProjectionBytes {
                HostLog.append("输入方式「\(source)」的编码太多，不生成折叠键盘（\(source)）")
                continue
            }
            guard let projection = projectionData.flatMap(CompactSchemaAdapter.SourceProjection.decode(json:))
            else {
                throw RecipeInstallError.deployment(
                    String(localized: "没能读取输入方式「\(source)」的拼写数据，请重新安装试试。"))
            }
            // Structural contract, NOT a candidate oracle:
            //   * no primary token at all          -> `.native` (nothing to represent);
            //   * token domain not exactly representable (over the versioned limit,
            //     duplicate, or an unrepresentable token) -> `.native` for the alias
            //     layer; the display companion may still be built, but no rewrite
            //     capability is written (never a fake one).
            // Whether a dictionary *happens* to contain some standalone candidate for
            // a probe is irrelevant and is never consulted.
            guard !projection.syllables.isEmpty else { continue }
            if let reason = CompactSchemaAdapter.foldBudgetExceeded(projection) {
                HostLog.append("输入方式「\(source)」的编码太多，不生成折叠键盘（\(source)）：\(reason)")
                continue
            }
            // The producer class used for the DISPLAY/REWRITE split is resolved from
            // the compiled schema with the SAME contract as `adaptability` and the
            // generators, so all three agree.
            let producer = CompactSchemaAdapter.autoAdaptableProducer(inCompiled: compiled)
            let isTableSource = producer?.klass == .table
            let aliasRepresentable =
                !isTableSource
                && CompactSchemaAdapter.tokenAliasDomain(projection) != nil

            // A source that already has a usable numeric (2–9) spelling space runs
            // natively on a phone-digit layout. This is derived from the projection's
            // own spellings, never from candidate presence.
            let routes = companionRoutes(
                requestedLayouts,
                numericSource: aliasRepresentable && CompactSchemaAdapter.isNumericCodeSource(projection)
                    && !CompactSchemaAdapter.declaresLetterClassPrefixSource(projection))
            if let digits = routes.native {
                adapters.append(
                    .init(
                        sourceSchemaID: source, schemaID: source, layout: digits.layout,
                        schemaName: engine.schemaValue(source, key: "schema/name")))
            }

            // Display (letter groups: source codes; 9 keys: canonical pinyin, declared sources
            // only) and rewrite (alias or direct-code layer) are decided by the plan.
            let sourceDelimiter =
                engine.schemaValue(source, key: "translator/delimiter")
                ?? engine.schemaValue(source, key: "speller/delimiter")
            let plan: CompactSchemaAdapter.CompanionPlan
            do {
                plan = try .init(
                    compiled: compiled, sourceID: source, projection: projection,
                    sourceDelimiter: sourceDelimiter)
            } catch {
                throw RecipeInstallError.deployment(
                    String(localized: "无法为输入方式「\(source)」生成按键显示：\(String(describing: error))"))
            }

            let availableDicts: Set<String> = Set(
                ((try? fm.contentsOfDirectory(atPath: build.path)) ?? [])
                    .compactMap { name in
                        name.hasSuffix(".table.bin") ? String(name.dropLast(".table.bin".count)) : nil
                    })
            // Requested layouts are always compact (needsGeneratedAdapter): letter groups or phone digits.
            for task in routes.companions {
                try Task.checkCancellation()
                let layout = task.layout
                let fold = task.fold
                let target = CompactSchemaAdapter.identifier(sourceID: source, fold: fold)
                let generated = userDataURL.appendingPathComponent(InstalledPackageLayout.schemaFile(target))
                guard
                    !fm.fileExists(
                        atPath: resourceURL.appendingPathComponent(InstalledPackageLayout.schemaFile(target)).path)
                else {
                    throw RecipeInstallError.deployment(
                        String(localized: "生成的键盘适配名称与已有输入方式冲突：\(target)"))
                }
                var adaptedAux: [String: String] = [:]
                for aux in CompactSchemaAdapter.auxiliaryPrismCompanions(
                    compiled: compiled, sourceID: source, fold: fold,
                    availableDictionaries: availableDicts)
                {
                    guard
                        !fm.fileExists(
                            atPath: resourceURL.appendingPathComponent(InstalledPackageLayout.schemaFile(aux.schemaID))
                                .path)
                    else { continue }
                    let auxFile = userDataURL.appendingPathComponent(InstalledPackageLayout.schemaFile(aux.schemaID))
                    try? aux.body.write(to: auxFile, options: .atomic)
                    try? fm.setAttributes(
                        [.modificationDate: Date().addingTimeInterval(2)],
                        ofItemAtPath: auxFile.path)
                    if (try? engine.deploySchemaFile(auxFile)) != nil,
                        fm.fileExists(atPath: build.appendingPathComponent("\(aux.schemaID).prism.bin").path)
                    {
                        adaptedAux[aux.namespace] = aux.schemaID
                    } else {
                        try? fm.removeItem(at: auxFile)
                    }
                }
                // A layout that cannot fold this source's own physical alphabet is skipped, not forced.
                guard let data = try plan.companion(fold: fold, adaptedAuxiliaryPrisms: adaptedAux) else { continue }
                try data.write(to: generated, options: .atomic)
                // Ensure the rewritten source is strictly newer than any recorded
                // build timestamp so a same-ID re-deploy actually replaces the
                // compiled adapter rather than serving the previous generation.
                try? fm.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(2)],
                    ofItemAtPath: generated.path)
                try engine.deploySchemaFile(generated)
                try engine.validateSchemaForActivation(schemaID: target)
                guard try compactKeysCompose(engine: engine, fold: fold) else {
                    let name = engine.schemaValue(source, key: "schema/name") ?? source
                    HostLog.append("「\(name)」不能用在\(layout.userTitle)上：它把数字键用作选字或其他功能（\(source)）")
                    try? fm.removeItem(at: generated)
                    continue
                }
                adapters.append(
                    .init(
                        sourceSchemaID: source, schemaID: target, layout: layout,
                        schemaName: engine.schemaValue(target, key: "schema/name"), fold: fold))
            }
        }

        // The registry is authoritative for THIS generation: it contains exactly the
        // companions generated for requested combinations and nothing else.
        try JSONEncoder().encode(adapters).write(
            to: build.appendingPathComponent(KeyboardResourceSet.adapterRegistryFileName), options: .atomic)
        try Data(String(CompactSchemaAdapter.displayGeneratorVersion).utf8)
            .write(to: build.appendingPathComponent(generatorVersionFileName), options: .atomic)
        if let first = sources.first {
            try engine.validateSchemaForActivation(schemaID: first)
            engine.clearComposition()
        }
        return adapters
    }

    /// Whether every key the layout sends reaches the composition of the selected companion.
    /// Only the 9-key layout is probed: its keys are digits, which a scheme's own processors
    /// may claim (a Lua processor that picks candidates with digits, say), while letter-group
    /// keys are letters the source already composes with. Each key is pressed twice so the
    /// second press arrives while a candidate menu is open. A swallowed press may commit a
    /// candidate; the probe stops at the first failure.
    static func compactKeysCompose(engine: RimeEngine, fold: CompactFold) throws -> Bool {
        guard fold.isPhoneDigits else { return true }
        defer { engine.clearComposition() }
        for character in fold.keysSent.sorted() {
            guard let key = RimeKey(character: character) else { return false }
            engine.clearComposition()
            try engine.processKey(key)
            guard try engine.processKey(key).state.input == String([character, character]) else { return false }
        }
        return true
    }

    /// One route per source/layout pair, since the registry rejects duplicates: a phone-digit
    /// layout served natively by a numeric source gets no generated companion.
    static func layoutRoutes(_ layouts: [KeyboardLayoutKind], numericSource: Bool)
        -> (native: KeyboardLayoutKind?, companions: [KeyboardLayoutKind])
    {
        let native = numericSource ? layouts.first { $0.keyFold == .phoneDigits } : nil
        return (native, layouts.filter { $0 != native })
    }

    /// `layoutRoutes` over companion tasks. Only the bundled 9-key grouping can run natively on a
    /// numeric source: the source's digits mean the bundled letters, never a grouping of the user's own.
    static func companionRoutes(_ tasks: [CompanionTask], numericSource: Bool)
        -> (native: CompanionTask?, companions: [CompanionTask])
    {
        let native = numericSource ? tasks.first { $0.layout.keyFold == .phoneDigits && $0.fold.isBuiltin } : nil
        return (native, tasks.filter { $0 != native })
    }

    /// Whether the launch-time rebuild applies: an enabled publication compiled by another engine
    /// version, or one with compact keyboards whose published build predates the current generator.
    /// The published copy is checked, not the installed one, so a publication that failed after
    /// preparation is retried.
    static func publicationNeedsRebuild(enabled: Bool, keyboards: [PublishedKeyboard], publishedBuild: URL)
        -> Bool
    {
        enabled
            && (!KeyboardRecipeStore.builtByCurrentEngine(publishedBuild)
                || keyboards.contains(where: \.needsGeneratedAdapter) && !generatorIsCurrent(build: publishedBuild))
    }

    /// The source the app failed to deploy again by itself. Opening the app over and over does not
    /// repeat a long deployment that fails: the next launch or 「重试」 does.
    struct RebuildAttempts {
        private var failed: String?

        func allows(_ source: String) -> Bool { failed != source }
        mutating func record(_ source: String, succeeded: Bool) { failed = succeeded ? nil : source }
        mutating func reset() { failed = nil }
    }

    /// Whether a requested combination (input method × layout) is satisfied by THIS
    /// generation: the enabled descriptors are the values just proven by the live
    /// engine. Reuses the production `KeyboardResourceSet` selection validation over
    /// the new generation's enabled schema list and its preserved author bindings.
    /// Never reads a prior generation's registry, so an invalidated old binding is not
    /// resurrected.
    static func combinationAvailable(
        resourceURL: URL, userDataURL: URL,
        enabledSchemas: [KeyboardSchemaDescriptor],
        requested: PublishedKeyboard,
        folds: [KeyboardLayoutKind: CompactFold?] = [:]
    ) -> Bool {
        availableEngineSchemaID(
            resourceURL: resourceURL, userDataURL: userDataURL, enabledSchemas: enabledSchemas, requested: requested,
            folds: folds)
            != nil
    }

    /// The engine schema that runs an available requested combination; nil when it is unavailable.
    static func availableEngineSchemaID(
        resourceURL: URL, userDataURL: URL,
        enabledSchemas: [KeyboardSchemaDescriptor],
        requested: PublishedKeyboard,
        folds: [KeyboardLayoutKind: CompactFold?] = [:]
    ) -> String? {
        let build = userDataURL.appendingPathComponent("build")
        var bindings: [KeyboardResourceSet.LayoutEntry] = []
        if let data = try? Data(
            contentsOf: resourceURL.appendingPathComponent(InstalledPackageLayout.keyboardPackageFile)),
            let declaration = try? JSONDecoder().decode(SchemePackageDeclaration.self, from: data)
        {
            bindings = declaration.bindings.compactMap { binding in
                guard let layout = KeyboardLayoutKind(rawValue: binding.layout) else { return nil }
                return .init(layout: layout, schemaID: binding.schemaID)
            }
        }
        let set = KeyboardResourceSet(
            id: "combination-check", name: "",
            sharedDirectory: resourceURL, userDirectory: userDataURL,
            layoutEntries: bindings, prebuiltDirectory: build,
            schemas: enabledSchemas, selectedSchemaID: requested.schemaID
        ).withFolds(folds)
        return set.availableCombinations.first {
            $0.schemaID == requested.schemaID && $0.layout == requested.layout
        }?.engineSchemaID
    }
}
