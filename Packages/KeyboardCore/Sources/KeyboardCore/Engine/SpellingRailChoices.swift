import Foundation

/// Selectable compact-key spellings come only from live engine reports or complete
/// candidate readings. Display-only sentence spelling is deliberately not an input.
public struct SpellingRailChoices: Equatable, Sendable {
    public private(set) var canUndoLock = false
    public private(set) var lockedOption: String?
    public private(set) var lockOptions: [String] = []
    public private(set) var isFiltering = false
    public private(set) var readingPrefix: [String] = []
    public private(set) var readings: [String] = []

    public var isEmpty: Bool { !canUndoLock && lockOptions.isEmpty && !isFiltering && readings.isEmpty }

    public init() {}

    public static func resolve(
        eligible: Bool, input: String, revision: Int,
        report: AmbiguitySpellingsReport?, reportRevision: Int,
        lockedOption: String? = nil, lockedInput: String? = nil,
        readings: CandidateReadingFilter
    ) -> Self {
        guard eligible, !input.isEmpty else { return Self() }
        var result = Self()
        if let lockedOption, !lockedOption.isEmpty, lockedInput == input {
            result.canUndoLock = true
            result.lockedOption = lockedOption
        } else if let report, reportRevision == revision, report.revisionInput == input,
            report.isComplete, report.isAmbiguous, report.isLockable,
            report.segment.lowerBound >= 0, !report.segment.isEmpty,
            report.segment.upperBound <= input.utf8.count
        {
            let candidates = report.allLockableOptions
            result.lockOptions =
                readings.coverage.flatMap { coverage in
                    SyllableOrder.typedKeys(of: report, in: input).map {
                        SyllableOrder.spellingOptions(
                            candidates, typedKeys: $0, keyForLetter: coverage.keyForLetter)
                    }
                } ?? candidates
        }
        if readings.revision == revision {
            result.isFiltering = readings.isFiltering
            result.readingPrefix = readings.prefix
            // Prefer a real engine rewrite when the same reading is available both ways.
            // The applied spelling is also a reading of the words it left; showing it twice adds nothing.
            let locks = Set(result.lockOptions + [result.lockedOption].compactMap { $0 })
            result.readings = readings.options.filter { !locks.contains($0) }
        }
        return result
    }

    /// Direct rail state from the native two-stage `songyan_ime` engine (supports chained
    /// multi-syllable locks while keeping next-syllable options immediately tappable).
    public static func native(lockedOptions: [String], options: [String]) -> Self {
        var result = Self()
        result.isFiltering = !lockedOptions.isEmpty
        result.readingPrefix = lockedOptions
        result.lockOptions = options
        return result
    }
}
