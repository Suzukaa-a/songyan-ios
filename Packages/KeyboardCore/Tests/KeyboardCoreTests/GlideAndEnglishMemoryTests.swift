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

    // MARK: Glide start (P1)

    func testShortVerticalMoveStaysAFlickAtTheLooserRatio() {
        // |dy| > 2.2 * |dx| and under 26 pt in the flick direction: still a flick.
        XCTAssertFalse(
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: true,
                flickEnabled: true, flickArmed: false, flickVoid: false, dxPt: 9, dyPt: -22))
        // Less vertical than that (ratio 1.8): a glide, where the old 1.65 ratio called it a flick.
        XCTAssertTrue(
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: true,
                flickEnabled: true, flickArmed: false, flickVoid: false, dxPt: 12, dyPt: -22))
        // Past the flick zone, or with flicks off, vertical entering a neighbour glides.
        XCTAssertTrue(
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: true,
                flickEnabled: true, flickArmed: false, flickVoid: false, dxPt: 2, dyPt: 32))
        XCTAssertTrue(
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: true,
                flickEnabled: false, flickArmed: false, flickVoid: false, dxPt: 0, dyPt: -18))
        // Opposite to the flick direction never blocks.
        XCTAssertTrue(
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: true,
                flickEnabled: true, flickArmed: false, flickVoid: true, dxPt: 1, dyPt: 26))
    }

    func testAnArmedFlickBecomesAGlideOnlyOnClearContinuation() {
        func start(entered: Bool, second: Bool, dx: Float, dy: Float) -> Bool {
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: entered,
                enteredSecondLetter: second, flickEnabled: true, flickArmed: true, flickVoid: false,
                dxPt: dx, dyPt: dy)
        }
        XCTAssertFalse(start(entered: false, second: false, dx: 4, dy: -64), "top row: no letter above")
        XCTAssertFalse(start(entered: true, second: false, dx: 3, dy: -32), "short straight lift stays a flick")
        XCTAssertTrue(start(entered: true, second: true, dx: 8, dy: -38), "a second distinct letter")
        XCTAssertTrue(start(entered: true, second: false, dx: 22, dy: -30), "18 pt or more sideways")
        XCTAssertTrue(start(entered: true, second: false, dx: 1, dy: -52), "50 pt of travel")
    }

    func testTravelAloneNeverStartsAGlide() {
        for (dx, dy) in [(40, 0), (0, 40), (-30, 30), (80, 5)] as [(Float, Float)] {
            for flick in [true, false] {
                XCTAssertFalse(
                    GlideArbitration.shouldStart(
                        glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: false,
                        flickEnabled: flick, flickArmed: false, flickVoid: false, dxPt: dx, dyPt: dy),
                    "travel (\(dx), \(dy)) flick=\(flick)")
            }
        }
    }

    func testEnteringAnotherLetterIsStickyForThePress() {
        var first = GlideArbitration.firstOtherLetter(firstOther: nil, start: "g", current: "g")
        XCTAssertNil(first)
        first = GlideArbitration.firstOtherLetter(firstOther: first, start: "g", current: "h")
        XCTAssertEqual(first, "h")
        first = GlideArbitration.firstOtherLetter(firstOther: first, start: "g", current: "g")
        XCTAssertEqual(first, "h")
        first = GlideArbitration.firstOtherLetter(firstOther: first, start: "g", current: nil)
        XCTAssertEqual(first, "h", "off the letters it still counts")
        XCTAssertTrue(
            GlideArbitration.shouldStart(
                glideEnabled: true, startedOnLetter: true, enteredDifferentLetter: first != nil,
                flickEnabled: true, flickArmed: false, flickVoid: false, dxPt: 16, dyPt: 3),
            "back on the start key, the glide still starts")

        XCTAssertFalse(GlideArbitration.entersSecondLetter(firstOther: nil, start: "l", current: "o"))
        XCTAssertFalse(GlideArbitration.entersSecondLetter(firstOther: "o", start: "l", current: "o"))
        XCTAssertFalse(GlideArbitration.entersSecondLetter(firstOther: "o", start: "l", current: "l"))
        XCTAssertTrue(GlideArbitration.entersSecondLetter(firstOther: "o", start: "l", current: "v"))
    }

    // MARK: Decoder (P4, cancellation)

    func testFullPinyinGlideMatchesTheLueSpellingTheSchemeAccepts() {
        let centers = qwertyCenters(includeSemicolon: true)
        let decoder = PinyinGlideDecoder(profile: .quanpin)
        for code in ["zhanlue", "celue", "zhanlve"] {
            let cands = decoder.decode(points: trace(code, centers: centers), keyCenters: centers, limit: 4)
            XCTAssertEqual(cands.first?.text, code, "got \(cands.map(\.text))")
        }
        let nue = decoder.decode(points: trace("nue", centers: centers), keyCenters: centers, limit: 4)
        XCTAssertTrue(nue.contains { $0.text == "nue" }, "got \(nue.map(\.text))")
        // Double pinyin has no lue spelling: ue is its own key there.
        let flypy = PinyinGlideDecoder(profile: .flypy)
        XCTAssertFalse(
            flypy.decode(points: trace("zhanlue", centers: centers), keyCenters: centers, limit: 4)
                .contains { $0.text == "zhanlue" })
    }

    func testOvershootOntoReturnOrSpaceStillDecodesPinyinAndEnglish() {
        let centers = qwertyCenters(includeSemicolon: false)
        let mCenter = centers.first { $0.ch == "m" }!
        let returnCorner = GlidePoint(x: mCenter.x + mCenter.width * 1.6, y: mCenter.y + mCenter.height * 1.1)
        let overshootTail = [
            GlidePoint(x: mCenter.x - mCenter.width * 0.1, y: mCenter.y + mCenter.height * 0.1),
            GlidePoint(x: mCenter.x + mCenter.width * 0.4, y: mCenter.y + mCenter.height * 0.25),
            GlidePoint(x: mCenter.x + mCenter.width * 1.0, y: mCenter.y + mCenter.height * 0.6),
            returnCorner,
        ]

        let pinyin = PinyinGlideDecoder(profile: .quanpin)
        let manOvershoot = trace("man", centers: centers) + overshootTail
        let manCands = pinyin.decode(points: manOvershoot, keyCenters: centers, limit: 4)
        XCTAssertEqual(manCands.first?.text, "man", "got \(manCands.map(\.text))")

        for word in ["women", "jintian"] {
            let cands = pinyin.decode(
                points: trace(word, centers: centers) + overshootTail, keyCenters: centers, limit: 4)
            XCTAssertTrue(cands.contains { $0.text == word }, "expected \(word), got \(cands.map(\.text))")
        }

        let nCenter = centers.first { $0.ch == "n" }!
        let enManSpaceOvershoot =
            trace("man", centers: centers)
            + [
                GlidePoint(x: nCenter.x, y: nCenter.y + nCenter.height * 1.1),
                GlidePoint(x: nCenter.x + nCenter.width * 0.2, y: nCenter.y + nCenter.height * 1.9),
            ]
        let enCands = EnglishGlideDecoder().decode(points: enManSpaceOvershoot, keyCenters: centers, limit: 4)
        XCTAssertEqual(enCands.first?.text.lowercased(), "man", "got \(enCands.map(\.text))")

        let oCenter = centers.first { $0.ch == "o" }!
        let helloOvershoot =
            trace("hello", centers: centers)
            + [
                GlidePoint(x: oCenter.x + oCenter.width * 0.05, y: oCenter.y - oCenter.height * 1.1),
                GlidePoint(x: oCenter.x + oCenter.width * 0.1, y: oCenter.y - oCenter.height * 1.9),
            ]
        let helloCands = EnglishGlideDecoder().decode(points: helloOvershoot, keyCenters: centers, limit: 4)
        XCTAssertEqual(helloCands.first?.text.lowercased(), "hello", "got \(helloCands.map(\.text))")

        let stub = pinyin.decode(points: trace("hgf", centers: centers), keyCenters: centers, limit: 1)
        XCTAssertNotEqual(stub.first?.text, "gongneng", "short stub should not jump to gongneng")
    }

    func testCancelledDecodeStopsAndReturnsNothing() {
        let centers = qwertyCenters(includeSemicolon: true)
        XCTAssertTrue(
            EnglishGlideDecoder().decode(
                points: trace("hello", centers: centers), keyCenters: centers, isCancelled: { true }
            ).isEmpty)
        let pinyin = PinyinGlideDecoder(profile: .quanpin)
        XCTAssertTrue(
            pinyin.decode(points: trace("nihao", centers: centers), keyCenters: centers, isCancelled: { true })
                .isEmpty)
        var polls = 0
        _ = pinyin.decode(
            points: trace("qwpzm", centers: centers), keyCenters: centers,
            isCancelled: {
                polls += 1
                return polls > 3
            })
        XCTAssertEqual(polls, 4, "the decoder stops at the first poll after cancellation")
    }

    func testBucketIndexRespectsEnglish26KeyAndPinyin27KeyBounds() {
        XCTAssertEqual(GlideGeometry.bucketIndex("", keyCount: 26), -1)
        XCTAssertEqual(GlideGeometry.bucketIndex("a", keyCount: 26), -1)
        XCTAssertEqual(GlideGeometry.bucketIndex("a1", keyCount: 26), -1)
        XCTAssertEqual(GlideGeometry.bucketIndex("1a", keyCount: GlideGeometry.keyCount), -1)
        XCTAssertEqual(GlideGeometry.bucketIndex("aa", keyCount: 0), -1)

        XCTAssertEqual(GlideGeometry.bucketIndex("aa", keyCount: 26), 0)
        XCTAssertEqual(GlideGeometry.bucketIndex("ba", keyCount: 26), 26)
        XCTAssertEqual(GlideGeometry.bucketIndex("zz", keyCount: 26), 25 * 26 + 25)

        XCTAssertEqual(GlideGeometry.bucketIndex("aa", keyCount: GlideGeometry.keyCount), 0)
        XCTAssertEqual(GlideGeometry.bucketIndex("ba", keyCount: GlideGeometry.keyCount), 27)
        XCTAssertEqual(GlideGeometry.bucketIndex("zz", keyCount: GlideGeometry.keyCount), 25 * 27 + 25)

        XCTAssertEqual(GlideGeometry.bucketIndex("q;", keyCount: 26), -1)
        XCTAssertEqual(GlideGeometry.bucketIndex(";q", keyCount: 26), -1)
        XCTAssertEqual(GlideGeometry.bucketIndex(";;", keyCount: 26), -1)

        XCTAssertEqual(GlideGeometry.bucketIndex("q;", keyCount: GlideGeometry.keyCount), 16 * 27 + 26)
        XCTAssertEqual(GlideGeometry.bucketIndex(";q", keyCount: GlideGeometry.keyCount), 26 * 27 + 16)
        XCTAssertEqual(GlideGeometry.bucketIndex(";;", keyCount: GlideGeometry.keyCount), 26 * 27 + 26)

        let centers = qwertyCenters(includeSemicolon: true)
        let english = EnglishGlideDecoder(entries: [
            .init(word: "q;", normalized: "q;", logFreq: 5),
            .init(word: "hello", normalized: "hello", logFreq: 5),
        ])
        XCTAssertTrue(english.decode(points: trace("q;", centers: centers), keyCenters: centers).isEmpty)
        XCTAssertEqual(
            english.decode(points: trace("hello", centers: centers), keyCenters: centers).first?.text, "hello")

        let pinyin = PinyinGlideDecoder(profile: .mspy, entries: [.init(code: "q;", logFreq: 5, syllableCount: 1)])
        XCTAssertEqual(pinyin.decode(points: trace("q;", centers: centers), keyCenters: centers).first?.text, "q;")
    }

    func testPhone9DisablesChineseGlideWhileKeepingEnglishAndOtherLayoutsEligible() {
        XCTAssertFalse(SongyanGlideProfile.supportsLayout(.phone9, isEnglishMode: false))
        XCTAssertTrue(SongyanGlideProfile.supportsLayout(.phone9, isEnglishMode: true))
        for layout: KeyboardLayoutKind in [.qwerty26, .merged18, .merged14] {
            XCTAssertTrue(SongyanGlideProfile.supportsLayout(layout, isEnglishMode: false))
            XCTAssertTrue(SongyanGlideProfile.supportsLayout(layout, isEnglishMode: true))
        }
    }

    func testNearbyKeysKeepsEveryLetterOnMergedPhysicalKeysWithinLimit() {
        let groups: [(String, Float, Float)] = [
            ("abc", 0, 0), ("def", 100, 0), ("ghi", 200, 0), ("jkl", 0, 100), ("mno", 100, 100),
        ]
        var centers: [GlideKeyCenter] = []
        for (letters, x, y) in groups {
            for ch in letters {
                centers.append(GlideKeyCenter(ch: ch, x: x, y: y, width: 100, height: 100))
            }
        }
        let keyMap = GlideGeometry.KeyMap(centers)
        let nearby = keyMap.nearbyKeys(x: 100, y: 0, maxDistKeys: 1.5, limit: 4)
        let letters = Set(nearby.map(\.0))
        XCTAssertEqual(letters, Set("abcdefghimno"), "all 4 nearby physical keys keep all 3 letters")
    }

    // MARK: English memory

    func testEachWordKeepsItsMostFrequentFollowersWithinCapacity() {
        var model = EnglishNextWordModel()
        for _ in 0..<3 { model.learn("prev", "common") }
        for index in 0...(EnglishNextWordModel.followerCapacity + 4) { model.learn("prev", "rare\(index)") }
        let followers = model.snapshot().bigrams["prev"] ?? [:]
        XCTAssertEqual(followers.count, EnglishNextWordModel.followerCapacity)
        XCTAssertEqual(followers["common"], 3)

        // A saved memory written before the cap loads back within it too.
        var restored = EnglishNextWordModel()
        let old = Dictionary(uniqueKeysWithValues: (0...40).map { ("w\($0)", $0 + 1) })
        restored.load(EnglishNextWordModel.Snapshot(bigrams: ["prev": old]))
        let loaded = restored.snapshot().bigrams["prev"] ?? [:]
        XCTAssertEqual(loaded.count, EnglishNextWordModel.followerCapacity)
        let expected = Set((25...40).map { "w\($0)" })
        XCTAssertEqual(Set(loaded.keys), expected, "the most frequent survive")
    }

    func testLearnedWordsIsSharedUntilAWordChanges() {
        var model = EnglishNextWordModel()
        model.learnWord("hello")
        XCTAssertEqual(model.learnedWords().map(\.display), ["hello"])
        model.learn("hello", "world")
        XCTAssertEqual(model.learnedWords().map(\.display), ["hello"])
        model.learnWord("world")
        XCTAssertEqual(model.learnedWords().map(\.display), ["hello", "world"])
        model.load(EnglishNextWordModel.Snapshot(words: [.init(display: "again", count: 2)]))
        XCTAssertEqual(model.learnedWords().map(\.display), ["hello", "world", "again"])
        XCTAssertEqual(model.snapshot().words, model.learnedWords())
    }

    func testAFullMemoryStaysUnderTheFileLimit() throws {
        var model = EnglishNextWordModel()
        func word(_ i: Int, _ length: Int) -> String {
            let letters = Array("abcdefghijklmnopqrstuvwxyz")
            var n = i
            var out = ""
            while out.count < length {
                out.append(letters[n % 26])
                n = n / 26 + out.count * 7
            }
            return out
        }
        for i in 0..<EnglishNextWordModel.wordCapacity { model.learnWord(word(i, 32)) }
        for key in 0..<EnglishNextWordModel.learnedCapacity {
            for follower in 0..<EnglishNextWordModel.followerCapacity {
                model.learn(word(key, 32), word(follower + 1000 * (key + 1), 24))
            }
        }
        let snapshot = model.snapshot()
        XCTAssertEqual(snapshot.bigrams.count, EnglishNextWordModel.learnedCapacity)
        let size = try JSONEncoder().encode(snapshot).count
        XCTAssertLessThanOrEqual(size, EnglishMemoryStore.maxBytes, "worst-case spellings, \(size) bytes")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EnglishMemoryStore(directory: dir)
        store.save(snapshot)
        XCTAssertEqual(store.load().bigrams.count, EnglishNextWordModel.learnedCapacity)
    }

    func testQueuedSavesLandInOrderBeforeALaterLoad() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EnglishMemoryStore(directory: dir)
        var model = EnglishNextWordModel()
        for index in 0..<20 {
            model.learnWord("word\(String(UnicodeScalar(UInt8(97 + index))))x")
            store.saveAsync(model.snapshot())
        }
        let loaded = await store.loadAsync()
        XCTAssertEqual(loaded.words.count, 20, "the last queued save is the one a later load sees")
    }

    // MARK: The word a glide wrote

    private func glided(
        word: String = "hello", previous: String? = "say", learns: Bool = true, leadingSpace: Bool = true
    ) -> LastGlideEnglishCommit {
        LastGlideEnglishCommit(
            inserted: leadingSpace ? " \(word)" : word, hadLeadingSpace: leadingSpace,
            alternates: ["help", "hell"], word: word, previousWord: previous, learns: learns)
    }

    func testAGlidedWordIsLearnedOnlyWhenConfirmed() {
        var model = EnglishNextWordModel()
        let pending = glided()
        // Writing it learns nothing: a misrecognition must not reinforce itself before it is kept.
        XCTAssertTrue(model.learnedWords().isEmpty)
        XCTAssertTrue(pending.learnInto(&model))
        XCTAssertEqual(model.learnedWords().map(\.display), ["hello"])
        XCTAssertEqual(model.predictions(after: "say", limit: 1), ["hello"])
    }

    func testAnAlternateReplacesTheWordAndItsPair() {
        var model = EnglishNextWordModel()
        let replaced = glided().replacedBy("help")
        XCTAssertEqual(replaced.inserted, " help")
        XCTAssertEqual(replaced.word, "help")
        XCTAssertEqual(replaced.previousWord, "say")
        replaced.learnInto(&model)
        XCTAssertEqual(model.learnedWords().map(\.display), ["help"])
        XCTAssertEqual(model.predictions(after: "say", limit: 1), ["help"])
        XCTAssertEqual(glided(leadingSpace: false).replacedBy("hell").inserted, "hell")
    }

    func testAFieldThatForbidsLearningLearnsNothing() {
        var model = EnglishNextWordModel()
        XCTAssertFalse(glided(learns: false).learnInto(&model))
        XCTAssertTrue(model.learnedWords().isEmpty)
        XCTAssertTrue(model.snapshot().bigrams.isEmpty)
    }

    func testOnlyAWordCharacterTakesThePendingSpace() {
        XCTAssertTrue(LastGlideEnglishCommit.startsNewWord("w"))
        XCTAssertTrue(LastGlideEnglishCommit.startsNewWord("W"))
        XCTAssertTrue(LastGlideEnglishCommit.startsNewWord("2"))
        for text in [",", ".", "?", "'", " ", "\n", ""] {
            XCTAssertFalse(LastGlideEnglishCommit.startsNewWord(text), "'\(text)' attaches to the word")
        }
    }

    func testThePendingSpaceNeedsEnglishInputAndTheGlidedTextStillBeforeTheCursor() {
        let word = glided()
        XCTAssertTrue(word.typesPendingSpace(before: "w", isEnglishInput: true, contextBeforeCursor: "say hello"))
        XCTAssertFalse(word.typesPendingSpace(before: "w", isEnglishInput: false, contextBeforeCursor: "say hello"))
        XCTAssertFalse(word.typesPendingSpace(before: "w", isEnglishInput: true, contextBeforeCursor: "say hello!"))
        XCTAssertFalse(word.typesPendingSpace(before: "w", isEnglishInput: true, contextBeforeCursor: nil))
        XCTAssertFalse(word.typesPendingSpace(before: ",", isEnglishInput: true, contextBeforeCursor: "say hello"))
    }
}
