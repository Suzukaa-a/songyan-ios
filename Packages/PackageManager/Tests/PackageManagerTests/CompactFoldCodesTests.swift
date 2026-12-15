import KeyboardCore
import XCTest

@testable import PackageManager

/// A layout's own grouping may put codes other than letters on a key; the companion folds them too.
final class CompactFoldCodesTests: XCTestCase {
    func testAMarkSharingALettersKeyFoldsOntoIt() throws {
        // The bundled 14-key grouping, plus `;` on the QW key.
        var map = CompactFold.merged14.map
        map[";"] = "q"
        let fold = try XCTUnwrap(CompactFold.of(kind: .merged14, map: map))
        let physical = try XCTUnwrap(
            CompactSchemaAdapter.physicalFold(sourceAlphabet: "abcdefghijklmnopqrstuvwxyz;", fold: fold))
        XCTAssertTrue(physical.rules.contains("derive/;/q/"), "\(physical.rules)")
        XCTAssertFalse(physical.ignoredCharacters.contains(";"))
        // Without it on a key, `;` is typed as itself, as before.
        let bundled = try XCTUnwrap(
            CompactSchemaAdapter.physicalFold(sourceAlphabet: "abcdefghijklmnopqrstuvwxyz;", fold: .merged14))
        XCTAssertFalse(bundled.rules.contains { $0.hasPrefix("derive/;") })
    }

    func testRegexCharactersAreEscaped() {
        XCTAssertEqual(CompactSchemaAdapter.deriveRule(code: ".", folded: "l"), "derive/\\./l/")
        XCTAssertEqual(CompactSchemaAdapter.deriveRule(code: "/", folded: "l"), "derive|\\/|l|")
        XCTAssertEqual(CompactSchemaAdapter.deriveRule(code: "'", folded: "q"), "derive/'/q/")
    }

    func testAGroupingOfItsOwnIsAGeneratedCompanion() throws {
        var map = CompactFold.merged14.map
        map["w"] = "e"
        map["e"] = "e"
        let fold = try XCTUnwrap(CompactFold.of(kind: .merged14, map: map))
        let id = CompactSchemaAdapter.identifier(sourceID: "pinyin", fold: fold)
        XCTAssertTrue(CompactSchemaAdapter.isGeneratedCompanionID(id), id)
    }

    func testAuxiliaryEnglishPrismsAreRewrittenForPhone9AndMerged14() throws {
        let sourceYAML = """
            schema:
              schema_id: songyan_quanpin
              name: 松烟拼音
            engine:
              translators:
                - script_translator
                - table_translator@en_ext
            speller:
              alphabet: zyxwvutsrqponmlkjihgfedcba
            translator:
              dictionary: songyan_pinyin
              prism: songyan_pinyin
            en_ext:
              dictionary: en_ext
              enable_sentence: false
              enable_completion: true
            """
        let compiled = Data(sourceYAML.utf8)
        let aux9 = CompactSchemaAdapter.auxiliaryPrismCompanions(
            compiled: compiled, sourceID: "songyan_quanpin", fold: .phone9)
        XCTAssertEqual(aux9.count, 1)
        XCTAssertEqual(aux9[0].namespace, "en_ext")
        XCTAssertEqual(aux9[0].dictionary, "en_ext")
        XCTAssertTrue(aux9[0].schemaID.contains("en_ext"))
        XCTAssertTrue(String(decoding: aux9[0].body, as: UTF8.self).contains("xlit/"))

        let aux14 = CompactSchemaAdapter.auxiliaryPrismCompanions(
            compiled: compiled, sourceID: "songyan_quanpin", fold: .merged14)
        XCTAssertEqual(aux14.count, 1)
        XCTAssertEqual(aux14[0].namespace, "en_ext")
        XCTAssertTrue(String(decoding: aux14[0].body, as: UTF8.self).contains("xlit/"))

        let generated9 = try CompactSchemaAdapter.generate(
            compiled: compiled, sourceID: "songyan_quanpin", fold: .phone9,
            adaptedAuxiliaryPrisms: [aux9[0].namespace: aux9[0].schemaID])
        let generatedText = String(decoding: generated9, as: UTF8.self)
        XCTAssertTrue(generatedText.contains("folded_en_filter"))
        XCTAssertTrue(generatedText.contains("initial_quality: 2.5"))
        XCTAssertTrue(generatedText.contains("enable_completion: false"))
    }

    func testNineKeyCompanionRaisesMaxHomophonesTo32WhileCompactLetterKeepsSource() throws {
        let sourceYAML = """
            schema:
              schema_id: songyan_quanpin
              name: 松烟拼音
            engine:
              translators:
                - script_translator
            speller:
              alphabet: zyxwvutsrqponmlkjihgfedcba
            translator:
              dictionary: songyan_pinyin
              prism: songyan_pinyin
              max_homophones: 8
            songyan_grammar:
              max_homophones: 8
            """
        let compiled = Data(sourceYAML.utf8)
        let generated9 = try CompactSchemaAdapter.generate(
            compiled: compiled, sourceID: "songyan_quanpin", fold: .phone9)
        let text9 = String(decoding: generated9, as: UTF8.self)
        XCTAssertTrue(text9.contains("max_homophones: 32"), text9)
        XCTAssertFalse(text9.contains("max_homophones: 8"), text9)

        let generated14 = try CompactSchemaAdapter.generate(
            compiled: compiled, sourceID: "songyan_quanpin", fold: .merged14)
        let text14 = String(decoding: generated14, as: UTF8.self)
        XCTAssertTrue(text14.contains("max_homophones: 8"), text14)
        XCTAssertFalse(text14.contains("max_homophones: 32"), text14)
    }
}
