import KeyboardCore
import XCTest
import Yams

@testable import PackageManager

final class PredictionTests: XCTestCase {
    private func compiled(
        id: String, processors: [String] = ["speller", "selector", "express_editor"],
        translators: [String] = ["script_translator"],
        alphabet: String? = "zyxwvutsrqponmlkjihgfedcba", extra: String = ""
    ) -> Data {
        var lines = ["schema:", "  schema_id: \(id)", "  name: Test", "engine:", "  processors:"]
        lines += processors.map { "    - \"\($0)\"" }
        lines.append("  translators:")
        lines += translators.map { "    - \"\($0)\"" }
        lines.append("speller:")
        if let alphabet { lines.append("  alphabet: \(alphabet)") }
        lines += ["translator:", "  dictionary: test_dict"]
        if !extra.isEmpty { lines.append(extra) }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// Byte layout of librime-predict `predict::Metadata` (format[32], checksum, two
    /// OffsetPtr+size pairs), with both regions placed right after the header.
    private func database(
        keyUnits: UInt32 = 4, valueBytes: UInt32 = 16, format: String = "Rime::Predict/1.0",
        truncate: Int = 0
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: 52)
        for (i, b) in format.utf8.prefix(31).enumerated() { bytes[i] = b }
        func put(_ value: UInt32, at: Int) {
            for i in 0..<4 { bytes[at + i] = UInt8((value >> (8 * UInt32(i))) & 0xff) }
        }
        let keyStart: UInt32 = 52, valueStart = 52 + keyUnits * 4
        put(keyStart - 36, at: 36)
        put(keyUnits, at: 40)
        put(valueStart - 44, at: 44)
        put(valueBytes, at: 48)
        bytes += [UInt8](repeating: 1, count: Int(keyUnits * 4 + valueBytes))
        return Data(bytes.dropLast(truncate))
    }

    func testDatabaseHeaderIsStructurallyChecked() throws {
        let valid = database()
        XCTAssertNoThrow(try Prediction.validateHeader(valid.prefix(52), fileSize: valid.count))
        let bad = database(format: "Rime::Table/4.0")
        XCTAssertThrowsError(try Prediction.validateHeader(bad.prefix(52), fileSize: bad.count))
        let truncated = database(truncate: 1)
        XCTAssertThrowsError(try Prediction.validateHeader(truncated.prefix(52), fileSize: truncated.count))
        let emptyTrie = database(keyUnits: 0)
        XCTAssertThrowsError(try Prediction.validateHeader(emptyTrie.prefix(52), fileSize: emptyTrie.count))
        XCTAssertThrowsError(try Prediction.validateHeader(Data("Rime::Predict/".utf8), fileSize: 14))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        try valid.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNoThrow(try Prediction.validateDatabase(at: url))
    }

    /// 14/9-key companions are generated from the compiled source and keep its prediction
    /// wiring unchanged; a source without prediction yields companions without it.
    func testCompanionsInheritThePredictionWiring() throws {
        let sourceProcessors = ["predictor", "speller", "selector", "express_editor"]
        let sourceTranslators = ["predict_translator", "script_translator"]
        let source = compiled(
            id: "src", processors: sourceProcessors, translators: sourceTranslators,
            extra:
                "songyan_prediction: true\npredictor:\n  db: predict.db\n  max_candidates: 8\nswitches:\n  - name: prediction\n    reset: 1"
        )
        for nine in [false, true] {
            let data = try CompactSchemaAdapter.generate(
                compiled: source, sourceID: "src", fold: nine ? .phone9 : .merged14, displayCapability: nil)
            let root = try XCTUnwrap(Yams.load(yaml: String(decoding: data, as: UTF8.self)) as? [String: Any])
            let engine = try XCTUnwrap(root["engine"] as? [String: Any])
            let processors = try XCTUnwrap(engine["processors"] as? [String])
            let translators = try XCTUnwrap(engine["translators"] as? [String])
            XCTAssertEqual(processors.first, "predictor", "nineKey=\(nine)")
            XCTAssertEqual(translators.first, "predict_translator", "nineKey=\(nine)")
            XCTAssertTrue(
                Prediction.sameWiring(sourceProcessors + sourceTranslators, processors + translators),
                "nineKey=\(nine)")
        }
        let plain = try CompactSchemaAdapter.generate(
            compiled: compiled(id: "src"), sourceID: "src", fold: .phone9, displayCapability: nil)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("predict"))
        XCTAssertFalse(Prediction.sameWiring(sourceProcessors + sourceTranslators, ["speller", "script_translator"]))
    }

    func testRootLevelDatabasesAreFileResources() {
        XCTAssertTrue(RecipeResourceBudget.isModel("predict.db"))
        XCTAssertTrue(Prediction.isDatabasePath("my_predict.db"))
        XCTAssertFalse(Prediction.isDatabasePath("lua/predict.db"))
        XCTAssertFalse(Prediction.isDatabasePath(".db"))
        XCTAssertFalse(Prediction.isDatabasePath("predict.db.yaml"))
    }

    /// A scheme package that mounts its own predictor and ships predict.db: the database is
    /// installed by reference (header-checked).
    func testSchemePackageShippingPredictDbIsCheckedAndKept() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("predict-pkg-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let schema = compiled(
            id: "own", processors: ["predictor", "speller"],
            translators: ["predict_translator", "script_translator"], extra: "predictor:\n  db: predict.db")
        try schema.write(to: root.appendingPathComponent("own.schema.yaml"))
        try Data("---\nname: test_dict\nversion: \"1\"\n...\n你\tni\n".utf8).write(
            to: root.appendingPathComponent("test_dict.dict.yaml"))
        try database().write(to: root.appendingPathComponent("predict.db"))
        let manager = RecipePackageManager(rootURL: root.appendingPathComponent("store"))
        let prepared = try manager.prepareSchemeImport(directory: root)
        XCTAssertNotNil(prepared.fileResources["predict.db"], "predict.db travels as a file resource")
        XCTAssertNil(prepared.sourceFiles["predict.db"])
        XCTAssertTrue(prepared.manifest.files.contains { $0.path == "predict.db" })

        try Data("SQLite format 3\u{0}".utf8 + Data(repeating: 0, count: 64)).write(
            to: root.appendingPathComponent("predict.db"))
        XCTAssertThrowsError(try manager.prepareSchemeImport(directory: root), "a non-predict .db fails closed")
    }

    func testPlanRejectsInvalidSuppliedDatabase() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        try Data(repeating: 7, count: 128).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let resource = try RecipeFileResource.reference(at: url)
        let recipe = try DeclarativeRecipe(
            path: "predict.recipe.yaml",
            source: Data("recipe:\n  Rx: predict\ninstall_files:\n  - predict.db\n".utf8))
        XCTAssertThrowsError(
            try DeclarativeRecipePlan(
                recipe: recipe, packageReference: "pkg", selectedRecipe: "predict", arguments: [],
                packageFiles: [:], existingFiles: [:], packageFileResources: ["predict.db": resource]))
    }
}
