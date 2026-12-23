import Foundation
import XCTest

@testable import RimeBridge

/// A scheme installed again lives in a new directory, with its grammar model under the same name. An
/// engine started later in the same process has to read the model of its own directory, or the app
/// reports a model that could not be loaded until it is reopened.
final class GrammarModelReloadTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("grammar-reload-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testALaterEngineReadsTheModelOfItsOwnDirectory() throws {
        let first = try install("first")
        try validate(first)
        let second = try install("second")
        try validate(second)
        // The replaced version is removed after an update; going on without it must work too.
        try FileManager.default.removeItem(at: first)
        try validate(second)
    }

    private func validate(_ home: URL) throws {
        let engine = RimeEngine(
            configuration: .init(
                sharedDirectory: home.appendingPathComponent("shared"),
                userDirectory: home.appendingPathComponent("user"), distributionVersion: "test"))
        try engine.start()
        defer { engine.shutdown() }
        XCTAssertTrue(engine.selectSchema("reload"))
        XCTAssertEqual(try engine.loadedGrammarLanguage(schemaID: "reload"), "reload_model")
    }

    private func install(_ name: String) throws -> URL {
        let home = root.appendingPathComponent(name)
        let shared = home.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let files = [
            "default.yaml": "config_version: \"1\"\nschema_list:\n  - schema: reload\n",
            "reload.schema.yaml": """
            schema: {schema_id: reload, name: Reload, version: "1"}
            engine:
              processors: [speller, selector, express_editor]
              segmentors: [abc_segmentor]
              translators: [script_translator]
            speller: {alphabet: abcdefghijklmnopqrstuvwxyz}
            translator: {dictionary: reload}
            grammar: {language: reload_model}
            """,
            "reload.dict.yaml": "---\nname: reload\nversion: \"1\"\nsort: by_weight\n...\n你\tni\t10\n好\thao\t10\n",
        ]
        for (file, text) in files {
            try Data(text.utf8).write(to: shared.appendingPathComponent(file))
        }
        try emptyModel().write(to: shared.appendingPathComponent("reload_model.gram"))
        return home
    }

    /// The smallest file the engine accepts as a grammar model: a header and one block without entries.
    private func emptyModel() -> Data {
        var data = Data("Rime::Grammar/1.0".utf8)
        data.append(Data(count: 36 - data.count))
        // Array size, then its position relative to this field, as librime stores offsets.
        for value in [UInt32(256), UInt32(4)] {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(Data(count: 256 * 4))
        return data
    }
}
