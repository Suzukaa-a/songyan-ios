import Foundation

/// Learned English single-word frequency + next-word bigrams for ABC and guarded mixed-English input.
///
/// The engine's own post-commit prediction (librime-predict, or a scheme's) works on engine commits
/// only, never on letters typed directly on the ABC page, so the keyboard carries a small built-in
/// table alongside guarded user learning (words and word pairs). Callers persist snapshots
/// asynchronously off the main thread through `EnglishMemoryStore`. Pure value.
public struct EnglishNextWordModel: Equatable, Sendable {
    /// One learned English word with its preferred display casing and commit count.
    public struct LearnedWord: Codable, Equatable, Sendable {
        public let display: String
        public let count: Int
        public init(display: String, count: Int) {
            self.display = display
            self.count = count
        }
    }

    /// Serializable snapshot of learned words and next-word bigrams.
    public struct Snapshot: Codable, Equatable, Sendable {
        public let words: [LearnedWord]
        public let bigrams: [String: [String: Int]]
        public init(words: [LearnedWord] = [], bigrams: [String: [String: Int]] = [:]) {
            self.words = words
            self.bigrams = bigrams
        }
    }

    /// Learned single English words kept, oldest dropped first.
    public static let wordCapacity = 2048
    /// Learned pairs kept, oldest dropped first.
    public static let learnedCapacity = 512
    /// Followers kept per word; the rarest makes room, so the saved memory stays under the file size limit.
    public static let followerCapacity = 16
    public static let minWordLength = 2
    public static let maxWordLength = 32
    private static let maxBigramLength = 24
    private static let maxCount = 100_000

    private var words: [String: LearnedWord] = [:]
    private var wordOrder: [String] = []
    /// Normalized word keys in sorted order for prefix range lookup.
    private var sortedKeys: [String] = []
    private var learned: [String: [String: Int]] = [:]
    private var learnedOrder: [String] = []
    /// `learnedWords()` as last built; dropped whenever a word changes.
    private var learnedWordsCache: [LearnedWord]?

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.words == rhs.words && lhs.wordOrder == rhs.wordOrder
            && lhs.learned == rhs.learned && lhs.learnedOrder == rhs.learnedOrder
    }

    /// Up to `limit` continuations of `previous` (case-insensitive), learned ones first.
    public func predictions(after previous: String, limit: Int = 3) -> [String] {
        let key = Self.normalized(previous)
        guard !key.isEmpty, limit > 0 else { return [] }
        var result: [String] = []
        let typed = (learned[key] ?? [:]).sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        for (word, _) in typed {
            let display = words[word]?.display ?? word
            if !result.contains(display) { result.append(display) }
        }
        for word in Self.seed[key] ?? [] where !result.contains(word) {
            result.append(word)
        }
        return Array(result.prefix(limit))
    }

    /// Up to `limit` learned words starting with `prefix` (case-insensitive), ranked by exact match then frequency.
    public func wordMatches(prefix: String, limit: Int = 3) -> [String] {
        let key = Self.normalized(prefix)
        guard !key.isEmpty, limit > 0 else { return [] }
        var top: [(key: String, word: LearnedWord)] = []
        top.reserveCapacity(min(limit, sortedKeys.count))
        if let exact = words[key] {
            if limit == 1 { return [exact.display] }
            top.append((key, exact))
        }
        var index = lowerBound(for: key)
        while index < sortedKeys.count {
            let candidateKey = sortedKeys[index]
            guard candidateKey.hasPrefix(key) else { break }
            index += 1
            if candidateKey == key { continue }
            guard let word = words[candidateKey] else { continue }
            let candidate = (key: candidateKey, word: word)
            if top.count == limit, !Self.ranksBefore(candidate, top[limit - 1], exactKey: key) {
                continue
            }
            var pos = top.count
            while pos > 0, Self.ranksBefore(candidate, top[pos - 1], exactKey: key) {
                pos -= 1
            }
            if top.count == limit {
                top.removeLast()
            }
            top.insert(candidate, at: pos)
        }
        return top.map(\.word.display)
    }

    /// Records a guarded single English word (preserving intentional mixed casing like `HyperOS`).
    @discardableResult
    public mutating func learnWord(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isLearnableWord(trimmed) else { return false }
        let key = Self.normalized(trimmed)
        guard !key.isEmpty else { return false }
        learnedWordsCache = nil
        if let existing = words[key] {
            words[key] = LearnedWord(
                display: Self.preferredDisplay(existing: existing.display, incoming: trimmed),
                count: min(existing.count + 1, Self.maxCount))
        } else {
            putNewWord(
                key, LearnedWord(display: Self.preferredDisplay(existing: nil, incoming: trimmed), count: 1))
        }
        return true
    }

    /// Remember that the user typed `next` right after `previous`.
    public mutating func learn(_ previous: String, _ next: String) {
        let key = Self.normalized(previous), value = Self.normalized(next)
        guard !key.isEmpty, !value.isEmpty, value.count <= Self.maxBigramLength else { return }
        openFollowers(of: key)
        addFollower(of: key, value, count: 1)
    }

    /// Learned words, oldest first. The array is shared until a word changes, so glide decoding can
    /// read it on every preview without rebuilding it or copying the bigram store.
    public mutating func learnedWords() -> [LearnedWord] {
        if let learnedWordsCache { return learnedWordsCache }
        let built = wordOrder.compactMap { words[$0] }
        learnedWordsCache = built
        return built
    }

    /// Produces an immutable snapshot for off-thread persistence.
    public func snapshot() -> Snapshot {
        let orderedWords = wordOrder.compactMap { words[$0] }
        var orderedBigrams: [String: [String: Int]] = [:]
        for key in learnedOrder {
            if let map = learned[key], !map.isEmpty {
                orderedBigrams[key] = map
            }
        }
        return Snapshot(words: orderedWords, bigrams: orderedBigrams)
    }

    /// Merges a persisted snapshot into memory without discarding words learned during startup.
    public mutating func load(_ snapshot: Snapshot) {
        learnedWordsCache = nil
        var keysChanged = false
        for entry in snapshot.words.suffix(Self.wordCapacity) {
            guard Self.isLearnableWord(entry.display), entry.count > 0 else { continue }
            let key = Self.normalized(entry.display)
            guard !key.isEmpty else { continue }
            if let existing = words[key] {
                words[key] = LearnedWord(
                    display: Self.preferredDisplay(existing: entry.display, incoming: existing.display),
                    count: min(existing.count + entry.count, Self.maxCount))
            } else {
                putNewWord(
                    key,
                    LearnedWord(display: entry.display, count: min(entry.count, Self.maxCount)),
                    updateIndex: false)
                keysChanged = true
            }
        }
        if keysChanged {
            sortedKeys = words.keys.sorted()
        }
        for (prev, nexts) in snapshot.bigrams {
            let key = Self.normalized(prev)
            guard !key.isEmpty, key.count <= Self.maxWordLength else { continue }
            openFollowers(of: key)
            // Most frequent first, so a file saved before the cap keeps its best followers.
            let ranked = nexts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            for (next, count) in ranked.prefix(Self.followerCapacity) where count > 0 {
                let nKey = Self.normalized(next)
                guard !nKey.isEmpty, nKey.count <= Self.maxWordLength else { continue }
                addFollower(of: key, nKey, count: count)
            }
        }
    }

    private mutating func putNewWord(_ key: String, _ word: LearnedWord, updateIndex: Bool = true) {
        wordOrder.append(key)
        if wordOrder.count > Self.wordCapacity {
            let evicted = wordOrder.removeFirst()
            words[evicted] = nil
            if updateIndex {
                let evictedIndex = lowerBound(for: evicted)
                if evictedIndex < sortedKeys.count, sortedKeys[evictedIndex] == evicted {
                    sortedKeys.remove(at: evictedIndex)
                }
            }
        }
        words[key] = word
        if updateIndex {
            let insertIndex = lowerBound(for: key)
            if insertIndex == sortedKeys.count || sortedKeys[insertIndex] != key {
                sortedKeys.insert(key, at: insertIndex)
            }
        }
    }

    private func lowerBound(for target: String) -> Int {
        var low = 0
        var high = sortedKeys.count
        while low < high {
            let mid = low + (high - low) / 2
            if sortedKeys[mid] < target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private static func ranksBefore(
        _ lhs: (key: String, word: LearnedWord),
        _ rhs: (key: String, word: LearnedWord),
        exactKey: String
    ) -> Bool {
        let lExact = lhs.key == exactKey
        let rExact = rhs.key == exactKey
        if lExact != rExact { return lExact }
        if lhs.word.count != rhs.word.count { return lhs.word.count > rhs.word.count }
        if lhs.key.count != rhs.key.count { return lhs.key.count < rhs.key.count }
        return lhs.key < rhs.key
    }

    private mutating func openFollowers(of key: String) {
        guard learned[key] == nil else { return }
        learnedOrder.append(key)
        if learnedOrder.count > Self.learnedCapacity {
            learned[learnedOrder.removeFirst()] = nil
        }
        learned[key] = [:]
    }

    /// Adds `count` to `next` after `key`; at capacity the rarest follower (ties: the later spelling) makes room.
    private mutating func addFollower(of key: String, _ next: String, count: Int) {
        var followers = learned[key] ?? [:]
        if followers[next] == nil, followers.count >= Self.followerCapacity,
            let rarest = followers.min(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key })
        {
            followers[rarest.key] = nil
        }
        followers[next] = min((followers[next] ?? 0) + count, Self.maxCount)
        learned[key] = followers
    }

    /// Guardrail for English word learning: ASCII letters with optional inner apostrophe or
    /// hyphen, 2..32 chars, at least 2 letters, no digits or symbols.
    public static func isLearnableWord(_ word: String) -> Bool {
        guard word.count >= minWordLength, word.count <= maxWordLength,
            let first = word.first, let last = word.last,
            isASCIILetter(first), isASCIILetter(last)
        else { return false }
        var letters = 0
        for ch in word {
            if isASCIILetter(ch) {
                letters += 1
            } else if ch == "'" || ch == "’" || ch == "-" {
                continue
            } else {
                return false
            }
        }
        return letters >= 2
    }

    private static func isASCIILetter(_ ch: Character) -> Bool {
        ch.isASCII && ch.isLetter
    }

    private static func preferredDisplay(existing: String?, incoming: String) -> String {
        let tail = incoming.dropFirst()
        let hasInternalUpper = tail.contains { $0.isUppercase }
        let isAllUpper = incoming.count > 1 && incoming.allSatisfy { !$0.isLetter || $0.isUppercase }
        guard let existing else {
            let sentenceInitialOnly =
                incoming.first?.isUppercase == true && tail.allSatisfy { !$0.isLetter || $0.isLowercase }
            return sentenceInitialOnly ? incoming.lowercased() : incoming
        }
        let existingHasInternalUpper = existing.dropFirst().contains { $0.isUppercase }
        if hasInternalUpper && !isAllUpper { return incoming }
        if existingHasInternalUpper { return existing }
        if isAllUpper && incoming.count <= 6 { return incoming }
        return existing
    }

    /// Lowercased with typographic apostrophes folded, so `I’ve` and `i've` match.
    public static func normalized(_ word: String) -> String {
        word.replacingOccurrences(of: "’", with: "'").lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "'- "))
    }

    /// Common continuations of frequent English words and contractions.
    static let seed: [String: [String]] = [
        "i": ["am", "have", "think", "will", "don't"],
        "i've": ["been", "got", "never", "seen", "had"],
        "i'm": ["not", "going", "so", "sure", "sorry"],
        "i'll": ["be", "have", "see", "never", "try"],
        "i'd": ["like", "love", "be", "rather", "have"],
        "you": ["can", "are", "have", "know", "will"],
        "you're": ["not", "welcome", "right", "going", "so"],
        "you've": ["been", "got", "never", "done", "seen"],
        "you'll": ["be", "see", "have", "need", "find"],
        "we": ["are", "have", "can", "will", "need"],
        "we're": ["going", "not", "all", "here", "still"],
        "we've": ["been", "got", "had", "never", "done"],
        "we'll": ["be", "see", "have", "need", "get"],
        "they": ["are", "have", "were", "will", "can"],
        "they're": ["not", "going", "all", "still", "just"],
        "they've": ["been", "got", "never", "had", "done"],
        "he": ["is", "was", "has", "said", "will"],
        "she": ["is", "was", "has", "said", "will"],
        "he's": ["not", "a", "been", "going", "just"],
        "she's": ["not", "a", "been", "going", "just"],
        "it": ["is", "was", "will", "has", "would"],
        "it's": ["a", "not", "been", "the", "just"],
        "that": ["is", "was", "the", "you", "it"],
        "that's": ["a", "not", "the", "what", "why"],
        "there": ["is", "are", "was", "were", "will"],
        "there's": ["a", "no", "nothing", "something", "the"],
        "this": ["is", "was", "one", "time", "week"],
        "what": ["is", "are", "do", "about", "happened"],
        "what's": ["the", "up", "going", "your", "new"],
        "how": ["are", "to", "about", "do", "much"],
        "how's": ["it", "your", "the", "everything", "work"],
        "where": ["are", "is", "do", "did", "can"],
        "when": ["you", "I", "is", "we", "are"],
        "why": ["not", "is", "do", "did", "are"],
        "who": ["is", "are", "was", "knows", "did"],
        "can": ["you", "I", "we", "be", "not"],
        "can't": ["wait", "be", "believe", "find", "help"],
        "could": ["you", "be", "not", "have", "I"],
        "would": ["you", "be", "like", "have", "love"],
        "should": ["be", "have", "I", "we", "not"],
        "will": ["be", "you", "not", "have", "do"],
        "won't": ["be", "have", "let", "work", "happen"],
        "don't": ["know", "have", "want", "think", "worry"],
        "doesn't": ["matter", "work", "have", "mean", "make"],
        "didn't": ["know", "have", "want", "see", "get"],
        "isn't": ["it", "a", "the", "that", "working"],
        "wasn't": ["a", "sure", "able", "the", "it"],
        "haven't": ["been", "seen", "had", "got", "heard"],
        "do": ["you", "not", "it", "we", "they"],
        "does": ["it", "not", "that", "this", "anyone"],
        "did": ["you", "not", "it", "I", "they"],
        "is": ["it", "a", "the", "not", "there"],
        "are": ["you", "we", "they", "not", "there"],
        "was": ["a", "the", "not", "it", "so"],
        "were": ["you", "not", "the", "in", "they"],
        "have": ["a", "you", "been", "to", "the"],
        "has": ["been", "a", "the", "to", "anyone"],
        "had": ["a", "to", "been", "the", "no"],
        "been": ["a", "the", "working", "there", "so"],
        "be": ["a", "the", "able", "there", "careful"],
        "get": ["the", "a", "it", "to", "back"],
        "got": ["it", "a", "to", "the", "home"],
        "go": ["to", "back", "home", "out", "for"],
        "going": ["to", "on", "out", "home", "back"],
        "want": ["to", "a", "it", "you", "the"],
        "need": ["to", "a", "help", "the", "you"],
        "like": ["a", "the", "to", "it", "this"],
        "love": ["you", "it", "the", "to", "this"],
        "thank": ["you", "god", "goodness"],
        "thanks": ["for", "a", "so", "again", "man"],
        "let": ["me", "us", "it", "you", "them"],
        "let's": ["go", "do", "see", "get", "talk"],
        "see": ["you", "the", "it", "what", "if"],
        "know": ["what", "that", "how", "the", "you"],
        "think": ["it", "so", "about", "that", "you"],
        "make": ["sure", "it", "a", "the", "me"],
        "take": ["a", "care", "the", "it", "your"],
        "come": ["on", "back", "to", "here", "over"],
        "tell": ["me", "you", "him", "her", "them"],
        "look": ["at", "for", "like", "forward", "good"],
        "looking": ["for", "forward", "at", "good", "into"],
        "talk": ["to", "about", "later", "soon", "with"],
        "call": ["me", "you", "it", "back", "him"],
        "please": ["let", "send", "call", "check", "help"],
        "good": ["morning", "night", "luck", "job", "idea"],
        "very": ["much", "good", "well", "nice", "important"],
        "so": ["much", "I", "the", "it", "that"],
        "not": ["sure", "a", "the", "really", "yet"],
        "just": ["a", "wanted", "the", "want", "got"],
        "all": ["the", "of", "right", "day", "good"],
        "one": ["of", "more", "day", "thing", "time"],
        "some": ["of", "time", "people", "more", "other"],
        "any": ["other", "more", "time", "of", "questions"],
        "no": ["problem", "one", "worries", "longer", "idea"],
        "a": ["lot", "few", "little", "good", "great"],
        "an": ["hour", "idea", "email", "issue", "example"],
        "the": ["same", "best", "first", "other", "end"],
        "my": ["own", "friend", "name", "life", "phone"],
        "your": ["own", "name", "help", "time", "phone"],
        "our": ["own", "team", "new", "first", "best"],
        "their": ["own", "new", "first", "best", "way"],
        "to": ["be", "the", "do", "get", "see"],
        "of": ["the", "a", "my", "course", "it"],
        "in": ["the", "a", "my", "your", "order"],
        "on": ["the", "a", "my", "your", "time"],
        "at": ["the", "a", "least", "home", "work"],
        "for": ["the", "a", "you", "me", "your"],
        "with": ["the", "a", "you", "me", "my"],
        "from": ["the", "a", "my", "your", "home"],
        "about": ["the", "it", "a", "this", "that"],
        "and": ["the", "I", "a", "then", "it"],
        "but": ["I", "it", "the", "not", "we"],
        "or": ["not", "the", "a", "something", "two"],
        "if": ["you", "I", "it", "we", "the"],
        "because": ["I", "it", "of", "the", "you"],
        "as": ["well", "a", "soon", "the", "much"],
        "more": ["than", "and", "time", "of", "information"],
        "right": ["now", "away", "here", "there", "back"],
        "happy": ["birthday", "new", "to", "holidays", "hour"],
        "nice": ["to", "one", "work", "day", "job"],
        "sorry": ["for", "I", "about", "to", "but"],
        "hope": ["you", "it", "to", "that", "we"],
        "miss": ["you", "it", "the", "my"],
        "wait": ["for", "a", "until", "and", "there"],
        "every": ["day", "time", "one", "week", "night"],
        "next": ["week", "time", "year", "day", "month"],
        "last": ["night", "week", "time", "year", "one"],
        "today": ["is", "I", "and", "was", "we"],
        "tomorrow": ["morning", "I", "is", "we", "night"],
        "yes": ["I", "it", "we", "please", "sir"],
        "ok": ["I", "thanks", "so", "let's", "sure"],
        "okay": ["I", "thanks", "so", "let's", "sure"],
    ]
}

/// What the ABC page's three suggestion slots show (see `KeyboardController`).
///
/// Engine predictions exist only right after an engine commit (a Chinese word, or a
/// prediction just tapped) and close on the next typed letter, so when present they are
/// the most recent context and take the row. Otherwise, after a finished English word,
/// the built-in next-word guesses; while a word is being typed, its completions.
public enum ABCSuggestionSlots {
    /// Distinct, non-empty prediction texts with their page-local candidate indices.
    public static func enginePredictions(_ snapshot: EngineSnapshot, limit: Int) -> [(index: Int, text: String)] {
        guard snapshot.isPrediction, limit > 0 else { return [] }
        var seen = Set<String>()
        var slots: [(index: Int, text: String)] = []
        for candidate in snapshot.candidates where !candidate.text.isEmpty && seen.insert(candidate.text).inserted {
            slots.append((candidate.index, candidate.text))
            if slots.count == limit { break }
        }
        return slots
    }
}
