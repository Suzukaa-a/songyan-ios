import KeyboardCore
import XCTest

@testable import PackageManager

final class SongyanPinyinSettingsTests: XCTestCase {
    private var basePackageFiles: [String: Data] {
        [
            "default.yaml": Data(
                "schema_list:\n  - schema: songyan_pinyin\n  - schema: songyan_flypy\n  - schema: songyan_double_pinyin\n  - schema: songyan_mspy\n"
                    .utf8),
            "songyan_pinyin.schema.yaml": Data(
                "schema:\n  schema_id: songyan_pinyin\n  name: Songyan Pinyin\n".utf8),
            "songyan_flypy.schema.yaml": Data(
                "schema:\n  schema_id: songyan_flypy\n  name: Songyan Flypy\n".utf8),
            "songyan_double_pinyin.schema.yaml": Data(
                "schema:\n  schema_id: songyan_double_pinyin\n  name: Songyan Double Pinyin\n".utf8),
            "songyan_mspy.schema.yaml": Data(
                "schema:\n  schema_id: songyan_mspy\n  name: Songyan MSPY\n".utf8),
        ]
    }

    func testDetectionGateMatchesOnlySongyanPinyinAndCanonicalSchemas() {
        XCTAssertEqual(
            SongyanPinyinScheme.allSchemaIDs,
            ["songyan_pinyin", "songyan_flypy", "songyan_double_pinyin", "songyan_mspy", "songyan_jyutping"])
        XCTAssertTrue(SongyanPinyinScheme.isKnownSchema("songyan_jyutping"))
        XCTAssertTrue(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["songyan_pinyin"]))
        XCTAssertTrue(
            SongyanPinyinScheme.isSongyanPinyin(
                schemaIDs: [
                    "songyan_pinyin", "songyan_flypy", "songyan_double_pinyin", "songyan_mspy", "songyan_jyutping",
                ]))
        XCTAssertEqual(
            SongyanPinyinScheme.targetSchemaIDs(in: [
                "songyan_pinyin", "songyan_flypy", "songyan_jyutping", "songyan_t9",
            ]),
            ["songyan_pinyin", "songyan_flypy", "songyan_jyutping"])

        // Built-in basic pinyin and third-party schemes must never activate dedicated UI or settings.
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["songyan_quanpin"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["rime_ice", "double_pinyin_flypy"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["rime_frost"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["wanxiang"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["luna_pinyin"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: []))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["songyan_flypy"]))
        XCTAssertFalse(SongyanPinyinScheme.isKnownSchema("songyan_t9"))
        XCTAssertFalse(SongyanPinyinScheme.isKnownSchema("songyan_sogou"))
        XCTAssertFalse(SongyanPinyinScheme.isKnownSchema("songyan_abc"))
        XCTAssertFalse(SongyanPinyinScheme.isKnownSchema("songyan_ziguang"))
    }

    func testSourceDetectionRequiresExactSchemaIDAndValidManifestWhenPresent() {
        let validSchema = Data("schema:\n  schema_id: songyan_pinyin\n".utf8)
        let validManifest = Data("id: songyan-pinyin\nschemaSettingsContractVersion: 1\n".utf8)
        let wrongManifest = Data("id: other-pinyin\nschemaSettingsContractVersion: 1\n".utf8)
        let spoofedSchema = Data("schema:\n  schema_id: rime_ice\n".utf8)

        XCTAssertTrue(SongyanPinyinScheme.isSongyanPinyin(sourceFiles: ["songyan_pinyin.schema.yaml": validSchema]))
        XCTAssertTrue(
            SongyanPinyinScheme.isSongyanPinyin(
                sourceFiles: ["songyan_pinyin.schema.yaml": validSchema, "manifest.yaml": validManifest]))
        XCTAssertFalse(
            SongyanPinyinScheme.isSongyanPinyin(
                sourceFiles: ["songyan_pinyin.schema.yaml": validSchema, "manifest.yaml": wrongManifest]))
        XCTAssertFalse(
            SongyanPinyinScheme.isSongyanPinyin(sourceFiles: ["songyan_pinyin.schema.yaml": spoofedSchema]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(sourceFiles: [:]))
    }

    func testRenderedYAMLMatchesFrozenContractV1AndRoundTripsCleanly() {
        let defaultsYAML = SongyanPinyinPatch.renderSettingsYAML(.default)
        XCTAssertTrue(defaultsYAML.contains("schema_settings_version: 1\n"), defaultsYAML)
        XCTAssertTrue(defaultsYAML.contains("script_reset: 0\n"), defaultsYAML)
        XCTAssertTrue(defaultsYAML.contains("zh_tw_opencc_config: s2tw.json\n"), defaultsYAML)
        XCTAssertTrue(defaultsYAML.contains("full_shape_reset: 0\n"), defaultsYAML)
        XCTAssertTrue(defaultsYAML.contains("ascii_punct_reset: 0\n"), defaultsYAML)
        XCTAssertTrue(
            defaultsYAML.contains("punct_half_shape:\n  __include: songyan_symbols:/half_shape_paired\n"),
            defaultsYAML)
        XCTAssertTrue(defaultsYAML.contains("emoji_reset: 0\n"), defaultsYAML)
        XCTAssertTrue(defaultsYAML.contains("en_tag: abc\n"), defaultsYAML)
        XCTAssertTrue(defaultsYAML.contains("en_initial_quality: 1.2\n"), defaultsYAML)
        XCTAssertTrue(defaultsYAML.contains("date_enabled: true\n"), defaultsYAML)
        XCTAssertTrue(
            defaultsYAML.contains("fuzzy_algebra:\n  __include: songyan_algebra:/fuzzy_empty\n  __patch: []\n"),
            defaultsYAML)
        XCTAssertTrue(
            defaultsYAML.contains(
                "songyan_grammar:\n  model: \"\"\n  edge_penalty: -8.0\n  no_model_edge_penalty: -5.0\n  max_homophones: 8\n"
            ),
            defaultsYAML)
        XCTAssertTrue(
            defaultsYAML.contains(
                "songyan_lm:\n  model: \"\"\n  sentence_prior_weight: 0.25\n  tier3: false\n  tier3_on_demand: false\n"
            ),
            defaultsYAML)
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(defaultsYAML), .default)

        let custom = SongyanPinyinSettings(
            scriptMode: .traditionalTW,
            taiwanPhrases: true,
            fullShape: true,
            englishMixed: false,
            emojiEnabled: true,
            punctuationMode: .englishHalf,
            pairedPunctuationStyle: .corner,
            quickDateTime: false)
        let customYAML = SongyanPinyinPatch.renderSettingsYAML(custom)
        XCTAssertTrue(customYAML.contains("script_reset: 2\n"), customYAML)
        XCTAssertTrue(customYAML.contains("zh_tw_opencc_config: s2twp.json\n"), customYAML)
        XCTAssertTrue(customYAML.contains("full_shape_reset: 1\n"), customYAML)
        XCTAssertTrue(customYAML.contains("ascii_punct_reset: 1\n"), customYAML)
        XCTAssertTrue(customYAML.contains("  __include: songyan_symbols:/half_shape_corner\n"), customYAML)
        XCTAssertTrue(customYAML.contains("emoji_reset: 1\n"), customYAML)
        XCTAssertTrue(customYAML.contains("en_tag: songyan_en_disabled\n"), customYAML)
        XCTAssertTrue(customYAML.contains("date_enabled: false\n"), customYAML)
        XCTAssertTrue(
            customYAML.contains(
                "fuzzy_algebra:\n  __include: songyan_algebra:/fuzzy_empty\n  __patch: []\n"
            ), customYAML)
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(customYAML), custom.normalized())

        XCTAssertEqual(SongyanPinyinSettings.ScriptMode.traditional.resetValue, 1)
        XCTAssertEqual(SongyanPinyinSettings.ScriptMode.traditionalTW.resetValue, 2)
        XCTAssertEqual(SongyanPinyinSettings.ScriptMode.traditionalHK.resetValue, 3)
    }

    func testNonSongyanSchemeProducesNoRecipe() throws {
        let recipe = try SongyanPinyinPatch.makeRecipe(schemaIDs: ["rime_ice", "double_pinyin_flypy"])
        XCTAssertNil(recipe)
    }

    func testDeclarativePlanWritesOnlyAppSettingsYAMLAndNeverModifiesCustomYAML() throws {
        let userMain = "# Hand-written user rules\npatch:\n  menu/page_size: 9\n  date_enabled: true\n"
        let userFlypy = "# Flypy user rules\npatch:\n  menu/page_size: 7\n"
        var existing = basePackageFiles
        existing["songyan_pinyin.custom.yaml"] = Data(userMain.utf8)
        existing["songyan_flypy.custom.yaml"] = Data(userFlypy.utf8)

        let settings = SongyanPinyinSettings(
            scriptMode: .traditionalHK,
            englishMixed: false,
            emojiEnabled: true)
        let recipe = try XCTUnwrap(
            try SongyanPinyinPatch.makeRecipe(
                schemaIDs: ["songyan_pinyin", "songyan_flypy", "songyan_double_pinyin", "songyan_mspy"]))
        XCTAssertTrue(recipe.patchTargets.isEmpty)

        var packageFiles = basePackageFiles
        packageFiles[recipe.path] = recipe.source
        packageFiles[SongyanPinyinScheme.settingsFileName] = Data(
            SongyanPinyinPatch.renderSettingsYAML(settings).utf8)

        let plan = try DeclarativeRecipePlan(
            recipe: recipe,
            packageReference: "pkg-songyan",
            selectedRecipe: recipe.declaredName!,
            arguments: [],
            packageFiles: packageFiles,
            existingFiles: existing)

        // User hand-written .custom.yaml files are NEVER modified byte-for-byte, and no new .custom.yaml is created.
        XCTAssertEqual(plan.files["songyan_pinyin.custom.yaml"], Data(userMain.utf8))
        XCTAssertEqual(plan.files["songyan_flypy.custom.yaml"], Data(userFlypy.utf8))
        XCTAssertNil(plan.files["songyan_double_pinyin.custom.yaml"])
        XCTAssertNil(plan.files["songyan_mspy.custom.yaml"])
        XCTAssertTrue(plan.changedPaths.contains(SongyanPinyinScheme.settingsFileName))
        XCTAssertFalse(plan.changedPaths.contains(where: { $0.hasSuffix(".custom.yaml") }))

        let artifact = String(
            decoding: try XCTUnwrap(plan.files[SongyanPinyinScheme.settingsFileName]), as: UTF8.self)
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(artifact), settings.normalized())
        XCTAssertTrue(artifact.contains("script_reset: 3\n"), artifact)
    }

    func testReadOnlyUserOwnedDetectionIdentifiesCustomYAMLOverrides() {
        let userCustom = Data(
            """
            patch:
              speller/algebra/+:
                - derive/^z/zh/
              zh_tw/opencc_config: custom.json
              songyan_en/initial_quality: 0.5
              emoji/opencc_config: my_emoji.json
              punctuator/half_shape: {}
              songyan_date/enabled: false
              translator/dictionary: custom_dict
              menu/page_size: 8
            """.utf8)
        XCTAssertEqual(
            SongyanPinyinPatch.userOwnedFeatures(customYAML: userCustom),
            Set(SongyanPinyinSettings.FeatureGroup.allCases))

        let unrelated = Data("patch:\n  menu/page_size: 9\n  songyan_grammar/edge_penalty: -3.5\n".utf8)
        XCTAssertTrue(SongyanPinyinPatch.userOwnedFeatures(customYAML: unrelated).isEmpty)
    }

    func testCompactSchemaAdapterAcceptsSongyanPinyinForPhone9AndMerged14() throws {
        // Compiled form matching Track 2's songyan_pinyin.schema.yaml + songyan_base.yaml
        // (script_translator primary + table_translator@songyan_en + lua_translator@*songyan_date).
        let compiled = Data(
            """
            schema:
              schema_id: songyan_pinyin
              name: 松烟拼音
              dependencies:
                - songyan_en
            engine:
              processors:
                - ascii_composer
                - recognizer
                - key_binder
                - speller
                - punctuator
                - selector
                - navigator
                - express_editor
              segmentors:
                - ascii_segmentor
                - matcher
                - abc_segmentor
                - punct_segmentor
                - fallback_segmentor
              translators:
                - punct_translator
                - script_translator
                - table_translator@songyan_en
                - lua_translator@*songyan_date
              filters:
                - simplifier@zht
                - simplifier@zh_tw
                - simplifier@zh_hk
                - simplifier@emoji
                - uniquifier
            speller:
              alphabet: zyxwvutsrqponmlkjihgfedcba
              delimiter: " '"
              algebra:
                - abbrev/^([a-z]).+$/$1/
            translator:
              dictionary: songyan_pinyin
              prism: songyan_pinyin
              user_dict: songyan_pinyin
            songyan_en:
              dictionary: songyan_en
              tag: abc
            keyboard_adapter_source: canonical_pinyin
            """.utf8)

        XCTAssertEqual(
            try CompactSchemaAdapter.adaptability(compiled: compiled, sourceID: "songyan_pinyin"), .adaptable)
        let projection = CompactSchemaAdapter.SourceProjection(
            sourceSchema: "songyan_pinyin",
            translatorNamespace: "translator",
            dictionary: "songyan_pinyin",
            alphabet: "zyxwvutsrqponmlkjihgfedcba",
            algebra: ["abbrev/^([a-z]).+$/$1/"],
            separator: " ",
            declaration: "canonical_pinyin",
            producerClass: "script_translator",
            syllables: ["a", "ai", "an", "ba", "ni", "hao", "zhong", "guo", "song", "yan"].map { token in
                CompactSchemaAdapter.ProjectedSyllable(
                    token: token,
                    spellings: [
                        CompactSchemaAdapter.ProjectedSpelling(text: token, isNormal: true, isCorrection: false)
                    ])
            })
        let plan = try CompactSchemaAdapter.CompanionPlan(
            compiled: compiled, sourceID: "songyan_pinyin", projection: projection, sourceDelimiter: " '")
        let phone9 = try XCTUnwrap(try plan.companion(fold: .phone9))
        let merged14 = try XCTUnwrap(try plan.companion(fold: .merged14))
        XCTAssertTrue(String(decoding: phone9, as: UTF8.self).contains("songyan_pinyin"))
        XCTAssertTrue(String(decoding: merged14, as: UTF8.self).contains("songyan_pinyin"))
    }

    func testOptionBPackagedDirectoryEnablesOnlyFullPinyinWhileKeepingAllFourSchemasDiscoverable() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("songyan-option-b-\(UUID().uuidString)", isDirectory: true)
        let packageDir = scratch.appendingPathComponent("songyan-pinyin", isDirectory: true)
        let storeDir = scratch.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: packageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let manifestYAML = """
            formatVersion: 1
            id: songyan-pinyin
            version: 1.0.0
            kind: schema
            name: 松烟拼音
            schemaSettingsContractVersion: 1
            settingsFile: songyan_app_settings.yaml
            entrypoints:
              primarySchema: songyan_pinyin
              schemas:
                - songyan_pinyin
                - songyan_flypy
                - songyan_double_pinyin
                - songyan_mspy
            """
        let defaultYAML = """
            config_version: "1.0"
            schema_list:
              - schema: songyan_pinyin
            """
        let dictYAML = "---\nname: songyan_pinyin\nversion: '1'\n...\n松\tsong\n烟\tyan\n"
        func minimalSchema(_ id: String, _ name: String) -> String {
            """
            schema:
              schema_id: \(id)
              name: \(name)
            engine:
              translators:
                - script_translator
            translator:
              dictionary: songyan_pinyin
            """
        }

        let files: [String: String] = [
            "manifest.yaml": manifestYAML + "\n",
            "default.yaml": defaultYAML + "\n",
            "songyan_app_settings.yaml": SongyanPinyinPatch.renderSettingsYAML(.default),
            "songyan_algebra.yaml": "fuzzy_empty: []\n",
            "songyan_symbols.yaml": "half_shape_paired: {}\n",
            "songyan_pinyin.dict.yaml": dictYAML,
            "songyan_pinyin_yue.dict.yaml": dictYAML.replacingOccurrences(
                of: "songyan_pinyin", with: "songyan_pinyin_yue"),
            "songyan_pinyin.schema.yaml": minimalSchema("songyan_pinyin", "松烟拼音") + "\n",
            "songyan_flypy.schema.yaml": minimalSchema("songyan_flypy", "松烟小鹤双拼") + "\n",
            "songyan_double_pinyin.schema.yaml": minimalSchema("songyan_double_pinyin", "松烟自然码双拼") + "\n",
            "songyan_mspy.schema.yaml": minimalSchema("songyan_mspy", "松烟微软双拼") + "\n",
        ]
        for (name, content) in files {
            try Data(content.utf8).write(to: packageDir.appendingPathComponent(name))
        }

        let prepared = try RecipePackageManager(rootURL: storeDir).prepareSchemeImport(directory: packageDir)

        // Option B: default.yaml enables ONLY songyan_pinyin while all 4 bundled schemas remain discoverable.
        XCTAssertEqual(prepared.offeredSchemaIDs, ["songyan_pinyin"])
        XCTAssertEqual(
            Set(prepared.schemaIDs),
            Set(["songyan_pinyin", "songyan_flypy", "songyan_double_pinyin", "songyan_mspy"]))
        XCTAssertTrue(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: prepared.offeredSchemaIDs))
        XCTAssertTrue(SongyanPinyinScheme.isSongyanPinyin(sourceFiles: prepared.sourceFiles))
        XCTAssertEqual(
            SongyanPinyinScheme.targetSchemaIDs(in: prepared.schemaIDs),
            ["songyan_pinyin", "songyan_flypy", "songyan_double_pinyin", "songyan_mspy"])

        // Updating Songyan Pinyin must carry over both `.sygr` models and user `songyan_app_settings.yaml`.
        let customSettings = SongyanPinyinSettings(
            scriptMode: .traditionalHK,
            englishMixed: false,
            emojiEnabled: true,
            performanceTier: .balance,
            cantoneseLexicon: true
        )
        let customYAMLString = SongyanPinyinPatch.renderSettingsYAML(customSettings)
        XCTAssertTrue(customYAMLString.contains("dictionary: songyan_pinyin_yue"))
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(customYAMLString)?.cantoneseLexicon, true)
        XCTAssertEqual(
            SongyanPinyinPatch.parseSettingsYAML(SongyanPinyinPatch.renderSettingsYAML(.default))?.cantoneseLexicon,
            false)
        let customYAML = Data(customYAMLString.utf8)
        let modelURL = scratch.appendingPathComponent("songyan_gram_12m.sygr")
        try Data("SYGR_DUMMY".utf8).write(to: modelURL)
        let modelResource = try RecipeFileResource.reference(at: modelURL)
        let installed = InstalledRecipeSources(
            files: [SongyanPinyinScheme.settingsFileName: customYAML],
            fileResources: ["songyan_gram_12m.sygr": modelResource],
            receipts: [])
        let carried = try prepared.carryingModels(from: installed)
        let carriedBytes = try XCTUnwrap(carried.preparedBytes(for: SongyanPinyinScheme.settingsFileName))
        let carriedYAML = try XCTUnwrap(String(data: carriedBytes, encoding: .utf8))
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(carriedYAML), customSettings.normalized())
        XCTAssertEqual(carried.fileResources["songyan_gram_12m.sygr"]?.sha256, modelResource.sha256)
    }

    func testLegacyJSONWithFuzzyPairsDecodesCleanly() throws {
        let data = Data(#"{"fuzzyPairs":["z-zh","uan-uang"],"englishMixed":false}"#.utf8)
        let decoded = try JSONDecoder().decode(SongyanPinyinSettings.self, from: data)
        XCTAssertFalse(decoded.englishMixed)
    }

    func testPerformanceTiersExposeExactlyThreeIOSLevelsAndRoundTripYAML() throws {
        // iOS intentionally excludes desktop/Android `aggressive` to stay under Jetsam memory limits.
        XCTAssertEqual(
            SongyanPinyinSettings.PerformanceTier.allCases,
            [.off, .light, .balance])
        XCTAssertEqual(SongyanPinyinSettings.PerformanceTier.off.requiredFiles, [])
        XCTAssertEqual(
            SongyanPinyinSettings.PerformanceTier.light.requiredFiles.map(\.fileName),
            ["songyan_gram_12m.sygr", "songyan_lm_18m_q4.sylm"])
        XCTAssertEqual(
            SongyanPinyinSettings.PerformanceTier.balance.requiredFiles.map(\.fileName),
            ["songyan_gram_12m.sygr", "songyan_lm_30m_q4.sylm"])
        XCTAssertEqual(
            SongyanPinyinSettings.PerformanceTier.grammar12m.url.absoluteString,
            "https://huggingface.co/Suzukaa-a/songyan-lm/resolve/main/models/songyan_gram_12m.sygr")
        XCTAssertEqual(
            SongyanPinyinSettings.PerformanceTier.lm18m.url.absoluteString,
            "https://huggingface.co/Suzukaa-a/songyan-lm/resolve/main/models/songyan_lm_18m_q4.sylm")
        XCTAssertEqual(
            SongyanPinyinSettings.PerformanceTier.lm30m.url.absoluteString,
            "https://huggingface.co/Suzukaa-a/songyan-lm/resolve/main/models/songyan_lm_30m_q4.sylm")

        let lightSettings = SongyanPinyinSettings(performanceTier: .light)
        let lightYAML = SongyanPinyinPatch.renderSettingsYAML(lightSettings)
        XCTAssertTrue(lightYAML.contains("  model: songyan_gram_12m.sygr\n"), lightYAML)
        XCTAssertTrue(lightYAML.contains("  model: songyan_lm_18m_q4.sylm\n"), lightYAML)
        XCTAssertTrue(lightYAML.contains("  tier3: true\n"), lightYAML)
        XCTAssertTrue(lightYAML.contains("  tier3_on_demand: false\n"), lightYAML)
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(lightYAML), lightSettings)

        let balanceSettings = SongyanPinyinSettings(performanceTier: .balance)
        let balanceYAML = SongyanPinyinPatch.renderSettingsYAML(balanceSettings)
        XCTAssertTrue(balanceYAML.contains("  model: songyan_gram_12m.sygr\n"), balanceYAML)
        XCTAssertTrue(balanceYAML.contains("  model: songyan_lm_30m_q4.sylm\n"), balanceYAML)
        XCTAssertTrue(balanceYAML.contains("  tier3: true\n"), balanceYAML)
        XCTAssertTrue(balanceYAML.contains("  tier3_on_demand: false\n"), balanceYAML)
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(balanceYAML), balanceSettings)

        // Legacy YAML without model/tier3 fields defaults cleanly to `.off`.
        let legacyYAML = """
            schema_settings_version: 1
            script_reset: 0
            songyan_grammar:
              edge_penalty: -8.0
              no_model_edge_penalty: -5.0
              max_homophones: 8
            songyan_lm:
              sentence_prior_weight: 0.25
            """
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(legacyYAML)?.performanceTier, .off)

        // Recipe with optional grammar file still has zero .custom.yaml patch targets.
        let grammarRecipe = try XCTUnwrap(
            try SongyanPinyinPatch.makeRecipe(
                schemaIDs: SongyanPinyinScheme.allSchemaIDs,
                installGrammarFileName: SongyanPinyinSettings.PerformanceTier.grammar12mFileName))
        XCTAssertTrue(grammarRecipe.patchTargets.isEmpty)
        XCTAssertEqual(
            grammarRecipe.installPatterns,
            [SongyanPinyinScheme.settingsFileName, "songyan_gram_12m.sygr"])
    }

    func testWiringDefaultTypoRepairFilterAddsManagedFilterBlockForSupportedSchemas() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("songyan-typo-filter-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let files: [String: String] = [
            "manifest.yaml": "id: songyan-pinyin\nname: 松烟拼音\nschemaSettingsContractVersion: 1\n",
            "default.yaml":
                "schema_list:\n  - schema: songyan_pinyin\n  - schema: songyan_flypy\n  - schema: songyan_mspy\n",
            "songyan_pinyin.schema.yaml": "schema:\n  schema_id: songyan_pinyin\n  name: 松烟拼音\n",
            "songyan_flypy.schema.yaml": "schema:\n  schema_id: songyan_flypy\n  name: 小鹤双拼\n",
            "songyan_mspy.schema.yaml": "schema:\n  schema_id: songyan_mspy\n  name: 微软双拼\n",
        ]
        for (name, content) in files {
            try Data(content.utf8).write(to: source.appendingPathComponent(name))
        }

        let manager = RecipePackageManager(rootURL: root.appendingPathComponent("store"))
        let prepared = try manager.prepareSchemeImport(directory: source)
        let wired = try SongyanPinyinPatch.wiringDefaultTypoRepairFilter(in: prepared)

        let pinyinCustom = try XCTUnwrap(
            wired.preparedBytes(for: "songyan_pinyin.custom.yaml").flatMap { String(data: $0, encoding: .utf8) })
        let flypyCustom = try XCTUnwrap(
            wired.preparedBytes(for: "songyan_flypy.custom.yaml").flatMap { String(data: $0, encoding: .utf8) })
        let expectedMarker = "# Rx: \(prepared.declaration.id):\(NeuralLanguageModelRecipe.recipeName): {"
        XCTAssertTrue(pinyinCustom.contains(expectedMarker), pinyinCustom)
        XCTAssertTrue(pinyinCustom.contains("engine/filters/@after last: songyan_lm_filter"), pinyinCustom)
        XCTAssertFalse(pinyinCustom.contains("translator/max_sentences"), pinyinCustom)
        let mspyCustom = try XCTUnwrap(
            wired.preparedBytes(for: "songyan_mspy.custom.yaml").flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(flypyCustom.contains("engine/filters/@after last: songyan_lm_filter"), flypyCustom)
        XCTAssertTrue(mspyCustom.contains("engine/filters/@after last: songyan_lm_filter"), mspyCustom)

        // Idempotent when called a second time.
        let again = try SongyanPinyinPatch.wiringDefaultTypoRepairFilter(in: wired)
        XCTAssertEqual(
            again.preparedBytes(for: "songyan_pinyin.custom.yaml"),
            wired.preparedBytes(for: "songyan_pinyin.custom.yaml"))
    }

    func testManagedModelInventoryAndUpgradePendingDetection() {
        typealias Tier = SongyanPinyinSettings.PerformanceTier
        XCTAssertTrue(Tier.isManagedNeuralFileName("songyan_lm_18m_q4.sylm"))
        XCTAssertTrue(Tier.isManagedNeuralFileName("SONGYAN_LM_30M_Q4.SYLM"))
        XCTAssertTrue(Tier.isManagedNeuralFileName("songyan_lm_50m_q4.sylm"))
        XCTAssertTrue(Tier.isManagedGrammarFileName("songyan_gram_12m.sygr"))
        XCTAssertTrue(Tier.isManagedFileName("songyan_lm_18m_q4.sylm"))
        XCTAssertFalse(Tier.isManagedFileName("user_custom_model.sylm"))

        XCTAssertEqual(
            Tier.light.supersededManagedNeuralFileNames,
            Set(["songyan_lm_30m_q4.sylm", "songyan_lm_50m_q4.sylm"]))
        XCTAssertEqual(
            Tier.balance.supersededManagedNeuralFileNames,
            Set(["songyan_lm_18m_q4.sylm", "songyan_lm_50m_q4.sylm"]))
        XCTAssertEqual(
            Tier.off.supersededManagedNeuralFileNames,
            Tier.knownManagedNeuralFileNames)

        // `.off` never reports a pending upgrade.
        XCTAssertFalse(Tier.off.hasManagedUpgradePending(activeModelName: "songyan_lm_18m_q4.sylm"))
        // Matching active file on `.light` has no pending upgrade.
        XCTAssertFalse(Tier.light.hasManagedUpgradePending(activeModelName: "songyan_lm_18m_q4.sylm"))
        XCTAssertTrue(Tier.light.hasManagedUpgradePending(activeModelName: "songyan_lm_30m_q4.sylm"))
        XCTAssertTrue(Tier.balance.hasManagedUpgradePending(activeModelName: nil))
        XCTAssertFalse(Tier.balance.hasManagedUpgradePending(activeModelName: "user.sylm"))
    }

    func testGrammarRepairPreservesSchemeOverrideAndFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("songyan-grammar-repair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = RecipePackageManager(rootURL: root.appendingPathComponent("store"))
        let schemaIDs = ["songyan_pinyin", "songyan_flypy"]
        let deploy: RecipePackageManager.Deploy = { deployment in
            let build = deployment.userDataURL.appendingPathComponent("build")
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            try Data("schema_list: [{schema: songyan_pinyin}, {schema: songyan_flypy}]\n".utf8).write(
                to: build.appendingPathComponent("default.yaml"))
            for id in schemaIDs {
                try Data("schema: {schema_id: \(id)}\n".utf8).write(
                    to: build.appendingPathComponent(id + ".schema.yaml"))
            }
            return .init(
                availableComponents: [],
                validatedSchemaID: "songyan_pinyin",
                validatedEnabledSchemaIDs: schemaIDs)
        }

        // The recipe's settings file refers to both, and an install refuses a package that lacks them.
        var packageFiles = basePackageFiles
        packageFiles["songyan_algebra.yaml"] = Data("fuzzy_empty: []\n".utf8)
        packageFiles["songyan_symbols.yaml"] = Data("half_shape_paired: {}\n".utf8)

        let managedGrammar = SongyanPinyinSettings.PerformanceTier.grammar12mFileName
        let damagedData = Data("damaged-sygr".utf8)
        let damagedURL = root.appendingPathComponent("damaged.sygr")
        try damagedData.write(to: damagedURL)
        let damagedResource = try RecipeFileResource.reference(at: damagedURL)

        let lightSettings = SongyanPinyinSettings(performanceTier: .light)
        let initialRecipe = try XCTUnwrap(
            try SongyanPinyinPatch.makeRecipe(schemaIDs: schemaIDs, installGrammarFileName: managedGrammar))
        var initialFiles = packageFiles
        initialFiles[initialRecipe.path] = initialRecipe.source
        initialFiles[SongyanPinyinScheme.settingsFileName] = Data(
            SongyanPinyinPatch.renderSettingsYAML(lightSettings).utf8)
        let initialPlan = try DeclarativeRecipePlan(
            recipe: initialRecipe,
            packageReference: "pkg-songyan",
            selectedRecipe: try XCTUnwrap(initialRecipe.declaredName),
            arguments: [],
            packageFiles: initialFiles,
            existingFiles: packageFiles,
            packageFileResources: [managedGrammar: damagedResource])
        _ = try await manager.installRecipePlan(
            initialPlan, packageID: "pkg-songyan", schemaID: "songyan_pinyin", deploy: deploy)

        // User chooses a separate grammar model for `songyan_flypy` on the grammar model page.
        let customGrammar = "custom_flypy.gram"
        let customData = Data("custom-flypy-grammar".utf8)
        let customURL = root.appendingPathComponent(customGrammar)
        try customData.write(to: customURL)
        let customResource = try RecipeFileResource.reference(at: customURL)

        let afterInitialInstall = try await manager.activeInstallation()
        let afterInitial = try XCTUnwrap(afterInitialInstall)
        let sourcesAfterInitial = try RecipePackageManager.readInstalledRecipeSources(
            resources: afterInitial.resourceURL)
        let snapshotAfterInitial = try RecipePackageManager.readRecipeWorkspaceSnapshot(
            resources: afterInitial.resourceURL, userConfiguration: afterInitial.userDataURL)
        let bindRecipe = try GrammarModelRecipe.make(modelPath: customGrammar, bindingSchemaIDs: ["songyan_flypy"])
        var bindFiles = sourcesAfterInitial.files
        bindFiles[bindRecipe.path] = bindRecipe.source
        var bindResources = sourcesAfterInitial.fileResources
        bindResources[customGrammar] = customResource
        let bindPlan = try DeclarativeRecipePlan(
            recipe: bindRecipe,
            packageReference: "pkg-songyan",
            selectedRecipe: try XCTUnwrap(bindRecipe.declaredName),
            arguments: [],
            packageFiles: bindFiles,
            existingFiles: snapshotAfterInitial.files,
            sourceRevision: afterInitial.installation.revision,
            expectedGeneration: afterInitial.installation.generation,
            packageFileResources: bindResources,
            existingFileResources: snapshotAfterInitial.fileResources,
            userCustomBaseline: snapshotAfterInitial.userCustomFiles,
            managedGrammar: true)
        _ = try await manager.installRecipePlan(
            bindPlan, packageID: "pkg-songyan", schemaID: "songyan_pinyin", deploy: deploy)

        // Repair replaces only the damaged managed grammar file without restoring overrides or
        // removing other grammar resources.
        let repairedData = Data("repaired-sygr".utf8)
        let repairedURL = root.appendingPathComponent("repaired.sygr")
        try repairedData.write(to: repairedURL)
        let repairedResource = try RecipeFileResource.reference(at: repairedURL)

        let beforeRepairInstall = try await manager.activeInstallation()
        let beforeRepair = try XCTUnwrap(beforeRepairInstall)
        let sourcesBeforeRepair = try RecipePackageManager.readInstalledRecipeSources(
            resources: beforeRepair.resourceURL)
        let snapshotBeforeRepair = try RecipePackageManager.readRecipeWorkspaceSnapshot(
            resources: beforeRepair.resourceURL, userConfiguration: beforeRepair.userDataURL)
        let repairRecipe = try XCTUnwrap(
            try SongyanPinyinPatch.makeRecipe(schemaIDs: schemaIDs, installGrammarFileName: managedGrammar))
        var repairFiles = sourcesBeforeRepair.files
        repairFiles[repairRecipe.path] = repairRecipe.source
        repairFiles[SongyanPinyinScheme.settingsFileName] = Data(
            SongyanPinyinPatch.renderSettingsYAML(lightSettings).utf8)
        var repairResources = sourcesBeforeRepair.fileResources
        repairResources[managedGrammar] = repairedResource
        let repairPlan = try DeclarativeRecipePlan(
            recipe: repairRecipe,
            packageReference: "pkg-songyan",
            selectedRecipe: try XCTUnwrap(repairRecipe.declaredName),
            arguments: [],
            packageFiles: repairFiles,
            existingFiles: snapshotBeforeRepair.files,
            sourceRevision: beforeRepair.installation.revision,
            expectedGeneration: beforeRepair.installation.generation,
            packageFileResources: repairResources,
            existingFileResources: snapshotBeforeRepair.fileResources,
            userCustomBaseline: snapshotBeforeRepair.userCustomFiles)
        _ = try await manager.installRecipePlan(
            repairPlan, packageID: "pkg-songyan", schemaID: "songyan_pinyin", deploy: deploy)

        let afterRepairInstall = try await manager.activeInstallation()
        let afterRepair = try XCTUnwrap(afterRepairInstall)
        let sourcesAfterRepair = try RecipePackageManager.readInstalledRecipeSources(
            resources: afterRepair.resourceURL)
        let snapshotAfterRepair = try RecipePackageManager.readRecipeWorkspaceSnapshot(
            resources: afterRepair.resourceURL, userConfiguration: afterRepair.userDataURL)

        // The damaged managed grammar file was replaced with the repaired bytes.
        XCTAssertEqual(
            try Data(contentsOf: afterRepair.resourceURL.appendingPathComponent(managedGrammar)),
            repairedData)
        XCTAssertEqual(snapshotAfterRepair.fileResources[managedGrammar]?.sha256, repairedResource.sha256)

        // `songyan_flypy` still keeps its chosen grammar model override and file.
        XCTAssertEqual(sourcesAfterRepair.grammarOverrides.map(\.schemaID), ["songyan_flypy"])
        XCTAssertEqual(
            GrammarModelRecipe.overrides(in: sourcesAfterRepair, files: snapshotAfterRepair.files).map(\.schemaID),
            ["songyan_flypy"])
        let flypyCustom = try String(
            contentsOf: afterRepair.userDataURL.appendingPathComponent("songyan_flypy.custom.yaml"),
            encoding: .utf8)
        XCTAssertTrue(flypyCustom.contains("grammar/language: \"custom_flypy\""), flypyCustom)
        XCTAssertEqual(
            try Data(contentsOf: afterRepair.resourceURL.appendingPathComponent(customGrammar)),
            customData)
        XCTAssertEqual(snapshotAfterRepair.fileResources[customGrammar]?.sha256, customResource.sha256)
    }
}
