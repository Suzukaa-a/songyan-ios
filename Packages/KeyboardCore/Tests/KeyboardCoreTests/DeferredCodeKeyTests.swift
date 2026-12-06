import XCTest

@testable import KeyboardCore

/// Long ambiguous compositions decode code keys on the engine queue; every other
/// action still sees exactly the composition a synchronous engine would have had.
@MainActor
final class DeferredCodeKeyTests: XCTestCase {
    private final class SlowEngine: EngineBackend {
        let kind: EngineBackendKind = .demoSimulator("slow-decode-test")
        var decodeDelay: TimeInterval = 0
        private let lock = NSLock()
        private var input = ""
        private(set) var processed: [String] = []
        /// Called on the decoding thread as each key reaches the engine.
        var onKey: (() -> Void)?
        /// Called on the decoding thread between a batch's keys and its closing read.
        var beforeClosingRead: (() -> Void)?
        private var storedClosingReads = 0
        var closingReads: Int {
            lock.lock()
            defer { lock.unlock() }
            return storedClosingReads
        }
        private var storedPendingKeyHistory: [Int] = []
        var pendingKeyHistory: [Int] {
            lock.lock()
            defer { lock.unlock() }
            return storedPendingKeyHistory
        }
        func setPendingKeyCount(_ count: Int) {
            lock.lock()
            storedPendingKeyHistory.append(count)
            lock.unlock()
        }

        func setup(sharedDirectory: URL, userDirectory: URL) throws {}
        func selectSchema(_ schemaID: String) throws {}
        /// Like the real backend: keys go in one by one, the state is read once at the end.
        func processKeys(_ keys: [String], gate: any EngineKeyGate) -> EngineKeyBatch {
            var batch = EngineKeyBatch()
            var committed = ""
            for key in keys {
                do {
                    guard try gate.admit({ committed += try processKey(key).committed }) else { break }
                    batch.processed += 1
                } catch {
                    batch.error = error
                    break
                }
            }
            guard batch.processed > 0 else { return batch }
            beforeClosingRead?()
            gate.settle {
                var snapshot = currentSnapshot()
                lock.lock()
                storedClosingReads += 1
                lock.unlock()
                snapshot.committed = committed
                batch.snapshot = snapshot
            }
            return batch
        }
        func processKey(_ keyValue: String) throws -> EngineSnapshot {
            onKey?()
            lock.lock()
            defer { lock.unlock() }
            processed.append(keyValue)
            var committed = ""
            switch keyValue {
            case "\u{08}": if !input.isEmpty { input.removeLast() }
            case " ":
                committed = input
                input = ""
            default:
                input += keyValue
                if decodeDelay > 0 { Thread.sleep(forTimeInterval: decodeDelay) }
            }
            var snapshot = state()
            snapshot.committed = committed
            return snapshot
        }
        private(set) var selections: [Int] = []
        func selectCandidate(_ index: Int) throws -> EngineSnapshot {
            selections.append(index)
            return currentSnapshot()
        }
        func nextPage() throws -> EngineSnapshot { currentSnapshot() }
        func previousPage() throws -> EngineSnapshot { currentSnapshot() }
        func currentSnapshot() -> EngineSnapshot {
            lock.lock()
            defer { lock.unlock() }
            return state()
        }
        /// When > 0 the composition offers `menuCount` candidates in pages of `pageSize`.
        var pageSize = 0
        var menuCount = 0
        private(set) var candidateReads: [Range<Int>] = []
        private func menu() -> [Candidate] {
            (0..<menuCount).map { Candidate(index: $0, text: "\(input)-\($0)") }
        }
        /// The composition highlights its first candidate, carrying this display value.
        var highlightsFirst = false
        var highlightedDisplay = ""
        private(set) var readingRequests: [(absoluteIndex: Int, text: String)] = []
        func verifiedHighlightedReading(
            absoluteIndex: Int, expectedText: String, physicalLayoutEligible: Bool
        ) throws -> String? {
            lock.lock()
            defer { lock.unlock() }
            readingRequests.append((absoluteIndex, expectedText))
            return "reading-" + expectedText
        }
        private func state() -> EngineSnapshot {
            guard pageSize > 0, !input.isEmpty else {
                var snapshot = EngineSnapshot(
                    candidates: input.isEmpty ? [] : [Candidate(index: 0, text: input)],
                    preedit: input, rawInput: input, isComposing: !input.isEmpty,
                    highlightedIndex: highlightsFirst && !input.isEmpty ? 0 : -1)
                snapshot.highlightedDisplay = highlightedDisplay
                return snapshot
            }
            let all = menu()
            return EngineSnapshot(
                candidates: Array(all.prefix(pageSize)), preedit: input, rawInput: input,
                isComposing: true, pageSize: pageSize, isLastPage: all.count <= pageSize)
        }
        func readCandidates(fromIndex: Int, count: Int) throws -> [Candidate] {
            lock.lock()
            defer { lock.unlock() }
            candidateReads.append(fromIndex..<(fromIndex + count))
            return Array(menu().dropFirst(fromIndex).prefix(count))
        }
        func shutdown() {}
        var statusSummary: String { "slow" }
    }

    /// Holds work until the test runs it, like a busy serial engine queue.
    private final class ManualQueue: EngineWorkQueue {
        private(set) var queued: [@Sendable () -> Void] = []
        func async(_ work: @escaping @Sendable () -> Void) { queued.append(work) }
        func runAll() {
            while !queued.isEmpty { queued.removeFirst()() }
        }
        func takeFirst() -> @Sendable () -> Void { queued.removeFirst() }
    }

    /// A compact definition, where the first key stays synchronous (a lone merged code has no
    /// readable echo); production marks it proven-compact, so the tests do too.
    private func makeSession(delay: TimeInterval) -> (InputSession, SlowEngine, ManualQueue) {
        let engine = SlowEngine()
        engine.decodeDelay = delay
        let session = InputSession(engine: engine, layout: .phone9)
        session.compactSpellingLayout = true
        let queue = ManualQueue()
        session.codeKeyQueue = queue
        return (session, engine, queue)
    }

    /// A plain 26-key definition: its first ordinary letter decodes on the engine queue too.
    private func makePlainSession(delay: TimeInterval) -> (InputSession, SlowEngine, ManualQueue) {
        let engine = SlowEngine()
        engine.decodeDelay = delay
        let session = InputSession(engine: engine, layout: .qwerty26)
        let queue = ManualQueue()
        session.codeKeyQueue = queue
        return (session, engine, queue)
    }

    /// The main-queue hop that applies a finished batch.
    private func deliverMainQueue() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testOnlyTheFirstKeyOfACompositionDecodesSynchronously() {
        let (session, engine, queue) = makeSession(delay: 0)
        session.tap(.code("6"))
        XCTAssertEqual(session.snapshot.rawInput, "6", "a new composition starts synchronously")
        XCTAssertTrue(queue.queued.isEmpty)
        session.tap(.code("4"))
        session.tap(.code("4"))
        XCTAssertEqual(session.snapshot.rawInput, "6", "even a fast decode stays off the main thread")
        XCTAssertEqual(session.pendingCodes, ["4", "4"])
        queue.runAll()
        deliverMainQueue()
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "644")
        XCTAssertTrue(session.pendingCodes.isEmpty)
        XCTAssertEqual(engine.processed, ["6", "4", "4"])
    }

    /// The plain definition's first letter is the one engine read every new word paid on the
    /// main thread; it now decodes on the queue like the rest of the composition.
    func testPlainFirstLetterDecodesOnTheEngineQueue() {
        let (session, _, queue) = makePlainSession(delay: 0)
        session.tap(.code("n"))
        XCTAssertEqual(session.pendingCodes, ["n"], "the tap returns with the letter still decoding")
        XCTAssertFalse(session.snapshot.isComposing, "no engine result is applied before the queue runs")
        XCTAssertEqual(session.snapshot.rawInput, "")
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "n")
        XCTAssertTrue(session.snapshot.isComposing)
        XCTAssertTrue(session.pendingCodes.isEmpty)
    }

    /// Only an ordinary lowercase letter may defer without a composition: a digit, punctuation or
    /// a capital can be committed directly by the schema, so it keeps the synchronous path.
    func testPlainFirstDigitAndCapitalKeepTheSynchronousPath() {
        let (session, _, queue) = makePlainSession(delay: 0)
        session.tap(.code("1"))
        XCTAssertEqual(session.snapshot.rawInput, "1", "an idle digit stays synchronous")
        XCTAssertTrue(queue.queued.isEmpty)
        session.tapShift()
        session.tap(.code("n"))
        XCTAssertEqual(session.snapshot.rawInput, "1N", "an armed capital reaches the engine in order")
        XCTAssertTrue(queue.queued.isEmpty, "a capital is never a deferred key")
    }

    func testKeysTypedWhileTheFirstKeyDecodesGoInOneBatch() {
        let (session, _, queue) = makePlainSession(delay: 0.03)
        session.tap(.code("n"))
        session.tap(.code("i"))
        XCTAssertEqual(session.pendingCodes, ["n", "i"], "the second key joins the undecoded first key")
        XCTAssertFalse(session.snapshot.isComposing)
        queue.runAll()
        deliverMainQueue()
        // The key typed meanwhile waits for the next batch (the queue hop that applies the first one).
        XCTAssertEqual(session.snapshot.rawInput, "n")
        XCTAssertEqual(session.pendingCodes, ["i"])
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "ni")
        XCTAssertTrue(session.pendingCodes.isEmpty)
    }

    /// The host settles the pending keys before deciding a non-code action, so the decision reads
    /// the real state (the key may compose, commit itself, or do nothing).
    func testSettlingPendingCodesLandsTheFirstKeyForHostDecisions() {
        let (session, _, queue) = makePlainSession(delay: 0)
        session.tap(.code("n"))
        session.settlePendingCodes()
        XCTAssertEqual(session.snapshot.rawInput, "n")
        XCTAssertTrue(session.pendingCodes.isEmpty)
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "n", "the stopped batch never applies twice")
    }

    func testCancelDropsThePendingFirstKeyBeforeItReachesTheEngine() {
        let (session, _, queue) = makePlainSession(delay: 0)
        session.tap(.code("n"))
        session.cancelPendingCodes()
        XCTAssertTrue(session.pendingCodes.isEmpty)
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "")
        XCTAssertFalse(session.snapshot.isComposing, "a cancelled first key never produces a result")
    }

    func testKeysTypedDuringADecodeGoInOneBatch() {
        let (session, engine, queue) = makeSession(delay: 0.03)
        session.tap(.code("6"))  // starts the composition synchronously
        XCTAssertEqual(session.snapshot.rawInput, "6")
        session.tap(.code("4"))  // composing: decodes off the main thread
        XCTAssertEqual(session.snapshot.rawInput, "6", "the snapshot waits for the engine")
        XCTAssertEqual(session.pendingCodes, ["4"])
        session.tap(.code("2"))
        session.tap(.code("6"))
        XCTAssertEqual(session.pendingCodes, ["4", "2", "6"], "keys typed meanwhile wait in order")

        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "64")
        XCTAssertEqual(session.pendingCodes, ["2", "6"])
        XCTAssertEqual(queue.queued.count, 1, "the keys typed meanwhile go in one batch")

        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "6426")
        XCTAssertTrue(session.pendingCodes.isEmpty)
        XCTAssertEqual(engine.processed, ["6", "4", "2", "6"])
    }

    func testABatchReadsTheNextPagesWithItsDecode() {
        let (session, engine, queue) = makeSession(delay: 0)
        engine.pageSize = 2
        engine.menuCount = 5
        session.codeBatchLookaheadPages = 2
        var seen: [(rawInput: String, pageSize: Int, candidates: [Candidate])?] = []
        session.onUpdate = { seen.append(session.candidateLookahead) }
        session.tap(.code("6"))  // synchronous: no lookahead
        XCTAssertNil(seen.last ?? nil)
        session.tap(.code("4"))
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "64")
        XCTAssertEqual(engine.candidateReads, [2..<6], "the pages after the first, in the decode's hop")
        let lookahead = seen.last ?? nil
        XCTAssertEqual(lookahead?.rawInput, "64")
        XCTAssertEqual(lookahead?.pageSize, 2)
        XCTAssertEqual(lookahead?.candidates.map(\.text), ["64-2", "64-3", "64-4"])
        XCTAssertNil(session.candidateLookahead, "only visible while the batch's update runs")
    }

    /// On a compact layout without a display value, the batch reads the highlighted reading in
    /// its own engine hop; the front end gets it with the snapshot instead of a second hop.
    func testABatchReadsTheHighlightedReadingWithItsDecode() {
        let (session, engine, queue) = makeSession(delay: 0)
        engine.highlightsFirst = true
        session.codeBatchReadsHighlightedReading = true
        var seen: [LandedHighlightedReading?] = []
        session.onUpdate = { seen.append(session.landedHighlightedReading) }
        session.tap(.code("6"))
        XCTAssertNil(seen.last ?? nil, "a synchronous key reads nothing extra")
        session.tap(.code("4"))
        queue.runAll()
        XCTAssertEqual(engine.readingRequests.map(\.text), ["64"], "read in the decode's hop, before landing")
        XCTAssertEqual(engine.readingRequests.first?.absoluteIndex, 0)
        deliverMainQueue()
        XCTAssertEqual(
            seen.last ?? nil, LandedHighlightedReading(absoluteIndex: 0, text: "64", reading: "reading-64"))
        XCTAssertNil(session.landedHighlightedReading, "only visible while the batch's update runs")
    }

    /// A schema display value, a plain layout or no request reads nothing extra.
    func testTheHighlightedReadingIsReadOnlyWhenTheFieldNeedsIt() {
        for setup in 0..<3 {
            let (session, engine, queue) = setup == 2 ? makePlainSession(delay: 0) : makeSession(delay: 0)
            engine.highlightsFirst = true
            engine.highlightedDisplay = setup == 0 ? "ni" : ""
            session.codeBatchReadsHighlightedReading = setup != 1
            session.tap(.code("6"))
            session.tap(.code("4"))
            for _ in 0..<2 {
                queue.runAll()
                deliverMainQueue()
            }
            XCTAssertTrue(session.pendingCodes.isEmpty)
            XCTAssertTrue(engine.readingRequests.isEmpty, "case \(setup)")
        }
    }

    func testOtherActionsDrainDeferredKeysFirst() {
        let (session, engine, _) = makeSession(delay: 0.03)
        var committed: [String] = []
        session.onCommitted = { committed.append($0) }
        session.tap(.code("6"))
        session.tap(.code("4"))
        session.tap(.code("2"))
        XCTAssertEqual(session.pendingCodes, ["4", "2"])
        session.tap(.space)
        XCTAssertEqual(engine.processed, ["6", "4", "2", " "], "space reaches the engine after every typed key")
        XCTAssertEqual(committed, ["642"])
        XCTAssertTrue(session.pendingCodes.isEmpty)
        deliverMainQueue()
        XCTAssertEqual(committed, ["642"], "the batch's late main-queue hop applies nothing twice")
        XCTAssertFalse(session.snapshot.isComposing)
    }

    func testBackspaceTakesBackAKeyTheEngineHasNotSeen() {
        let (session, engine, queue) = makeSession(delay: 0.03)
        session.tap(.code("6"))
        session.tap(.code("4"))  // decoding
        session.tap(.code("2"))  // waiting
        let revision = session.pendingCodesRevision
        XCTAssertTrue(session.removeLastPendingCode())
        XCTAssertEqual(session.pendingCodes, ["4"])
        XCTAssertNotEqual(session.pendingCodesRevision, revision, "the removal is an effect")
        XCTAssertFalse(session.removeLastPendingCode(), "a key already decoding goes through the engine")
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "64")
        XCTAssertEqual(engine.processed, ["6", "4"])
    }

    /// A delete inside a settled composition never runs the engine on the calling thread; it
    /// lands like a code key and leaves the same composition a synchronous delete would.
    func testCompositionDeleteDecodesOnTheEngineQueue() {
        let (session, engine, queue) = makeSession(delay: 0)
        session.tap(.code("6"))
        session.tap(.code("4"))
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "64")
        session.deleteInComposition()
        XCTAssertEqual(engine.processed, ["6", "4"], "the press returns before the engine deletes")
        XCTAssertEqual(session.snapshot.rawInput, "64")
        XCTAssertEqual(session.pendingCodes, [EngineCodeKeyToken.backspace])
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(engine.processed, ["6", "4", "\u{08}"])
        XCTAssertEqual(session.snapshot.rawInput, "6")
        XCTAssertTrue(session.pendingCodes.isEmpty)
    }

    /// The next press while that delete decodes settles it first, so the last code is deleted
    /// once and the empty composition is reported, exactly as with synchronous deletes.
    func testDeleteDuringADecodingDeleteSettlesFirst() {
        let (session, engine, queue) = makeSession(delay: 0)
        session.tap(.code("6"))
        XCTAssertEqual(session.snapshot.rawInput, "6")
        session.deleteInComposition()
        XCTAssertEqual(session.pendingCodes, [EngineCodeKeyToken.backspace])
        XCTAssertFalse(session.removeLastPendingCode(), "a decoding delete is never taken back")
        session.settlePendingCodes()
        XCTAssertFalse(session.snapshot.isComposing, "the settled delete ended the composition")
        XCTAssertEqual(engine.processed, ["6", "\u{08}"])
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(engine.processed, ["6", "\u{08}"], "the taken-back batch never deletes twice")
    }

    /// Without a composition, or with keys still decoding, the delete keeps the synchronous path.
    func testDeleteOutsideASettledCompositionStaysSynchronous() {
        let (session, engine, queue) = makeSession(delay: 0)
        session.tap(.code("6"))
        session.tap(.code("4"))
        XCTAssertEqual(session.pendingCodes, ["4"])
        session.deleteInComposition()
        XCTAssertEqual(engine.processed, ["6", "4", "\u{08}"], "the decoding key lands, then the delete runs")
        XCTAssertEqual(session.snapshot.rawInput, "6")
        XCTAssertTrue(session.pendingCodes.isEmpty)
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "6")
    }

    func testCandidateTappedDuringDecodingIsFoundAgainOrNotSelected() {
        let (session, engine, _) = makeSession(delay: 0.03)
        session.tap(.code("6"))
        session.tap(.code("4"))
        XCTAssertEqual(session.snapshot.candidates.first?.text, "6", "the list on screen")
        session.selectCandidate(0)
        XCTAssertEqual(session.snapshot.rawInput, "64", "the deferred key landed first")
        XCTAssertTrue(engine.selections.isEmpty, "「6」 is gone; the 「64」 now in its place is not selected")
        session.selectCandidate(0)
        XCTAssertEqual(engine.selections, [0], "without deferred keys the tap selects as before")
    }

    func testCancelDropsDeferredKeysBeforeTheEngineSeesThem() {
        let (session, engine, queue) = makeSession(delay: 0.03)
        session.tap(.code("6"))
        session.tap(.code("4"))
        session.tap(.code("2"))
        session.cancelPendingCodes()
        XCTAssertTrue(session.pendingCodes.isEmpty)
        queue.runAll()  // the queued batch starts after the cancel
        deliverMainQueue()
        XCTAssertEqual(engine.processed, ["6"], "no cancelled key reaches the engine")
        XCTAssertEqual(session.snapshot.rawInput, "6")
    }

    func testDrainTakesBackABatchTheQueueHasNotStarted() {
        let (session, engine, queue) = makeSession(delay: 0.03)
        session.tap(.code("6"))
        session.tap(.code("4"))  // queued behind other engine work
        session.nextPage()  // drains without waiting for that queue
        XCTAssertEqual(engine.processed, ["6", "4"])
        XCTAssertEqual(session.snapshot.rawInput, "64")
        queue.runAll()
        deliverMainQueue()
        XCTAssertEqual(engine.processed, ["6", "4"], "the taken-back batch never runs")
    }

    /// Starts the queued batch on another thread and returns once its first key is in the engine.
    private func startBatchInBackground(_ engine: SlowEngine, _ queue: ManualQueue) -> DispatchSemaphore {
        let inKey = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        engine.onKey = { inKey.signal() }
        let work = queue.takeFirst()
        DispatchQueue.global().async {
            work()
            finished.signal()
        }
        inKey.wait()
        engine.onKey = nil
        return finished
    }

    func testCancelledBatchSkipsItsClosingRead() {
        let (session, engine, queue) = makeSession(delay: 0)
        session.tap(.code("6"))
        session.tap(.code("4"))
        engine.beforeClosingRead = { MainActor.assumeIsolated { session.cancelPendingCodes() } }
        queue.runAll()
        XCTAssertEqual(engine.processed, ["6", "4"])
        XCTAssertEqual(engine.closingReads, 0, "a discarded batch reads nothing after the cancel")
        deliverMainQueue()
        XCTAssertEqual(session.snapshot.rawInput, "6", "nothing from the cancelled batch is applied")
    }

    func testDrainLandsAStoppedBatchWithItsClosingRead() {
        let (session, engine, queue) = makeSession(delay: 0.05)
        var committed: [String] = []
        session.onCommitted = { committed.append($0) }
        session.tap(.code("6"))
        session.tap(.code("4"))
        session.tap(.code("2"))
        let finished = startBatchInBackground(engine, queue)
        session.tap(.space)
        finished.wait()
        XCTAssertEqual(engine.processed, ["6", "4", "2", " "])
        XCTAssertEqual(engine.closingReads, 2, "the stopped batch and the drained rest each read once")
        XCTAssertEqual(committed, ["642"])
        deliverMainQueue()
        XCTAssertEqual(committed, ["642"])
        XCTAssertFalse(session.snapshot.isComposing)
    }

    func testDefaultBatchMatchesKeyByKey() throws {
        let keys = ["n", "i", "\u{08}", "i", "h", "a", "o", " ", "x", "i", "Esc", "n", "\n"]
        let stepped = EngineProvider.makeDemoEngine()
        var last: EngineSnapshot?
        var committed = ""
        for key in keys {
            let next = try stepped.processKey(key)
            committed += next.committed
            last = next
        }
        last?.committed = committed
        let batched = EngineProvider.makeDemoEngine()
        let batch = batched.processKeys(keys, gate: OpenKeyGate())
        XCTAssertEqual(batch.processed, keys.count)
        XCTAssertNil(batch.error)
        XCTAssertEqual(batch.snapshot, last)
    }

    func testBurstReportsPendingKeyCountAndClearsOnSettle() {
        let (session, engine, queue) = makePlainSession(delay: 0)
        session.tap(.code("n"))
        session.tap(.code("i"))
        session.tap(.code("h"))
        // First key is in-flight in the first batch; trailing keys report > 0 pending.
        XCTAssertTrue(engine.pendingKeyHistory.contains(where: { $0 > 0 }))
        while !queue.queued.isEmpty {
            queue.runAll()
            deliverMainQueue()
        }
        XCTAssertEqual(engine.pendingKeyHistory.last, 0)
        XCTAssertEqual(session.snapshot.rawInput, "nih")
    }

    func testRapidComposingBackspacesCoalesceAndNeverPopQueuedDeletes() {
        let (session, engine, queue) = makePlainSession(delay: 0)
        for ch in ["z", "h", "o", "n", "g", "g"] {
            session.tap(.code(ch))
        }
        while !queue.queued.isEmpty {
            queue.runAll()
            deliverMainQueue()
        }
        XCTAssertEqual(session.snapshot.rawInput, "zhongg")

        session.deleteInComposition()
        XCTAssertFalse(session.removeLastPendingCode(), "queued backspace must not be popped")
        XCTAssertTrue(session.canCoalesceComposingBackspace)
        session.enqueueCodeKeys([EngineCodeKeyToken.backspace])
        XCTAssertTrue(session.canCoalesceComposingBackspace)
        session.enqueueCodeKeys([EngineCodeKeyToken.backspace])
        XCTAssertTrue(engine.pendingKeyHistory.contains(where: { $0 >= 2 }))
        XCTAssertFalse(session.removeLastPendingCode(), "trailing queued backspaces must not be popped")

        while !queue.queued.isEmpty {
            queue.runAll()
            deliverMainQueue()
        }
        XCTAssertEqual(session.snapshot.rawInput, "zho")
        XCTAssertEqual(engine.pendingKeyHistory.last, 0)

        // Near the composition boundary (rawInput length 3 -> 2 queued deletes leaves 1 char),
        // coalescing stops so the final boundary delete settles safely before touching host text.
        session.deleteInComposition()
        XCTAssertTrue(session.canCoalesceComposingBackspace)
        session.enqueueCodeKeys([EngineCodeKeyToken.backspace])
        XCTAssertFalse(session.canCoalesceComposingBackspace)
        while !queue.queued.isEmpty {
            queue.runAll()
            deliverMainQueue()
        }
        XCTAssertEqual(session.snapshot.rawInput, "z")
        XCTAssertEqual(engine.pendingKeyHistory.last, 0)
    }
}
