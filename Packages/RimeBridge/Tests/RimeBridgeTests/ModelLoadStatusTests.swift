import Foundation
import RimeKit
import XCTest

@testable import RimeBridge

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

    private func makeMinimalValidSygr() -> Data {
        var data = Data(count: 104)
        data.replaceSubrange(0..<4, with: Data("SYGR".utf8))
        var version: UInt32 = 1
        var maxOrder: UInt32 = 4
        var defaultUnigramLP: Float = -10.0
        withUnsafeBytes(of: &version) { data.replaceSubrange(4..<8, with: $0) }
        withUnsafeBytes(of: &maxOrder) { data.replaceSubrange(8..<12, with: $0) }
        withUnsafeBytes(of: &defaultUnigramLP) { data.replaceSubrange(16..<20, with: $0) }
        return data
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

    func testDamagedModelRecordsWarningAndClearsAfterValidModelLoads() throws {
        let engine = RimeEngine(configuration: .init(sharedDirectory: root, userDirectory: root))
        defer {
            engine.unloadNeuralModel()
            engine.unloadSongyanGrammar()
        }

        let damagedNeural = root.appendingPathComponent("truncated.sylm")
        try (Data("SYLM".utf8) + Data([2, 0, 0, 0]) + Data(count: 64)).write(to: damagedNeural)
        let neuralStatus = engine.loadNeuralModelWithStatus(at: damagedNeural)
        XCTAssertEqual(neuralStatus, .damagedOrIncompatible)
        XCTAssertTrue(
            SongyanLMRuntime.recordNeuralFailure(
                .init(schemaID: "", modelName: damagedNeural.lastPathComponent, status: .damagedOrIncompatible),
                in: root
            )
        )

        let damagedGrammar = root.appendingPathComponent("truncated.sygr")
        try (Data("SYGR".utf8) + Data([1, 0, 0, 0]) + Data(count: 32)).write(to: damagedGrammar)
        let grammarStatus = engine.loadSongyanGrammarWithStatus(at: damagedGrammar)
        XCTAssertEqual(grammarStatus, .damagedOrIncompatible)
        XCTAssertTrue(
            SongyanLMRuntime.recordGrammarFailure(
                .init(
                    schemaID: "songyan_pinyin",
                    modelName: damagedGrammar.lastPathComponent,
                    status: .damagedOrIncompatible
                ),
                in: root
            )
        )

        let recorded = SongyanLMRuntime.loadRuntimeReceipt(in: root)
        XCTAssertEqual(recorded?.neural?.status, .damagedOrIncompatible)
        XCTAssertEqual(recorded?.grammar?.status, .damagedOrIncompatible)

        // Importing and loading a valid grammar model clears only the grammar warning.
        let validGrammar = root.appendingPathComponent("valid.sygr")
        try makeMinimalValidSygr().write(to: validGrammar)
        XCTAssertEqual(engine.loadSongyanGrammarWithStatus(at: validGrammar), .ok)
        XCTAssertTrue(SongyanLMRuntime.clearGrammarFailure(in: root))

        let afterGrammarFix = SongyanLMRuntime.loadRuntimeReceipt(in: root)
        XCTAssertNil(afterGrammarFix?.grammar)
        XCTAssertEqual(afterGrammarFix?.neural?.status, .damagedOrIncompatible)

        // Removing or replacing the failed neural model clears the remaining warning.
        XCTAssertTrue(SongyanLMRuntime.clearNeuralFailure(in: root))
        XCTAssertNil(SongyanLMRuntime.loadRuntimeReceipt(in: root))
    }
}
