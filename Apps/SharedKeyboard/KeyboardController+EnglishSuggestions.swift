import CandidateKit
import Combine
import Foundation
import KeyboardCore
import LayoutKit
import OSLog
import UIKit

extension KeyboardController {
    // MARK: ABC word guessing (the current input scheme's own English candidates, read-only session)

    static let englishSuggestionLimit = 3
    static let englishTypoProbeHopSize = EnglishTypoProbeBatch.defaultHopSize
    /// Raw candidates scanned per query: a pinyin scheme mixes Chinese results in.
    nonisolated static let englishCandidateScan = 40

    @discardableResult
    func advanceEnglishQueryID() -> UInt64 {
        englishQueryGeneration &+= 1
        liveEnglishQueryID.set(englishQueryGeneration)
        return englishQueryGeneration
    }

    /// The scheme the user installed, not a layout adapter or a fixed recipe id:
    /// whatever English translator that source mounts is what ABC suggests from.
    private var englishSourceSchemaID: String {
        session.resourceSet?.sourceSchemaID(selectedSchemaID) ?? selectedSchemaID
    }

    func releaseWordSession() {
        englishQueryTask?.cancel()
        englishQueryTask = nil
        advanceEnglishQueryID()
        // EngineBackend is not Sendable; its calls are serialized on EngineOpQueue.
        nonisolated(unsafe) let engine = session.engine
        Task { @MainActor in try? await EngineOpQueue.async { engine.releaseWordCompletions() } }
    }

    func probeEnglishSuggestions() {
        let source = englishSourceSchemaID
        // Probed on ABC entry only: the probe opens a second engine session, which
        // Chinese-only use of the keyboard should never pay for.
        guard !retired, isEnglishMode, !source.isEmpty, englishProbeSchemaID != source else { return }
        englishProbeSchemaID = source
        // EngineBackend is not Sendable; its calls are serialized on EngineOpQueue.
        nonisolated(unsafe) let engine = session.engine
        Task { @MainActor in
            let chosen: String?
            do {
                chosen = try await EngineOpQueue.async {
                    for schemaID in try engine.wordCompletionSchemas(sourceSchemaID: source) {
                        let words =
                            try engine.wordCompletions(
                                prefix: "th", schemaID: schemaID,
                                limit: Self.englishCandidateScan) ?? []
                        if Self.englishWords(words).count >= 2 { return schemaID }
                    }
                    return nil
                }
            } catch {
                // Engine not ready / session suspended: not evidence of "unsupported".
                // The next ABC entry probes again.
                if englishProbeSchemaID == source { englishProbeSchemaID = nil }
                return
            }
            guard !retired, session.engine === engine, englishSourceSchemaID == source else {
                if englishProbeSchemaID == source { englishProbeSchemaID = nil }
                return
            }
            englishWordSchemaID = chosen
            let supported = englishWordSchemaID != nil
            if englishSuggestionsSupported != supported { englishSuggestionsSupported = supported }
            // Input may have arrived while the capability probe was outstanding.
            // Reconcile the current word (or prediction slots), never the probe's prefix.
            if isEnglishMode { scheduleEnglishSuggestions() }
        }
    }

    // MARK: Persistent English memory (guarded, off main thread)

    /// Attaches a persistent store and merges any saved English words/bigrams asynchronously.
    public func attachEnglishMemoryStore(_ store: EnglishMemoryStore) {
        englishMemoryStore = store
        Task { @MainActor [weak self] in
            let loaded = await store.loadAsync()
            // Merged even after a teardown: words learned while the file was loading must not be lost.
            guard let self else { return }
            self.nextWords.load(loaded)
            self.englishMemoryLoaded = true
            if self.englishMemoryDirty { self.flushEnglishMemory() }
        }
    }

    /// Debounced save. The snapshot is taken and queued in one main-actor step, and the store's single file
    /// queue keeps saves (and the next keyboard's load) in that order. Nothing is saved before the file has
    /// been merged in, or the unloaded model would overwrite it.
    func scheduleEnglishMemorySave() {
        guard !hostIsSecureTextEntry, englishMemoryStore != nil else { return }
        englishMemoryDirty = true
        guard englishMemoryLoaded else { return }
        englishMemorySaveTask?.cancel()
        englishMemorySaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.flushEnglishMemory()
        }
    }

    /// Queues any unsaved learning now (teardown, or the load that was still pending finished).
    func flushEnglishMemory() {
        englishMemorySaveTask?.cancel()
        englishMemorySaveTask = nil
        guard englishMemoryDirty, englishMemoryLoaded, let store = englishMemoryStore else { return }
        englishMemoryDirty = false
        store.saveAsync(nextWords.snapshot())
    }

    /// Learns an English word explicitly chosen from the candidate bar in Chinese mode (never raw Enter pinyin).
    func learnExplicitEnglishCandidate(_ text: String) {
        guard !hostIsSecureTextEntry, !isEnglishMode, EnglishNextWordModel.isLearnableWord(text) else { return }
        if nextWords.learnWord(text) {
            scheduleEnglishMemorySave()
        }
    }

    /// Letters (and inner apostrophes, `I've`) extend the word; a space finishes it
    /// and makes it the context for next-word guesses; anything else ends both.
    func noteCommitForEnglishWord(_ text: String) {
        guard isEnglishMode, !text.isEmpty, !hostIsSecureTextEntry else {
            englishWord = ""
            previousEnglishWord = nil
            scheduleEnglishSuggestions()
            return
        }
        let boundaryPunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", "\n", "\r", ")", "]", "”", "\""]
        var mutated = false
        for character in text {
            if character.isASCII && character.isLetter
                || (character == "'" || character == "’" || character == "-") && !englishWord.isEmpty
            {
                englishWord.append(character)
            } else if character == " " {
                guard !englishWord.isEmpty else { continue }
                if nextWords.learnWord(englishWord) { mutated = true }
                if let previous = previousEnglishWord {
                    nextWords.learn(previous, englishWord)
                    mutated = true
                }
                previousEnglishWord = englishWord
                englishWord = ""
            } else if boundaryPunctuation.contains(character) {
                if !englishWord.isEmpty {
                    if nextWords.learnWord(englishWord) { mutated = true }
                    if let previous = previousEnglishWord {
                        nextWords.learn(previous, englishWord)
                        mutated = true
                    }
                }
                englishWord = ""
                previousEnglishWord = nil
            } else {
                englishWord = ""
                previousEnglishWord = nil
            }
        }
        if mutated { scheduleEnglishMemorySave() }
        scheduleEnglishSuggestions()
    }

    /// The host's document or insertion point changed (a UI event): the live glide ends and a queued finish
    /// goes stale, then the tracked word is forgotten.
    public func hostContextDidChange() {
        hostContextGeneration &+= 1
        clearCommitUndo()
        cancelPendingGlides(revertRimePreview: false)
        resetEnglishWord()
    }

    /// Forgets the tracked word and its context. Also reached from engine results and commits, so it never
    /// touches live-glide state or `glideGeneration`: a stroke may have started after that work was queued.
    /// UI events that must end a glide cancel it themselves first.
    public func resetEnglishWord() {
        englishQueryTask?.cancel()
        englishQueryTask = nil
        advanceEnglishQueryID()
        englishDocumentGeneration &+= 1
        settleGlideEnglishCommit()
        lastGlideStrokeLengths.removeAll()
        // These flags belong to the old insertion point even when no word or
        // suggestions are buffered (for example after an English digit + space).
        lastEnglishInputWasWordChar = false
        doubleSpaceArmedAt = nil
        guard !englishWord.isEmpty || previousEnglishWord != nil || !englishSuggestions.isEmpty else { return }
        englishWord = ""
        previousEnglishWord = nil
        scheduleEnglishSuggestions()
    }

    /// Next-word guesses shaped for the position: capitalized when the host armed
    /// automatic capitalization (sentence start).
    private func nextWordSuggestions() -> [String] {
        guard !hostIsSecureTextEntry, let previous = previousEnglishWord else { return [] }
        let capitalize = shiftState != .off
        return nextWords.predictions(after: previous, limit: Self.englishSuggestionLimit).map { word in
            capitalize ? word.prefix(1).uppercased() + word.dropFirst() : word
        }
    }

    func scheduleEnglishSuggestions() {
        englishQueryTask?.cancel()
        let queryID = advanceEnglishQueryID()
        guard !hostIsSecureTextEntry else {
            englishQueryTask = nil
            englishEnginePredictionIndices = []
            englishSuggestionsArePredictions = false
            if !englishSuggestions.isEmpty { englishSuggestions = [] }
            return
        }
        let word = englishWord
        if isEnglishMode, word.isEmpty {
            englishQueryTask = nil
            let slots = ABCSuggestionSlots.enginePredictions(session.snapshot, limit: Self.englishSuggestionLimit)
            englishEnginePredictionTexts = slots.map(\.text)
            if !slots.isEmpty {
                // Right after an engine commit: the engine's own predictions.
                englishEnginePredictionIndices = slots.map(\.index)
                englishSuggestionsArePredictions = true
                if englishSuggestions != englishEnginePredictionTexts {
                    englishSuggestions = englishEnginePredictionTexts
                }
                return
            }
            // Between words: guess the next one from the word just finished.
            englishEnginePredictionIndices = []
            let guesses = nextWordSuggestions()
            englishSuggestionsArePredictions = !guesses.isEmpty
            if englishSuggestions != guesses { englishSuggestions = guesses }
            return
        }
        englishEnginePredictionIndices = []
        guard isEnglishMode, !word.isEmpty else {
            englishQueryTask = nil
            englishSuggestionsArePredictions = false
            if !englishSuggestions.isEmpty { englishSuggestions = [] }
            return
        }
        guard englishSuggestionsSupported == true, let schemaID = englishWordSchemaID else {
            englishQueryTask = nil
            englishSuggestionsArePredictions = false
            let learned = nextWords.wordMatches(prefix: word, limit: Self.englishSuggestionLimit)
            let shaped = Self.shapeEnglishSuggestions(learned, typed: word)
            if englishSuggestions != shaped { englishSuggestions = shaped }
            return
        }
        // EngineBackend is not Sendable; its calls are serialized on EngineOpQueue.
        nonisolated(unsafe) let engine = session.engine
        // The previous row stays until the new one is ready: one row swap, no blank.
        englishQueryTask = Task { @MainActor in
            // Coalesce fast typing: only the word the user pauses on is queried, so
            // the serial engine queue is not filled ahead of the next key.
            do { try await Task.sleep(nanoseconds: 30_000_000) } catch { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !retired && session.engine === engine
                    && englishWord == word && liveEnglishQueryID.matches(queryID)
            }
            guard isCurrent() else { return }
            let learned = nextWords.wordMatches(prefix: word, limit: Self.englishSuggestionLimit)
            let lower = word.lowercased()
            let canFallback = learned.isEmpty && EnglishTypoSuggestions.isEligible(word)
            var exact: [String] = []
            var repairs: [String] = []
            do {
                exact = try await EngineOpQueue.async { [liveEnglishQueryID] in
                    guard liveEnglishQueryID.matches(queryID) else { throw CancellationError() }
                    let raw =
                        try engine.wordCompletions(
                            prefix: lower, schemaID: schemaID,
                            limit: Self.englishCandidateScan) ?? []
                    return Self.englishWords(raw)
                }
                guard isCurrent() else { return }
                if exact.isEmpty, canFallback {
                    repairs = try await EnglishTypoProbeBatch.resolveRepairs(
                        for: word,
                        hopSize: Self.englishTypoProbeHopSize,
                        isCurrent: isCurrent,
                        probeChunk: { [liveEnglishQueryID] chunk, remaining in
                            try await EngineOpQueue.async {
                                guard liveEnglishQueryID.matches(queryID) else { throw CancellationError() }
                                var matches: [String] = []
                                for probe in chunk {
                                    guard matches.count < remaining else { break }
                                    guard liveEnglishQueryID.matches(queryID) else { throw CancellationError() }
                                    let probeRaw =
                                        try engine.wordCompletions(prefix: probe, schemaID: schemaID, limit: 4) ?? []
                                    if let match = Self.englishWords(probeRaw).first(where: {
                                        $0.lowercased() == probe
                                    }) {
                                        matches.append(match)
                                    }
                                }
                                return matches
                            }
                        },
                        fetchBucket: { [liveEnglishQueryID] prefix, limit in
                            try await EngineOpQueue.async {
                                guard liveEnglishQueryID.matches(queryID) else { throw CancellationError() }
                                let bucket =
                                    try engine.wordCompletions(
                                        prefix: prefix, schemaID: schemaID, limit: limit) ?? []
                                return Self.englishWords(bucket)
                            }
                        })
                }
            } catch is CancellationError {
                return
            } catch {
                exact = []
                repairs = []
            }
            guard isCurrent() else { return }
            let merged = learned + exact
            let source = merged.isEmpty && !repairs.isEmpty ? [word] + repairs : merged
            let shaped = Self.shapeEnglishSuggestions(source, typed: word)
            englishSuggestionsArePredictions = false
            if englishSuggestions != shaped { englishSuggestions = shaped }
        }
    }

    /// Keep only single English words (letters with inner apostrophes/hyphens).
    nonisolated static func englishWords(_ candidates: [String]) -> [String] {
        candidates.filter { word in
            guard let first = word.first, first.isASCII, first.isLetter else { return false }
            return word.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "'" || $0 == "-") }
        }
    }

    /// Match the typed capitalization, drop duplicates, keep order (preserving intentional mixed case like `HyperOS`).
    static func shapeEnglishSuggestions(_ words: [String], typed: String) -> [String] {
        let allCaps = typed.count > 1 && typed.allSatisfy(\.isUppercase)
        let capitalized = typed.first?.isUppercase == true
        var seen = Set<String>()
        var result: [String] = []
        for word in words {
            let hasInternalUpper = word.dropFirst().contains { $0.isUppercase }
            let shaped: String
            if allCaps {
                shaped = word.uppercased()
            } else if hasInternalUpper {
                shaped = word
            } else if capitalized {
                shaped = word.prefix(1).uppercased() + word.dropFirst()
            } else {
                shaped = word
            }
            guard seen.insert(shaped.lowercased()).inserted else { continue }
            result.append(shaped)
            if result.count == englishSuggestionLimit { break }
        }
        return result
    }

    /// Replace the word being typed with a suggestion and a trailing space.
    /// A next-word guess is inserted as is, then guesses continue from it.
    public func selectEnglishSuggestion(_ word: String) {
        guard isEnglishMode, !liveGlideEnglishActive, let slot = englishSuggestions.firstIndex(of: word) else { return }
        // A candidate tap is a UI event: it ends any live glide, without restoring.
        cancelPendingGlides(revertRimePreview: false)
        if tryReplaceGlideAlternate(word) { return }
        // A next-word guess after a glided word is a new word: the glide's pending space goes first.
        typePendingGlideSpace(before: word)
        if !englishEnginePredictionIndices.isEmpty, englishWord.isEmpty {
            // An engine prediction: select it there, so it commits and predicts again.
            guard slot < englishEnginePredictionIndices.count, session.snapshot.isPrediction else { return }
            session.selectCandidate(englishEnginePredictionIndices[slot])
            return
        }
        if englishSuggestionsArePredictions, englishWord.isEmpty {
            _ = dispatchCommit(word + " ")
            return
        }
        let typedWord = englishWord
        let documentGeneration = englishDocumentGeneration
        guard !typedWord.isEmpty else { return }
        // Reading the host may discover a new document and reset our word. Keep
        // that rejection inside this operation; never retry through delete/commit.
        guard let context = onReadDocumentContext?(),
            englishDocumentGeneration == documentGeneration, englishWord == typedWord,
            context.hasSuffix(typedWord),
            onReplaceLiteralSuffix?(
                String(context.suffix(T9PunctuationCycle.contextLimit)),
                typedWord, word + " ") == true
        else {
            resetEnglishWord()
            return
        }
        deleteSequence += typedWord.count
        commitSequence += 1
        englishWord = ""
        lastEnglishInputWasWordChar = false
        doubleSpaceArmedAt = nil
        punctuationCycle.reset()
        noteCommitForEnglishWord(word + " ")
    }

    // MARK: Songyan Pinyin–exclusive glide typing (Full Pinyin, 3 Shuangpin schemes, and English)

    /// Lazily initialized off-main decoders shared across sessions (zero startup cost when off).
    private actor GlideDecoderPool {
        static let shared = GlideDecoderPool()
        private var english: EnglishGlideDecoder?
        private var pinyinByProfile: [SongyanGlideProfile: PinyinGlideDecoder] = [:]

        /// Builds the decoders (lexicon parsing) off the main thread, once; later decodes find them ready.
        func prewarm(english needsEnglish: Bool, profile: SongyanGlideProfile?) {
            if needsEnglish { _ = englishDecoder() }
            if let profile { _ = pinyinDecoder(profile) }
        }

        /// Releases cached glide lexicons under memory pressure; next glide stroke rebuilds lazily.
        func trimMemory() {
            english = nil
            pinyinByProfile.removeAll()
        }

        private func englishDecoder() -> EnglishGlideDecoder {
            if let english { return english }
            let created = EnglishGlideDecoder()
            english = created
            return created
        }

        private func pinyinDecoder(_ profile: SongyanGlideProfile) -> PinyinGlideDecoder {
            if let existing = pinyinByProfile[profile] { return existing }
            let created = PinyinGlideDecoder(profile: profile)
            pinyinByProfile[profile] = created
            return created
        }

        /// A superseded decode stops early: `Task.isCancelled` is the calling task's.
        func decodeEnglish(
            points: [GlidePoint],
            keyCenters: [GlideKeyCenter],
            learnedWords: [EnglishNextWordModel.LearnedWord],
            bigramBoosts: Set<String>,
            limit: Int
        ) -> [GlideCandidate] {
            englishDecoder().decode(
                points: points, keyCenters: keyCenters,
                learnedWords: learnedWords, bigramBoosts: bigramBoosts, limit: limit,
                isCancelled: { Task.isCancelled })
        }

        func decodePinyin(
            profile: SongyanGlideProfile,
            points: [GlidePoint],
            keyCenters: [GlideKeyCenter],
            limit: Int
        ) -> [GlideCandidate] {
            pinyinDecoder(profile).decode(
                points: points, keyCenters: keyCenters, limit: limit, isCancelled: { Task.isCancelled })
        }
    }

    public var isSongyanPinyinPackage: Bool {
        SongyanGlideProfile.isSongyanPinyinPackage(availableSchemas.map(\.id))
    }

    /// True when glide typing is turned on, inside a normal text field, under Songyan Pinyin,
    /// and on an eligible letter surface (26-key, 18-key, 14-key, custom letter layouts, or the
    /// 26-key English page of 9-key; excludes the 9-key Chinese keypad).
    public func canGlideType(isLettersPage: Bool, enabled: Bool) -> Bool {
        guard !retired, inputUnavailableReason == nil,
            enabled,
            !hostIsSecureTextEntry,
            hostFieldMarks == .sentence,
            isLettersPage,
            isSongyanPinyinPackage,
            SongyanGlideProfile.supportsLayout(layout, isEnglishMode: isEnglishMode)
        else { return false }
        let profile = SongyanGlideProfile.from(schemaID: selectedSchemaID)
        return isEnglishMode || profile != nil
    }

    /// Releases cached glide lexicons on memory warning so the next glide stroke can rebuild lazily.
    public func trimGlideMemory() {
        glideDecodersRequested.removeAll()
        Task.detached(priority: .utility) {
            await GlideDecoderPool.shared.trimMemory()
        }
    }

    /// Warms only the active language's glide decoder when a real glide stroke begins.
    private func prewarmActiveGlideDecoder() {
        let needsEnglish = isEnglishMode && glideDecodersRequested.insert("english").inserted
        let profile = isEnglishMode ? nil : SongyanGlideProfile.from(schemaID: selectedSchemaID)
        let needsProfile = profile.map { glideDecodersRequested.insert($0.rawValue).inserted } ?? false
        guard needsEnglish || needsProfile else { return }
        let warmProfile = needsProfile ? profile : nil
        Task.detached(priority: .userInitiated) {
            await GlideDecoderPool.shared.prewarm(english: needsEnglish, profile: warmProfile)
        }
    }

    /// Called once when a touch enters glide mode: allocates a fresh stroke ID and pauses Tier-3.
    public func handleGlideBegin() {
        prewarmActiveGlideDecoder()
        liveGlidePreviewSeq &+= 1
        liveGlideActive = true
        liveGlideCancelled = false
        liveGlideEnglishActive = false
        liveGlidePreviewTask?.cancel()
        liveGlidePreviewTask = nil
        liveGlideBaseRawInput = nil
        liveGlideLastEncoded = nil
        session.cancelLiveRawInputOps()
        cancelTier3Trigger()
    }

    /// Cancels any in-flight live glide preview (called on non-glide keys, candidate picks, or resets).
    /// When `revertRimePreview` is true and a Chinese live preview already mutated Rime's buffer,
    /// restores the pre-glide `rawInput` so non-rollover cancellations never leave half-glided input.
    ///
    /// Only UI events may end a live glide. Work queued behind a glide finish (`isDispatchingDeferredGlideAction`)
    /// never does, because the user may have started a new stroke after that work was queued.
    func cancelLiveGlidePreview(revertRimePreview: Bool = true) {
        guard !isDispatchingDeferredGlideAction else { return }
        guard liveGlideActive || liveGlidePreviewTask != nil || liveGlideBaseRawInput != nil || liveGlideEnglishActive
        else {
            session.cancelLiveRawInputOps()
            return
        }
        let base = liveGlideBaseRawInput
        if liveGlideActive { liveGlideCancelled = true }
        liveGlidePreviewSeq &+= 1
        liveGlideActive = false
        liveGlideEnglishActive = false
        liveGlidePreviewTask?.cancel()
        liveGlidePreviewTask = nil
        liveGlideBaseRawInput = nil
        liveGlideLastEncoded = nil
        session.cancelLiveRawInputOps()
        if revertRimePreview, let base, !retired {
            session.replaceRawInput(base)
        }
    }

    /// Invalidates any in-flight live glide preview AND queued glide finish so a subsequent non-glide
    /// key tap or candidate selection can never be overwritten or resurrected by a late glide decode.
    func cancelPendingGlides(revertRimePreview: Bool = true) {
        glideGeneration &+= 1
        cancelLiveGlidePreview(revertRimePreview: revertRimePreview)
        glideFinishTask?.cancel()
        glideFinishTask = nil
    }

    /// Live candidate preview while gliding: decodes off the main actor and updates English
    /// suggestions or Chinese composition candidates asynchronously without blocking `@MainActor`.
    public func handleGlideUpdate(points: [GlidePoint], keyCenters: [GlideKeyCenter], enabled: Bool = true) {
        guard liveGlideActive, glideFinishInFlightCount == 0, points.count >= 4, !keyCenters.isEmpty,
            canGlideType(isLettersPage: true, enabled: enabled)
        else { return }
        let expectedGen = glideGeneration
        liveGlidePreviewSeq &+= 1
        let expectedSeq = liveGlidePreviewSeq
        let englishMode = isEnglishMode
        cancelTier3Trigger()
        liveGlidePreviewTask?.cancel()
        if englishMode {
            guard !hostIsSecureTextEntry else { return }
            let learnedWords = nextWords.learnedWords()
            let bigramBoosts: Set<String> = {
                guard let prev = previousEnglishWord else { return [] }
                return Set(nextWords.predictions(after: prev, limit: 5).map { $0.lowercased() })
            }()
            liveGlidePreviewTask = Task { @MainActor [weak self] in
                let cands = await GlideDecoderPool.shared.decodeEnglish(
                    points: points, keyCenters: keyCenters,
                    learnedWords: learnedWords, bigramBoosts: bigramBoosts,
                    limit: Self.englishSuggestionLimit)
                guard let self, !self.retired, self.liveGlideActive, self.glideFinishInFlightCount == 0,
                    self.glideGeneration == expectedGen,
                    self.liveGlidePreviewSeq == expectedSeq, !cands.isEmpty
                else { return }
                let shift = self.shiftState
                let shaped = cands.map { cand -> String in
                    if shift == .locked { return cand.text.uppercased() }
                    if shift == .once {
                        let hasInternalUpper = cand.text.dropFirst().contains { $0.isUppercase }
                        return hasInternalUpper ? cand.text : cand.text.prefix(1).uppercased() + cand.text.dropFirst()
                    }
                    return cand.text
                }
                self.liveGlideEnglishActive = true
                self.englishEnginePredictionIndices = []
                self.englishSuggestionsArePredictions = false
                self.englishSuggestions = shaped
            }
        } else {
            guard let profile = SongyanGlideProfile.from(schemaID: selectedSchemaID) else { return }
            liveGlidePreviewTask = Task { @MainActor [weak self] in
                let cands = await GlideDecoderPool.shared.decodePinyin(
                    profile: profile, points: points, keyCenters: keyCenters, limit: 1)
                guard let self, !self.retired, self.liveGlideActive, self.glideFinishInFlightCount == 0,
                    self.glideGeneration == expectedGen,
                    self.liveGlidePreviewSeq == expectedSeq, let top = cands.first
                else { return }
                let encoded = self.encodeGlideForLayout(top.text, keyCenters: keyCenters)
                guard encoded != self.liveGlideLastEncoded else { return }
                if self.liveGlideBaseRawInput == nil {
                    self.session.settlePendingCodes()
                    guard !self.retired, self.liveGlideActive, self.glideFinishInFlightCount == 0,
                        self.glideGeneration == expectedGen, self.liveGlidePreviewSeq == expectedSeq,
                        !self.isEnglishMode
                    else { return }
                    if self.snapshot.isComposing && self.snapshot.preeditSelStart != 0 { return }
                    if self.ambiguityPicker.phase == .locked {
                        guard self.restoreAmbiguityBeforeContinuedInput() else { return }
                    }
                    self.liveGlideBaseRawInput = self.snapshot.isComposing ? self.snapshot.rawInput : ""
                }
                guard let base = self.liveGlideBaseRawInput else { return }
                let applied = await self.session.replaceRawInputAsync(base + encoded) {
                    !self.retired && self.liveGlideActive && self.glideFinishInFlightCount == 0
                        && self.glideGeneration == expectedGen
                        && self.liveGlidePreviewSeq == expectedSeq
                }
                if applied {
                    self.liveGlideLastEncoded = encoded
                }
            }
        }
    }

    public func handleGlideCancel() {
        let wasEnglishLive = liveGlideEnglishActive
        let base = liveGlideBaseRawInput
        liveGlidePreviewSeq &+= 1
        liveGlideActive = false
        liveGlideCancelled = false
        liveGlideEnglishActive = false
        liveGlidePreviewTask?.cancel()
        liveGlidePreviewTask = nil
        liveGlideBaseRawInput = nil
        liveGlideLastEncoded = nil
        session.cancelLiveRawInputOps()
        if let base {
            session.replaceRawInput(base)
            scheduleTier3TriggerIfNeeded()
        } else if wasEnglishLive {
            scheduleEnglishSuggestions()
        } else {
            scheduleTier3TriggerIfNeeded()
        }
    }

    private func encodeGlideForLayout(_ decoded: String, keyCenters: [GlideKeyCenter]) -> String {
        guard keyCenters.contains(where: { $0.ch != $0.transport }) else { return decoded }
        var transportByLetter: [Character: Character] = [:]
        for center in keyCenters {
            if let lower = center.ch.lowercased().first {
                transportByLetter[lower] = center.transport
            }
        }
        return String(
            decoded.map { ch in
                let lower = ch.lowercased().first ?? ch
                return transportByLetter[lower] ?? ch
            })
    }

    public func handleGlideFinish(points: [GlidePoint], keyCenters: [GlideKeyCenter], enabled: Bool = true) {
        if liveGlideCancelled {
            liveGlideCancelled = false
            return
        }
        let wasEnglishLive = liveGlideEnglishActive
        let capturedBase = liveGlideBaseRawInput
        liveGlidePreviewSeq &+= 1
        liveGlideActive = false
        liveGlideEnglishActive = false
        liveGlidePreviewTask?.cancel()
        liveGlidePreviewTask = nil
        liveGlideBaseRawInput = nil
        liveGlideLastEncoded = nil
        session.cancelLiveRawInputOps()
        guard points.count >= 2, !keyCenters.isEmpty,
            canGlideType(isLettersPage: true, enabled: enabled)
        else {
            if let capturedBase {
                session.replaceRawInput(capturedBase)
                scheduleTier3TriggerIfNeeded()
            } else if wasEnglishLive {
                scheduleEnglishSuggestions()
            } else {
                scheduleTier3TriggerIfNeeded()
            }
            return
        }
        let expectedGen = glideGeneration
        let englishMode = isEnglishMode
        let previousFinish = glideFinishTask
        glideFinishInFlightCount += 1
        glideFinishTask = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.glideFinishInFlightCount = max(0, self.glideFinishInFlightCount - 1)
                }
            }
            await previousFinish?.value
            guard let self, !Task.isCancelled, !self.retired, self.glideGeneration == expectedGen else { return }
            if englishMode {
                let suppress = self.hostIsSecureTextEntry
                let learnedWords = suppress ? [] : self.nextWords.learnedWords()
                let bigramBoosts: Set<String> = {
                    guard !suppress, let prev = self.previousEnglishWord else { return [] }
                    return Set(self.nextWords.predictions(after: prev, limit: 5).map { $0.lowercased() })
                }()
                let cands = await GlideDecoderPool.shared.decodeEnglish(
                    points: points, keyCenters: keyCenters,
                    learnedWords: learnedWords, bigramBoosts: bigramBoosts,
                    limit: Self.englishSuggestionLimit + 1)
                guard !Task.isCancelled, !self.retired, self.glideGeneration == expectedGen else { return }
                if cands.isEmpty {
                    if wasEnglishLive { self.scheduleEnglishSuggestions() }
                    return
                }
                self.applyEnglishGlideResult(cands.map(\.text))
            } else {
                guard let profile = SongyanGlideProfile.from(schemaID: self.selectedSchemaID) else { return }
                let cands = await GlideDecoderPool.shared.decodePinyin(
                    profile: profile, points: points, keyCenters: keyCenters, limit: 3)
                guard !Task.isCancelled, !self.retired, self.glideGeneration == expectedGen else { return }
                guard let top = cands.first else {
                    if let capturedBase { self.session.replaceRawInput(capturedBase) }
                    self.scheduleTier3TriggerIfNeeded()
                    return
                }
                if self.ambiguityPicker.phase == .locked {
                    guard self.restoreAmbiguityBeforeContinuedInput() else { return }
                }
                let encoded = self.encodeGlideForLayout(top.text, keyCenters: keyCenters)
                if let capturedBase {
                    self.session.settlePendingCodes()
                    let targetRaw = capturedBase + encoded
                    let appliedLen: Int
                    if (!self.session.hasUnappliedLivePreview && self.snapshot.rawInput == targetRaw)
                        || self.session.replaceRawInput(targetRaw)
                    {
                        appliedLen = encoded.count
                    } else {
                        appliedLen = max(0, self.snapshot.rawInput.count - capturedBase.count)
                    }
                    self.settleGlideEnglishCommit()
                    if self.snapshot.isComposing && appliedLen > 0 {
                        self.lastGlideStrokeLengths.append(appliedLen)
                    } else if !self.snapshot.isComposing {
                        self.lastGlideStrokeLengths.removeAll()
                    }
                } else {
                    self.applyPinyinGlideResult(pinyin: encoded)
                }
                self.scheduleTier3TriggerIfNeeded()
            }
        }
    }

    private func applyEnglishGlideResult(_ rawWords: [String]) {
        guard !rawWords.isEmpty else { return }
        // A second glide confirms the first word before writing its own.
        settleGlideEnglishCommit()
        let shift = shiftState
        let shaped = rawWords.map { word -> String in
            if shift == .locked { return word.uppercased() }
            if shift == .once {
                let hasInternalUpper = word.dropFirst().contains { $0.isUppercase }
                return hasInternalUpper ? word : word.prefix(1).uppercased() + word.dropFirst()
            }
            return word
        }
        let top = shaped[0]
        let before = onReadDocumentContext?() ?? hostContextBeforeInput ?? ""
        let needsLeadingSpace = before.last.map { GlideArbitration.shouldAutoSpace(before: $0) } ?? false
        let inserted = needsLeadingSpace ? " \(top)" : top
        let previousWord = previousEnglishWord

        externalLiteralDepth += 1
        let committed = insertLiteral(inserted)
        externalLiteralDepth -= 1
        guard committed else { return }
        if shift == .once {
            automaticShiftArmed = false
            session.tapShift()
        }
        reconcileShiftAfterLetterInput()
        englishQueryTask?.cancel()
        englishQueryTask = nil
        advanceEnglishQueryID()
        englishDocumentGeneration &+= 1
        // The tracker sees the word as finished: the space after it is pending. Nothing is learned yet;
        // the word is learned once the next input confirms it.
        englishWord = ""
        previousEnglishWord = top
        let alternates = Array(
            NSOrderedSet(array: Array(shaped.dropFirst())).compactMap { $0 as? String }
                .prefix(Self.englishSuggestionLimit))
        lastGlideEnglishCommit = LastGlideEnglishCommit(
            inserted: inserted, hadLeadingSpace: needsLeadingSpace, alternates: alternates,
            word: top, previousWord: previousWord, learns: !hostIsSecureTextEntry)
        lastGlideStrokeLengths.removeAll()
        if !alternates.isEmpty && !hostIsSecureTextEntry {
            englishEnginePredictionIndices = []
            englishSuggestionsArePredictions = false
            englishSuggestions = alternates
        } else {
            scheduleEnglishSuggestions()
        }
    }

    private func applyPinyinGlideResult(pinyin: String) {
        guard !pinyin.isEmpty else { return }
        session.settlePendingCodes()
        // Always append into the open composition without auto-committing previous words, so the
        // user controls when candidates commit and the engine can rank multi-word glided sentences.
        if !snapshot.isComposing {
            lastGlideStrokeLengths.removeAll()
        }
        settleGlideEnglishCommit()
        session.appendRawInput(pinyin)
        if snapshot.isComposing {
            lastGlideStrokeLengths.append(pinyin.count)
        } else {
            lastGlideStrokeLengths.removeAll()
        }
    }

    func tryUndoGlideOnBackspace() -> Bool {
        guard !lastGlideStrokeLengths.isEmpty || lastGlideEnglishCommit != nil else { return false }
        session.settlePendingCodes()
        if snapshot.isComposing, let count = lastGlideStrokeLengths.popLast() {
            session.trimRawInput(count: count)
            if !snapshot.isComposing {
                lastGlideStrokeLengths.removeAll()
            }
            return true
        }
        guard let lastEn = lastGlideEnglishCommit else { return false }
        lastGlideEnglishCommit = nil
        guard let context = onReadDocumentContext?(), context.hasSuffix(lastEn.inserted),
            onRequestDeleteBackward != nil
        else { return false }
        for _ in 0..<lastEn.inserted.count {
            deleteSequence += 1
            onRequestDeleteBackward?()
        }
        resetEnglishWord()
        return true
    }

    /// The input after an English glide arrived (or its record is dropped for another reason): the glided
    /// word is confirmed and learned. Only a single-Backspace undo discards it unlearned.
    func settleGlideEnglishCommit() {
        guard let last = lastGlideEnglishCommit else { return }
        lastGlideEnglishCommit = nil
        if last.learnInto(&nextWords) { scheduleEnglishMemorySave() }
    }

    /// Called before `text` is typed: settles the glided word, and when `text` starts a new word in English
    /// input it first types the space the glide left pending.
    func typePendingGlideSpace(before text: String) {
        guard let last = lastGlideEnglishCommit else { return }
        settleGlideEnglishCommit()
        guard
            last.typesPendingSpace(
                before: text, isEnglishInput: isEnglishMode,
                contextBeforeCursor: isEnglishMode ? onReadDocumentContext?() : nil)
        else { return }
        // Not typing: the tracker already holds the glided word as finished, and this space is not an input
        // that learns or re-arms double-space.
        externalLiteralDepth += 1
        defer { externalLiteralDepth -= 1 }
        _ = insertLiteral(" ")
    }

    private func tryReplaceGlideAlternate(_ chosen: String) -> Bool {
        guard let lastEn = lastGlideEnglishCommit, lastEn.alternates.contains(chosen) else { return false }
        let replacement = lastEn.hadLeadingSpace ? " \(chosen)" : chosen
        guard let context = onReadDocumentContext?(),
            context.hasSuffix(lastEn.inserted),
            onReplaceLiteralSuffix?(
                String(context.suffix(T9PunctuationCycle.contextLimit)),
                lastEn.inserted, replacement) == true
        else {
            lastGlideEnglishCommit = nil
            return false
        }
        deleteSequence += lastEn.inserted.count
        commitSequence += 1
        lastGlideEnglishCommit = lastEn.replacedBy(chosen)
        englishWord = ""
        previousEnglishWord = chosen
        englishSuggestions = []
        return true
    }
}
