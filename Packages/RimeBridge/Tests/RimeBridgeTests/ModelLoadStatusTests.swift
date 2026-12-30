import Foundation
import RimeKit
import XCTest

/// Settings can only say what is wrong with a model if the engine reports why it refused the file.
final class ModelLoadStatusTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("load-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        rb_lm_unload_model()
        rb_lm_unload_grammar()
        try? FileManager.default.removeItem(at: root)
    }

    func testAMissingModelIsUnreadable() {
        let path = root.appendingPathComponent("missing").path
        XCTAssertEqual(rb_lm_load_model(path), 0)
        XCTAssertEqual(rb_lm_last_model_status(), 1)
        XCTAssertEqual(rb_lm_load_grammar(path), 0)
        XCTAssertEqual(rb_lm_last_grammar_status(), 1)
    }

    func testADamagedModelIsReportedAsDamaged() throws {
        // A good signature is not enough: everything after it is empty.
        let model = root.appendingPathComponent("damaged.sylm")
        try (Data("SYLM".utf8) + Data([2, 0, 0, 0]) + Data(count: 4096)).write(to: model)
        XCTAssertEqual(rb_lm_load_model(model.path), 0)
        XCTAssertEqual(rb_lm_last_model_status(), 2)

        let grammar = root.appendingPathComponent("damaged.sygr")
        try (Data("SYGR".utf8) + Data([1, 0, 0, 0]) + Data(count: 4096)).write(to: grammar)
        XCTAssertEqual(rb_lm_load_grammar(grammar.path), 0)
        XCTAssertEqual(rb_lm_last_grammar_status(), 2)
    }
}
