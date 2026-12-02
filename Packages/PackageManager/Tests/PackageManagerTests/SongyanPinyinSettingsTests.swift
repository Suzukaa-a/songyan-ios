import XCTest

@testable import PackageManager

final class SongyanPinyinSettingsTests: XCTestCase {
    private var basePackageFiles: [String: Data] {
        [
            "default.yaml": Data(
                "schema_list:\n  - schema: songyan_pinyin\n  - schema: songyan_flypy\n  - schema: songyan_t9\n".utf8),
            "songyan_pinyin.schema.yaml": Data(
                "schema:\n  schema_id: songyan_pinyin\n  name: Songyan Pinyin\n".utf8),
            "songyan_flypy.schema.yaml": Data(
                "schema:\n  schema_id: songyan_flypy\n  name: Songyan Flypy\n".utf8),
            "songyan_t9.schema.yaml": Data(
                "schema:\n  schema_id: songyan_t9\n  name: Songyan T9\n".utf8),
        ]
    }

    func testDetectionGateMatchesOnlySongyanPinyin() {
        XCTAssertTrue(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["songyan_pinyin"]))
        XCTAssertTrue(
            SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["songyan_pinyin", "songyan_flypy", "songyan_t9"]))

        // Built-in basic pinyin and third-party schemes must never activate dedicated UI or patches.
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["songyan_quanpin"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["rime_ice", "double_pinyin_flypy"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["rime_frost"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["wanxiang"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["luna_pinyin"]))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: []))
        // Even a sibling ID alone without primary `songyan_pinyin` fails closed.
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(schemaIDs: ["songyan_flypy"]))
    }

    func testSourceDetectionRequiresExactSchemaID() {
        let valid = ["songyan_pinyin.schema.yaml": Data("schema:\n  schema_id: songyan_pinyin\n".utf8)]
        let spoofed = ["songyan_pinyin.schema.yaml": Data("schema:\n  schema_id: rime_ice\n".utf8)]
        let other = ["rime_ice.schema.yaml": Data("schema:\n  schema_id: rime_ice\n".utf8)]

        XCTAssertTrue(SongyanPinyinScheme.isSongyanPinyin(sourceFiles: valid))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(sourceFiles: spoofed))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(sourceFiles: other))
        XCTAssertFalse(SongyanPinyinScheme.isSongyanPinyin(sourceFiles: [:]))
    }

    func testNonSongyanSchemeProducesNoRecipe() throws {
        let settings = SongyanPinyinSettings(fuzzyPairs: ["z-zh", "r-l"], englishMixed: false)
        let recipe = try SongyanPinyinPatch.makeRecipe(
            settings: settings,
            schemaIDs: ["rime_ice", "double_pinyin_flypy"],
            customFiles: [:],
            packageReference: "pkg-rime-ice")
        XCTAssertNil(recipe)
    }

    func testDeclarativePlanPreservesHandEditedCustomYAMLAndSiblingFiles() throws {
        let userMain = "# Hand-written user rules\npatch:\n  menu/page_size: 9\n  translator/enable_user_dict: false\n"
        let userFlypy = "# Flypy user rules\npatch:\n  menu/page_size: 7\n"
        var existing = basePackageFiles
        existing["songyan_pinyin.custom.yaml"] = Data(userMain.utf8)
        existing["songyan_flypy.custom.yaml"] = Data(userFlypy.utf8)

        let settings = SongyanPinyinSettings(
            fuzzyPairs: ["uan-uang", "z-zh", "r-l"],
            scriptMode: .traditionalTW,
            englishMixed: false,
            emojiEnabled: false,
            punctuationMode: .englishHalf,
            smartPairedPunctuation: false,
            quickDateTime: false)
        let recipe = try XCTUnwrap(
            try SongyanPinyinPatch.makeRecipe(
                settings: settings,
                schemaIDs: ["songyan_pinyin", "songyan_flypy", "songyan_t9"],
                customFiles: existing,
                packageReference: "pkg-songyan"))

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

        let mainOut = String(decoding: try XCTUnwrap(plan.files["songyan_pinyin.custom.yaml"]), as: UTF8.self)
        XCTAssertTrue(mainOut.hasPrefix(userMain), mainOut)
        XCTAssertTrue(mainOut.contains("# Rx: pkg-songyan:songyan-pinyin-settings: {"), mainOut)
        XCTAssertTrue(mainOut.contains("fuzz/^zh/z/"), mainOut)
        XCTAssertTrue(mainOut.contains("fuzz/^r/l/"), mainOut)
        XCTAssertTrue(mainOut.contains("fuzz/uan(?!g)/uang/"), mainOut)
        XCTAssertTrue(mainOut.contains("\"traditionalization/opencc_config\": \"s2tw.json\""), mainOut)
        XCTAssertTrue(mainOut.contains("\"switches/@songyan_en/reset\": 0"), mainOut)
        XCTAssertTrue(mainOut.contains("\"switches/@emoji/reset\": 0"), mainOut)
        XCTAssertTrue(mainOut.contains("\"switches/@ascii_punct/reset\": 1"), mainOut)
        XCTAssertTrue(mainOut.contains("\"songyan_punct/paired_symbols\": false"), mainOut)
        XCTAssertTrue(mainOut.contains("\"songyan_quick_triggers/date_time\": false"), mainOut)

        let flypyOut = String(decoding: try XCTUnwrap(plan.files["songyan_flypy.custom.yaml"]), as: UTF8.self)
        XCTAssertTrue(flypyOut.hasPrefix(userFlypy), flypyOut)
        XCTAssertTrue(flypyOut.contains("fuzz/^zh/z/"), flypyOut)
        XCTAssertTrue(flypyOut.contains("\"switches/@songyan_en/reset\": 0"), flypyOut)

        // T9 receives shared switches but never alphabetic fuzzy rules.
        let t9Out = String(decoding: try XCTUnwrap(plan.files["songyan_t9.custom.yaml"]), as: UTF8.self)
        XCTAssertFalse(t9Out.contains("speller/algebra"), t9Out)
        XCTAssertTrue(t9Out.contains("\"switches/@songyan_en/reset\": 0"), t9Out)

        let artifact = String(
            decoding: try XCTUnwrap(plan.files[SongyanPinyinScheme.settingsFileName]), as: UTF8.self)
        XCTAssertEqual(SongyanPinyinPatch.parseSettingsYAML(artifact), settings.normalized())
    }

    func testUserOwnedKeysYieldWithoutDroppingNonConflictingManagedSettings() throws {
        let userCustom =
            "patch:\n  speller/algebra/+:\n    - derive/^z/zh/\n  traditionalization/opencc_config: custom.json\n  menu/page_size: 8\n"
        var existing = basePackageFiles
        existing["songyan_pinyin.custom.yaml"] = Data(userCustom.utf8)

        let owned = SongyanPinyinPatch.userOwnedFeatures(
            customYAML: existing["songyan_pinyin.custom.yaml"],
            packageReference: "pkg-songyan")
        XCTAssertEqual(owned, [.fuzzyPinyin, .scriptMode])

        let settings = SongyanPinyinSettings(
            fuzzyPairs: ["z-zh", "n-l"],
            scriptMode: .traditionalHK,
            englishMixed: false,
            emojiEnabled: true)
        let recipe = try XCTUnwrap(
            try SongyanPinyinPatch.makeRecipe(
                settings: settings,
                schemaIDs: ["songyan_pinyin"],
                customFiles: existing,
                packageReference: "pkg-songyan"))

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

        let out = String(decoding: try XCTUnwrap(plan.files["songyan_pinyin.custom.yaml"]), as: UTF8.self)
        XCTAssertTrue(out.hasPrefix(userCustom), out)
        let managed = try XCTUnwrap(out.components(separatedBy: "# Rx: pkg-songyan:songyan-pinyin-settings: {").last)
        XCTAssertFalse(managed.contains("speller/algebra"), managed)
        XCTAssertFalse(managed.contains("traditionalization"), managed)
        XCTAssertTrue(managed.contains("\"switches/@songyan_en/reset\": 0"), managed)
        XCTAssertTrue(managed.contains("\"switches/@emoji/reset\": 1"), managed)
    }

    func testRepeatedSavesReplaceOnlyOurBlockAndKeepForeignBlocks() throws {
        let initial =
            "# user comment\npatch:\n  menu/page_size: 6\n__patch:\n# Rx: other:plugin: {\n  - patch/+:\n      translator/enable_sentence: true\n# }\n"
        var existing = basePackageFiles
        existing["songyan_pinyin.custom.yaml"] = Data(initial.utf8)

        func apply(_ settings: SongyanPinyinSettings, onto files: [String: Data]) throws -> [String: Data] {
            let recipe = try XCTUnwrap(
                try SongyanPinyinPatch.makeRecipe(
                    settings: settings,
                    schemaIDs: ["songyan_pinyin"],
                    customFiles: files,
                    packageReference: "pkg-songyan"))
            var inputs = basePackageFiles
            inputs[recipe.path] = recipe.source
            inputs[SongyanPinyinScheme.settingsFileName] = Data(
                SongyanPinyinPatch.renderSettingsYAML(settings).utf8)
            return try DeclarativeRecipePlan(
                recipe: recipe,
                packageReference: "pkg-songyan",
                selectedRecipe: recipe.declaredName!,
                arguments: [],
                packageFiles: inputs,
                existingFiles: files
            ).files
        }

        let first = try apply(SongyanPinyinSettings(fuzzyPairs: ["z-zh"], englishMixed: false), onto: existing)
        let second = try apply(SongyanPinyinSettings(fuzzyPairs: ["n-l"], englishMixed: true), onto: first)
        let out = String(decoding: try XCTUnwrap(second["songyan_pinyin.custom.yaml"]), as: UTF8.self)
        XCTAssertTrue(out.contains("# user comment"), out)
        XCTAssertTrue(out.contains("menu/page_size: 6"), out)
        XCTAssertTrue(out.contains("# Rx: other:plugin: {"), out)
        XCTAssertTrue(out.contains("translator/enable_sentence: true"), out)
        XCTAssertFalse(out.contains("fuzz/^zh/z/"), out)
        XCTAssertTrue(out.contains("fuzz/^n/l/"), out)
        XCTAssertEqual(out.components(separatedBy: "# Rx: pkg-songyan:songyan-pinyin-settings: {").count - 1, 1)
    }

    func testUnclosedManagedBlockFailsClosedAsUserOwned() {
        let damaged = Data(
            "__patch:\n# Rx: pkg-songyan:songyan-pinyin-settings: {\n  - patch/+:\n      switches/@emoji/reset: 0\n"
                .utf8)
        let owned = SongyanPinyinPatch.userOwnedFeatures(customYAML: damaged, packageReference: "pkg-songyan")
        XCTAssertEqual(owned, Set(SongyanPinyinSettings.FeatureGroup.allCases))
    }

    func testNormalizationOrdersAndDeduplicatesElevenFuzzyPairs() {
        let raw = SongyanPinyinSettings(fuzzyPairs: ["uan-uang", "unknown", "z-zh", "z-zh", "ian-iang"])
        let normalized = raw.normalized()
        XCTAssertEqual(normalized.fuzzyPairs, ["z-zh", "ian-iang", "uan-uang"])
        XCTAssertEqual(SongyanPinyinSettings.FuzzyPair.allCases.count, 11)
    }
}
