import Foundation

extension InputSession {
    /// One batch of code keys on the engine queue. The engine runs each key and the
    /// closing state read inside `lock` (`admit` / `settle`), so once `stop()` returns
    /// no further key reaches the engine; a batch the queue has not started yet never
    /// touches it at all.
    // @unchecked: every mutable field is guarded by `lock`, and `engine` (not Sendable) only
    // touches the engine under that lock while the session, which stops and waits first, is not.
    final class CodeBatch: EngineKeyGate, @unchecked Sendable {
        let keys: [String]
        private let engine: EngineBackend
        private let lock = NSLock()
        private let finished = DispatchSemaphore(value: 0)
        private var started = false
        private var stopped = false
        private var discarded = false
        private var done = false
        private(set) var processed = 0
        private(set) var snapshot: EngineSnapshot?
        private(set) var error: Error?
        private(set) var lookahead: [Candidate]?
        let lookaheadPages: Int
        private(set) var highlightedReading: LandedHighlightedReading?
        let readsHighlightedReading: Bool

        init(keys: [String], engine: EngineBackend, lookaheadPages: Int, readsHighlightedReading: Bool = false) {
            self.keys = keys
            self.engine = engine
            self.lookaheadPages = lookaheadPages
            self.readsHighlightedReading = readsHighlightedReading
        }

        func run() {
            lock.lock()
            guard !stopped else {
                lock.unlock()
                return
            }
            started = true
            lock.unlock()
            let result = engine.processKeys(keys, gate: self)
            lock.lock()
            processed = result.processed
            snapshot = result.snapshot
            error = result.error
            // A failed read leaves `lookahead` nil and the front end reads the pages itself.
            if !stopped, error == nil, lookaheadPages > 0, let s = snapshot, s.isComposing,
                s.pageSize > 0, s.pageIndex == 0, !s.isLastPage, s.candidates.count == s.pageSize
            {
                lookahead = try? engine.readCandidates(fromIndex: s.pageSize, count: s.pageSize * lookaheadPages)
            }
            if !stopped, error == nil, readsHighlightedReading, let s = snapshot, s.isComposing,
                s.highlightedDisplay.isEmpty, s.candidates.indices.contains(s.highlightedIndex), s.pageIndex >= 0
            {
                let absolute = s.pageSize > 0 ? s.pageIndex * s.pageSize + s.highlightedIndex : s.highlightedIndex
                let text = s.candidates[s.highlightedIndex].text
                // A failed read counts as unproven, like a nil reading.
                let reading = try? engine.verifiedHighlightedReading(
                    absoluteIndex: absolute, expectedText: text, physicalLayoutEligible: true)
                highlightedReading = LandedHighlightedReading(
                    absoluteIndex: absolute, text: text, reading: reading)
            }
            done = true
            lock.unlock()
            finished.signal()
        }

        func admit(_ key: () throws -> Void) rethrows -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped else { return false }
            try key()
            return true
        }

        /// Even once stopped, a drain lands the keys already processed; a discarded
        /// batch leaves the engine alone.
        func settle(_ read: () -> Void) {
            lock.lock()
            defer { lock.unlock() }
            guard !discarded else { return }
            read()
        }

        /// No key reaches the engine after this returns, nor anything else when
        /// `discarding`. True when the worker started (its result then covers
        /// `processed` keys once `waitUntilDone` returns).
        func stop(discarding: Bool = false) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            stopped = true
            discarded = discarded || discarding
            return started
        }

        /// Only after `stop()` returned true: at most the key decoding now.
        func waitUntilDone() { finished.wait() }

        var isDone: Bool {
            lock.lock()
            defer { lock.unlock() }
            return done
        }
    }

    /// One atomic `setRawInput` / `cancelComposition` preview queued on `codeKeyQueue` (`EngineOpQueue`).
    /// Mirrors `CodeBatch`'s lock + semaphore contract so `drainPendingCodes()` / `cancelPendingCodes()`
    /// can stop queued previews and wait for any already-started call before synchronous engine work runs.
    // @unchecked: mutable state is guarded by `lock`; `engine` is only touched on `codeKeyQueue` while
    // `started` is true, and callers wait for `finished` before touching `engine` on `@MainActor`.
    final class RawInputReplaceOp: @unchecked Sendable {
        let fullText: String
        private let engine: EngineBackend
        private let lock = NSLock()
        private let finished = DispatchSemaphore(value: 0)
        private var started = false
        private var stopped = false
        private var done = false

        init(fullText: String, engine: EngineBackend) {
            self.fullText = fullText
            self.engine = engine
        }

        func run() -> EngineSnapshot? {
            lock.lock()
            guard !stopped else {
                done = true
                lock.unlock()
                finished.signal()
                return nil
            }
            started = true
            lock.unlock()
            let updated: EngineSnapshot? =
                fullText.isEmpty
                ? (try? engine.cancelComposition())
                : (try? engine.setRawInput(fullText))
            lock.lock()
            done = true
            let wasStopped = stopped
            lock.unlock()
            finished.signal()
            return wasStopped ? nil : updated
        }

        /// Marks the op stopped. Returns true if it already started executing on `codeKeyQueue`
        /// (meaning the caller must call `waitUntilDone()` before touching `engine` directly).
        func stop() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            stopped = true
            return started
        }

        func waitUntilDone() { finished.wait() }

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }

        var isDone: Bool {
            lock.lock()
            defer { lock.unlock() }
            return done
        }

        var didStart: Bool {
            lock.lock()
            defer { lock.unlock() }
            return started
        }
    }

    @discardableResult
    private func stopActiveRawInputReplaceOps() -> Bool {
        guard !activeRawInputReplaceOps.isEmpty else { return false }
        let ops = activeRawInputReplaceOps
        activeRawInputReplaceOps.removeAll()
        var anyStarted = false
        for op in ops where op.stop() {
            op.waitUntilDone()
            anyStarted = true
        }
        if anyStarted { hasUnappliedLivePreview = true }
        return anyStarted
    }

    /// Marks any queued live-glide preview ops stopped without blocking `@MainActor`.
    /// Any already-started op will still be waited on by `drainPendingCodes()` / `cancelPendingCodes()`
    /// / `settleBeforeSelecting()` before synchronous engine access runs.
    public func cancelLiveRawInputOps() {
        guard !activeRawInputReplaceOps.isEmpty else { return }
        for op in activeRawInputReplaceOps {
            if op.stop() { hasUnappliedLivePreview = true }
        }
        activeRawInputReplaceOps.removeAll { $0.isDone }
    }

    /// Code keys decode on `codeKeyQueue`: every key after the first of a composition, and with
    /// no composition yet the first ordinary lowercase letter of a plain definition (`tap` applies
    /// that value check). Compact/numeric codes and capitals stay synchronous.
    var defersCodeKeys: Bool {
        codeKeyQueue != nil && mode == .chinese && !snapshot.isAsciiMode
            && (snapshot.isComposing || (!compactSpellingLayout && !numericTransportLayout))
    }

    func deferCode(_ value: String) {
        cancelLiveRawInputOps()
        pendingCodes.append(value)
        pendingCodesRevision &+= 1
        onPendingCodesChanged?()
        startCodeBatch()
        syncPendingKeyCount()
    }

    /// Queues one gesture's engine code keys and starts the same asynchronous batch as every
    /// other deferred key. Unlike `deferCode`, this defers the very first key of a composition
    /// too: a kana press is computed from the last landed snapshot and must never occupy the
    /// main thread with engine work. The keys keep their order behind any batch already
    /// running; `onPendingCodesChanged` fires once they land, which is how a gesture that
    /// arrived meanwhile learns that it may now compute its own keys.
    public func enqueueCodeKeys(_ keys: [String]) {
        guard !retired, !keys.isEmpty, inputAvailable() else { return }
        cancelLiveRawInputOps()
        guard codeKeyQueue != nil else {
            // No asynchronous queue (demo engine / tests): one synchronous batch keeps the
            // gesture's keys in order and applies the same closing snapshot.
            processSynchronously(keys)
            return
        }
        pendingCodes.append(contentsOf: keys)
        pendingCodesRevision &+= 1
        onPendingCodesChanged?()
        startCodeBatch()
        syncPendingKeyCount()
    }

    private func syncPendingKeyCount() {
        let inFlight = batch?.keys.count ?? 0
        let trailing = max(0, pendingCodes.count - inFlight)
        engine.setPendingKeyCount(trailing)
    }

    private func startCodeBatch() {
        guard !retired, let queue = codeKeyQueue, batch == nil, !pendingCodes.isEmpty else { return }
        let next = CodeBatch(
            keys: pendingCodes, engine: engine, lookaheadPages: codeBatchLookaheadPages,
            readsHighlightedReading: codeBatchReadsHighlightedReading && compactSpellingLayout && mode == .chinese)
        batch = next
        syncPendingKeyCount()
        queue.async { [weak self] in
            next.run()
            DispatchQueue.main.async { self?.finishCodeBatch(next) }
        }
    }

    /// Applies a finished batch once; a batch drained or cancelled meanwhile is ignored.
    private func finishCodeBatch(_ finished: CodeBatch) {
        guard batch === finished, finished.isDone else { return }
        batch = nil
        guard !retired else {
            engine.setPendingKeyCount(0)
            return
        }
        landBatch(finished)
        syncPendingKeyCount()
        onPendingCodesChanged?()
        startCodeBatch()
    }

    private func landBatch(_ landed: CodeBatch) {
        pendingCodes.removeFirst(min(landed.processed, pendingCodes.count))
        pendingCodesRevision &+= 1
        if let snapshot = landed.snapshot {
            candidateLookahead = landed.lookahead.map { (snapshot.rawInput, snapshot.pageSize, $0) }
            landedHighlightedReading = landed.highlightedReading
            apply(snapshot, continuingCandidateSelection: true)
            candidateLookahead = nil
            landedHighlightedReading = nil
        }
        if let error = landed.error {
            pendingCodes.removeAll()
            onError?(error)
        }
    }

    /// Host entry point of `drainPendingCodes()`: lands the accepted code keys in order so a
    /// non-code action (confirm/delete/mode switch) can branch on the real state — a first key
    /// may compose, commit itself, or do nothing. No-op when nothing is pending.
    public func settlePendingCodes() { drainPendingCodes() }

    /// Every other engine action first lands the deferred keys, in order, so it sees
    /// exactly the composition a synchronous engine would have had. It waits at most
    /// for the key decoding now, never for other work queued on the engine queue: a
    /// batch the queue has not started is taken back and its keys run here.
    func drainPendingCodes() {
        let liveOpRan = stopActiveRawInputReplaceOps() || hasUnappliedLivePreview
        guard batch != nil || !pendingCodes.isEmpty else {
            if liveOpRan, !retired {
                apply(engine.currentSnapshot(), continuingCandidateSelection: true)
            }
            return
        }
        if let current = batch {
            batch = nil
            if current.stop() {
                current.waitUntilDone()
                landBatch(current)
            }
        }
        let rest = pendingCodes
        if !rest.isEmpty, !retired {
            pendingCodes = []
            pendingCodesRevision &+= 1
            engine.setPendingKeyCount(0)
            processSynchronously(rest)
        } else {
            engine.setPendingKeyCount(0)
        }
        onPendingCodesChanged?()
    }

    /// The remaining keys in one pass: commits keep their order, the front end
    /// refreshes once.
    private func processSynchronously(_ keys: [String]) {
        let result = engine.processKeys(keys, gate: OpenKeyGate())
        if let final = result.snapshot { apply(final, continuingCandidateSelection: true) }
        if let failure = result.error { onError?(failure) }
    }

    /// Drops the deferred keys without delivering them (a clear, a discard, the host
    /// going away). No dropped key reaches the engine after this returns.
    public func cancelPendingCodes() {
        let liveOpRan = stopActiveRawInputReplaceOps() || hasUnappliedLivePreview
        guard batch != nil || !pendingCodes.isEmpty else {
            engine.setPendingKeyCount(0)
            if liveOpRan, !retired {
                apply(engine.currentSnapshot(), continuingCandidateSelection: true)
            }
            return
        }
        if let current = batch {
            batch = nil
            _ = current.stop(discarding: true)
        }
        pendingCodes = []
        pendingCodesRevision &+= 1
        engine.setPendingKeyCount(0)
        onPendingCodesChanged?()
    }

    /// A candidate tapped while code keys were still decoding was picked from the list
    /// on screen, which those keys replace. After they land it is found again by its
    /// text on the current page; nil (select nothing) when it is gone, never whatever
    /// now sits at the same position. A candidate beyond the current page is known
    /// only by the caller's `seenText`.
    func settleBeforeSelecting(_ index: Int, absolute: Bool, seenText: String? = nil) -> Int? {
        let pageStart = absolute && snapshot.pageSize > 0 ? snapshot.pageIndex * snapshot.pageSize : 0
        let seen = seenText ?? snapshot.candidates.first { $0.index == index - pageStart }?.text
        let liveOpRan = stopActiveRawInputReplaceOps() || hasUnappliedLivePreview
        guard liveOpRan || batch != nil || !pendingCodes.isEmpty else { return index }
        if batch != nil || !pendingCodes.isEmpty {
            drainPendingCodes()
        } else if liveOpRan, !retired {
            apply(engine.currentSnapshot(), continuingCandidateSelection: true)
        }
        guard let seen, let match = snapshot.candidates.first(where: { $0.text == seen }) else { return nil }
        return absolute && snapshot.pageSize > 0 ? snapshot.pageIndex * snapshot.pageSize + match.index : match.index
    }

    /// Backspace inside a composition. With nothing decoding, the engine's composition is the
    /// one on screen, so the delete goes to the engine queue like a code key and the press never
    /// waits for the engine on the main thread. A press that arrives while it decodes settles it
    /// first (`settlePendingCodes`) and decides engine or host delete on the landed state.
    public func deleteInComposition() {
        guard codeKeyQueue != nil, batch == nil, pendingCodes.isEmpty, activeRawInputReplaceOps.isEmpty,
            !hasUnappliedLivePreview, mode == .chinese, snapshot.isComposing, !snapshot.isPrediction
        else {
            tap(.backspace)
            return
        }
        enqueueCodeKeys([EngineCodeKeyToken.backspace])
    }

    /// Appends a multi-character raw code sequence (e.g. a glided word) in one atomic `setRawInput`
    /// call when safe, so composition and on-device LM reranking run once instead of per character.
    public func appendRawInput(_ text: String) {
        guard !text.isEmpty else { return }
        settlePendingCodes()
        guard mode == .chinese, !snapshot.isAsciiMode else {
            for ch in text { tap(.code(String(ch))) }
            return
        }
        let canUseAtomic = !snapshot.isComposing || (snapshot.preeditSelStart == 0 && !snapshot.rawInput.isEmpty)
        if canUseAtomic {
            let next = snapshot.isComposing ? snapshot.rawInput + text : text
            if let updated = try? engine.setRawInput(next) {
                apply(updated)
                return
            }
        }
        for ch in text {
            tap(.code(String(ch)))
        }
    }

    /// Replaces the entire uncommitted raw input buffer in one atomic engine step (used by live
    /// glide preview so candidates update smoothly while sliding with a single compose + LM pass).
    @discardableResult
    public func replaceRawInput(_ fullText: String) -> Bool {
        settlePendingCodes()
        guard mode == .chinese, !snapshot.isAsciiMode else { return false }
        if fullText.isEmpty {
            guard snapshot.isComposing else { return true }
            if let cleared = try? engine.cancelComposition() {
                apply(cleared)
                return true
            }
            return false
        }
        if snapshot.isComposing && snapshot.preeditSelStart != 0 { return false }
        guard let updated = try? engine.setRawInput(fullText) else { return false }
        apply(updated)
        return true
    }

    /// Runs `setRawInput` on `codeKeyQueue` (`EngineOpQueue`, never blocking `@MainActor` / `touchesMoved`
    /// and never racing with `CodeBatch` or synchronous engine calls), then verifies cancellation and
    /// `shouldApply()` before publishing the resulting snapshot.
    @discardableResult
    public func replaceRawInputAsync(
        _ fullText: String,
        shouldApply: @MainActor () -> Bool
    ) async -> Bool {
        guard !retired, mode == .chinese, !snapshot.isAsciiMode else { return false }
        if !fullText.isEmpty && snapshot.isComposing && snapshot.preeditSelStart != 0 { return false }
        guard let queue = codeKeyQueue else {
            guard !Task.isCancelled, shouldApply() else { return false }
            return replaceRawInput(fullText)
        }
        // Settle any deferred key batch first, while superseding older live previews without blocking
        // `@MainActor` (they share the same serial `codeKeyQueue`, so this op runs strictly after them).
        if batch != nil || !pendingCodes.isEmpty {
            drainPendingCodes()
            guard !retired, !Task.isCancelled, shouldApply(), mode == .chinese, !snapshot.isAsciiMode else {
                return false
            }
            if !fullText.isEmpty && snapshot.isComposing && snapshot.preeditSelStart != 0 { return false }
        }
        for existing in activeRawInputReplaceOps { _ = existing.stop() }
        let op = RawInputReplaceOp(fullText: fullText, engine: engine)
        activeRawInputReplaceOps.append(op)
        let updated: EngineSnapshot? = await withCheckedContinuation { continuation in
            queue.async {
                let result = op.run()
                continuation.resume(returning: result)
            }
        }
        let wasTracked = activeRawInputReplaceOps.contains { $0 === op }
        activeRawInputReplaceOps.removeAll { $0 === op || $0.isDone }
        guard !Task.isCancelled, !retired, !op.isStopped, shouldApply(), let updated else {
            if wasTracked && op.didStart { hasUnappliedLivePreview = true }
            return false
        }
        apply(updated)
        return true
    }

    /// Removes `count` trailing raw input characters in one atomic engine step (or clears the
    /// composition when `count` covers the whole buffer), avoiding N separate LM reranks on undo.
    public func trimRawInput(count: Int) {
        guard count > 0 else { return }
        settlePendingCodes()
        guard snapshot.isComposing else { return }
        if snapshot.preeditSelStart == 0 {
            let raw = snapshot.rawInput
            if raw.count <= count {
                if let cleared = try? engine.cancelComposition() {
                    apply(cleared)
                }
                return
            }
            if let updated = try? engine.setRawInput(String(raw.dropLast(count))) {
                apply(updated)
                return
            }
        }
        for _ in 0..<count {
            if !snapshot.isComposing { break }
            deleteInComposition()
        }
    }

    /// True when an additional backspace is guaranteed to stay strictly inside the active
    /// composition (never crossing into host text deletion), so rapid or held deletes can be
    /// coalesced onto `codeKeyQueue` without blocking the main thread on `settlePendingCodes()`.
    public var canCoalesceComposingBackspace: Bool {
        guard codeKeyQueue != nil, mode == .chinese, !snapshot.isAsciiMode,
            snapshot.isComposing, !snapshot.isPrediction,
            !compactSpellingLayout, !numericTransportLayout,
            !pendingCodes.isEmpty,
            pendingCodes.allSatisfy({ $0 == EngineCodeKeyToken.backspace })
        else { return false }
        return snapshot.rawInput.count > pendingCodes.count + 1
    }

    /// Backspace on a key the engine has not seen yet just takes it back. Control tokens
    /// (queued backspaces / caret moves) are never popped so rapid deletes accumulate properly.
    public func removeLastPendingCode() -> Bool {
        guard pendingCodes.count > (batch?.keys.count ?? 0),
            let last = pendingCodes.last,
            last != EngineCodeKeyToken.backspace,
            last != EngineCodeKeyToken.cursorLeft,
            last != EngineCodeKeyToken.cursorRight
        else { return false }
        pendingCodes.removeLast()
        pendingCodesRevision &+= 1
        syncPendingKeyCount()
        onPendingCodesChanged?()
        return true
    }
}

/// The highlighted candidate's engine-proven reading, read in a deferred batch's own hop.
public struct LandedHighlightedReading: Equatable, Sendable {
    public let absoluteIndex: Int
    public let text: String
    /// nil when the engine cannot prove it.
    public let reading: String?
}

/// Engine control keys the front end may queue as code keys beside ordinary text keys.
/// Each named token is mapped to its own engine key by the backend; these tokens are never
/// inserted as text, echoed as pending input, or counted as letters.
public enum EngineCodeKeyToken {
    /// Delete one code unit. This is the actual U+0008 control key the engine reads as
    /// BackSpace, so it can travel in the same batch as the text keys that follow it.
    public static let backspace = "\u{08}"
    /// Move the composition caret one step left without confirming the composition. Queueing
    /// it in the same batch keeps a later replacement from overtaking the move.
    public static let cursorLeft = "Left"
    /// The same step to the right.
    public static let cursorRight = "Right"
}
