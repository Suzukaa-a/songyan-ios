import Foundation
import KeyboardCore
import XCTest

@testable import CandidateKit

final class CandidateLayoutCacheTests: XCTestCase {
    private let pageSize = 24
    private let pagesPerBatch = 6
    private var batchSize: Int { pageSize * pagesPerBatch }  // 144

    private func makeGeneration(revision: Int = 1, rawInput: String = "zhong") -> CandidateGeneration {
        CandidateGeneration(
            revision: revision, schemaID: "rime_ice", layout: "qwerty",
            rawInput: rawInput, pageSize: pageSize, isComposing: true)
    }

    private func makeBatchCandidates(pageIndex: Int) -> [Candidate] {
        let samples: [(text: String, comment: String, badge: String?)] = [
            ("中", "zhōng", nil),
            ("中国", "zhōng guó", "1"),
            ("中文输入法", "zhōng wén shū rù fǎ", nil),
            ("hello", "en", nil),
            ("🚀", "rocket", nil),
            ("松烟", "sōng yān", "2"),
            ("高性能候选栏布局缓存", "long phrase", nil),
            ("字", "", nil),
        ]
        return (0..<pageSize).map { local in
            let sample = samples[(pageIndex * pageSize + local) % samples.count]
            let suffix = local % 5 == 0 ? "\(pageIndex)" : ""
            return Candidate(
                index: local,
                text: sample.text + suffix,
                comment: sample.comment,
                selectKey: sample.badge,
                selectLabel: sample.badge)
        }
    }

    private func makeBrowserWithBatches(
        _ batchCount: Int,
        generation: CandidateGeneration? = nil
    ) -> CandidateBrowser {
        let gen = generation ?? makeGeneration()
        let firstPage = makeBatchCandidates(pageIndex: 0)
        let state = CandidatePresentationState(
            schemaID: gen.schemaID, preedit: gen.rawInput, rawInput: gen.rawInput,
            candidates: firstPage, highlightedIndex: 0, pageIndex: 0,
            pageSize: pageSize, canPageBackward: false, canPageForward: true,
            isComposing: true, layout: gen.layout, revision: gen.revision)
        var browser = CandidateBrowser()
        browser.reset(state)
        let totalPages = batchCount * pagesPerBatch
        for page in 1..<totalPages {
            browser.append(pageIndex: page, candidates: makeBatchCandidates(pageIndex: page), pageSize: pageSize)
        }
        return browser
    }

    private func makeEntries(pageStart: Int, pageCount: Int) -> [BrowserCandidate] {
        var result: [BrowserCandidate] = []
        result.reserveCapacity(pageCount * pageSize)
        for page in pageStart..<(pageStart + pageCount) {
            for candidate in makeBatchCandidates(pageIndex: page) {
                result.append(
                    BrowserCandidate(pageIndex: page, pageLocalIndex: candidate.index, candidate: candidate))
            }
        }
        return result
    }

    // MARK: - Exact layout equivalence (1 to 10 appended batches of 144 candidates)

    func testCollapsedIncrementalCacheMatchesFullLayoutAcrossTenBatches() {
        let typography = CandidateTypography(candidateSize: 20, secondarySize: 10)
        let generation = makeGeneration()
        let collapsed = CandidateBarDefinition.systemDefault.collapsed
        let availableWidth: CGFloat = 340

        for fillsAvailableWidth in [false, true] {
            for showsComments in [false, true] {
                var cache = CandidateCollapsedFlow.IncrementalCache()
                var entries: [BrowserCandidate] = []
                let key = CandidateCollapsedFlow.IncrementalCache.Key(
                    generation: generation,
                    availableWidth: availableWidth,
                    typography: typography,
                    collapsed: collapsed,
                    fillsAvailableWidth: fillsAvailableWidth,
                    showsComments: showsComments)

                for batch in 0..<10 {
                    let appended = makeEntries(pageStart: batch * pagesPerBatch, pageCount: pagesPerBatch)
                    entries.append(contentsOf: appended)
                    let display = showsComments ? entries : entries.map { $0.withoutComment() }
                    let incremental = cache.layout(entries: display, key: key)
                    let baseline = CandidateCollapsedFlow.layout(
                        entries: display, collapsed: collapsed, typography: typography,
                        availableWidth: availableWidth, fillsAvailableWidth: fillsAvailableWidth,
                        showsComments: showsComments)
                    XCTAssertEqual(
                        incremental, baseline,
                        "collapsed mismatch at batch \(batch + 1) "
                            + "(fills=\(fillsAvailableWidth), comments=\(showsComments))")
                }
            }
        }
    }

    func testExpandedIncrementalCacheMatchesFullTableAcrossTenBatches() {
        let typography = CandidateTypography(candidateSize: 20, secondarySize: 10)
        let generation = makeGeneration()
        let cellPaddingX = CandidateBarDefinition.systemDefault.collapsed.cellPaddingX
        let gap = CGFloat(CandidateBarDefinition.systemDefault.expandedColumnSpacing)
        let availableWidth: CGFloat = 376

        for expandedSkips in [0, 5] {
            for showsComments in [false, true] {
                var cache = CandidateExpandedFlow.IncrementalCache()
                var entries: [BrowserCandidate] = []
                let key = CandidateExpandedFlow.IncrementalCache.Key(
                    generation: generation,
                    expandedSkips: expandedSkips,
                    availableWidth: availableWidth,
                    typography: typography,
                    cellPaddingX: cellPaddingX,
                    gap: gap,
                    showsComments: showsComments)

                for batch in 0..<10 {
                    let appended = makeEntries(pageStart: batch * pagesPerBatch, pageCount: pagesPerBatch)
                    entries.append(contentsOf: appended)
                    let display = showsComments ? entries : entries.map { $0.withoutComment() }
                    let slice = expandedSkips > 0 ? display.dropFirst(expandedSkips) : display[...]
                    let incremental = cache.rows(entries: slice, key: key)
                    let baseline = CandidateExpandedFlow.table(
                        entries: Array(slice), typography: typography, cellPaddingX: cellPaddingX,
                        availableWidth: availableWidth, gap: gap)
                    XCTAssertEqual(
                        incremental, baseline,
                        "expanded mismatch at batch \(batch + 1) (skips=\(expandedSkips), comments=\(showsComments))")
                }
            }
        }
    }

    func testExpandedIncrementalCacheRecomputesWhenGrowingPastFirstPageSample() {
        let typography = CandidateTypography(candidateSize: 20, secondarySize: 10)
        let key = CandidateExpandedFlow.IncrementalCache.Key(
            generation: makeGeneration(), expandedSkips: 0, availableWidth: 360,
            typography: typography, cellPaddingX: 7, gap: 5)
        var cache = CandidateExpandedFlow.IncrementalCache()

        // Start with 4 narrow single-character candidates (< firstPageSample = 10).
        var entries = (0..<4).map { idx in
            BrowserCandidate(pageIndex: 0, pageLocalIndex: idx, candidate: Candidate(index: idx, text: "字"))
        }
        let rows4 = cache.rows(entries: entries, key: key)
        XCTAssertEqual(
            rows4,
            CandidateExpandedFlow.table(
                entries: entries, typography: typography, cellPaddingX: 7, availableWidth: 360, gap: 5))

        // Append 8 wide candidates so the first 10 entries now change the 75th-percentile column width.
        entries.append(
            contentsOf: (4..<12).map { idx in
                BrowserCandidate(
                    pageIndex: 0, pageLocalIndex: idx,
                    candidate: Candidate(index: idx, text: "比较长的候选词"))
            })
        var measured = 0
        let rows12 = cache.rows(entries: entries, key: key) { entry in
            measured += 1
            return CandidateExpandedFlow.cellWidth(for: entry, typography: typography, cellPaddingX: 7)
        }
        XCTAssertEqual(measured, 12, "growing from < firstPageSample must recompute columns from scratch")
        XCTAssertEqual(
            rows12,
            CandidateExpandedFlow.table(
                entries: entries, typography: typography, cellPaddingX: 7, availableWidth: 360, gap: 5))

        // Subsequent append after >= firstPageSample extends incrementally.
        entries.append(contentsOf: makeEntries(pageStart: 1, pageCount: 1))
        measured = 0
        let rows36 = cache.rows(entries: entries, key: key) { entry in
            measured += 1
            return CandidateExpandedFlow.cellWidth(for: entry, typography: typography, cellPaddingX: 7)
        }
        XCTAssertEqual(measured, pageSize)
        XCTAssertEqual(
            rows36,
            CandidateExpandedFlow.table(
                entries: entries, typography: typography, cellPaddingX: 7, availableWidth: 360, gap: 5))
    }

    // MARK: - Cache invalidation correctness

    func testExpandedIncrementalCacheInvalidatesOnKeyAndPrefixChanges() {
        let typography = CandidateTypography(candidateSize: 20, secondarySize: 10)
        let baseEntries = makeEntries(pageStart: 1, pageCount: 6)
        let baseKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 1), expandedSkips: 5, availableWidth: 376,
            typography: typography, cellPaddingX: 7, gap: 5, showsComments: true,
            isFiltered: false, filteredLeadingEntryID: nil)
        var cache = CandidateExpandedFlow.IncrementalCache()

        func run(
            _ entries: [BrowserCandidate],
            skips: Int = 5,
            key: CandidateExpandedFlow.IncrementalCache.Key
        ) -> Int {
            let slice = skips > 0 ? entries.dropFirst(skips) : entries[...]
            var measured = 0
            let rows = cache.rows(entries: slice, key: key) { entry in
                measured += 1
                return CandidateExpandedFlow.cellWidth(
                    for: entry, typography: key.typography, cellPaddingX: key.cellPaddingX)
            }
            let expected = CandidateExpandedFlow.table(
                entries: Array(slice), typography: key.typography, cellPaddingX: key.cellPaddingX,
                availableWidth: key.availableWidth, gap: key.gap)
            XCTAssertEqual(rows, expected)
            return measured
        }

        // Initial fill + exact cache hit.
        XCTAssertEqual(run(baseEntries, key: baseKey), baseEntries.count - 5)
        XCTAssertEqual(run(baseEntries, key: baseKey), 0)

        // Generation change.
        let genKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), expandedSkips: 5, availableWidth: 376,
            typography: typography, cellPaddingX: 7, gap: 5, showsComments: true)
        XCTAssertEqual(run(baseEntries, key: genKey), baseEntries.count - 5)

        // Available width change.
        let widthKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), expandedSkips: 5, availableWidth: 320,
            typography: typography, cellPaddingX: 7, gap: 5, showsComments: true)
        XCTAssertEqual(run(baseEntries, key: widthKey), baseEntries.count - 5)

        // Typography change.
        let fontKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), expandedSkips: 5, availableWidth: 320,
            typography: CandidateTypography(candidateSize: 24, secondarySize: 12),
            cellPaddingX: 7, gap: 5, showsComments: true)
        XCTAssertEqual(run(baseEntries, key: fontKey), baseEntries.count - 5)

        // showsComments change.
        let commentKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), expandedSkips: 5, availableWidth: 320,
            typography: CandidateTypography(candidateSize: 24, secondarySize: 12),
            cellPaddingX: 7, gap: 5, showsComments: false)
        let stripped = baseEntries.map { $0.withoutComment() }
        XCTAssertEqual(run(stripped, key: commentKey), stripped.count - 5)

        // expandedSkips change.
        let skipsKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), expandedSkips: 3, availableWidth: 320,
            typography: CandidateTypography(candidateSize: 24, secondarySize: 12),
            cellPaddingX: 7, gap: 5, showsComments: false)
        XCTAssertEqual(run(stripped, skips: 3, key: skipsKey), stripped.count - 3)

        // visibleEntries filter change.
        let filteredKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), expandedSkips: 0, availableWidth: 320,
            typography: CandidateTypography(candidateSize: 24, secondarySize: 12),
            cellPaddingX: 7, gap: 5, showsComments: false,
            isFiltered: true, filteredLeadingEntryID: stripped.first?.id)
        XCTAssertEqual(run(stripped, skips: 0, key: filteredKey), stripped.count)

        // Prepending an earlier page (page 0 before pages 1...6) must invalidate and recompute all.
        let prepended = makeEntries(pageStart: 0, pageCount: 1).map { $0.withoutComment() } + stripped
        XCTAssertEqual(run(prepended, skips: 0, key: filteredKey), prepended.count)

        // Shrinking entry count invalidates and recomputes.
        let shrunk = Array(prepended.prefix(20))
        XCTAssertEqual(run(shrunk, skips: 0, key: filteredKey), shrunk.count)

        // Empty entries clears cache cleanly.
        XCTAssertEqual(run([], skips: 0, key: filteredKey), 0)
    }

    func testCollapsedIncrementalCacheInvalidatesOnKeyAndPrefixChanges() {
        let typography = CandidateTypography(candidateSize: 20, secondarySize: 10)
        let collapsed = CandidateBarDefinition.systemDefault.collapsed
        let baseEntries = makeEntries(pageStart: 1, pageCount: 6)
        let baseKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 1), availableWidth: 340,
            typography: typography, collapsed: collapsed, fillsAvailableWidth: false,
            showsComments: true, isFiltered: false, filteredLeadingEntryID: nil)
        var cache = CandidateCollapsedFlow.IncrementalCache()

        func run(_ entries: [BrowserCandidate], key: CandidateCollapsedFlow.IncrementalCache.Key) -> Int {
            var measured = 0
            let layout = cache.layout(entries: entries, key: key) { entry in
                measured += 1
                return CandidateCollapsedFlow.intrinsicCellWidth(
                    text: entry.text, comment: entry.comment, selectionBadge: entry.selectionBadge,
                    showsComment: key.showsComments, typography: key.typography,
                    cellPaddingX: key.collapsed.cellPaddingX)
            }
            let expected = CandidateCollapsedFlow.layout(
                entries: entries, collapsed: key.collapsed, typography: key.typography,
                availableWidth: key.availableWidth, fillsAvailableWidth: key.fillsAvailableWidth,
                showsComments: key.showsComments)
            XCTAssertEqual(layout, expected)
            return measured
        }

        // Initial fill + exact cache hit.
        XCTAssertEqual(run(baseEntries, key: baseKey), baseEntries.count)
        XCTAssertEqual(run(baseEntries, key: baseKey), 0)

        // Generation change.
        let genKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), availableWidth: 340,
            typography: typography, collapsed: collapsed, fillsAvailableWidth: false, showsComments: true)
        XCTAssertEqual(run(baseEntries, key: genKey), baseEntries.count)

        // Available width change.
        let widthKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), availableWidth: 280,
            typography: typography, collapsed: collapsed, fillsAvailableWidth: false, showsComments: true)
        XCTAssertEqual(run(baseEntries, key: widthKey), baseEntries.count)

        // Typography change.
        let fontKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), availableWidth: 280,
            typography: CandidateTypography(candidateSize: 22, secondarySize: 11),
            collapsed: collapsed, fillsAvailableWidth: false, showsComments: true)
        XCTAssertEqual(run(baseEntries, key: fontKey), baseEntries.count)

        // showsComments change.
        let commentKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), availableWidth: 280,
            typography: CandidateTypography(candidateSize: 22, secondarySize: 11),
            collapsed: collapsed, fillsAvailableWidth: false, showsComments: false)
        let stripped = baseEntries.map { $0.withoutComment() }
        XCTAssertEqual(run(stripped, key: commentKey), stripped.count)

        // visibleEntries filter change.
        let filteredKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: makeGeneration(revision: 2), availableWidth: 280,
            typography: CandidateTypography(candidateSize: 22, secondarySize: 11),
            collapsed: collapsed, fillsAvailableWidth: false, showsComments: false,
            isFiltered: true, filteredLeadingEntryID: stripped.first?.id)
        XCTAssertEqual(run(stripped, key: filteredKey), stripped.count)

        // Prepending an earlier page (page 0 before pages 1...6) must invalidate and recompute all.
        let prepended = makeEntries(pageStart: 0, pageCount: 1).map { $0.withoutComment() } + stripped
        XCTAssertEqual(run(prepended, key: filteredKey), prepended.count)

        // Shrinking entry count invalidates and recomputes.
        let shrunk = Array(prepended.prefix(15))
        XCTAssertEqual(run(shrunk, key: filteredKey), shrunk.count)

        // Empty entries clears cache cleanly.
        XCTAssertEqual(run([], key: filteredKey), 0)
    }

    // MARK: - Materialized displayEntries and ArraySlice expandedEntrySlice

    func testDisplayEntriesMaterializedAndExpandedSliceMatches() {
        let browser = makeBrowserWithBatches(1)
        let state = CandidatePresentationState(
            schemaID: "rime_ice", rawInput: "zhong",
            candidates: makeBatchCandidates(pageIndex: 0),
            pageIndex: 0, pageSize: pageSize, canPageForward: true, isComposing: true)
        var context = CandidateAreaContext(
            state: state, bar: .systemDefault, actions: CandidateAreaActionSink { _ in },
            typography: .standard, browser: browser, isExpanded: true, showsComments: false)
        context.expandedSkips = 5

        // Repeated reads return the same materialized stripped entries.
        XCTAssertEqual(context.displayEntries.count, batchSize)
        XCTAssertTrue(context.displayEntries.allSatisfy { $0.comment.isEmpty })
        XCTAssertEqual(context.displayEntries, context.displayEntries)

        // expandedEntrySlice drops expandedSkips without copying and matches expandedEntries.
        let slice = context.expandedEntrySlice
        XCTAssertEqual(slice.startIndex, 5)
        XCTAssertEqual(slice.count, batchSize - 5)
        XCTAssertEqual(Array(slice), context.expandedEntries)
        XCTAssertEqual(slice.first, context.displayEntries[5])
    }

    // MARK: - Regression guard: O(batch) measurements per append

    func testIncrementalAppendRegressionGuardCountsMeasurements() {
        let typography = CandidateTypography(candidateSize: 20, secondarySize: 10)
        let generation = makeGeneration()
        let bar = CandidateBarDefinition.systemDefault
        let expandedSkips = 5
        let totalBatches = 8

        var collapsedCache = CandidateCollapsedFlow.IncrementalCache()
        var expandedCache = CandidateExpandedFlow.IncrementalCache()
        let collapsedKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: generation, availableWidth: 340, typography: typography,
            collapsed: bar.collapsed, fillsAvailableWidth: false, showsComments: false)
        let expandedKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: generation, expandedSkips: expandedSkips, availableWidth: 376,
            typography: typography, cellPaddingX: bar.collapsed.cellPaddingX,
            gap: CGFloat(bar.expandedColumnSpacing), showsComments: false)

        var entries: [BrowserCandidate] = []
        var totalCollapsedMeasurements = 0
        var totalExpandedMeasurements = 0

        for batch in 0..<totalBatches {
            let appended = makeEntries(pageStart: batch * pagesPerBatch, pageCount: pagesPerBatch)
                .map { $0.withoutComment() }
            entries.append(contentsOf: appended)
            let slice = entries.dropFirst(expandedSkips)

            var collapsedMeasured = 0
            _ = collapsedCache.layout(entries: entries, key: collapsedKey) { entry in
                collapsedMeasured += 1
                return CandidateCollapsedFlow.intrinsicCellWidth(
                    text: entry.text, comment: entry.comment, selectionBadge: entry.selectionBadge,
                    showsComment: false, typography: typography, cellPaddingX: bar.collapsed.cellPaddingX)
            }
            XCTAssertEqual(collapsedMeasured, batchSize, "batch \(batch + 1) must only measure appended suffix")
            totalCollapsedMeasurements += collapsedMeasured

            // Re-render with identical entries must perform zero measurements.
            var collapsedHitMeasured = 0
            _ = collapsedCache.layout(entries: entries, key: collapsedKey) { entry in
                collapsedHitMeasured += 1
                return CandidateCollapsedFlow.intrinsicCellWidth(
                    text: entry.text, comment: entry.comment, selectionBadge: entry.selectionBadge,
                    showsComment: false, typography: typography, cellPaddingX: bar.collapsed.cellPaddingX)
            }
            XCTAssertEqual(collapsedHitMeasured, 0)

            var expandedMeasured = 0
            _ = expandedCache.rows(entries: slice, key: expandedKey) { entry in
                expandedMeasured += 1
                return CandidateExpandedFlow.cellWidth(
                    for: entry, typography: typography, cellPaddingX: bar.collapsed.cellPaddingX)
            }
            let expectedExpanded = batch == 0 ? (batchSize - expandedSkips) : batchSize
            XCTAssertEqual(expandedMeasured, expectedExpanded, "batch \(batch + 1) must only measure appended suffix")
            totalExpandedMeasurements += expandedMeasured

            // Re-render with identical slice must perform zero measurements.
            var expandedHitMeasured = 0
            _ = expandedCache.rows(entries: slice, key: expandedKey) { entry in
                expandedHitMeasured += 1
                return CandidateExpandedFlow.cellWidth(
                    for: entry, typography: typography, cellPaddingX: bar.collapsed.cellPaddingX)
            }
            XCTAssertEqual(expandedHitMeasured, 0)
        }

        XCTAssertEqual(totalCollapsedMeasurements, totalBatches * batchSize)
        XCTAssertEqual(totalExpandedMeasurements, totalBatches * batchSize - expandedSkips)
    }

    // MARK: - Repeatable 8 x 144-candidate benchmark (1,152 total)

    func testIncrementalLayoutBenchmarkEightBatchesOf144() {
        let typography = CandidateTypography(candidateSize: 20, secondarySize: 10)
        let generation = makeGeneration()
        let bar = CandidateBarDefinition.systemDefault
        let expandedSkips = 5
        let totalBatches = 8
        let clock = ContinuousClock()

        let batches: [[BrowserCandidate]] = (0..<totalBatches).map { batch in
            makeEntries(pageStart: batch * pagesPerBatch, pageCount: pagesPerBatch)
                .map { $0.withoutComment() }
        }

        // Baseline: full recomputation from index 0 on every append.
        var baselineCollapsedResults: [CandidateCollapsedLayout] = []
        var baselineExpandedResults: [[CandidateExpandedFlow.Row]] = []
        let baselineCollapsedElapsed = clock.measure {
            var accumulated: [BrowserCandidate] = []
            for batch in batches {
                accumulated.append(contentsOf: batch)
                baselineCollapsedResults.append(
                    CandidateCollapsedFlow.layout(
                        entries: accumulated, collapsed: bar.collapsed, typography: typography,
                        availableWidth: 340, fillsAvailableWidth: false, showsComments: false))
            }
        }
        let baselineExpandedElapsed = clock.measure {
            var accumulated: [BrowserCandidate] = []
            for batch in batches {
                accumulated.append(contentsOf: batch)
                let expanded = Array(accumulated.dropFirst(expandedSkips))
                baselineExpandedResults.append(
                    CandidateExpandedFlow.table(
                        entries: expanded, typography: typography,
                        cellPaddingX: bar.collapsed.cellPaddingX,
                        availableWidth: 376, gap: CGFloat(bar.expandedColumnSpacing)))
            }
        }

        // Incremental: extend caches only over the newly appended 144-candidate suffix.
        let collapsedKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: generation, availableWidth: 340, typography: typography,
            collapsed: bar.collapsed, fillsAvailableWidth: false, showsComments: false)
        let expandedKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: generation, expandedSkips: expandedSkips, availableWidth: 376,
            typography: typography, cellPaddingX: bar.collapsed.cellPaddingX,
            gap: CGFloat(bar.expandedColumnSpacing), showsComments: false)

        var incrementalCollapsedResults: [CandidateCollapsedLayout] = []
        var incrementalExpandedResults: [[CandidateExpandedFlow.Row]] = []
        let incrementalCollapsedElapsed = clock.measure {
            var cache = CandidateCollapsedFlow.IncrementalCache()
            var accumulated: [BrowserCandidate] = []
            for batch in batches {
                accumulated.append(contentsOf: batch)
                incrementalCollapsedResults.append(cache.layout(entries: accumulated, key: collapsedKey))
            }
        }
        let incrementalExpandedElapsed = clock.measure {
            var cache = CandidateExpandedFlow.IncrementalCache()
            var accumulated: [BrowserCandidate] = []
            for batch in batches {
                accumulated.append(contentsOf: batch)
                let slice = accumulated.dropFirst(expandedSkips)
                incrementalExpandedResults.append(cache.rows(entries: slice, key: expandedKey))
            }
        }

        XCTAssertEqual(incrementalCollapsedResults, baselineCollapsedResults)
        XCTAssertEqual(incrementalExpandedResults, baselineExpandedResults)
        print(
            "BENCHMARK_COLLAPSED baseline=\(baselineCollapsedElapsed) incremental=\(incrementalCollapsedElapsed)"
        )
        print(
            "BENCHMARK_EXPANDED baseline=\(baselineExpandedElapsed) incremental=\(incrementalExpandedElapsed)"
        )
    }
}
