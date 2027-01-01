import Foundation
import XCTest

@testable import RimeBridge

final class PredictionFixtureTests: XCTestCase {
    private var root: URL!
    private var fixture: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tests/EngineFixtures/Prediction", isDirectory: true)
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("prediction-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: root.appendingPathComponent("shared"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func start() throws -> RimeEngine {
        let engine = RimeEngine(
            configuration: .init(
                sharedDirectory: root.appendingPathComponent("shared"),
                userDirectory: root.appendingPathComponent("user"), distributionVersion: "test"))
        try engine.start()
        try engine.validateSchemaForActivation(schemaID: "prediction_probe")
        return engine
    }

    private func commitNi(_ engine: RimeEngine) throws -> RimeState {
        let typed = try engine.processKeySequence("ni").state
        XCTAssertEqual(typed.input, "ni")
        XCTAssertEqual(typed.candidates.first?.text, "你")
        let state = try XCTUnwrap(engine.selectCandidate(0))
        XCTAssertEqual(state.commitText, "你")
        XCTAssertEqual(state.input, "")
        return state
    }

    func testSchemeScriptPredictsAfterACommit() throws {
        let engine = try start()
        defer { engine.shutdown() }

        let predicted = try commitNi(engine)
        XCTAssertTrue(predicted.isComposing, "an open segment without input is a prediction")
        XCTAssertEqual(predicted.preedit, "")
        XCTAssertEqual(predicted.candidates.map(\.text), ["好"])

        let dismissed = try engine.processKey(RimeKey(keycode: RimeKeyCode.keyEscape)).state
        XCTAssertFalse(dismissed.isComposing)
        XCTAssertTrue(dismissed.candidates.isEmpty)
        XCTAssertEqual(dismissed.commitText, "")

        XCTAssertFalse(try engine.cancelComposition().isComposing, "nothing predicts again after Esc")

        // A bare clear lets the script predict again from the commit history, so a cancel that skips Esc
        // is reported instead of passing for an idle state.
        _ = try commitNi(engine)
        XCTAssertThrowsError(try engine.cancelComposition())
    }

    func testAPredictionCanBeCommitted() throws {
        let engine = try start()
        defer { engine.shutdown() }
        _ = try commitNi(engine)
        let state = try XCTUnwrap(engine.selectCandidate(0))
        XCTAssertEqual(state.commitText, "好")
        XCTAssertFalse(state.isComposing)
    }

    /// The engine has no librime-predict. A scheme that mounts it still deploys, activates and types.
    func testASchemeMountingLibrimePredictTypesWithoutPredictions() throws {
        let schema = root.appendingPathComponent("shared/prediction_probe.schema.yaml")
        let text = try String(contentsOf: schema, encoding: .utf8)
            .replacingOccurrences(of: "lua_processor@*prediction_probe/processor", with: "predictor")
            .replacingOccurrences(of: "lua_translator@*prediction_probe/translator", with: "predict_translator")
            .appending("\npredictor:\n  db: predict.db\n")
        XCTAssertFalse(text.contains("- lua_"))
        try Data(text.utf8).write(to: schema)
        try Data("unused".utf8).write(to: root.appendingPathComponent("shared/predict.db"))

        let engine = try start()
        defer { engine.shutdown() }
        XCTAssertEqual(engine.schemaComponents("prediction_probe").filter { $0.hasPrefix("predict") }.count, 2)
        XCTAssertEqual(engine.unavailableComponents(schemaID: "prediction_probe"), [])
        for _ in 0..<2 {
            let state = try commitNi(engine)
            XCTAssertFalse(state.isComposing)
            XCTAssertTrue(state.candidates.isEmpty)
        }
    }

    func testOtherMissingComponentsStillBlockActivation() throws {
        let schema = root.appendingPathComponent("shared/prediction_probe.schema.yaml")
        let text = try String(contentsOf: schema, encoding: .utf8)
            .replacingOccurrences(of: "lua_translator@*prediction_probe/translator", with: "missing_translator")
        try Data(text.utf8).write(to: schema)
        XCTAssertThrowsError(try start())
    }
}
