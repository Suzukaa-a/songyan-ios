import Foundation
import XCTest

@testable import KeyboardCore

final class GlideAndEnglishMemoryTests: XCTestCase {
    private func qwertyCenters(includeSemicolon: Bool = false) -> [GlideKeyCenter] {
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        let w: Float = 38
        let h: Float = 52
        var centers: [GlideKeyCenter] = []
        for (r, row) in rows.enumerated() {
            let offsetX: Float = r == 1 ? w * 0.5 : (r == 2 ? w * 1.5 : 0)
            for (c, ch) in row.enumerated() {
                centers.append(
                    GlideKeyCenter(
                        ch: ch, x: offsetX + Float(c) * w + w * 0.5, y: Float(r) * h + h * 0.5, width: w, height: h))
            }
        }
        if includeSemicolon {
            centers.append(GlideKeyCenter(ch: ";", x: w * 0.5 + 9 * w + w * 0.5, y: h + h * 0.5, width: w, height: h))
        }
        return centers
    }

    private func trace(_ word: String, centers: [GlideKeyCenter]) -> [GlidePoint] {
        let map = Dictionary(uniqueKeysWithValues: centers.map { ($0.ch, $0) })
        let pts = word.compactMap { map[$0] }
        var out: [GlidePoint] = []
        for i in 0..<(pts.count - 1) {
            let a = pts[i], b = pts[i + 1]
            for s in 0..<5 {
                let t = Float(s) / 5
                out.append(GlidePoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        if let last = pts.last { out.append(GlidePoint(x: last.x, y: last.y)) }
        return out
    }

    func testEnglishMemoryPreservesCasingAndPersists() throws {
        var model = EnglishNextWordModel()
        XCTAssertTrue(model.learnWord("HyperOS"))
        XCTAssertTrue(model.learnWord("Hello"))
        XCTAssertFalse(model.learnWord("a"))
        XCTAssertFalse(model.learnWord("p@ss123"))
        model.learn("HyperOS", "rocks")
        XCTAssertEqual(model.wordMatches(prefix: "hyp"), ["HyperOS"])
        XCTAssertEqual(model.wordMatches(prefix: "hel"), ["hello"])
        XCTAssertEqual(model.predictions(after: "hyperos").first, "rocks")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EnglishMemoryStore(directory: dir)
        store.save(model.snapshot())
        var restored = EnglishNextWordModel()
        restored.load(store.load())
        XCTAssertEqual(restored.wordMatches(prefix: "hyp"), ["HyperOS"])
        XCTAssertEqual(restored.predictions(after: "HyperOS").first, "rocks")
    }

    func testEnglishGlideDecodesCommonAndLearnedWords() {
        let centers = qwertyCenters()
        let decoder = EnglishGlideDecoder()
        let hello = decoder.decode(points: trace("hello", centers: centers), keyCenters: centers)
        XCTAssertEqual(hello.first?.text.lowercased(), "hello")

        var mem = EnglishNextWordModel()
        mem.learnWord("HyperOS")
        let hyper = decoder.decode(
            points: trace("hyperos", centers: centers), keyCenters: centers,
            learnedWords: mem.snapshot().words)
        XCTAssertEqual(hyper.first?.text, "HyperOS")
    }

    func testSongyanPinyinAndAllThreeShuangpinGlideDecode() {
        let centers = qwertyCenters(includeSemicolon: true)
        XCTAssertEqual(SongyanShuangpin.encodeSyllables(["ni", "hao"], profile: .flypy), "nihc")
        XCTAssertEqual(SongyanShuangpin.encodeSyllables(["ni", "hao"], profile: .ziranma), "nihk")
        XCTAssertEqual(SongyanShuangpin.encodeSyllables(["qing", "dao"], profile: .mspy), "q;dk")

        let qp = PinyinGlideDecoder(profile: .quanpin)
        let nihao = qp.decode(points: trace("nihao", centers: centers), keyCenters: centers)
        XCTAssertEqual(nihao.first?.text, "nihao")
        XCTAssertEqual(nihao.first?.syllableCount, 2)

        let flypy = PinyinGlideDecoder(profile: .flypy)
        let nihc = flypy.decode(points: trace("nihc", centers: centers), keyCenters: centers)
        XCTAssertEqual(nihc.first?.text, "nihc")
        XCTAssertEqual(nihc.first?.syllableCount, 2)

        let mspy = PinyinGlideDecoder(profile: .mspy)
        let qingdao = mspy.decode(points: trace("q;dk", centers: centers), keyCenters: centers)
        XCTAssertTrue(qingdao.prefix(3).map(\.text).contains("q;dk"))
    }

    func testGlideProfileGateAndArbitration() {
        XCTAssertEqual(SongyanGlideProfile.from(schemaID: "songyan_pinyin"), .quanpin)
        XCTAssertEqual(SongyanGlideProfile.from(schemaID: "songyan_flypy"), .flypy)
        XCTAssertEqual(SongyanGlideProfile.from(schemaID: "songyan_double_pinyin"), .ziranma)
        XCTAssertEqual(SongyanGlideProfile.from(schemaID: "songyan_mspy"), .mspy)
        XCTAssertNil(SongyanGlideProfile.from(schemaID: "rime_ice"))
        XCTAssertTrue(SongyanGlideProfile.isSongyanPinyinPackage(["songyan_pinyin", "songyan_flypy"]))
        XCTAssertFalse(SongyanGlideProfile.isSongyanPinyinPackage(["rime_ice"]))

        XCTAssertFalse(
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: true,
                flickEnabled: true, flickArmed: false, flickVoid: false, dxPt: 2, dyPt: -18))
        XCTAssertTrue(
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: true,
                enteredSecondLetter: true, flickEnabled: true, flickArmed: true, flickVoid: false,
                dxPt: 8, dyPt: -38))
    }
}
