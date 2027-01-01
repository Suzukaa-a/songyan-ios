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
        }
        let plain = try CompactSchemaAdapter.generate(
            compiled: compiled(id: "src"), sourceID: "src", fold: .phone9, displayCapability: nil)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("predict"))
    }

    func testOnlyRootLevelDatabasesAreFileResources() {
        XCTAssertTrue(RecipeResourceBudget.isModel("predict.db"))
        XCTAssertTrue(RecipeResourceBudget.isDatabase("my_predict.db"))
        XCTAssertFalse(RecipeResourceBudget.isDatabase("lua/predict.db"))
        XCTAssertFalse(RecipeResourceBudget.isDatabase(".db"))
        XCTAssertFalse(RecipeResourceBudget.isDatabase("predict.db.yaml"))
    }

    /// A scheme package that mounts its own predictor and ships predict.db still imports: the
    /// database travels by reference whatever it contains, and may also be absent.
    func testSchemePackageWithItsOwnPredictorImports() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("predict-pkg-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let schema = compiled(
            id: "own", processors: ["predictor", "speller"],
            translators: ["predict_translator", "script_translator"], extra: "predictor:\n  db: predict.db")
        try schema.write(to: root.appendingPathComponent("own.schema.yaml"))
        try Data("---\nname: test_dict\nversion: \"1\"\n...\n你\tni\n".utf8).write(
            to: root.appendingPathComponent("test_dict.dict.yaml"))
        let manager = RecipePackageManager(rootURL: root.appendingPathComponent("store"))
        XCTAssertNoThrow(try manager.prepareSchemeImport(directory: root), "without the database")

        for bytes in [Data("Rime::Predict/1.0".utf8), Data("SQLite format 3".utf8), Data()] {
            try bytes.write(to: root.appendingPathComponent("predict.db"))
            let prepared = try manager.prepareSchemeImport(directory: root)
            XCTAssertEqual(prepared.fileResources["predict.db"]?.size, bytes.count)
            XCTAssertNil(prepared.sourceFiles["predict.db"])
            XCTAssertTrue(prepared.manifest.files.contains { $0.path == "predict.db" })
        }
    }

    /// Nothing reads the database, so a recipe that downloads one is installed without asking for it.
    func testRecipeDoesNotRequireAPredictionDatabase() throws {
        let recipe = try DeclarativeRecipe(
            path: "predict.recipe.yaml",
            source: Data(
                """
                recipe:
                  Rx: predict
                download_files:
                  - predict.db::https://example.com/predict.db
                install_files:
                  - predict.db
                patch_files:
                  own.custom.yaml:
                    - patch/+:
                        menu/page_size: 7

                """.utf8))
        XCTAssertEqual(recipe.downloads, [])
        let plan = try DeclarativeRecipePlan(
            recipe: recipe, packageReference: "pkg", selectedRecipe: "predict", arguments: [],
            packageFiles: [:], existingFiles: [:])
        XCTAssertNotNil(plan.files["own.custom.yaml"])
        XCTAssertNil(plan.fileResources["predict.db"])
    }
}
