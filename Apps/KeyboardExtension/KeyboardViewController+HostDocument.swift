import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import OSLog
import SwiftUI
import UIKit

extension KeyboardViewController {
    private func documentIdentity() -> UUID? {
        guard let identity = RimeDocumentIdentifier(textDocumentProxy) as UUID? else {
            abandonDocumentOwnership()
            return nil
        }
        return identity
    }

    /// Forgets local state before clearing the engine: the clear republishes the
    /// composition and re-enters `onMarkedComposition`, which must find nothing owned.
    /// Never cancels host text through an unowned proxy.
    private func abandonDocumentOwnership() {
        let hadOwnership = activeDocumentID != nil || markedDocument != nil || pendingMarked != nil
        forgetLocalDocumentState()
        if hadOwnership { clearComposition() }
    }

    /// The host may invalidate `textDocumentProxy` before or during disappearance
    /// (lock screen, host suspension, process replacement), so teardown only drops
    /// local state and never touches the departing proxy. A stale engine composition
    /// is cleared when a new visible controller owns a valid host again.
    func detachFromHostWithoutUsingProxy() {
        forgetLocalDocumentState()
        proxyWriteInProgress = false
    }

    /// Touches only process-local state: never `textDocumentProxy`, never the engine.
    private func forgetLocalDocumentState() {
        #if canImport(UIKit)
            resetToolDocumentGateway()
        #endif
        activeDocumentID = nil
        markedDocument = nil
        pendingMarked = nil
        lastEchoedMarked = nil
        markedBaselineContext = nil
        markedInsertionContext = nil
        keyboardOnlyComposition = false
        cancelledMarkedEcho = nil
        expectedContext = nil
        deferredMarked = nil
        session.reportCompositionPresentation(.idle)
        session.resetHostContext()
    }

    private func adoptDocument(_ id: UUID) {
        abandonDocumentOwnership()
        activeDocumentID = id
        expectedContext = proxyContext
        // The first key can precede the host's text and selection callbacks.
        // Apply privacy before the prefix, while no new mark can mask the switch.
        refreshHostTraits()
        syncNeuralContext()
    }

    /// Before a key: when the proxy already shows another field, adopt it now. Only the old
    /// field's composition is dropped; the key then starts fresh in the new field. Waiting for
    /// the write instead (`writableDocument`) drops the key along with the old composition.
    func adoptChangedDocument() {
        guard !proxyWriteInProgress, !hostDocumentAttachPending, isBoundHost,
            let current = documentIdentity(), current != activeDocumentID
        else { return }
        adoptDocument(current)
    }

    /// Whether `document` is still the one this controller owns, for use after a
    /// step that may have dropped ownership (a nil identity gap clears it).
    func stillOwns(_ document: UUID) -> Bool {
        documentIdentity() == document && activeDocumentID == document
    }

    /// The document a proxy write may target, or nil. If the proxy now shows another
    /// document (the field changed before any callback arrived), the caller's captured
    /// composition/commit belongs to the old one: it is dropped and the new document is
    /// adopted for the next operation. A first adoption with nothing owned proceeds, so
    /// the first key after an identity gap is not lost.
    func writableDocument() -> UUID? {
        // Before the host document attach the proxy may still be mid-handoff;
        // the attach (cancelOrphanedMarked) reconciles anything skipped here.
        guard isBoundHost, !hostDocumentAttachPending,
            session.backend?.hostInputIsReady != false,
            let current = documentIdentity()
        else { return nil }
        if activeDocumentID != current {
            let hadOwner = activeDocumentID != nil
            adoptDocument(current)
            if hadOwner { return nil }
        }
        return current
    }
    /// Shared default-on preference; the external host owns marked-text appearance.
    /// `KeyboardCompositionPreferences.defaults` builds a suite store and re-registers
    /// defaults on each access; this runs on every marked write, so keep one store.
    private static let compositionDefaults = KeyboardCompositionPreferences.defaults
    private var inlineCompositionEnabled: Bool {
        SharedPreferences.object(forKey: KeyboardCompositionPreferences.enabledKey, in: Self.compositionDefaults)
            as? Bool ?? KeyboardCompositionPreferences.defaultInlineEnabled
    }

    @discardableResult
    func observeMarkedEcho() -> Bool {
        guard let current = documentIdentity(), let owner = markedDocument,
            owner == current, let pendingMarked
        else { return false }
        let before = textDocumentProxy.documentContextBeforeInput
        let after = textDocumentProxy.documentContextAfterInput
        let context = ProxyDocumentContext(before: before, after: after, selected: textDocumentProxy.selectedText)
        if lastEchoedMarked == pendingMarked, expectedContext != context { return false }
        let changed = markedBaselineContext != context || lastEchoedMarked == pendingMarked
        guard changed, pendingMarked.isEchoed(before: before, after: after, selectedText: context.selected) else {
            return false
        }
        lastEchoedMarked = pendingMarked
        expectedContext = context
        session.reportCompositionPresentation(.inline(evidence: .documentContextEcho))
        return true
    }

    /// Removing our short native mark may be acknowledged on a later callback.
    /// Accept only the exact insertion contexts captured before that mark, in the
    /// same document. A suffix match cannot authorize a document edit.
    @discardableResult
    func observeCancelledMarkedEcho() -> Bool {
        guard let echo = cancelledMarkedEcho,
            let current = documentIdentity(), current == echo.document,
            echo.context == proxyContext,
            echo.context.selected == nil
        else { return false }
        expectedContext = echo.context
        cancelledMarkedEcho = nil
        return true
    }

    func writeProxy(_ action: () -> Void) {
        proxyWriteInProgress = true
        lastSyncedNeuralContext = nil
        action()
        expectedContext = proxyContext
        proxyWriteInProgress = false
        #if SONGYAN_PERF
            noteHostWriteForPerformance()
        #endif
        // Our own writes often arrive without text/selection callbacks, so the cached
        // "field is empty" (return key enablement) would stay at the value from before
        // e.g. a chat app cleared the field on send. Re-read now and after the host
        // has applied the edit.
        refreshHostTraits()
        scheduleHostTraitsRefresh()
    }

    #if SONGYAN_PERF
        /// Also counts a write skipped because the host already shows that text.
        private func noteHostWriteForPerformance() {
            guard session?.controller?.hostTextSettled != false else { return }
            KeyboardPerformanceTrace.hostWriteSettled()
        }
    #endif

    func scheduleHostTraitsRefresh() {
        guard !hostTraitsRefreshScheduled else { return }
        hostTraitsRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.hostTraitsRefreshScheduled = false
            self?.refreshHostTraits()
            self?.syncNeuralContext()
        }
    }

    func updateMarked(_ composition: MarkedComposition?) {
        if joinedCommit?.isEmpty == false {
            joinedMarked = composition
            return
        }
        deferredMarked = nil
        guard let composition, !composition.text.isEmpty else {
            cancelOwnedMarked()
            keyboardOnlyComposition = false
            return
        }
        _ = observeCancelledMarkedEcho()
        guard let document = writableDocument() else {
            // No adoptable document, or the field changed under this key: its
            // engine-only composition must not leak into the new document.
            clearComposition()
            return
        }
        guard inlineCompositionEnabled else {
            cancelOwnedMarked()
            session.reportCompositionPresentation(.keyboard(reason: "未开启在输入框中显示拼写"))
            return
        }
        if keyboardOnlyComposition || !composition.isWithinProxyInlineBudget {
            if !keyboardOnlyComposition { cancelOwnedMarked() }
            keyboardOnlyComposition = true
            session.reportCompositionPresentation(.keyboard(reason: "长拼写在键盘内显示"))
            #if SONGYAN_PERF
                noteHostWriteForPerformance()
            #endif
            return
        }
        // Every controller refresh re-sends the composition. Re-marking identical
        // text makes some hosts redraw (and re-scroll) the field on each key.
        // One read: each is three proxy IPCs, and nothing below writes before setMarkedText.
        let context = proxyContext
        if composition == pendingMarked, markedDocument == document,
            expectedContext == context
        {
            #if SONGYAN_PERF
                noteHostWriteForPerformance()
            #endif
            return
        }
        if hostTextFinalizedThisTurn {
            deferredMarked = composition
            return
        }
        if markedDocument == nil { markedInsertionContext = context }
        cancelledMarkedEcho = nil
        markedBaselineContext = context
        pendingMarked = composition
        markedDocument = document
        writeProxy {
            textDocumentProxy.setMarkedText(composition.text, selectedRange: composition.selection)
        }
        if !observeMarkedEcho() {
            // A proxy does not expose acceptance or markedTextRange; context can exclude
            // visible marked text entirely. Missing echo is not evidence of rejection.
            session.reportCompositionPresentation(.awaitingHost)
        }
    }

    /// Commit over the owned marked range in one host-side step.
    /// Echoed hosts: insertText finalizes the replacement and its caret in one operation;
    /// re-marking and unmarking lets some of them restore the replacement-start selection.
    /// Hosts that keep marked text out of the proxy context (Flutter among them) get the
    /// system keyboard's commit instead: re-mark with the result, then unmark. iOS merges
    /// the proxy calls of one turn, so clearing the mark before insertText reaches such a host
    /// as a bare insertText over its still-marked range, which older Flutter engines apply at
    /// the caret (leaving the spelling) and others answer with a moved caret.
    func commitOverOwnedMarked(_ text: String, document: UUID) -> Bool {
        guard markedDocument == document, let pendingMarked,
            expectedContext == proxyContext
        else { return false }
        let echoed = lastEchoedMarked == pendingMarked
        self.pendingMarked = nil
        lastEchoedMarked = nil
        markedDocument = nil
        markedInsertionContext = nil
        cancelledMarkedEcho = nil
        keyboardOnlyComposition = false
        session.reportCompositionPresentation(.idle)
        writeProxy {
            if echoed {
                textDocumentProxy.insertText(text)
            } else {
                textDocumentProxy.setMarkedText(
                    text, selectedRange: NSRange(location: (text as NSString).length, length: 0))
                textDocumentProxy.unmarkText()
            }
        }
        noteHostTextFinalized()
        return true
    }

    /// See `hostTextFinalizedThisTurn`: the next turn writes the mark held meanwhile.
    private func noteHostTextFinalized() {
        guard !hostTextFinalizedThisTurn else { return }
        hostTextFinalizedThisTurn = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hostTextFinalizedThisTurn = false
            guard let marked = self.deferredMarked else { return }
            self.updateMarked(marked)
        }
    }

    func cancelOwnedMarked() {
        _ = observeMarkedEcho()
        let wasEchoed = pendingMarked != nil && pendingMarked == lastEchoedMarked
        let insertionContext = markedInsertionContext
        pendingMarked = nil
        lastEchoedMarked = nil
        markedInsertionContext = nil
        session.reportCompositionPresentation(.idle)
        guard let owner = markedDocument else { return }
        markedDocument = nil
        guard let current = documentIdentity(), owner == current else {
            abandonDocumentOwnership()
            return
        }
        guard expectedContext == proxyContext else { return }
        if wasEchoed, let insertionContext {
            cancelledMarkedEcho = CancelledMarkedEcho(
                document: owner,
                context: ProxyDocumentContext(
                    before: insertionContext.before, after: insertionContext.after, selected: nil))
        }
        writeProxy {
            textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
            textDocumentProxy.unmarkText()
        }
        noteHostTextFinalized()
        _ = observeCancelledMarkedEcho()
    }

    /// Removes it with an empty mark at an empty caret, which only replaces a marked
    /// range: a host that already finalized the text keeps it (nothing is marked, so
    /// nothing is inserted), and a selection, which an empty mark would replace, is
    /// never touched. The document identity is not compared (iOS issues a new one
    /// when it presents the keyboard again), and many hosts leave marked text out of
    /// the proxy context, so its echo cannot be required either.
    func cancelOrphanedMarked() {
        guard Self.orphanedMarked else { return }
        guard markedDocument == nil else {
            Self.orphanedMarked = false
            return
        }
        guard writableDocument() != nil else { return }
        Self.orphanedMarked = false
        let cancel = (textDocumentProxy.selectedText ?? "").isEmpty
        KeyboardLifecycleDiagnostics.emit("orphanedMarked", ["outcome": cancel ? "cancelled" : "kept"])
        guard cancel else { return }
        writeProxy {
            textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
            textDocumentProxy.unmarkText()
        }
    }

    func checkDocumentOwnership() {
        guard !proxyWriteInProgress, !hostDocumentAttachPending, isBoundHost,
            let current = documentIdentity()
        else { return }
        if activeDocumentID != current {
            adoptDocument(current)
            return
        }
        // Some hosts report their marked-text context asynchronously after setMarkedText returns.
        // Accept only an observed full echo in the same document; do not discard it as an external edit.
        if observeMarkedEcho() || observeCancelledMarkedEcho() { return }
        guard expectedContext != proxyContext else { return }
        // A late echo of one of our own earlier marks also lands here and wipes the
        // composition; the line tells that apart from a real outside edit in device logs.
        KeyboardLifecycleDiagnostics.emit(
            "compositionClearedByOutsideEdit",
            [
                "marked": pendingMarked == nil ? "0" : "1",
                "echoed": lastEchoedMarked != nil && lastEchoedMarked == pendingMarked ? "1" : "0",
            ])
        // External selection/focus move: never mutate the new target or delete host text.
        // Both a marked and a keyboard-only composition belong to the old insertion point.
        markedDocument = nil
        pendingMarked = nil
        lastEchoedMarked = nil
        markedInsertionContext = nil
        cancelledMarkedEcho = nil
        keyboardOnlyComposition = false
        session.reportCompositionPresentation(.idle)
        session.resetHostContext()
        clearComposition()
        expectedContext = proxyContext
    }

    /// The first proxy contact of an appearance. UIKit delivers the new host's
    /// controller state on an XPC thread around `viewWillAppear` and replaces the
    /// proxy's state object there; a main-thread proxy read during that handoff
    /// messaged the released object (device crashes in `documentIdentifier`). The
    /// handoff finishes with a sync hop to the main queue, so the next main turn,
    /// or `viewDidAppear` if it comes first, reads the settled state.
    func attachToHostDocument() {
        guard hostDocumentAttachPending, isBoundHost else { return }
        hostDocumentAttachPending = false
        checkDocumentOwnership()
        expectedContext = proxyContext
        syncInputModeSwitchKey()
        // A ready session (nothing to resume) can clean up now; otherwise the resume does.
        cancelOrphanedMarked()
        refreshHostTraits()
        // The tool runtime may have been injected during viewDidLoad, before the
        // proxy attached; now the panel can build its driver and toolbar entry.
        reapplyToolPanelIfNeeded()
    }

    /// Unbinds the shared proxy/session. Only the still-bound controller may call this.
    func unbindSharedProxy() {
        guard isBoundHost else { return }
        session?.controller?.cancelRailSelection()
        if markedDocument != nil, pendingMarked != nil { Self.orphanedMarked = true }
        // `viewWillDisappear` can run after the host invalidated its document proxy
        // (notably while locking). Never read/write that proxy from teardown.
        detachFromHostWithoutUsingProxy()
        session.unbind(self)
        session.resetHostContext()
        // The engine session suspends below; a batch decoding on the engine queue
        // must not race it or land a composition into a hidden keyboard. Only after
        // the proxy callbacks are gone: dropping the echo republishes marked text.
        session.controller?.session.cancelPendingCodes()
        let suspendStarted = ProcessInfo.processInfo.systemUptime
        if session.setHostVisibility(false) {
            KeyboardLifecycleDiagnostics.emit(
                "engineSessionSuspended",
                [
                    "ms": String(format: "%.1f", (ProcessInfo.processInfo.systemUptime - suspendStarted) * 1000),
                    "route": session.runningRouteKey?.diagnosticDescription ?? "-",
                ])
        }
        // The suspended engine has no composition; without this the next appearance
        // shows the old candidates (taps on them fail) until the session resumes.
        // Reads the backend's cached state only; the proxy callbacks are already gone.
        session.controller?.session.refresh()
        KeyboardFeedbackService.shared.release()
        activeDocumentID = nil
    }

    func clearComposition() {
        // Keys still decoding belong to the old insertion point too: drop them before
        // the engine clears, so none can compose again afterwards.
        session.controller?.session.cancelPendingCodes()
        session.backend?.clearComposition()
        session.controller?.session.refresh()
    }

    func refreshHostTraits() {
        guard isBoundHost, let controller = session?.controller else { return }
        updateHostTraits(on: controller)
    }

    func updateHostTraits(on controller: KeyboardController) {
        guard isBoundHost, !hostDocumentAttachPending else { return }
        let ownsDocument = writableDocument() != nil
        let proxy = textDocumentProxy
        controller.updateHostTraits(
            keyboardType: proxy.keyboardType ?? .default,
            returnKeyType: proxy.returnKeyType ?? .default,
            keyboardAppearance: proxy.keyboardAppearance ?? .default,
            autocapitalizationType: proxy.autocapitalizationType,
            enablesReturnKeyAutomatically: proxy.enablesReturnKeyAutomatically,
            beforeCursor: ownsDocument ? proxy.documentContextBeforeInput : nil,
            documentIsEmpty: ownsDocument ? !proxy.hasText : nil,
            isSecureTextEntry: proxy.isSecureTextEntry == true)
    }
}

/// Engine output from the process session; called only while this controller is bound.
extension KeyboardViewController: KeyboardPadHost {
    func dispatchCommit(_ text: String) -> Bool {
        guard session.backend?.hostInputIsReady != false else { return false }
        guard let document = writableDocument() else { return false }
        // The commit replaces any composition still waiting to be marked.
        deferredMarked = nil
        _ = observeMarkedEcho()
        _ = observeCancelledMarkedEcho()
        guard expectedContext == proxyContext else {
            // The engine already committed: this text is dropped. Logged so a host whose
            // context lags our own writes can be told apart from a real outside edit.
            KeyboardLifecycleDiagnostics.emit(
                "commitRefused", ["marked": pendingMarked == nil ? "0" : "1"])
            checkDocumentOwnership()
            return false
        }
        if let held = joinedCommit {
            joinedCommit = held + text
            session.quickInsert.recordCommitted(text)
            return true
        }
        guard writeCommit(text, document: document) else { return false }
        session.quickInsert.recordCommitted(text)
        return true
    }

    /// A confirmed word and the mark typed after it are two commits of one turn. The host applies
    /// the first one's unmark last (see `hostTextFinalizedThisTurn`), which puts the mark before
    /// the word, so both go in as one insertion.
    func joinCommits(_ operation: () -> Bool) -> Bool {
        guard joinedCommit == nil else { return operation() }
        joinedCommit = ""
        let completed = operation()
        let text = joinedCommit ?? ""
        let marked = joinedMarked
        joinedCommit = nil
        joinedMarked = nil
        guard !text.isEmpty else { return completed }
        guard let document = writableDocument(), writeCommit(text, document: document) else { return false }
        if let marked { updateMarked(marked) }
        return completed
    }

    private func writeCommit(_ text: String, document: UUID) -> Bool {
        if commitOverOwnedMarked(text, document: document) { return true }
        cancelOwnedMarked()
        // The payload belongs to `document`; cancelling can find another one.
        guard stillOwns(document) else { return false }
        cancelledMarkedEcho = nil
        keyboardOnlyComposition = false
        writeProxy { textDocumentProxy.insertText(text) }
        noteHostTextFinalized()
        return true
    }

    func hostContextIdentifier() -> String? {
        writableDocument()?.uuidString
    }

    func readDocumentContext() -> String? {
        guard writableDocument() != nil, textDocumentProxy.selectedText?.isEmpty != false else { return nil }
        return textDocumentProxy.documentContextBeforeInput
    }

    func prepareCommitUndo(_ text: String) -> (@MainActor () -> Bool)? {
        // Use the cached insertion point before any mark or selection was replaced.
        // A tap on Undo can precede the host's selection-change notification.
        guard let document = activeDocumentID,
            let insertion = markedInsertionContext ?? cancelledMarkedEcho?.context ?? expectedContext
        else { return nil }
        let anchor = ProxyDocumentContext(
            before: (insertion.before ?? "") + text, after: insertion.after, selected: nil)
        return { [weak self] in
            guard let self, self.activeDocumentID == document, self.writableDocument() == document,
                self.textDocumentProxy.isSecureTextEntry != true,
                let before = self.textDocumentProxy.documentContextBeforeInput, before.hasSuffix(text),
                ProxyDocumentContext(
                    before: before, after: self.textDocumentProxy.documentContextAfterInput,
                    selected: self.textDocumentProxy.selectedText) == anchor
            else { return false }
            self.writeLiteralReplacement(old: text, new: "")
            return true
        }
    }

    func replaceLiteralSuffix(expected: String, old: String, new: String) -> Bool {
        guard writableDocument() != nil,
            textDocumentProxy.selectedText?.isEmpty != false,
            let before = textDocumentProxy.documentContextBeforeInput,
            String(before.suffix(T9PunctuationCycle.contextLimit)) == expected,
            before.hasSuffix(old)
        else { return false }
        writeLiteralReplacement(old: old, new: new)
        return true
    }

    private func writeLiteralReplacement(old: String, new: String) {
        writeProxy {
            for _ in old { textDocumentProxy.deleteBackward() }
            if !new.isEmpty { textDocumentProxy.insertText(new) }
        }
        syncNeuralContext(force: true)
    }

    func deleteBackward() {
        guard writableDocument() != nil else { return }
        writeProxy { textDocumentProxy.deleteBackward() }
        syncNeuralContext(force: true)
    }

    func moveCursor(by offset: Int) {
        guard writableDocument() != nil else { return }
        writeProxy { textDocumentProxy.adjustTextPosition(byCharacterOffset: offset) }
        syncNeuralContext(force: true)
    }

    func switchKeyboard() {
        advanceToNextInputMode()
    }
}
