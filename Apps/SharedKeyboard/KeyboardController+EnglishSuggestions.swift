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
    /// Raw candidates scanned per query: a pinyin scheme mixes Chinese results in.
    nonisolated static let englishCandidateScan = 40

    /// The scheme the user installed, not a layout adapter or a fixed recipe id:
    /// whatever English translator that source mounts is what ABC suggests from.
    private var englishSourceSchemaID: String {
        session.resourceSet?.sourceSchemaID(selectedSchemaID) ?? selectedSchemaID
    }

    func releaseWordSession() {
        englishQueryTask?.cancel()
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
            let loaded = await Task.detached(priority: .utility) { store.load() }.value
            guard let self, !self.retired else { return }
            self.nextWords.load(loaded)
        }
    }

    func scheduleEnglishMemorySave() {
        guard !hostIsSecureTextEntry, let store = englishMemoryStore else { return }
        englishMemorySaveTask?.cancel()
        let snap = nextWords.snapshot()
        englishMemorySaveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            store.save(snap)
        }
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

    /// The host moved the insertion point or changed the document.
    public func resetEnglishWord() {
        englishDocumentGeneration &+= 1
        glideGeneration &+= 1
        lastGlideEnglishCommit = nil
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
        let learned = nextWords.wordMatches(prefix: word, limit: Self.englishSuggestionLimit)
        guard englishSuggestionsSupported == true, let schemaID = englishWordSchemaID else {
            englishQueryTask = nil
            englishSuggestionsArePredictions = false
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
            let words = try? await EngineOpQueue.async {
                try engine.wordCompletions(
                    prefix: word.lowercased(), schemaID: schemaID,
                    limit: Self.englishCandidateScan)
            }
            guard !Task.isCancelled, !retired, session.engine === engine, englishWord == word else { return }
            let merged = learned + Self.englishWords(words ?? [])
            let shaped = Self.shapeEnglishSuggestions(merged, typed: word)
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
        guard isEnglishMode, let slot = englishSuggestions.firstIndex(of: word) else { return }
        if tryReplaceGlideAlternate(word) { return }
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

        func decodeEnglish(
            points: [GlidePoint],
            keyCenters: [GlideKeyCenter],
            learnedWords: [EnglishNextWordModel.LearnedWord],
            bigramBoosts: Set<String>,
            limit: Int
        ) -> [GlideCandidate] {
            let decoder =
                english
                ?? {
                    let created = EnglishGlideDecoder()
                    english = created
                    return created
                }()
            return decoder.decode(
                points: points, keyCenters: keyCenters,
                learnedWords: learnedWords, bigramBoosts: bigramBoosts, limit: limit)
        }

        func decodePinyin(
            profile: SongyanGlideProfile,
            points: [GlidePoint],
            keyCenters: [GlideKeyCenter],
            limit: Int
        ) -> [GlideCandidate] {
            let decoder =
                pinyinByProfile[profile]
                ?? {
                    let created = PinyinGlideDecoder(profile: profile)
                    pinyinByProfile[profile] = created
                    return created
                }()
            return decoder.decode(points: points, keyCenters: keyCenters, limit: limit)
        }
    }

    public var isSongyanPinyinPackage: Bool {
        SongyanGlideProfile.isSongyanPinyinPackage(availableSchemas.map(\.id))
    }

    /// True when glide typing is turned on, inside a normal text field, under Songyan Pinyin,
    /// and on any letter surface (26-key, 14-key, 18-key, 9-key, or custom letter layouts).
    public func canGlideType(isLettersPage: Bool, enabled: Bool) -> Bool {
        guard !retired, inputUnavailableReason == nil,
            enabled,
            !hostIsSecureTextEntry,
            hostFieldMarks == .sentence,
            isLettersPage,
            isSongyanPinyinPackage
        else { return false }
        if isEnglishMode { return true }
        return SongyanGlideProfile.from(schemaID: selectedSchemaID) != nil
    }

    public func handleGlideFinish(points: [GlidePoint], keyCenters: [GlideKeyCenter], enabled: Bool = true) {
        guard points.count >= 2, !keyCenters.isEmpty,
            canGlideType(isLettersPage: true, enabled: enabled)
        else { return }
        let expectedGen = glideGeneration
        let englishMode = isEnglishMode
        if englishMode {
            let suppress = hostIsSecureTextEntry
            let learnedWords = suppress ? [] : nextWords.snapshot().words
            let bigramBoosts: Set<String> = {
                guard !suppress, let prev = previousEnglishWord else { return [] }
                return Set(nextWords.predictions(after: prev, limit: 5).map { $0.lowercased() })
            }()
            Task { @MainActor [weak self] in
                let cands = await GlideDecoderPool.shared.decodeEnglish(
                    points: points, keyCenters: keyCenters,
                    learnedWords: learnedWords, bigramBoosts: bigramBoosts,
                    limit: Self.englishSuggestionLimit + 1)
                guard let self, !self.retired, self.glideGeneration == expectedGen, !cands.isEmpty else { return }
                self.applyEnglishGlideResult(cands.map(\.text))
            }
        } else {
            guard let profile = SongyanGlideProfile.from(schemaID: selectedSchemaID) else { return }
            Task { @MainActor [weak self] in
                let cands = await GlideDecoderPool.shared.decodePinyin(
                    profile: profile, points: points, keyCenters: keyCenters, limit: 3)
                guard let self, !self.retired, self.glideGeneration == expectedGen, let top = cands.first else {
                    return
                }
                let encoded: String
                if self.layout != .qwerty26 {
                    var transportByLetter: [Character: Character] = [:]
                    for center in keyCenters {
                        if let lower = center.ch.lowercased().first {
                            transportByLetter[lower] = center.transport
                        }
                    }
                    encoded = String(
                        top.text.map { ch in
                            let lower = ch.lowercased().first ?? ch
                            return transportByLetter[lower] ?? ch
                        })
                } else {
                    encoded = top.text
                }
                self.applyPinyinGlideResult(pinyin: encoded)
            }
        }
    }

    private func applyEnglishGlideResult(_ rawWords: [String]) {
        guard !rawWords.isEmpty else { return }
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
        englishQueryTask?.cancel()
        englishQueryTask = nil
        englishDocumentGeneration &+= 1
        englishWord = ""
        previousEnglishWord = top
        if !hostIsSecureTextEntry {
            var mutated = nextWords.learnWord(top)
            if let prev = previousWord {
                nextWords.learn(prev, top)
                mutated = true
            }
            if mutated { scheduleEnglishMemorySave() }
        }
        let alternates = Array(
            NSOrderedSet(array: Array(shaped.dropFirst())).compactMap { $0 as? String }
                .prefix(Self.englishSuggestionLimit))
        lastGlideEnglishCommit = LastGlideEnglishCommit(
            inserted: inserted, hadLeadingSpace: needsLeadingSpace, alternates: alternates)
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
        lastGlideEnglishCommit = nil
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
        lastGlideEnglishCommit = LastGlideEnglishCommit(
            inserted: replacement, hadLeadingSpace: lastEn.hadLeadingSpace, alternates: lastEn.alternates)
        if !hostIsSecureTextEntry, nextWords.learnWord(chosen) {
            scheduleEnglishMemorySave()
        }
        englishWord = ""
        previousEnglishWord = chosen
        englishSuggestions = []
        return true
    }
}
