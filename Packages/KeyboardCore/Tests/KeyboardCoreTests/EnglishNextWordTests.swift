import XCTest

@testable import KeyboardCore

final class EnglishNextWordTests: XCTestCase {
    func testContractionsHaveContinuations() {
        let model = EnglishNextWordModel()
        XCTAssertEqual(model.predictions(after: "I've"), ["been", "got", "never"])
        XCTAssertEqual(model.predictions(after: "I’ve"), ["been", "got", "never"], "typographic apostrophe")
        XCTAssertEqual(model.predictions(after: "zzz"), [])
        XCTAssertEqual(model.predictions(after: ""), [])
    }

    func testTypedPairsRankFirst() {
        var model = EnglishNextWordModel()
        model.learn("I've", "decided")
        XCTAssertEqual(model.predictions(after: "i've"), ["decided", "been", "got"])
        model.learn("I've", "got")
        model.learn("I've", "got")
        XCTAssertEqual(model.predictions(after: "I've").first, "got")
    }

    func testLearnedContextsAreBounded() {
        var model = EnglishNextWordModel()
        for index in 0...EnglishNextWordModel.learnedCapacity { model.learn("w\(index)", "next") }
        XCTAssertEqual(model.predictions(after: "w0"), [], "oldest context dropped")
        XCTAssertEqual(model.predictions(after: "w1"), ["next"])
    }

    func testWordMatchesRankingAndEdgeCases() {
        var model = EnglishNextWordModel()
        // Exact match ranks first even when a longer prefix match has higher frequency.
        model.learnWord("app")
        for _ in 0..<5 { model.learnWord("application") }
        for _ in 0..<3 { model.learnWord("apple") }
        for _ in 0..<3 { model.learnWord("apply") }
        for _ in 0..<3 { model.learnWord("apps") }
        model.learnWord("can't")
        model.learnWord("cantor")

        // Exact match ("app") > count 5 ("application") > count 3 shorter ("apps")
        // > count 3 same length lexicographical ("apple" < "apply").
        XCTAssertEqual(model.wordMatches(prefix: "app", limit: 5), ["app", "application", "apps", "apple", "apply"])
        XCTAssertEqual(model.wordMatches(prefix: "APP", limit: 3), ["app", "application", "apps"])
        XCTAssertEqual(model.wordMatches(prefix: "app", limit: 1), ["app"])
        XCTAssertEqual(model.wordMatches(prefix: "appl", limit: 1), ["application"])
        XCTAssertEqual(model.wordMatches(prefix: "can’t", limit: 3), ["can't"])
        XCTAssertEqual(model.wordMatches(prefix: "zzz", limit: 3), [])
        XCTAssertEqual(model.wordMatches(prefix: "", limit: 3), [])
        XCTAssertEqual(model.wordMatches(prefix: "---", limit: 3), [])
        XCTAssertEqual(model.wordMatches(prefix: "app", limit: 0), [])
        XCTAssertEqual(model.wordMatches(prefix: "app", limit: -2), [])

        // Updating an existing word increments frequency without duplicating index entries.
        for _ in 0..<4 { model.learnWord("apple") }
        XCTAssertEqual(model.wordMatches(prefix: "app", limit: 4), ["app", "apple", "application", "apps"])
        XCTAssertEqual(model.wordMatches(prefix: "apple", limit: 3), ["apple"])
    }

    func testWordMatchesCapacityEviction() {
        var model = EnglishNextWordModel()
        let overflow = 10
        let total = EnglishNextWordModel.wordCapacity + overflow
        for index in 0..<total {
            XCTAssertTrue(model.learnWord(Self.indexedWord(index, prefix: "ev")))
        }
        // The oldest `overflow` words were evicted from both storage and the sorted index.
        for index in 0..<overflow {
            let evicted = Self.indexedWord(index, prefix: "ev")
            XCTAssertEqual(model.wordMatches(prefix: evicted, limit: 3), [], "evicted word \(evicted) should not match")
        }
        // Retained words remain searchable.
        for index in [overflow, overflow + 1, total - 2, total - 1] {
            let kept = Self.indexedWord(index, prefix: "ev")
            XCTAssertEqual(model.wordMatches(prefix: kept, limit: 3), [kept])
        }
    }

    func testWordMatchesSnapshotReloadAndMerge() {
        var saved = EnglishNextWordModel()
        for _ in 0..<3 { saved.learnWord("alpha") }
        saved.learnWord("alpine")
        saved.learnWord("HyperOS")
        let snapshot = saved.snapshot()

        // Reloading into a fresh model preserves Equatable parity and prefix lookup.
        var restored = EnglishNextWordModel()
        restored.load(snapshot)
        XCTAssertEqual(restored, saved)
        XCTAssertEqual(restored.wordMatches(prefix: "alp", limit: 3), ["alpha", "alpine"])
        XCTAssertEqual(restored.wordMatches(prefix: "hyp", limit: 3), ["HyperOS"])

        // Merging into a model that already learned words during startup sums counts and keeps index consistent.
        var startup = EnglishNextWordModel()
        for _ in 0..<4 { startup.learnWord("alpine") }
        startup.learnWord("alps")
        startup.load(snapshot)
        // alpine: 4 + 1 = 5, alpha: 3, alps: 1
        XCTAssertEqual(startup.wordMatches(prefix: "alp", limit: 3), ["alpine", "alpha", "alps"])

        // Merging a full snapshot past capacity evicts startup words and rebuilds the sorted index cleanly.
        var overflowing = EnglishNextWordModel()
        overflowing.learnWord("aaastartup")
        var fullEntries: [EnglishNextWordModel.LearnedWord] = []
        fullEntries.reserveCapacity(EnglishNextWordModel.wordCapacity)
        for index in 0..<EnglishNextWordModel.wordCapacity {
            fullEntries.append(.init(display: Self.indexedWord(index, prefix: "sn"), count: 1))
        }
        overflowing.load(EnglishNextWordModel.Snapshot(words: fullEntries))
        XCTAssertEqual(overflowing.wordMatches(prefix: "aaastartup", limit: 3), [])
        XCTAssertEqual(
            overflowing.wordMatches(prefix: Self.indexedWord(0, prefix: "sn"), limit: 3),
            [Self.indexedWord(0, prefix: "sn")])
        let lastSnapshotWord = Self.indexedWord(EnglishNextWordModel.wordCapacity - 1, prefix: "sn")
        XCTAssertEqual(
            overflowing.wordMatches(prefix: lastSnapshotWord, limit: 3),
            [lastSnapshotWord])
    }

    func testFullCapacityPrefixLookupParityAndRuntime() {
        var model = EnglishNextWordModel()
        for index in 0..<EnglishNextWordModel.wordCapacity {
            let bucket = index % 26
            let lead = String(UnicodeScalar(UInt8(97 + bucket)))
            let word = Self.indexedWord(index, prefix: lead + "p")
            let repeats = (index % 5) + 1
            for _ in 0..<repeats {
                model.learnWord(word)
            }
        }
        let allPairs = model.snapshot().words.map { (key: EnglishNextWordModel.normalized($0.display), word: $0) }

        // Verify parity against a reference linear scan + 4-tier sort across all buckets and limits.
        func referenceMatches(prefix: String, limit: Int) -> [String] {
            let key = EnglishNextWordModel.normalized(prefix)
            guard !key.isEmpty, limit > 0 else { return [] }
            let sorted = allPairs.filter { $0.key.hasPrefix(key) }.sorted { lhs, rhs in
                let lExact = lhs.key == key
                let rExact = rhs.key == key
                if lExact != rExact { return lExact }
                if lhs.word.count != rhs.word.count { return lhs.word.count > rhs.word.count }
                if lhs.key.count != rhs.key.count { return lhs.key.count < rhs.key.count }
                return lhs.key < rhs.key
            }
            return Array(sorted.prefix(limit).map(\.word.display))
        }

        let probes =
            (0..<26).map { String(UnicodeScalar(UInt8(97 + $0))) + "p" }
            + [Self.indexedWord(42, prefix: "qp"), "zz"]
        for probe in probes {
            for limit in [1, 3, 5] {
                XCTAssertEqual(
                    model.wordMatches(prefix: probe, limit: limit),
                    referenceMatches(prefix: probe, limit: limit),
                    "parity mismatch for prefix '\(probe)' limit \(limit)")
            }
        }

        // Benchmark 1,000 prefix lookups over a full 2,048-word dictionary.
        let clock = ContinuousClock()
        var totalMatches = 0
        let elapsed = clock.measure {
            for iteration in 0..<1000 {
                let probe = probes[iteration % probes.count]
                totalMatches += model.wordMatches(prefix: probe, limit: 3).count
            }
        }
        XCTAssertGreaterThan(totalMatches, 0)
        XCTAssertLessThan(elapsed, .seconds(1), "1,000 indexed prefix lookups took \(elapsed)")
    }

    private static func indexedWord(_ index: Int, prefix: String) -> String {
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        var n = index
        var suffix = ""
        for _ in 0..<5 {
            suffix.append(letters[n % 26])
            n /= 26
        }
        return prefix + suffix
    }
}
