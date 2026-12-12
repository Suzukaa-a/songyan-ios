import KeyboardCore
import XCTest

final class CommitUndoOfferTests: XCTestCase {
    func testEligibleChineseCommitProducesOfferWithExpiry() {
        let offer = CommitUndoPolicy.offer(
            committedText: "比如", rawInput: "bieu",
            wasComposing: true, nowComposing: false,
            isEnglish: false, isPrivate: false, now: 100)
        XCTAssertEqual(offer?.committedText, "比如")
        XCTAssertEqual(offer?.rawInput, "bieu")
        XCTAssertEqual(offer?.expiresAt, 108)
        XCTAssertEqual(offer?.isExpired(at: 107.9), false)
        XCTAssertEqual(offer?.isExpired(at: 108.0), true)
    }

    func testSupportsDoublePinyinSemicolonAndNineKeyDigits() {
        XCTAssertNotNil(
            CommitUndoPolicy.offer(
                committedText: "晴天", rawInput: "q;tm",
                wasComposing: true, nowComposing: false,
                isEnglish: false, isPrivate: false, now: 0))
        XCTAssertNotNil(
            CommitUndoPolicy.offer(
                committedText: "你好", rawInput: "64426",
                wasComposing: true, nowComposing: false,
                isEnglish: false, isPrivate: false, now: 0))
        XCTAssertNotNil(
            CommitUndoPolicy.offer(
                committedText: "西安", rawInput: "xi'an",
                wasComposing: true, nowComposing: false,
                isEnglish: false, isPrivate: false, now: 0))
    }

    func testRejectsPrivateEnglishPartialSingleCharAndRawAsciiCommits() {
        XCTAssertNil(
            CommitUndoPolicy.offer(
                committedText: "比如", rawInput: "bieu",
                wasComposing: true, nowComposing: false,
                isEnglish: false, isPrivate: true, now: 0))
        XCTAssertNil(
            CommitUndoPolicy.offer(
                committedText: "hello", rawInput: "hello",
                wasComposing: true, nowComposing: false,
                isEnglish: true, isPrivate: false, now: 0))
        XCTAssertNil(
            CommitUndoPolicy.offer(
                committedText: "今天", rawInput: "jintianwan",
                wasComposing: true, nowComposing: true,
                isEnglish: false, isPrivate: false, now: 0))
        XCTAssertNil(
            CommitUndoPolicy.offer(
                committedText: "别", rawInput: "bie",
                wasComposing: true, nowComposing: false,
                isEnglish: false, isPrivate: false, now: 0))
        XCTAssertNil(
            CommitUndoPolicy.offer(
                committedText: "hello", rawInput: "hello",
                wasComposing: true, nowComposing: false,
                isEnglish: false, isPrivate: false, now: 0))
    }

    func testLabelTruncatesLongCommitsCleanly() {
        let offer = CommitUndoOffer(committedText: "今天天气真不错呀啊", rawInput: "jintiantianqi", expiresAt: 10)
        XCTAssertEqual(offer.label(maxChars: 8), "今天天气真不错…")
    }
}
