import Foundation

/// Pure 1-edit QWERTY typo suggestion helpers for English direct input (ABC mode).
/// Used only as a read-only fallback when exact prefix completions are empty.
public enum EnglishTypoSuggestions {
    public static let minLength = 3
    public static let maxLength = 20
    public static let prefixBucketLimit = 120
    public static let maxExactProbes = 28

    /// QWERTY neighbors ordered by proximity (same-row horizontal neighbors first).
    private static let qwertyNeighbors: [UInt8: [UInt8]] = {
        let raw: [Character: String] = [
            "q": "wa",
            "w": "qesa",
            "e": "wrds",
            "r": "etfd",
            "t": "rygf",
            "y": "tuhg",
            "u": "yijh",
            "i": "uokj",
            "o": "iplk",
            "p": "ol",
            "a": "sqwz",
            "s": "adwexz",
            "d": "sfecrx",
            "f": "dgrtcv",
            "g": "fhtybv",
            "h": "gjyunb",
            "j": "hkiumn",
            "k": "jloim",
            "l": "kop",
            "z": "xas",
            "x": "zcsd",
            "c": "xvdf",
            "v": "cbfg",
            "b": "vngh",
            "n": "bmhj",
            "m": "njk",
        ]
        var table: [UInt8: [UInt8]] = [:]
        for (key, neighbors) in raw {
            guard let k = key.asciiValue else { continue }
            var seen = Set<UInt8>()
            table[k] = neighbors.utf8.filter { seen.insert($0).inserted }
        }
        return table
    }()

    /// True when `word` is an ASCII-letter word eligible for 1-edit typo fallback.
    public static func isEligible(_ word: String) -> Bool {
        let count = word.utf8.count
        guard count >= minLength, count <= maxLength else { return false }
        return word.utf8.allSatisfy { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }
    }

    /// Returns true if two lowercase ASCII letters are adjacent on a standard QWERTY layout.
    public static func isQwertyNeighbor(_ a: UInt8, _ b: UInt8) -> Bool {
        qwertyNeighbors[a]?.contains(b) == true
    }

    /// Edit quality tier for a single Damerau-Levenshtein edit between lowercase ASCII strings:
    /// 0 = adjacent transposition, 1 = QWERTY-neighbor substitution, 2 = insertion/deletion,
    /// 3 = non-neighbor substitution; `nil` if identical or distance > 1.
    public static func editTier(typed: String, candidate: String) -> Int? {
        let a = Array(typed.utf8)
        let b = Array(candidate.utf8)
        let n = a.count
        let m = b.count
        if n == m {
            var i = 0
            while i < n && a[i] == b[i] { i += 1 }
            if i == n { return nil }
            // Adjacent transposition.
            if i + 1 < n && a[i] == b[i + 1] && a[i + 1] == b[i] {
                var j = i + 2
                while j < n && a[j] == b[j] { j += 1 }
                if j == n { return 0 }
                return nil
            }
            // Single substitution.
            var j = i + 1
            while j < n && a[j] == b[j] { j += 1 }
            if j == n {
                return isQwertyNeighbor(a[i], b[i]) ? 1 : 3
            }
            return nil
        }
        if n + 1 == m {
            var i = 0
            while i < n && a[i] == b[i] { i += 1 }
            var j = i
            while j < n && a[j] == b[j + 1] { j += 1 }
            return j == n ? 2 : nil
        }
        if n == m + 1 {
            var i = 0
            while i < m && a[i] == b[i] { i += 1 }
            var j = i
            while j < m && a[j + 1] == b[j] { j += 1 }
            return j == m ? 2 : nil
        }
        return nil
    }

    /// Prefix string to query for omission/tail-edit bucket scanning: uses 3 letters for words of
    /// length >= 4 so high-frequency 2-letter prefixes ("be", "co", "re") do not overflow the scan limit.
    public static func bucketPrefix(for typed: String) -> String {
        let lower = typed.lowercased()
        let take = lower.utf8.count >= 4 ? 3 : 2
        return String(lower.prefix(take))
    }

    /// Ranks 1-edit typo matches from a dictionary candidate bucket (preserving dictionary order within a tier).
    public static func rankPrefixBucket(
        typed: String,
        candidates: [String],
        limit: Int = 2
    ) -> [String] {
        guard limit > 0, isEligible(typed) else { return [] }
        let lowerTyped = typed.lowercased()
        var bestByLower: [String: (word: String, tier: Int, rank: Int)] = [:]
        for (rank, candidate) in candidates.enumerated() {
            guard abs(candidate.utf8.count - lowerTyped.utf8.count) <= 1 else { continue }
            let lowerCand = candidate.lowercased()
            guard let tier = editTier(typed: lowerTyped, candidate: lowerCand) else { continue }
            if let existing = bestByLower[lowerCand] {
                if tier < existing.tier || (tier == existing.tier && rank < existing.rank) {
                    bestByLower[lowerCand] = (candidate, tier, rank)
                }
            } else {
                bestByLower[lowerCand] = (candidate, tier, rank)
            }
        }
        return bestByLower.values
            .sorted { lhs, rhs in
                if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                return lhs.rank < rhs.rank
            }
            .prefix(limit)
            .map(\.word)
    }

    /// Prioritized exact-lookup probe strings covering adjacent transpositions, extra-key deletions,
    /// and horizontal-first QWERTY neighbor substitutions across the whole word.
    public static func exactEditProbes(for typed: String, limit: Int = maxExactProbes) -> [String] {
        guard limit > 0, isEligible(typed) else { return [] }
        let lower = typed.lowercased()
        let bytes = Array(lower.utf8)
        let n = bytes.count
        var seen: Set<String> = [lower]
        var probes: [String] = []

        func emit(_ mutated: [UInt8]) {
            guard probes.count < limit, let s = String(bytes: mutated, encoding: .ascii) else { return }
            if seen.insert(s).inserted { probes.append(s) }
        }

        // 1. All adjacent transpositions (e.g. "becuase" -> "because", "wrold" -> "world", "hte" -> "the").
        for i in 0..<(n - 1) where bytes[i] != bytes[i + 1] {
            var swapped = bytes
            swapped.swapAt(i, i + 1)
            emit(swapped)
        }
        // 2. Duplicate-letter deletions first (e.g. "helllo" -> "hello", "tthe" -> "the").
        if n >= 4 {
            for i in 0..<(n - 1) where bytes[i] == bytes[i + 1] {
                var deleted = bytes
                deleted.remove(at: i)
                emit(deleted)
            }
        }
        // 3. Same-row horizontal QWERTY neighbor substitutions (first 2 neighbors per key).
        for pass in 0..<2 {
            for i in 0..<n {
                guard let neighbors = qwertyNeighbors[bytes[i]], pass < neighbors.count else { continue }
                var sub = bytes
                sub[i] = neighbors[pass]
                emit(sub)
            }
        }
        // 4. General 1-char deletions (e.g. accidental extra neighbor key "wprld" / "helplo").
        if n >= 4 {
            for i in 0..<n {
                var deleted = bytes
                deleted.remove(at: i)
                emit(deleted)
            }
        }
        return probes
    }
}

/// Runs English typo fallback probes in bounded cooperative hops so interactive keystrokes
/// and mode switches can interleave on the serial engine queue without publishing partial repairs.
public enum EnglishTypoProbeBatch {
    public enum BatchError: Error { case invalidRequest }

    public static let defaultHopSize = 2
    public static let maxHopSize = 2
    public static let repairLimit = 2

    @MainActor
    public static func resolveRepairs(
        for word: String,
        hopSize: Int = defaultHopSize,
        repairLimit: Int = repairLimit,
        isCurrent: @MainActor () -> Bool,
        probeChunk: ([String], Int) async throws -> [String],
        fetchBucket: (String, Int) async throws -> [String]
    ) async throws -> [String] {
        guard hopSize > 0, hopSize <= maxHopSize, repairLimit > 0 else {
            throw BatchError.invalidRequest
        }
        guard isCurrent() else { throw CancellationError() }
        let probes = EnglishTypoSuggestions.exactEditProbes(for: word)
        var repairs: [String] = []
        var seen = Set<String>()
        var index = 0
        while index < probes.count, repairs.count < repairLimit {
            guard isCurrent() else { throw CancellationError() }
            let end = min(index + hopSize, probes.count)
            let chunk = Array(probes[index..<end])
            index = end
            let remaining = repairLimit - repairs.count
            let matches = try await probeChunk(chunk, remaining)
            guard isCurrent() else { throw CancellationError() }
            for match in matches {
                guard repairs.count < repairLimit else { break }
                if seen.insert(match.lowercased()).inserted {
                    repairs.append(match)
                }
            }
        }
        if repairs.count < repairLimit {
            guard isCurrent() else { throw CancellationError() }
            let bucketPrefix = EnglishTypoSuggestions.bucketPrefix(for: word)
            let bucketWords = try await fetchBucket(bucketPrefix, EnglishTypoSuggestions.prefixBucketLimit)
            guard isCurrent() else { throw CancellationError() }
            for match in EnglishTypoSuggestions.rankPrefixBucket(
                typed: word, candidates: bucketWords, limit: repairLimit)
            {
                guard repairs.count < repairLimit else { break }
                if seen.insert(match.lowercased()).inserted {
                    repairs.append(match)
                }
            }
        }
        guard isCurrent() else { throw CancellationError() }
        return repairs
    }
}
