import KeyboardCore
import XCTest

final class EnglishTypoSuggestionsTests: XCTestCase {
    func testEligibility() {
        XCTAssertFalse(EnglishTypoSuggestions.isEligible(""))
        XCTAssertFalse(EnglishTypoSuggestions.isEligible("ab"))
        XCTAssertTrue(EnglishTypoSuggestions.isEligible("teh"))
        XCTAssertTrue(EnglishTypoSuggestions.isEligible("Becuase"))
        XCTAssertFalse(EnglishTypoSuggestions.isEligible("don't"))
        XCTAssertFalse(EnglishTypoSuggestions.isEligible("abc1"))
        XCTAssertFalse(EnglishTypoSuggestions.isEligible(String(repeating: "a", count: 21)))
    }

    func testEditTierPriority() {
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "becuase", candidate: "because"), 0)
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "wprld", candidate: "world"), 1)
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "helo", candidate: "hello"), 2)
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "helllo", candidate: "hello"), 2)
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "heqlo", candidate: "hello"), 3)
        XCTAssertNil(EnglishTypoSuggestions.editTier(typed: "hello", candidate: "hello"))
        XCTAssertNil(EnglishTypoSuggestions.editTier(typed: "hexxo", candidate: "hello"))
    }

    func testRankPrefixBucketPrefersTranspositionAndNeighborOverDistant() {
        let bucket = ["hezo", "hello", "healed", "hell"]
        let ranked = EnglishTypoSuggestions.rankPrefixBucket(typed: "helo", candidates: bucket, limit: 3)
        XCTAssertEqual(ranked, ["hell", "hello", "hezo"])

        let subBucket = ["wzrld", "world", "would"]
        let subRanked = EnglishTypoSuggestions.rankPrefixBucket(typed: "wprld", candidates: subBucket, limit: 2)
        XCTAssertEqual(subRanked, ["world", "wzrld"])

        let transBucket = ["because", "becames", "became"]
        let transRanked = EnglishTypoSuggestions.rankPrefixBucket(typed: "becuase", candidates: transBucket, limit: 2)
        XCTAssertEqual(transRanked, ["because"])
    }

    func testExactEditProbesCoverTranspositionsDeletionsAndNeighbors() {
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "becuase").contains("because"))
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "recieve").contains("receive"))
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "teh").contains("the"))
        XCTAssertEqual(EnglishTypoSuggestions.exactEditProbes(for: "hte").first, "the")
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "wprld").contains("world"))
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "tthe").contains("the"))
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "helllo").contains("hello"))
        XCTAssertEqual(EnglishTypoSuggestions.bucketPrefix(for: "becuase"), "bec")
        XCTAssertEqual(EnglishTypoSuggestions.bucketPrefix(for: "hte"), "ht")
    }
}
