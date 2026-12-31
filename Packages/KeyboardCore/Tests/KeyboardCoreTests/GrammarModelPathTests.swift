import XCTest

@testable import KeyboardCore

final class GrammarModelPathTests: XCTestCase {
    func testSafeModelPathsPreserveUnicodeAndSubdirectories() {
        for path in ["model.gram", "模型.gram", "models/中文模型.gram", "models/my model.gram"] {
            XCTAssertTrue(GrammarModelPath.isValid(path), path)
            XCTAssertEqual(GrammarModelPath.path(for: String(path.dropLast(5))), path)
        }
    }

    func testSygrPublicationPathsArePreservedWithoutAppendingGram() {
        for path in [
            "songyan_gram_12m.sygr",
            "models/中文模型.sygr",
            "models/my model.sygr",
        ] {
            XCTAssertTrue(GrammarModelPath.isValid(path), path)
            XCTAssertEqual(GrammarModelPath.path(for: path), path)
        }
        XCTAssertEqual(GrammarModelPath.path(for: "zh-hans-t-essay-bgw"), "zh-hans-t-essay-bgw.gram")
    }

    func testUnsafeAndEmptyReferencesAreRejected() {
        for path in [
            ".gram", ".sygr", "..gram", "..sygr", "...gram", "", "model.txt",
            "/model.gram", "/model.sygr", "../model.gram", "../model.sygr",
            "models/../model.gram", "models/../model.sygr",
            "./model.gram", "models//model.gram", "models/\\model.gram", "C:model.gram",
            "models/\u{0}model.gram", "models/\nmodel.gram", "models/\u{7f}model.gram",
        ] {
            XCTAssertFalse(GrammarModelPath.isValid(path), path)
        }
        XCTAssertNil(GrammarModelPath.path(for: ""))
        XCTAssertNil(GrammarModelPath.path(for: "../evil.sygr"))
    }
}
