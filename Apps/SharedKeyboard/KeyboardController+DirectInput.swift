import CandidateKit
import Combine
import Foundation
import KeyboardCore
import LayoutKit
import OSLog
import UIKit

extension KeyboardController {
    // MARK: Input mode and direct input (common entry for digit/symbol keys and English mode)

    /// Sets the input mode (中/英). Switching to English first confirms the composition, so typed text is not lost.
    public func setInputMode(_ mode: InputMode) {
        clearCommitUndo()
        cancelPendingGlides()
        settleGlideEnglishCommit()
        if mode == .english && inputMode != .english {
            guard confirmReadingTarget() else { return }
        }
        session.setMode(mode)
        if inputMode == .english { reconcileAutomaticShift() }
    }

    /// Enabled only for front-end English direct input, outside composition, in fields that are not URL/email/numeric.
    var doubleSpacePeriodAllowed: Bool {
        guard inputMode == .english, !snapshot.isComposing else { return false }
        switch HostKeyboardTypeKind(keyboardType) {
        case .url, .emailAddress, .webSearch, .numberPad, .decimalPad, .asciiCapableNumberPad,
            .phonePad, .numbersAndPunctuation:
            return false
        default: return true
        }
    }

    /// URL and email fields put the address marks they type most beside the space bar.
    var hostFieldMarks: KeyboardControlPolicy.FieldMarks {
        switch HostKeyboardTypeKind(keyboardType) {
        case .url: return .url
        case .emailAddress: return .email
        default: return .sentence
        }
    }

    public func toggleInputMode() {
        cancelPendingGlides()
        settleGlideEnglishCommit()
        hostRestoredMode = nil
        automaticShiftArmed = false
        // Settle a decoding first key so the raw composition is committed only when one exists.
        session.settlePendingCodes()
        if inputMode == .english {
            setInputMode(.chinese)
        } else if snapshot.isAsciiMode {
            setOption("ascii_mode", value: false)
        } else {
            // Same as the system pinyin keyboard: switching to English during 26-key composition commits the typed letters
            // (hand return to the engine; Rime's default commit_raw_input), not the top candidate. On 14/9-key the raw code is
            // merged key codes, so keep confirming the candidate.
            if snapshot.isComposing, !session.compactSpellingLayout, !session.numericTransportLayout {
                inputError = nil
                session.tap(.enter)
            }
            setInputMode(.english)
        }
    }

    /// The UI's real English state: both front-end direct input and `ascii_mode` entered by Rime via
    /// key_binder/options. The latter still hands code keys to Rime; the front end only mirrors it and does not pose as owner.
    public var isEnglishMode: Bool { inputMode == .english || snapshot.isAsciiMode }

    /// Main key row for English direct input (standalone 26-key QWERTY); key-cap case follows the current Shift state,
    /// and the action is always lowercase `.code`. For Chinese mode use `KeyboardLayoutTable.mainRows(for:)`.
    public var englishLetterRows: [KeyboardRow] {
        KeyboardLayoutTable.englishRows(displayShift: shiftState)
    }

    // MARK: Shift (English direct-input three states; tap/double-tap timing is recognized in the UI, which then calls this controller)

    /// Shift only changes case within an already-English session. Chinese
    /// composition and its engine mode remain untouched; the explicit ABC/中文
    /// control is the sole language switch.
    public func handleShiftTap() {
        automaticShiftArmed = false
        session.tapShift()
    }

    /// Shift double-tap = English Caps Lock on/off.
    public func handleShiftDoubleTap() {
        automaticShiftArmed = false
        session.doubleTapShift()
    }

    // MARK: Cursor movement (relative offset; the host consumes it via onMoveCursor)

    /// Requests a relative cursor move of `offset` characters (negative = left). While a spelling is composed
    /// it moves the engine's composition caret and confirms nothing. Otherwise it forwards to `onMoveCursor`
    /// (after confirming a prediction); if that is nil it does nothing: the main app omits the callback when it
    /// cannot move the selection precisely, rather than pretending.
    public func moveCursor(by offset: Int) {
        // The tracked English word belongs to the old insertion point; a caret drag ends a live glide.
        clearCommitUndo()
        cancelPendingGlides()
        resetEnglishWord()
        // While a spelling is composed the drag walks the engine's caret through it, so a letter
        // can be fixed in the middle without retyping; the composition is never confirmed.
        if session.movesCompositionCaret {
            // A caret move is never the state the kana model predicted.
            invalidateKana12Ownership()
            session.moveCompositionCaret(by: offset)
            return
        }
        session.moveCursor(by: offset)
    }

    // MARK: Delete swipe (hold Delete, slide left to mark text, lift to delete it)

    /// How many characters before the caret the swipe in progress can mark.
    public var deleteSwipeReach: Int { deleteSwipe?.context.count ?? 0 }

    /// Starts marking. The context is read once here; false (nothing changes) when the setting is off, something is
    /// being typed, VoiceOver is on, or the field gives no text before the caret.
    @discardableResult
    public func beginDeleteSwipe(settingOn: Bool, voiceOverRunning: Bool) -> Bool {
        cancelDeleteSwipe()
        guard !retired, inputUnavailableReason == nil, onRequestDeleteBackward != nil,
            KeyboardDeleteSwipePolicy.isAvailable(
                settingOn: settingOn, isComposing: snapshot.isComposing,
                hasPendingCodes: !session.pendingCodes.isEmpty, voiceOverRunning: voiceOverRunning),
            let context = onReadDocumentContext?(), !context.isEmpty
        else { return false }
        deleteSwipe = (KeyboardDeleteSwipePolicy.reachable(context), 0)
        return true
    }

    /// Marks `count` characters before the caret, as far as the text read at the start reaches.
    public func updateDeleteSwipe(count: Int) {
        guard var swipe = deleteSwipe else { return }
        let clamped = min(max(count, 0), swipe.context.count)
        guard clamped != swipe.count else { return }
        swipe.count = clamped
        deleteSwipe = swipe
        deleteSwipeText = clamped == 0 ? nil : KeyboardDeleteSwipePolicy.marked(in: swipe.context, count: clamped)
    }

    /// Ends the swipe. `commit` deletes exactly the marked characters, one Delete per character, and only if the
    /// text before the caret is still what the swipe read; otherwise nothing is deleted.
    public func endDeleteSwipe(commit: Bool) {
        guard let swipe = deleteSwipe else { return }
        cancelDeleteSwipe()
        guard commit, swipe.count > 0, !retired, !snapshot.isComposing, session.pendingCodes.isEmpty,
            let current = onReadDocumentContext?(),
            KeyboardDeleteSwipePolicy.reachable(current) == swipe.context
        else { return }
        cancelPendingGlides()
        resetEnglishWord()
        for _ in 0..<swipe.count {
            deleteSequence += 1
            onRequestDeleteBackward?()
        }
    }

    /// Drops the swipe without touching the document.
    public func cancelDeleteSwipe() {
        deleteSwipe = nil
        if deleteSwipeText != nil { deleteSwipeText = nil }
    }

    // Only physical keys can extend an amount. Pasted text and tool output
    // must keep the direct-insert contract, even for a single digit.
    @discardableResult
    func insertLiteralKey(_ text: String) -> Bool {
        if text.utf8.count == 1, let byte = text.utf8.first, byte == 46 || (48...57).contains(byte),
            layout == .qwerty26, !session.compactSpellingLayout, !session.numericTransportLayout,
            isComposingOrDecoding, isNativeImeActive, let backend = session.engine as? RimeBackend
        {
            // The last letter of the shortcut may still be on the engine queue.
            session.settlePendingCodes()
            if !retired, backend.consumeAmountKey(byte) {
                clearCommitUndo()
                punctuationCycle.reset()
                session.refresh()
                return true
            }
        }
        return insertLiteral(text)
    }

    /// Inserts text directly (including pasted text and English-mode letters):
    /// while composing it first confirms (`session.commitComposition`), then commits the text without going through the engine.
    /// True only when this literal reached a live host outlet. Partial composition
    /// commits do not count; public proxy APIs do not promise document acceptance.
    @discardableResult
    public func insertLiteral(_ text: String) -> Bool {
        clearCommitUndo()
        if externalLiteralDepth == 0 {
            cancelLiveGlidePreview()
            typePendingGlideSpace(before: text)
            lastGlideStrokeLengths.removeAll()
        }
        punctuationCycle.reset()
        guard !text.isEmpty else { return false }
        let insert = { [self] in confirmReadingTarget() && session.insertLiteral(text) }
        let completed = onJoinCommits.map { $0(insert) } ?? insert()
        if completed { ambiguityPicker.clear() }
        return completed
    }

    /// Text that did not come from typing (a tool result) reaches the same outlet but never seeds ABC learning.
    @discardableResult
    public func insertExternalLiteral(_ text: String) -> Bool {
        externalLiteralDepth += 1
        defer { externalLiteralDepth -= 1 }
        resetEnglishWord()
        return insertLiteral(text)
    }

    @discardableResult
    func dispatchCommit(_ text: String) -> Bool {
        guard !retired else { return false }
        // A host can still echo the old selection immediately after a write.
        let rawInput = lastComposingRawInput
        let canUndo =
            externalLiteralDepth == 0 && !committingRawEnter && !isEnglishMode
            && !hostIsSecureTextEntry && !rawInput.isEmpty && commitUndoEnabled()
        let undo = canUndo ? onPrepareCommitUndo?(text) : nil
        let dispatched: Bool
        if let onDispatchCommit {
            dispatched = onDispatchCommit(text)
        } else if let onCommit {
            onCommit(text)
            dispatched = true
        } else {
            dispatched = false
        }
        if dispatched {
            commitSequence += 1
            if committingRawEnter { learnExplicitEnglishCandidate(text) }
            if externalLiteralDepth == 0 { noteCommitForEnglishWord(text) }
            if let undo { pendingCommitForUndo = (text, rawInput, undo) }
        }
        return dispatched
    }
}
