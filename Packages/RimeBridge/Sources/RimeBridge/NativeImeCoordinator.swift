import Foundation
import os

/// One candidate produced by the native `songyan_ime` C++20 decoder middleware.
public struct NativeImeCandidate: Equatable, Sendable {
    public let text: String
    public let canonicalSyllables: String
    public let spanStart: Int
    public let spanEnd: Int
    public let score: Float
    public let isSentence: Bool
    public let isEnglish: Bool
    public let isCodeSwitched: Bool
    public let isUserWord: Bool
    public let isTypoRepaired: Bool

    public init(
        text: String,
        canonicalSyllables: String = "",
        spanStart: Int = 0,
        spanEnd: Int = 0,
        score: Float = 0,
        isSentence: Bool = false,
        isEnglish: Bool = false,
        isCodeSwitched: Bool = false,
        isUserWord: Bool = false,
        isTypoRepaired: Bool = false
    ) {
        self.text = text
        self.canonicalSyllables = canonicalSyllables
        self.spanStart = spanStart
        self.spanEnd = spanEnd
        self.score = score
        self.isSentence = isSentence
        self.isEnglish = isEnglish
        self.isCodeSwitched = isCodeSwitched
        self.isUserWord = isUserWord
        self.isTypoRepaired = isTypoRepaired
    }
}

/// One syllable chip on the T9 disambiguation rail (either locked or selectable).
public struct NativeImeRailItem: Equatable, Sendable {
    public let spelling: String
    public let syllableID: UInt16
    public let spanStart: Int
    public let spanEnd: Int
    public let isExact: Bool
    public let isFuzzy: Bool

    public init(
        spelling: String,
        syllableID: UInt16 = 0,
        spanStart: Int = 0,
        spanEnd: Int = 0,
        isExact: Bool = true,
        isFuzzy: Bool = false
    ) {
        self.spelling = spelling
        self.syllableID = syllableID
        self.spanStart = spanStart
        self.spanEnd = spanEnd
        self.isExact = isExact
        self.isFuzzy = isFuzzy
    }
}

/// Immutable UI snapshot produced by either Stage 1 (fast lattice/lexicon) or Stage 2 (neural rescore).
public struct NativeImeSnapshot: Equatable, Sendable {
    public let generation: UInt64
    public let lmRescored: Bool
    public let preedit: String
    public let committedPrefix: String
    public let rawInput: String
    public let commitText: String
    public let cursorPos: Int
    public let allowedPacksMask: UInt8
    public let hasMore: Bool
    public let totalLoaded: Int
    public let candidates: [NativeImeCandidate]
    public let railLocked: [NativeImeRailItem]
    public let railOptions: [NativeImeRailItem]

    public var isComposing: Bool {
        !rawInput.isEmpty || !preedit.isEmpty || !committedPrefix.isEmpty
    }

    public var shownPreedit: String { preedit.isEmpty ? rawInput : preedit }

    /// The caret in `shownPreedit`. `cursorPos` counts typed keys, while the preedit adds the
    /// confirmed prefix and a space between syllables.
    public var preeditCaret: String.Index {
        let shown = shownPreedit
        let keys = Array(rawInput.utf8)
        guard cursorPos < keys.count else { return shown.endIndex }
        var index = shown.hasPrefix(committedPrefix) ? committedPrefix.endIndex : shown.startIndex
        if index > shown.startIndex, index < shown.endIndex, shown[index] == " " {
            index = shown.index(after: index)
        }
        var typed = 0
        while typed < cursorPos, index < shown.endIndex {
            // A typed separator can be shown as the space between two syllables.
            if shown[index] != " " || keys[typed] == UInt8(ascii: "'") { typed += 1 }
            index = shown.index(after: index)
        }
        return index
    }

    /// A partial choice stays editable in the decoder. Only its final commit
    /// contains the confirmed prefix, and an idle snapshot can retain an older commit.
    public func committingLiteral(
        _ literal: String, selectFirst: (NativeImeSnapshot) -> NativeImeSnapshot?
    ) -> String? {
        guard isComposing else { return literal }
        var current = self
        while current.isComposing {
            guard !current.candidates.isEmpty, let next = selectFirst(current),
                next.rawInput.utf8.count < current.rawInput.utf8.count
            else { return nil }
            current = next
        }
        guard !current.commitText.isEmpty else { return nil }
        return current.commitText + literal
    }

    // A rescore can finish on the engine queue before its page reaches the screen.
    // The score and position may change, but the choice must consume the same keys.
    func index(of shown: NativeImeCandidate) -> Int? {
        candidates.firstIndex {
            $0.spanStart == shown.spanStart && $0.spanEnd == shown.spanEnd
                && $0.text == shown.text && $0.canonicalSyllables == shown.canonicalSyllables
        }
    }

    public static let empty = NativeImeSnapshot(
        generation: 0,
        lmRescored: false,
        preedit: "",
        committedPrefix: "",
        rawInput: "",
        commitText: "",
        cursorPos: 0,
        allowedPacksMask: 0,
        hasMore: false,
        totalLoaded: 0,
        candidates: [],
        railLocked: [],
        railOptions: []
    )

    public init(
        generation: UInt64,
        lmRescored: Bool,
        preedit: String,
        committedPrefix: String,
        rawInput: String,
        commitText: String,
        cursorPos: Int,
        allowedPacksMask: UInt8,
        hasMore: Bool,
        totalLoaded: Int,
        candidates: [NativeImeCandidate],
        railLocked: [NativeImeRailItem],
        railOptions: [NativeImeRailItem]
    ) {
        self.generation = generation
        self.lmRescored = lmRescored
        self.preedit = preedit
        self.committedPrefix = committedPrefix
        self.rawInput = rawInput
        self.commitText = commitText
        self.cursorPos = cursorPos
        self.allowedPacksMask = allowedPacksMask
        self.hasMore = hasMore
        self.totalLoaded = totalLoaded
        self.candidates = candidates
        self.railLocked = railLocked
        self.railOptions = railOptions
    }
}

/// Coordinates the non-blocking two-stage native IME pipeline:
/// - Main thread calls `bumpGenerationFromMainThread(nativeGeneration:)` on keydown without
///   waiting for the engine queue, immediately invalidating any queued or in-flight Stage 2 rescore.
/// - Stage 1 (`acceptStage1`) publishes fast lattice/lexicon/rail results immediately and requests
///   at most one coalesced Stage 2 rescore for the latest generation.
/// - Stage 2 (`beginPendingStage2` / `acceptStage2`) runs latest-wins and silently drops stale
///   results so candidates never jump under the user's thumb.
/// - User selections/actions (`bindUserActionToDisplayedGeneration`) bind deterministically to the
///   exact generation currently shown on screen and invalidate any in-flight Stage 2 for it.
public final class NativeImeTwoStageScheduler: @unchecked Sendable {

    public struct Stage1Decision: Equatable, Sendable {
        public let shouldPublish: Bool
        public let rescoreGeneration: UInt64?

        public init(shouldPublish: Bool, rescoreGeneration: UInt64?) {
            self.shouldPublish = shouldPublish
            self.rescoreGeneration = rescoreGeneration
        }
    }

    private struct State {
        var latestHintGeneration: UInt64 = 0
        var displayedGeneration: UInt64 = 0
        var displayedLMRescored: Bool = false
        var pendingRescoreGeneration: UInt64?
        var inFlightRescoreGeneration: UInt64?
        var sessionEpoch: UInt64 = 0
    }

    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

    public init() {}

    /// Current generation shown on screen.
    public var displayedGeneration: UInt64 {
        stateLock.withLock { $0.displayedGeneration }
    }

    /// Current highest generation hint (including main-thread bumps ahead of the engine queue).
    public var latestHintGeneration: UInt64 {
        stateLock.withLock { $0.latestHintGeneration }
    }

    /// Current session epoch (incremented on `resetForNewSession()` so stale callbacks from an old
    /// native engine instance cannot bleed into a newly bound session).
    public var sessionEpoch: UInt64 {
        stateLock.withLock { $0.sessionEpoch }
    }

    /// Called on the main/UI thread immediately upon keydown (before enqueueing engine work) to
    /// cancel any pending or in-flight Stage 2 neural rescore for previous keystrokes.
    @discardableResult
    public func bumpGenerationFromMainThread(nativeGeneration: UInt64? = nil) -> UInt64 {
        stateLock.withLock { state in
            let next = max(state.latestHintGeneration &+ 1, nativeGeneration ?? 0)
            state.latestHintGeneration = next
            state.pendingRescoreGeneration = nil
            return next
        }
    }

    /// Evaluates a Stage 1 fast snapshot from the engine queue.
    /// Returns whether the UI should publish this snapshot and, if eligible, the generation to
    /// schedule for a coalesced Stage 2 neural rescore.
    public func acceptStage1(
        _ snapshot: NativeImeSnapshot,
        epoch: UInt64? = nil,
        allowStage2: Bool = true
    ) -> Stage1Decision {
        stateLock.withLock { state in
            if let epoch, epoch != state.sessionEpoch {
                return Stage1Decision(shouldPublish: false, rescoreGeneration: nil)
            }
            if snapshot.generation < state.displayedGeneration {
                return Stage1Decision(shouldPublish: false, rescoreGeneration: nil)
            }
            if snapshot.generation == state.displayedGeneration && state.displayedLMRescored && !snapshot.lmRescored {
                return Stage1Decision(shouldPublish: false, rescoreGeneration: nil)
            }
            state.displayedGeneration = snapshot.generation
            state.displayedLMRescored = snapshot.lmRescored
            if snapshot.generation > state.latestHintGeneration {
                state.latestHintGeneration = snapshot.generation
            }

            let eligibleForStage2 =
                allowStage2
                && !snapshot.lmRescored
                && snapshot.isComposing
                && (!snapshot.candidates.isEmpty || snapshot.rawInput.utf8.count >= 7)
                && snapshot.generation == state.latestHintGeneration

            if eligibleForStage2 {
                if state.inFlightRescoreGeneration == snapshot.generation {
                    state.pendingRescoreGeneration = nil
                    return Stage1Decision(shouldPublish: true, rescoreGeneration: nil)
                }
                let shouldDispatch = state.pendingRescoreGeneration != snapshot.generation
                state.pendingRescoreGeneration = snapshot.generation
                return Stage1Decision(
                    shouldPublish: true,
                    rescoreGeneration: shouldDispatch ? snapshot.generation : nil
                )
            } else {
                state.pendingRescoreGeneration = nil
                return Stage1Decision(shouldPublish: true, rescoreGeneration: nil)
            }
        }
    }

    /// Claims the latest coalesced Stage 2 rescore job right before invoking native rescoring on
    /// the engine queue. Returns `nil` if a newer keystroke already superseded it.
    public func beginPendingStage2(expectedEpoch: UInt64? = nil) -> UInt64? {
        stateLock.withLock { state in
            if let expectedEpoch, expectedEpoch != state.sessionEpoch {
                return nil
            }
            guard let gen = state.pendingRescoreGeneration else { return nil }
            state.pendingRescoreGeneration = nil
            guard gen == state.latestHintGeneration,
                gen == state.displayedGeneration,
                !state.displayedLMRescored,
                state.inFlightRescoreGeneration != gen
            else {
                return nil
            }
            state.inFlightRescoreGeneration = gen
            return gen
        }
    }

    /// Returns true if `generation` is still the active, un-rescored generation displayed on screen.
    public func isStage2Current(_ generation: UInt64, epoch: UInt64? = nil) -> Bool {
        stateLock.withLock { state in
            if let epoch, epoch != state.sessionEpoch {
                return false
            }
            return generation == state.latestHintGeneration
                && generation == state.displayedGeneration
                && !state.displayedLMRescored
        }
    }

    /// Validates a completed Stage 2 rescored snapshot. Returns `true` only if `snapshot.generation`
    /// still matches both the displayed generation and the latest main-thread hint; otherwise drops
    /// it silently so candidates never jump after a newer keystroke or user tap.
    public func acceptStage2(_ snapshot: NativeImeSnapshot, epoch: UInt64? = nil) -> Bool {
        stateLock.withLock { state in
            if let epoch, epoch != state.sessionEpoch {
                return false
            }
            if state.inFlightRescoreGeneration == snapshot.generation {
                state.inFlightRescoreGeneration = nil
            }
            guard snapshot.generation == state.displayedGeneration,
                snapshot.generation == state.latestHintGeneration,
                !state.displayedLMRescored
            else {
                return false
            }
            state.displayedLMRescored = true
            return true
        }
    }

    /// Re-verifies on the main actor right before applying a completed Stage 2 snapshot that no
    /// main-thread keydown or session reset arrived between `acceptStage2` and main-actor delivery.
    public func isStillValidForMainThreadDelivery(_ generation: UInt64, epoch: UInt64? = nil) -> Bool {
        stateLock.withLock { state in
            if let epoch, epoch != state.sessionEpoch {
                return false
            }
            return generation == state.displayedGeneration
                && generation == state.latestHintGeneration
                && state.displayedLMRescored
        }
    }

    /// Releases the in-flight Stage 2 marker when native `rb_ime_rescore_if_current` aborted early.
    public func finishStage2Dropped(_ generation: UInt64, epoch: UInt64? = nil) {
        stateLock.withLock { state in
            if let epoch, epoch != state.sessionEpoch {
                return
            }
            if state.inFlightRescoreGeneration == generation {
                state.inFlightRescoreGeneration = nil
            }
        }
    }

    /// Binds a user action (candidate tap, Space, Backspace, syllable lock) deterministically to
    /// the exact generation currently displayed on screen, while bumping the hint so any in-flight
    /// Stage 2 rescore for that generation is immediately invalidated.
    public func bindUserActionToDisplayedGeneration(nativeGeneration: UInt64? = nil) -> UInt64 {
        stateLock.withLock { state in
            let bound = state.displayedGeneration
            let next = max(state.latestHintGeneration &+ 1, nativeGeneration ?? 0)
            state.latestHintGeneration = next
            state.pendingRescoreGeneration = nil
            return bound
        }
    }

    /// Resets scheduler state when binding a fresh native session or shutting down. Increments
    /// `sessionEpoch` so any in-flight callbacks from the previous session are rejected.
    @discardableResult
    public func resetForNewSession(initialGeneration: UInt64 = 0) -> UInt64 {
        stateLock.withLock { state in
            state.sessionEpoch &+= 1
            state.latestHintGeneration = initialGeneration
            state.displayedGeneration = initialGeneration
            state.displayedLMRescored = false
            state.pendingRescoreGeneration = nil
            state.inFlightRescoreGeneration = nil
            return state.sessionEpoch
        }
    }
}
