import XCTest

@testable import KeyboardCore

/// The idle toolbar's choice, stored form, width limit and assembly. Mirrors the Android
/// `ToolbarLayoutTest` and `ToolbarActionsTest` cases.
final class IdleToolbarLayoutTests: XCTestCase {
    private typealias Item = IdleToolbarItem

    func testVerticalDictationGesturesKeepHorizontalDriftOutOfCancel() {
        XCTAssertEqual(DictationSlide(dx: 0, dy: 58), .cancel)
        XCTAssertEqual(DictationSlide(dx: -8, dy: -58), .lock)
        XCTAssertEqual(DictationSlide(dx: -60, dy: 4), .normal)
        XCTAssertEqual(DictationSlide(dx: 80, dy: 6), .normal)
        XCTAssertEqual(DictationSlide(dx: 66, dy: 90), .cancel)
    }

    func testDictationNoticeDurationScalesWithMessageLengthAndVoiceOver() {
        let shortPrompt = "没听清，请再说一次。"
        let permissionNotice = "未获麦克风权限，请在系统设置中允许录音。"
        let offlineNotice = "请先在松烟的「语音输入」里打开「离线识别」。"
        let longNotice = String(repeating: "请检查设置并重试。", count: 8)

        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: "", isVoiceOverRunning: false), .milliseconds(3500))
        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: shortPrompt, isVoiceOverRunning: false), .milliseconds(3500))
        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: permissionNotice, isVoiceOverRunning: false),
            .milliseconds(4500))
        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: offlineNotice, isVoiceOverRunning: false), .milliseconds(4700))
        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: longNotice, isVoiceOverRunning: false), .milliseconds(6000))

        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: shortPrompt, isVoiceOverRunning: true), .milliseconds(6000))
        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: permissionNotice, isVoiceOverRunning: true), .milliseconds(7000))
        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: offlineNotice, isVoiceOverRunning: true), .milliseconds(7200))
        XCTAssertEqual(
            DictationNoticePolicy.displayDuration(for: longNotice, isVoiceOverRunning: true), .milliseconds(8000))
    }

    func testDefaultKeepsMicrophoneFirstWhenAvailable() {
        XCTAssertEqual(IdleToolbarLayout.default.shown, [.voice, .emoji, .oneHand, .settings])
        XCTAssertTrue(IdleToolbarLayout.default.isDefault)
        XCTAssertEqual(IdleToolbarLayout.parse(nil), .default)
        XCTAssertEqual(IdleToolbarLayout.parse("  "), .default)
    }

    func testWireRoundTripKeepsOrderAndOffItems() {
        let layout = IdleToolbarLayout.default
            .moving(fromOffsets: IndexSet(integer: 3), toOffset: 1)
            .withShown(.emoji, false)
        XCTAssertEqual(layout.toWire(), "voice,settings,-emoji,one_hand")
        XCTAssertEqual(IdleToolbarLayout.parse(layout.toWire()), layout)
        XCTAssertFalse(layout.isDefault)
    }

    func testParseSkipsUnknownAndRepeatedNamesAndRestoresMissingOnes() {
        let layout = IdleToolbarLayout.parse("settings,bogus,-settings,,emoji")
        XCTAssertEqual(layout.toWire(), "voice,settings,emoji,one_hand")
        XCTAssertEqual(IdleToolbarLayout.parse("nothing,else"), .default)
        XCTAssertEqual(IdleToolbarLayout.parse("-emoji").toWire(), "voice,-emoji,one_hand,settings")
    }

    /// A value stored before the one-handed button existed gains it on, after the user's entries.
    func testStoredValueFromBeforeTheOneHandedButtonGainsIt() {
        XCTAssertEqual(IdleToolbarLayout.parse("emoji,settings").toWire(), "voice,emoji,settings,one_hand")
        XCTAssertEqual(IdleToolbarLayout.parse("settings,-emoji").toWire(), "voice,settings,-emoji,one_hand")
    }

    func testRemovedItemsInStoredValueDropOut() {
        XCTAssertEqual(IdleToolbarLayout.parse("clipboard,emoji,one_hand,settings,tools"), .default)
        XCTAssertEqual(IdleToolbarLayout.parse("-clipboard,tools,-emoji").toWire(), "voice,-emoji,one_hand,settings")
        XCTAssertEqual(IdleToolbarLayout.parse("settings,tools,emoji").toWire(), "voice,settings,emoji,one_hand")
        XCTAssertEqual(IdleToolbarLayout.parse("-tools,pinned:x"), .default)
        XCTAssertEqual(IdleToolbarLayout.parse("clipboard"), .default)
    }

    func testEverythingCanBeOff() {
        let wire = Item.allCases.map { "-" + $0.rawValue }.joined(separator: ",")
        let layout = IdleToolbarLayout.parse(wire)
        XCTAssertTrue(layout.shown.isEmpty)
        XCTAssertEqual(layout.toWire(), wire)
        XCTAssertTrue(IdleToolbarAssembly.slots(layout: layout, hidden: false, oneHandAvailable: true).isEmpty)
    }

    func testMovingAmongAllEntriesIncludingOffOnes() {
        let off = IdleToolbarLayout.default.withShown(.emoji, false)
        XCTAssertEqual(
            off.moving(fromOffsets: IndexSet(integer: 1), toOffset: 4).toWire(), "voice,one_hand,settings,-emoji")
        XCTAssertEqual(
            off.moving(fromOffsets: IndexSet(integer: 3), toOffset: 1).toWire(), "voice,settings,-emoji,one_hand")
        XCTAssertEqual(off.moving(fromOffsets: IndexSet(integer: 0), toOffset: 1), off)
    }

    func testVoiceAvailabilityPreservesToolbarOrderAndVisibility() {
        let saved = IdleToolbarLayout.parse("settings,voice,emoji,-one_hand")
        func slots(_ layout: IdleToolbarLayout, enabled: Bool) -> [IdleToolbarSlot] {
            IdleToolbarAssembly.slots(
                layout: layout, hidden: false, oneHandAvailable: true, voiceAvailable: enabled)
        }
        XCTAssertEqual(slots(saved, enabled: false), [.settings, .emoji])
        XCTAssertEqual(slots(saved, enabled: true), [.settings, .voice, .emoji])
        let muted = IdleToolbarLayout.parse(saved.withShown(.voice, false).toWire())
        XCTAssertEqual(slots(muted, enabled: false), [.settings, .emoji])
        XCTAssertEqual(slots(muted, enabled: true), [.settings, .emoji])
        XCTAssertEqual(slots(muted.withShown(.voice, true), enabled: true), [.settings, .voice, .emoji])
        XCTAssertEqual(slots(.parse("settings,-one_hand,emoji"), enabled: true), [.voice, .settings, .emoji])
    }

    func testLimitFollowsWidth() {
        XCTAssertEqual(IdleToolbarCapacity.limit(width: 375), 8)
        XCTAssertEqual(IdleToolbarCapacity.limit(width: 430), 9)
        XCTAssertEqual(IdleToolbarCapacity.limit(width: 375, fixedSlots: 1), 7)
        XCTAssertEqual(IdleToolbarCapacity.limit(width: 100), 2)
        XCTAssertEqual(IdleToolbarCapacity.limit(width: 30, fixedSlots: 1), 0)
    }

    func testOverflowDropsFromTheEndAndFixedSlotsStay() {
        let slots = [IdleToolbarCapacity.Slot](repeating: .init(minWidth: 44, droppable: true), count: 4)
        XCTAssertEqual(IdleToolbarCapacity.keep(width: 400, slots: slots), [true, true, true, true])
        XCTAssertEqual(IdleToolbarCapacity.keep(width: 100, slots: slots), [true, true, false, false])
        let withFixed = slots + [.init(minWidth: 44, droppable: false)]
        XCTAssertEqual(IdleToolbarCapacity.keep(width: 100, slots: withFixed), [true, false, false, false, true])
        XCTAssertEqual(IdleToolbarCapacity.keep(width: 10, slots: withFixed), [false, false, false, false, true])
    }

    func testPredictionsLeaveRoomForDictationUntilSelectionOrTyping() {
        var input = IdleToolbarInput()
        input.hasPrediction = true
        input.hasCandidates = true
        XCTAssertTrue(input.allowsDictation)
        XCTAssertFalse(input.allowsToolbar)
        input.isExpanded = true
        XCTAssertFalse(input.allowsDictation)
        input.isExpanded = false
        input.hasPrediction = false
        XCTAssertFalse(input.allowsDictation)
        input.hasCandidates = false
        input.isComposing = true
        XCTAssertFalse(input.allowsDictation)
    }

    func testInputHoldsTheToolbarBackButPanelsAndNoticesDoNot() {
        let typing: [WritableKeyPath<IdleToolbarInput, Bool>] = [
            \.isComposing, \.hasPrediction, \.hasCandidates, \.hasEnglishSuggestions, \.hasActiveEnglishInput,
            \.hasCompositionFallback, \.hasReadingContent, \.hasPendingQueries,
        ]
        XCTAssertFalse(IdleToolbarInput().showsInput)
        for key in typing {
            var input = IdleToolbarInput()
            input[keyPath: key] = true
            XCTAssertTrue(input.showsInput)
        }
        // Closing a panel or a notice brings the toolbar back at once.
        XCTAssertFalse(IdleToolbarInput(hasStatus: true, isExpanded: true, isCovered: true).showsInput)
    }

    func testFittingKeepsFrontOfUsersOrder() {
        let layout = IdleToolbarLayout.parse("settings,emoji,-one_hand")
        let chosen = IdleToolbarAssembly.slots(layout: layout, hidden: false, oneHandAvailable: true)
        XCTAssertEqual(chosen, [.settings, .emoji])
        XCTAssertEqual(IdleToolbarAssembly.fitting(chosen, width: 60), [.settings])
        XCTAssertEqual(IdleToolbarAssembly.fitting(chosen, width: 100, fixedSlots: 1), [.settings])
        XCTAssertEqual(IdleToolbarAssembly.fitting(chosen, width: 375), chosen)
    }

    func testAssemblyRespectsUserOrderAndOffItems() {
        let layout = IdleToolbarLayout.parse("settings,-emoji,-one_hand")
        XCTAssertEqual(IdleToolbarAssembly.slots(layout: layout, hidden: false, oneHandAvailable: true), [.settings])
        XCTAssertTrue(IdleToolbarAssembly.slots(layout: .default, hidden: true, oneHandAvailable: true).isEmpty)
    }

    /// Where the surface has no one-handed mode (iPad, landscape) the button is left out, and the
    /// entries after it close up.
    func testOneHandedButtonShowsOnlyWhereOneHandedModeExists() {
        XCTAssertEqual(
            IdleToolbarAssembly.slots(layout: .default, hidden: false, oneHandAvailable: true),
            [.emoji, .oneHand, .settings])
        XCTAssertEqual(
            IdleToolbarAssembly.slots(layout: .default, hidden: false, oneHandAvailable: false), [.emoji, .settings])
    }
}
