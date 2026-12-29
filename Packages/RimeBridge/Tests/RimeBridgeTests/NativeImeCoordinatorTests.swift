import XCTest

@testable import RimeBridge

final class NativeImeCoordinatorTests: XCTestCase {

    private func makeSnapshot(
        generation: UInt64,
        lmRescored: Bool = false,
        rawInput: String = "64426",
        preedit: String = "ni hao",
        committedPrefix: String = "",
        commitText: String = "",
        cursorPos: Int? = nil,
        candidates: [NativeImeCandidate] = [
            NativeImeCandidate(text: "\u{4F60}\u{597D}", canonicalSyllables: "ni hao", spanEnd: 5, score: 1.0)
        ],
        railLocked: [NativeImeRailItem] = [],
        railOptions: [NativeImeRailItem] = [
            NativeImeRailItem(spelling: "ni", syllableID: 1, spanStart: 0, spanEnd: 2)
        ]
    ) -> NativeImeSnapshot {
        NativeImeSnapshot(
            generation: generation,
            lmRescored: lmRescored,
            preedit: preedit,
            committedPrefix: committedPrefix,
            rawInput: rawInput,
            commitText: commitText,
            cursorPos: cursorPos ?? rawInput.utf8.count,
            allowedPacksMask: 0x03,
            hasMore: false,
            totalLoaded: candidates.count,
            candidates: candidates,
            railLocked: railLocked,
            railOptions: railOptions
        )
    }

    func testCaretFollowsTheTypedKeysThroughTheShownSpelling() {
        func beforeCaret(_ raw: String, _ preedit: String, _ cursor: Int, prefix: String = "") -> String {
            let snapshot = makeSnapshot(
                generation: 1, rawInput: raw, preedit: preedit, committedPrefix: prefix, cursorPos: cursor)
            return String(snapshot.shownPreedit[..<snapshot.preeditCaret])
        }
        XCTAssertEqual(beforeCaret("nihaom", "ni hao m", 6), "ni hao m")
        XCTAssertEqual(beforeCaret("nihaom", "ni hao m", 5), "ni hao")
        XCTAssertEqual(beforeCaret("nihaom", "ni hao m", 2), "ni")
        XCTAssertEqual(beforeCaret("nihaom", "ni hao m", 0), "")
        XCTAssertEqual(beforeCaret("nihaom", "", 3), "nih")
        XCTAssertEqual(beforeCaret("64426", "ni hao", 5), "ni hao")
        XCTAssertEqual(beforeCaret("haoma", "你 hao ma", 5, prefix: "你"), "你 hao ma")
        XCTAssertEqual(beforeCaret("haoma", "你 hao ma", 4, prefix: "你"), "你 hao m")
        XCTAssertEqual(beforeCaret("haoma", "你 hao ma", 0, prefix: "你"), "你 ")
        XCTAssertEqual(beforeCaret("xi'anma", "xi an ma", 5), "xi an")
        XCTAssertEqual(beforeCaret("xi'anma", "xi'an ma", 5), "xi'an")
    }

    func testPunctuationWaitsForACompleteChoiceAfterLockingAnUnlistedReading() {
        let blocked = makeSnapshot(
            generation: 6, rawInput: "48", preedit: "你 gu", committedPrefix: "你", candidates: [],
            railLocked: [NativeImeRailItem(spelling: "gu", spanEnd: 2)], railOptions: [])
        XCTAssertNil(blocked.committingLiteral(",") { _ in nil })

        let corrected = makeSnapshot(
            generation: 8, rawInput: "48", preedit: "你 hu", committedPrefix: "你",
            candidates: [NativeImeCandidate(text: "湖", spanEnd: 2)])
        let done = makeSnapshot(
            generation: 9, rawInput: "", preedit: "", commitText: "你湖", candidates: [], railOptions: [])
        XCTAssertNil(corrected.committingLiteral(",") { _ in nil })
        XCTAssertNil(corrected.committingLiteral(",") { _ in corrected })
        XCTAssertEqual(corrected.committingLiteral(",") { _ in done }, "你湖,")
        XCTAssertEqual(done.committingLiteral("！") { _ in nil }, "！")
    }

    func testPunctuationFollowsAllPartialChoicesWithoutCommittingTheirRawKeys() {
        func segment(_ count: Int) -> NativeImeSnapshot {
            let remaining = String(repeating: "64", count: count)
            let prefix = String(repeating: "你", count: 10 - count)
            return makeSnapshot(
                generation: UInt64(10 - count), rawInput: remaining,
                preedit: count == 0 ? "" : prefix + String(repeating: " ni", count: count),
                committedPrefix: count == 0 ? "" : prefix, commitText: count == 0 ? prefix : "",
                candidates: count == 0 ? [] : [NativeImeCandidate(text: "你", spanEnd: 2)])
        }
        let committed = segment(10).committingLiteral("。") { snapshot in
            segment(snapshot.rawInput.count / 2 - 1)
        }
        XCTAssertEqual(committed, String(repeating: "你", count: 10) + "。")
    }

    func testStage1ImmediatePublishAndStage2CurrentAcceptance() {
        let scheduler = NativeImeTwoStageScheduler()
        let stage1 = makeSnapshot(generation: 5, lmRescored: false)
        let decision = scheduler.acceptStage1(stage1)

        XCTAssertTrue(decision.shouldPublish)
        XCTAssertEqual(decision.rescoreGeneration, 5)
        XCTAssertEqual(scheduler.displayedGeneration, 5)

        // Claiming coalesced Stage 2 succeeds once; a second claim returns nil.
        XCTAssertEqual(scheduler.beginPendingStage2(), 5)
        XCTAssertNil(scheduler.beginPendingStage2())
        XCTAssertTrue(scheduler.isStage2Current(5))

        let stage2 = makeSnapshot(generation: 5, lmRescored: true)
        XCTAssertTrue(scheduler.acceptStage2(stage2))
        XCTAssertTrue(scheduler.isStillValidForMainThreadDelivery(5))
        XCTAssertFalse(scheduler.isStage2Current(5))

        // If a main-thread keydown bump arrives after acceptStage2 but before MainActor delivery,
        // delivery MUST be dropped.
        _ = scheduler.bumpGenerationFromMainThread(nativeGeneration: 6)
        XCTAssertFalse(scheduler.isStillValidForMainThreadDelivery(5))

        // Duplicate Stage 2 for the same already-rescored generation is ignored.
        XCTAssertFalse(scheduler.acceptStage2(stage2))
    }

    func testChoiceKeepsItsTextAndConsumedKeysWhenTheRescoreFinishesBeforeTheTap() {
        let shown = NativeImeCandidate(text: "你好", canonicalSyllables: "ni hao", spanEnd: 5, score: 1)
        let newPage = makeSnapshot(
            generation: 8, lmRescored: true,
            candidates: [
                NativeImeCandidate(text: "你", canonicalSyllables: "ni", spanEnd: 2),
                NativeImeCandidate(text: "你好", canonicalSyllables: "ni hao", spanEnd: 4),
                NativeImeCandidate(text: "你好", canonicalSyllables: "ni hao", spanEnd: 5, score: 0.5),
            ])
        XCTAssertEqual(newPage.index(of: shown), 2)
        XCTAssertNil(newPage.index(of: NativeImeCandidate(text: "妮好", canonicalSyllables: "ni hao", spanEnd: 5)))
    }

    func testRapidBurstMainThreadBumpDropsStaleStage2() {
        let scheduler = NativeImeTwoStageScheduler()
        let stage1Gen5 = makeSnapshot(generation: 5, lmRescored: false)
        let d5 = scheduler.acceptStage1(stage1Gen5)
        XCTAssertTrue(d5.shouldPublish)
        XCTAssertEqual(d5.rescoreGeneration, 5)
        XCTAssertEqual(scheduler.beginPendingStage2(), 5)

        // User taps the next key on the main thread while Stage 2 for gen 5 is still running.
        let bumped = scheduler.bumpGenerationFromMainThread(nativeGeneration: 6)
        XCTAssertGreaterThanOrEqual(bumped, 6)
        XCTAssertFalse(scheduler.isStage2Current(5))

        // Late Stage 2 result for gen 5 MUST be silently dropped so candidates never jump.
        let lateStage2 = makeSnapshot(generation: 5, lmRescored: true)
        XCTAssertFalse(scheduler.acceptStage2(lateStage2))

        // Queued Stage 2 before beginPendingStage2 is also cancelled by a main-thread bump.
        let stage1Gen7 = makeSnapshot(generation: 7, lmRescored: false)
        let d7 = scheduler.acceptStage1(stage1Gen7)
        XCTAssertEqual(d7.rescoreGeneration, 7)
        _ = scheduler.bumpGenerationFromMainThread(nativeGeneration: 8)
        XCTAssertNil(scheduler.beginPendingStage2())
    }

    func testLatestWinsCoalescingDuringFastTyping() {
        let scheduler = NativeImeTwoStageScheduler()

        // Rapid Stage 1 snapshots arrive for generations 1, 2, 3 before Stage 2 runs.
        XCTAssertEqual(scheduler.acceptStage1(makeSnapshot(generation: 1)).rescoreGeneration, 1)
        XCTAssertEqual(scheduler.acceptStage1(makeSnapshot(generation: 2)).rescoreGeneration, 2)
        XCTAssertEqual(scheduler.acceptStage1(makeSnapshot(generation: 3)).rescoreGeneration, 3)

        // Only the latest generation (3) is claimed for Stage 2; generations 1 and 2 are coalesced away.
        XCTAssertEqual(scheduler.beginPendingStage2(), 3)
        XCTAssertNil(scheduler.beginPendingStage2())
        XCTAssertTrue(scheduler.acceptStage2(makeSnapshot(generation: 3, lmRescored: true)))
    }

    func testOutOfOrderStage1IsRejected() {
        let scheduler = NativeImeTwoStageScheduler()
        let d10 = scheduler.acceptStage1(makeSnapshot(generation: 10))
        XCTAssertTrue(d10.shouldPublish)
        XCTAssertEqual(d10.rescoreGeneration, 10)

        // Older Stage 1 (gen 9) arriving out of order must not overwrite displayed gen 10.
        let d9 = scheduler.acceptStage1(makeSnapshot(generation: 9))
        XCTAssertFalse(d9.shouldPublish)
        XCTAssertNil(d9.rescoreGeneration)
        XCTAssertEqual(scheduler.displayedGeneration, 10)

        // Once gen 10 is LM-rescored, a non-rescored Stage 1 for gen 10 must not regress it.
        _ = scheduler.beginPendingStage2()
        XCTAssertTrue(scheduler.acceptStage2(makeSnapshot(generation: 10, lmRescored: true)))
        let regressed = scheduler.acceptStage1(makeSnapshot(generation: 10, lmRescored: false))
        XCTAssertFalse(regressed.shouldPublish)
    }

    func testBindUserActionBindsExactDisplayedGenerationAndCancelsStage2() {
        let scheduler = NativeImeTwoStageScheduler()
        let d4 = scheduler.acceptStage1(makeSnapshot(generation: 4, lmRescored: false))
        XCTAssertEqual(d4.rescoreGeneration, 4)
        XCTAssertEqual(scheduler.beginPendingStage2(), 4)

        // User taps candidate 0 while gen 4 is on screen and Stage 2 is in flight.
        let boundGen = scheduler.bindUserActionToDisplayedGeneration(nativeGeneration: 5)
        XCTAssertEqual(boundGen, 4)
        XCTAssertFalse(scheduler.isStage2Current(4))
        XCTAssertFalse(scheduler.acceptStage2(makeSnapshot(generation: 4, lmRescored: true)))
    }

    func testSessionEpochResetRejectsStaleSessionCallbacks() {
        let scheduler = NativeImeTwoStageScheduler()
        let epoch1 = scheduler.sessionEpoch
        let d2 = scheduler.acceptStage1(makeSnapshot(generation: 2), epoch: epoch1)
        XCTAssertEqual(d2.rescoreGeneration, 2)

        let epoch2 = scheduler.resetForNewSession(initialGeneration: 0)
        XCTAssertNotEqual(epoch1, epoch2)
        XCTAssertNil(scheduler.beginPendingStage2(expectedEpoch: epoch1))
        XCTAssertFalse(scheduler.acceptStage2(makeSnapshot(generation: 2, lmRescored: true), epoch: epoch1))

        let dFresh = scheduler.acceptStage1(makeSnapshot(generation: 1), epoch: epoch2)
        XCTAssertTrue(dFresh.shouldPublish)
        XCTAssertEqual(dFresh.rescoreGeneration, 1)
    }

    func testEmptyOrNonComposingSnapshotSkipsStage2() {
        let scheduler = NativeImeTwoStageScheduler()
        let empty = NativeImeSnapshot.empty
        XCTAssertFalse(empty.isComposing)
        let decision = scheduler.acceptStage1(empty)
        XCTAssertTrue(decision.shouldPublish)
        XCTAssertNil(decision.rescoreGeneration)

        let disabledLM = scheduler.acceptStage1(makeSnapshot(generation: 2), allowStage2: false)
        XCTAssertTrue(disabledLM.shouldPublish)
        XCTAssertNil(disabledLM.rescoreGeneration)
    }
}
