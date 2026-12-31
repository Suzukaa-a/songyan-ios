import XCTest

@testable import LayoutKit

final class LayoutKeyFaceEditingTests: XCTestCase {
    func testPairingALegacyFixedLiteralMakesItsFaceFollowTheBranchUnlessTheAuthorTypedOne() {
        let fixed = LayoutKey(label: "笑脸", action: .init(.literal, value: "☺"))
        XCTAssertFalse(fixed.supportsLiveTitle)
        let paired = fixed.editingAction(LayoutAction(.literal, value: "☺", asciiValue: ":)"), allowsTitleMode: true)
        XCTAssertEqual(paired.titleMode, .automatic, "the face shows what the key types in the current branch")
        XCTAssertEqual(paired.displayedTitleMode, .automatic)
        XCTAssertTrue(paired.supportsLiveTitle)
        XCTAssertEqual(
            paired.editingAction(LayoutAction(.literal, value: "☺"), allowsTitleMode: true).titleMode, .automatic)
        XCTAssertNil(
            fixed.editingAction(
                LayoutAction(.literal, value: "☺", asciiValue: ":)"), allowsTitleMode: false
            ).titleMode, "an editor without title modes keeps the stored face")

        let custom = paired.settingTitleMode(.custom)
        let clearedCustom = custom.editingAction(LayoutAction(.literal, value: "☺"), allowsTitleMode: true)
        XCTAssertEqual(clearedCustom.titleMode, .custom, "clearing the pair keeps an authored custom face")
        let repaired = clearedCustom.editingAction(
            LayoutAction(.literal, value: "☺", asciiValue: ":)"), allowsTitleMode: true)
        XCTAssertEqual(repaired.titleMode, .custom, "re-pairing never overrides the author's title")
    }

    func testSwitchingBetweenFunctionAndLiteralResetsTheLiveFace() {
        let function = LayoutKey(label: "中英", action: .languageSwitch(), titleMode: .automatic)
        XCTAssertNil(function.editingAction(LayoutAction(.literal, value: "。"), allowsTitleMode: true).titleMode)
        let fixed = LayoutKey(label: "笑脸", action: .init(.literal, value: "☺"))
        XCTAssertEqual(fixed.editingAction(.languageSwitch(), allowsTitleMode: true).titleMode, .automatic)
        XCTAssertNil(
            function.editingAction(LayoutAction(.code, value: "a"), allowsTitleMode: true).titleMode,
            "a character key carries no title class")
    }

    func testRenamingALiveKeySwitchesItToTheAuthorsTitleAndKeepsEveryOtherField() {
        let digit = LayoutKey(
            label: "1", width: 2, action: .init(.literal, value: "1"),
            longPress: [LayoutOption(label: "一", action: .init(.literal, value: "一"))], titleMode: .automatic)
        XCTAssertTrue(digit.supportsLiveTitle)
        XCTAssertEqual(digit.displayedTitleMode, .automatic)
        let renamed = digit.editingLabel("壹", allowsTitleMode: true)
        XCTAssertEqual(renamed.label, "壹")
        XCTAssertEqual(renamed.titleMode, .custom)
        XCTAssertEqual(renamed.action.value, "1")
        XCTAssertEqual(renamed.width, 2)
        XCTAssertEqual(renamed.longPress?.first?.label, "一")

        let pairedAutomatic = LayoutKey(
            label: "，", width: 2.5, action: .init(.literal, value: "，", asciiValue: ","), titleMode: .automatic)
        let cleared = pairedAutomatic.editingAction(LayoutAction(.literal, value: "，"), allowsTitleMode: true)
        XCTAssertEqual(cleared.titleMode, .automatic, "clearing a pair keeps its automatic face")
        XCTAssertTrue(cleared.supportsLiveTitle)
        XCTAssertEqual(cleared.editingLabel("逗", allowsTitleMode: true).titleMode, .custom)
    }

    func testLegacyFixedLiteralsAndEditorsWithoutTitleModesKeepTheStoredFace() {
        let legacy = LayoutKey(label: "☺", action: .init(.literal, value: "☺"))
        let renamed = legacy.editingLabel("作者笑脸", allowsTitleMode: true)
        XCTAssertEqual(renamed.label, "作者笑脸")
        XCTAssertNil(renamed.titleMode)

        let enter = LayoutKey(label: "换行", action: LayoutAction(.enter))
        XCTAssertNil(enter.editingLabel("发送", allowsTitleMode: false).titleMode)
        XCTAssertNil(enter.editingAction(LayoutAction(.space), allowsTitleMode: false).titleMode)
        XCTAssertEqual(LayoutKey(label: "空格", action: LayoutAction(.space)).displayedTitleMode, .custom)
        XCTAssertEqual(enter.displayedTitleMode, .automatic)
    }

    func testDictationIsAPlainFunctionAction() throws {
        let key = LayoutKey(label: "a", action: .init(.voice), longPress: [.init(label: "語", action: .init(.voice))])
        XCTAssertNoThrow(try key.action.validate())
        XCTAssertThrowsError(try LayoutAction(.voice, value: "a").validate())
        let stored = try JSONEncoder().encode(key)
        XCTAssertTrue(String(decoding: stored, as: UTF8.self).contains(#""type":"voice""#))
        XCTAssertEqual(try JSONDecoder().decode(LayoutKey.self, from: stored), key)
        let choices = LayoutAction.Kind.editorChoices(
            allowsCode: true, allowsFunctionActions: true, allowsJump: false, stored: .code)
        XCTAssertTrue(choices.contains(.voice))
    }

    func testDictationNamesAnOptionThatStillShowsItsText() {
        let fresh = LayoutOption(label: "。", action: .init(.literal, value: "。"))
        XCTAssertEqual(fresh.settingAction(.init(.voice)), LayoutOption(label: "语音", action: .init(.voice)))
        let named = LayoutOption(label: "句号", action: .init(.literal, value: "。"))
        XCTAssertEqual(named.settingAction(.init(.voice)).label, "句号")
        XCTAssertEqual(fresh.settingAction(.init(.enter)).label, "⏎")
        XCTAssertEqual(fresh.settingAction(.init(.enter)).settingAction(.pageSwitch(.symbols)).label, "符号")
    }

    func testALongPressOffersEverythingATapDoesAndMovingTheCursor() {
        func choices(longPress: Bool) -> [LayoutAction.Kind] {
            LayoutAction.Kind.editorChoices(
                allowsCode: true, allowsFunctionActions: true, allowsJump: true, isLongPress: longPress, stored: .code)
        }
        XCTAssertEqual(choices(longPress: true), choices(longPress: false) + [.moveCursor])
        XCTAssertThrowsError(try LayoutAction(.moveCursor, value: "a").validate())
    }

    func testASpaceBarMovesTheCursorWhenHeldUntilItsOptionsSayOtherwise() throws {
        let cursor = LayoutOption(LayoutAction(.moveCursor))
        let stop = LayoutOption(LayoutAction(.literal, value: "。"))
        let space = LayoutKey(label: "空格", action: .init(.space))
        XCTAssertEqual(space.holdOptions, [cursor])
        XCTAssertTrue(space.hasNativeHold)

        let both = space.settingHoldOptions(space.holdOptions + [stop])
        XCTAssertEqual(both.longPress, [cursor, stop])
        XCTAssertFalse(both.hasNativeHold)
        XCTAssertEqual(both.firstChoiceLabel, "。")
        XCTAssertTrue(
            String(decoding: try JSONEncoder().encode(both), as: UTF8.self).contains(#""type":"moveCursor""#))

        XCTAssertNil(both.settingHoldOptions([cursor]).longPress)
        XCTAssertTrue(space.settingLongPress([cursor]).hasNativeHold)
        XCTAssertEqual(both.settingHoldOptions([stop]).holdOptions, [stop])
        XCTAssertEqual(LayoutKey(label: "a", action: .init(.code, value: "a")).holdOptions, [])
    }

    func testAHeldKeySlideIsTheCursorsUntilTheFingerRises() {
        var hold = CursorHold()
        XCTAssertFalse(hold.slidesCursor(dx: 13, rise: 0))
        XCTAssertTrue(hold.slidesCursor(dx: -14, rise: 5))
        XCTAssertFalse(hold.slidesCursor(dx: 0, rise: 14))
        XCTAssertTrue(hold.isChoosing)
        XCTAssertFalse(hold.slidesCursor(dx: 60, rise: 30))
        XCTAssertTrue(hold.slidesCursor(dx: 60, rise: 9))
        XCTAssertFalse(hold.isChoosing)
    }
}
