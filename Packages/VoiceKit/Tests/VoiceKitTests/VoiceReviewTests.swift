import Foundation
import VoiceKit
import XCTest

final class VoiceReviewTests: XCTestCase {
    func testMissingWordUsesNextChipOnlyWhenChosen() throws {
        let text = "我同意。We use GitHub now."
        var draft = VoiceReview.Draft(
            VoiceReview(
                text: text,
                choices: [
                    .init(start: 1, end: 2, replacement: "不同", secondary: true),
                    .init(start: 11, end: 17, replacement: "private GitHub", secondary: true),
                ]))
        XCTAssertEqual(draft.text, text)
        XCTAssertFalse(draft.words.contains(where: \.isHighlighted))
        let chinese = try XCTUnwrap(draft.words.first { $0.original.contains("同") })
        draft.replace(chinese.id, with: try XCTUnwrap(chinese.alternatives.first))
        XCTAssertEqual(draft.text, "我不同意。We use GitHub now.")
        let english = try XCTUnwrap(draft.words.first { $0.original == "GitHub" })
        draft.replace(english.id, with: try XCTUnwrap(english.alternatives.first))
        XCTAssertEqual(draft.text, "我不同意。We use private GitHub now.")
        XCTAssertEqual(draft.undo(), english.id)
        XCTAssertEqual(draft.text, "我不同意。We use GitHub now.")
        XCTAssertEqual(draft.undo(), chinese.id)
        XCTAssertEqual(draft.text, text)
    }

    func testEditsKeepTheSpacingAroundEnglish() throws {
        func edited(_ text: String, _ word: String, _ replacement: String, spaced: Bool = false) throws -> String {
            var draft = VoiceReview.Draft(VoiceReview(text: text, choices: [], spaced: spaced))
            let id = try XCTUnwrap(draft.words.first { $0.original == word }, "\(draft.words.map(\.original))").id
            draft.replace(id, with: replacement)
            let result = draft.text
            draft.restore(id)
            XCTAssertEqual(draft.text, text)
            return result
        }
        // Two English words must not run together once the Chinese between them is gone.
        XCTAssertEqual(try edited("app的UI", "的", ""), "app UI")
        XCTAssertEqual(try edited("我很like你", "很", "really"), "我really like你")
        XCTAssertEqual(try edited("我很like你", "like", "喜欢"), "我很喜欢你")
        XCTAssertEqual(try edited("我很 like 你", "like", "喜欢", spaced: true), "我很喜欢你")
        XCTAssertEqual(try edited("我很 like 你", "like", "", spaced: true), "我很你")
        XCTAssertEqual(try edited("我很像你", "像", "like", spaced: true), "我很 like 你")
        XCTAssertEqual(try edited("I like it", "like", "love"), "I love it")
        XCTAssertEqual(try edited("I like it", "like", "喜欢"), "I喜欢it")
        XCTAssertEqual(try edited("你好 今天", "今天", "明天"), "你好 明天")
    }

    func testTypedChoicesUseCurrentDraftAndPreserveTheOtherEdits() throws {
        var draft = VoiceReview.Draft(
            VoiceReview(
                text: "🙂深真。",
                choices: [.init(start: 2, end: 4, replacement: "深贞")]))
        let word = try XCTUnwrap(draft.words.first { $0.original == "深真" })
        let window = try XCTUnwrap(draft.window(for: word.id))
        XCTAssertEqual(window.text, "🙂深真。")
        XCTAssertEqual(window.start..<window.end, 2..<4)
        let replies: [VoiceReview.Choice] = [
            .init(start: 3, end: 4, replacement: "贞"),
            .init(start: 3, end: 4, replacement: "圳"),
            .init(start: 2, end: 4, replacement: "深圳"),
        ]
        XCTAssertEqual(window.suggestions(from: replies), [.word("深圳")])
        draft.replace(word.id, with: "申真")
        let changed = try XCTUnwrap(draft.window(for: word.id))
        XCTAssertEqual(changed.suggestions(from: [replies[1]]), [.word("申圳")])
        draft.replace(word.id, with: "申圳")
        XCTAssertEqual(draft.text, "🙂申圳。")
        draft.undo()
        XCTAssertEqual(draft.text, "🙂申真。")
    }

    func testHomophoneShowsTheWholeNameAndEditsJustTheTappedChip() throws {
        var draft = VoiceReview.Draft(VoiceReview(text: "深真", choices: []))
        let window = try XCTUnwrap(draft.window(for: 1))
        let data = Data(#"[{"start":1,"end":2,"replacement":"圳","label":"深圳"}]"#.utf8)
        let replies = try JSONDecoder().decode([VoiceReview.Choice].self, from: data)
        guard case .word(let value, let label) = window.suggestions(from: replies).first else {
            return XCTFail("Missing homophone")
        }
        XCTAssertEqual(label, "深圳")
        draft.replace(1, with: value)
        XCTAssertEqual(draft.text, "深圳")
        XCTAssertEqual(draft.words.map(\.text), ["深", "圳"])
        XCTAssertEqual(draft.undo(), 1)
        XCTAssertEqual(draft.text, "深真")
    }

    func testReviewDoesNotOverwriteOtherEditedOrDeletedWords() throws {
        var draft = VoiceReview.Draft(VoiceReview(text: "深 真", choices: []))
        let choice = VoiceReview.Choice(start: 0, end: 3, replacement: "申 圳")
        let offered = try XCTUnwrap(draft.window(for: 1)).suggestions(from: [choice])
        guard case .phrase(let phrase) = offered.first else { return XCTFail("Missing phrase") }
        let selected = draft.apply(phrase, from: 1)
        XCTAssertEqual(draft.text, "申 圳")
        draft.restore(selected)
        XCTAssertEqual(draft.text, "深 真")
        draft.replace(0, with: "沈")
        XCTAssertTrue(try XCTUnwrap(draft.window(for: 1)).suggestions(from: [choice]).isEmpty)
        draft.delete(0)
        XCTAssertEqual(draft.window(for: 1)?.text, "真")
        XCTAssertNil(draft.window(for: 0))
    }

    func testReviewWindowStaysWithinCompleteWordsAndRejectsSplitEmoji() throws {
        let draft = VoiceReview.Draft(
            VoiceReview(text: String(repeating: "a", count: 30) + " 👨‍👩‍👧 真 Apple", choices: []))
        let word = try XCTUnwrap(draft.words.first { $0.text == "真" })
        let window = try XCTUnwrap(draft.window(for: word.id))
        XCTAssertFalse(window.text.contains("aaaa"))
        XCTAssertTrue(window.text.contains("👨‍👩‍👧"))
        XCTAssertNil(draft.window(for: 0))
        let choices: [VoiceReview.Choice] = [
            .init(start: 1, end: window.end, replacement: "圳"),
            .init(start: window.start, end: window.end + 1_000, replacement: "圳"),
            .init(start: 0, end: window.end, replacement: "🙂 真"),
        ]
        XCTAssertTrue(window.suggestions(from: choices).isEmpty)
    }

    func testExtraSpellingsDoNotHighlightOrMergeWords() throws {
        let data = Data(
            """
            [{"start":0,"end":6,"replacement":"GitLab","secondary":true},
             {"start":0,"end":11,"replacement":"GitLab Pro","secondary":true},
             {"start":7,"end":11,"replacement":"Place"}]
            """.utf8)
        let choices = try JSONDecoder().decode([VoiceReview.Choice].self, from: data)
        var draft = VoiceReview.Draft(VoiceReview(text: "GitHub Play", choices: choices))
        XCTAssertEqual(draft.words.map(\.original), ["GitHub", "Play"])
        XCTAssertEqual(draft.words[0].alternatives, ["GitLab"])
        XCTAssertFalse(draft.words[0].isHighlighted)
        XCTAssertTrue(draft.words[1].isHighlighted)
        let phrase = try XCTUnwrap(draft.phrases(for: 1).first)
        XCTAssertEqual(draft.phrases(for: 0), [phrase])
        draft.replace(0, with: draft.words[0].alternatives[0])
        XCTAssertEqual(draft.text, "GitLab Play")
        XCTAssertTrue(draft.phrases(for: 1).isEmpty)
        draft.apply(phrase, from: 1)
        XCTAssertEqual(draft.text, "GitLab Play")
        draft.replace(1, with: "Place")
        XCTAssertFalse(draft.words[1].isHighlighted)
        draft.restore(1)
        XCTAssertTrue(draft.words[1].isHighlighted)
    }

    func testCrossWordSpellingUndoRestoresBothWordsAndLaterChoices() throws {
        let review = VoiceReview(
            text: "他订了票。",
            choices: [
                .init(start: 0, end: 2, replacement: "她定", secondary: true),
                .init(start: 3, end: 4, replacement: "漂"),
            ])
        var draft = VoiceReview.Draft(review)
        let words = draft.words.map(\.original)
        let tapped = try XCTUnwrap(draft.words.first { $0.original == "订" })
        let ticket = try XCTUnwrap(draft.words.first { $0.original == "票" })
        let phrase = try XCTUnwrap(draft.phrases(for: tapped.id).first)
        XCTAssertEqual(phrase.original, "他订")
        let joined = draft.apply(phrase, from: tapped.id)
        XCTAssertEqual(draft.text, "她定了票。")
        draft.replace(ticket.id, with: "车票")
        XCTAssertEqual(draft.text, "她定了车票。")
        draft.restore(joined)
        XCTAssertEqual(draft.text, "他订了车票。")
        XCTAssertEqual(draft.undo(), joined)
        XCTAssertEqual(draft.text, "她定了车票。")
        XCTAssertEqual(draft.undo(), ticket.id)
        XCTAssertEqual(draft.text, "她定了票。")
        XCTAssertEqual(draft.undo(), tapped.id)
        XCTAssertEqual(draft.text, review.text)
        XCTAssertEqual(draft.words.map(\.original), words)
        XCTAssertFalse(draft.canUndo)
    }

    func testSegmentationPreservesOriginalTextAndSeparators() {
        let text = "  今天去上海，Can you  help me?\n🧑‍💻\t23 岁。"
        let draft = VoiceReview.Draft(VoiceReview(text: text, choices: []))
        XCTAssertEqual(draft.text, text)
        XCTAssertTrue(draft.words.contains { $0.original == "上海" })
        XCTAssertTrue(draft.words.contains { $0.original == "help" })
        XCTAssertTrue(draft.words.contains { $0.original == "🧑‍💻" })
        XCTAssertFalse(draft.words.contains { $0.original.allSatisfy(\.isWhitespace) })
    }

    func testModelChoiceIdentifiesOneOccurrenceAfterEmojiAndEarlierEdits() throws {
        let text = "🧑‍💻换 GPU，再换 GPU。"
        let start = "🧑‍💻换 GPU，再换 ".utf16.count
        let review = VoiceReview(
            text: text,
            choices: [
                .init(start: start, end: start + 3, replacement: "CPU"),
                .init(start: start, end: start + 3, replacement: "CPU"),
                .init(start: start, end: start + 3, replacement: "GPU"),
                .init(start: start, end: start + 3, replacement: "TPU"),
            ])
        var draft = VoiceReview.Draft(review)
        let first = try XCTUnwrap(draft.words.first { $0.original == "GPU" })
        let second = try XCTUnwrap(draft.words.last { $0.original == "GPU" })
        XCTAssertTrue(first.alternatives.isEmpty)
        XCTAssertEqual(second.alternatives, ["CPU", "TPU"])
        draft.replace(first.id, with: "RTX 4080")
        draft.replace(second.id, with: second.alternatives[0])
        XCTAssertEqual(draft.text, "🧑‍💻换 RTX 4080，再换 CPU。")
        draft.restore(second.id)
        XCTAssertEqual(draft.text, "🧑‍💻换 RTX 4080，再换 GPU。")
        draft.restore(first.id)
        XCTAssertEqual(draft.text, text)
    }

    func testPhraseAndPartialWordChoicesKeepUnchangedText() throws {
        var draft = VoiceReview.Draft(
            VoiceReview(
                text: "去 New York 吧。",
                choices: [
                    .init(start: 2, end: 10, replacement: "Newark"),
                    .init(start: 6, end: 7, replacement: "W"),
                ]))
        let phrase = try XCTUnwrap(draft.words.first { !$0.alternatives.isEmpty })
        XCTAssertEqual(phrase.original, "New York")
        XCTAssertEqual(phrase.alternatives, ["Newark", "New Work"])
        draft.replace(phrase.id, with: phrase.alternatives[1])
        XCTAssertEqual(draft.text, "去 New Work 吧。")
    }

    func testChoosingASpellingAfterRedictatingTheSameBubblePreservesTheNewWords() throws {
        var draft = VoiceReview.Draft(
            VoiceReview(
                text: "查 李明 GPU。",
                choices: [
                    .init(start: 2, end: 8, replacement: "黎明 CPU"),
                    .init(start: 2, end: 4, replacement: "李铭", secondary: true),
                    .init(start: 5, end: 8, replacement: "CPU"),
                ]))
        let word = try XCTUnwrap(draft.words.first { $0.original == "李明 GPU" })
        draft.replace(word.id, with: "李明 RTX 4080")
        XCTAssertEqual(draft.words[word.id].alternatives, ["黎明 CPU", "李铭 RTX 4080"])
        draft.replace(word.id, with: try XCTUnwrap(draft.words[word.id].alternatives.last))
        XCTAssertEqual(draft.text, "查 李铭 RTX 4080。")
        draft.undo()
        XCTAssertEqual(draft.text, "查 李明 RTX 4080。")
        draft.replace(word.id, with: "🧑‍💻 小王 GPU")
        XCTAssertEqual(draft.words[word.id].alternatives, ["黎明 CPU", "🧑‍💻 小王 CPU"])
        draft.restore(word.id)
        XCTAssertEqual(draft.words[word.id].alternatives, word.alternatives)
    }

    func testPartialChoicesCannotMoveToADifferentOccurrenceOrSplitAGrapheme() {
        var draft = VoiceReview.Draft(
            VoiceReview(
                text: "A B",
                choices: [
                    .init(start: 0, end: 3, replacement: "CD"),
                    .init(start: 0, end: 1, replacement: "Z", secondary: true),
                ]))
        for edited in ["A A", "X A B C", "A\u{301} B"] {
            draft.replace(0, with: edited)
            XCTAssertEqual(draft.words[0].alternatives, ["CD"])
        }
    }

    func testASecondaryChoiceEndingInsideAGraphemeIsIgnored() {
        let review = VoiceReview(
            text: "好e\u{301}", choices: [.init(start: 0, end: 2, replacement: "号", secondary: true)])
        let draft = VoiceReview.Draft(review)
        XCTAssertEqual(draft.text, review.text)
        XCTAssertTrue(draft.words.allSatisfy { $0.alternatives.isEmpty })
        let whole = VoiceReview.Draft(
            VoiceReview(text: "好e\u{301}", choices: [.init(start: 0, end: 3, replacement: "号", secondary: true)]))
        XCTAssertEqual(whole.text, review.text)
    }

    func testDeleteAndRestoreWordOrPunctuation() throws {
        let text = "I want tea, please.\n谢谢！"
        var draft = VoiceReview.Draft(VoiceReview(text: text, choices: []))
        let first = try XCTUnwrap(draft.words.first)
        let want = try XCTUnwrap(draft.words.first { $0.original == "want" })
        let comma = try XCTUnwrap(draft.words.first { $0.original == "," })
        draft.delete(want.id)
        XCTAssertEqual(draft.text, "I tea, please.\n谢谢！")
        draft.delete(first.id)
        draft.delete(comma.id)
        XCTAssertEqual(draft.text, "tea please.\n谢谢！")
        for word in [first, want, comma] { draft.restore(word.id) }
        XCTAssertEqual(draft.text, text)
    }

    func testMalformedAlternativesCannotSplitGraphemesOrChangeTranscript() {
        let text = "🧑‍💻e\u{301}好"
        let review = VoiceReview(
            text: text,
            choices: [
                .init(start: -1, end: 5, replacement: "A"), .init(start: 0, end: 1, replacement: "B"),
                .init(start: 0, end: 2, replacement: "C"), .init(start: 5, end: 6, replacement: "D"),
                .init(start: 7, end: 7, replacement: "E"), .init(start: 8, end: 7, replacement: "F"),
                .init(start: 0, end: Int.max, replacement: "G"), .init(start: 7, end: 8, replacement: ""),
            ])
        let draft = VoiceReview.Draft(review)
        XCTAssertEqual(draft.text, text)
        XCTAssertTrue(draft.words.allSatisfy { $0.alternatives.isEmpty })
    }
}
