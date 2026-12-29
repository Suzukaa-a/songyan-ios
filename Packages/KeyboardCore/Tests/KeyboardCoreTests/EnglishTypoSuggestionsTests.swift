import Foundation
import KeyboardCore
import XCTest

final class EnglishTypoSuggestionsTests: XCTestCase {
    func testEligibility() {
        XCTAssertFalse(EnglishTypoSuggestions.isEligible(""))
        XCTAssertFalse(EnglishTypoSuggestions.isEligible("ab"))
        XCTAssertTrue(EnglishTypoSuggestions.isEligible("teh"))
        XCTAssertTrue(EnglishTypoSuggestions.isEligible("Becuase"))
        XCTAssertFalse(EnglishTypoSuggestions.isEligible("don't"))
        XCTAssertFalse(EnglishTypoSuggestions.isEligible("abc1"))
        XCTAssertFalse(EnglishTypoSuggestions.isEligible(String(repeating: "a", count: 21)))
    }

    func testEditTierPriority() {
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "becuase", candidate: "because"), 0)
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "wprld", candidate: "world"), 1)
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "helo", candidate: "hello"), 2)
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "helllo", candidate: "hello"), 2)
        XCTAssertEqual(EnglishTypoSuggestions.editTier(typed: "heqlo", candidate: "hello"), 3)
        XCTAssertNil(EnglishTypoSuggestions.editTier(typed: "hello", candidate: "hello"))
        XCTAssertNil(EnglishTypoSuggestions.editTier(typed: "hexxo", candidate: "hello"))
    }

    func testRankPrefixBucketPrefersTranspositionAndNeighborOverDistant() {
        let bucket = ["hezo", "hello", "healed", "hell"]
        let ranked = EnglishTypoSuggestions.rankPrefixBucket(typed: "helo", candidates: bucket, limit: 3)
        XCTAssertEqual(ranked, ["hell", "hello", "hezo"])

        let subBucket = ["wzrld", "world", "would"]
        let subRanked = EnglishTypoSuggestions.rankPrefixBucket(typed: "wprld", candidates: subBucket, limit: 2)
        XCTAssertEqual(subRanked, ["world", "wzrld"])

        let transBucket = ["because", "becames", "became"]
        let transRanked = EnglishTypoSuggestions.rankPrefixBucket(typed: "becuase", candidates: transBucket, limit: 2)
        XCTAssertEqual(transRanked, ["because"])
    }

    func testExactEditProbesCoverTranspositionsDeletionsAndNeighbors() {
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "becuase").contains("because"))
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "recieve").contains("receive"))
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "teh").contains("the"))
        XCTAssertEqual(EnglishTypoSuggestions.exactEditProbes(for: "hte").first, "the")
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "wprld").contains("world"))
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "tthe").contains("the"))
        XCTAssertTrue(EnglishTypoSuggestions.exactEditProbes(for: "helllo").contains("hello"))
        XCTAssertEqual(EnglishTypoSuggestions.bucketPrefix(for: "becuase"), "bec")
        XCTAssertEqual(EnglishTypoSuggestions.bucketPrefix(for: "hte"), "ht")
    }

    @MainActor
    func testCooperativeProbeBatchBoundsHopSizeAndStopsAtTwoRepairs() async throws {
        // 1. Unknown word miss splits all 28 probes into <= 2-probe hops plus 1 bucket hop.
        var missChunkSizes: [Int] = []
        var missBucketCalls = 0
        let missRepairs = try await EnglishTypoProbeBatch.resolveRepairs(
            for: "zxqvwk",
            isCurrent: { true },
            probeChunk: { chunk, _ in
                missChunkSizes.append(chunk.count)
                return []
            },
            fetchBucket: { prefix, limit in
                missBucketCalls += 1
                XCTAssertEqual(prefix, EnglishTypoSuggestions.bucketPrefix(for: "zxqvwk"))
                XCTAssertEqual(limit, EnglishTypoSuggestions.prefixBucketLimit)
                return []
            })
        let expectedProbes = EnglishTypoSuggestions.exactEditProbes(for: "zxqvwk")
        XCTAssertTrue(missRepairs.isEmpty)
        XCTAssertEqual(missBucketCalls, 1)
        XCTAssertTrue(missChunkSizes.allSatisfy { $0 > 0 && $0 <= 2 })
        XCTAssertEqual(missChunkSizes.reduce(0, +), expectedProbes.count)

        // 2. Stops as soon as two unique repairs match and skips remaining probes and bucket lookup.
        let probes = EnglishTypoSuggestions.exactEditProbes(for: "becuase")
        let targetFirst = try XCTUnwrap(probes.first)
        let targetSecond = try XCTUnwrap(probes.dropFirst(2).first)
        let known: Set<String> = [targetFirst, targetSecond]
        var earlyChunkCalls = 0
        var earlyBucketCalls = 0
        let earlyRepairs = try await EnglishTypoProbeBatch.resolveRepairs(
            for: "becuase",
            isCurrent: { true },
            probeChunk: { chunk, remaining in
                earlyChunkCalls += 1
                var matches: [String] = []
                for probe in chunk where matches.count < remaining {
                    if known.contains(probe) { matches.append(probe) }
                }
                return matches
            },
            fetchBucket: { _, _ in
                earlyBucketCalls += 1
                return []
            })
        XCTAssertEqual(earlyRepairs, [targetFirst, targetSecond])
        XCTAssertEqual(earlyChunkCalls, 2)
        XCTAssertEqual(earlyBucketCalls, 0)

        // 3. Bucket fallback fills the second slot and deduplicates against probe repairs.
        let combined = try await EnglishTypoProbeBatch.resolveRepairs(
            for: "helo",
            isCurrent: { true },
            probeChunk: { chunk, _ in
                chunk.filter { $0 == "hell" }
            },
            fetchBucket: { _, _ in
                ["hezo", "hello", "healed", "hell"]
            })
        XCTAssertEqual(combined, ["hell", "hello"])

        // 4. Invalid hop sizes fail closed.
        for invalidHop in [0, 3] {
            do {
                _ = try await EnglishTypoProbeBatch.resolveRepairs(
                    for: "becuase",
                    hopSize: invalidHop,
                    isCurrent: { true },
                    probeChunk: { _, _ in
                        XCTFail("Invalid hop size must not invoke probeChunk")
                        return []
                    },
                    fetchBucket: { _, _ in
                        XCTFail("Invalid hop size must not invoke fetchBucket")
                        return []
                    })
                XCTFail("Invalid hop size \(invalidHop) should throw")
            } catch EnglishTypoProbeBatch.BatchError.invalidRequest {}
        }
    }

    @MainActor
    func testCooperativeProbeBatchCancelsMidBatch() async throws {
        var current = true
        var chunkCalls = 0
        var bucketCalls = 0
        do {
            _ = try await EnglishTypoProbeBatch.resolveRepairs(
                for: "zxqvwk",
                isCurrent: { current },
                probeChunk: { _, _ in
                    chunkCalls += 1
                    current = false
                    return []
                },
                fetchBucket: { _, _ in
                    bucketCalls += 1
                    return []
                })
            XCTFail("Stale typo batch must throw CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(chunkCalls, 1)
        XCTAssertEqual(bucketCalls, 0)
    }

    @MainActor
    func testCooperativeProbeBatchInterleavesInteractiveQueueWorkAndCutsWaitLatency() async throws {
        final class QueueProbeState: @unchecked Sendable {
            private let lock = NSLock()
            var completedQueries = 0
            var queriesAtInteractive = 0
            var monolithicWaitSeconds: Double = 0
            var cooperativeWaitSeconds: Double = 0
            var pausedFirstProbe = false

            func recordQuery() -> Bool {
                lock.withLock {
                    completedQueries += 1
                    if !pausedFirstProbe {
                        pausedFirstProbe = true
                        return true
                    }
                    return false
                }
            }

            func isFirstProbePaused() -> Bool {
                lock.withLock { pausedFirstProbe }
            }

            func setMonolithicWait(_ seconds: Double) {
                lock.withLock { monolithicWaitSeconds = seconds }
            }

            func recordInteractive(waitSeconds: Double) {
                lock.withLock {
                    queriesAtInteractive = completedQueries
                    cooperativeWaitSeconds = waitSeconds
                }
            }

            func summary() -> (queriesAtInteractive: Int, cooperativeWait: Double, monolithicWait: Double) {
                lock.withLock { (queriesAtInteractive, cooperativeWaitSeconds, monolithicWaitSeconds) }
            }
        }

        let serialQueue = DispatchQueue(label: "test.songyan.english.typo.hops", qos: .userInitiated)
        let state = QueueProbeState()
        let perQueryDelay: TimeInterval = 0.002

        func runHop<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
            try await withCheckedThrowingContinuation { continuation in
                serialQueue.async {
                    do {
                        continuation.resume(returning: try body())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        // Before: monolithic 30-query closure holding the serial queue without yielding.
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            serialQueue.async {
                started.resume()
                for _ in 0..<29 {
                    Thread.sleep(forTimeInterval: perQueryDelay)
                }
            }
        }
        let monolithicStart = DispatchTime.now().uptimeNanoseconds
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            serialQueue.async {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - monolithicStart) / 1_000_000_000
                state.setMonolithicWait(elapsed)
                done.resume()
            }
        }

        // After: cooperative 2-probe hops allow an interactive queue task to run between hops.
        let firstProbeRelease = DispatchSemaphore(value: 0)
        let batchTask = Task { @MainActor in
            try await EnglishTypoProbeBatch.resolveRepairs(
                for: "zxqvwk",
                hopSize: 2,
                isCurrent: { true },
                probeChunk: { chunk, _ in
                    try await runHop {
                        for _ in chunk {
                            if state.recordQuery() {
                                _ = firstProbeRelease.wait(timeout: .now() + 5)
                            }
                            Thread.sleep(forTimeInterval: perQueryDelay)
                        }
                        return []
                    }
                },
                fetchBucket: { _, _ in
                    try await runHop {
                        _ = state.recordQuery()
                        Thread.sleep(forTimeInterval: perQueryDelay)
                        return []
                    }
                })
        }

        for _ in 0..<500 where !state.isFirstProbePaused() {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(state.isFirstProbePaused(), "First cooperative probe hop never started")

        let cooperativeStart = DispatchTime.now().uptimeNanoseconds
        await withCheckedContinuation { (interactiveDone: CheckedContinuation<Void, Never>) in
            serialQueue.async {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - cooperativeStart) / 1_000_000_000
                state.recordInteractive(waitSeconds: elapsed)
                interactiveDone.resume()
            }
            firstProbeRelease.signal()
        }
        _ = try await batchTask.value

        let result = state.summary()
        XCTAssertLessThanOrEqual(
            result.queriesAtInteractive, 2,
            "Interactive queue work must interleave after at most one 2-probe hop")
        XCTAssertLessThan(
            result.cooperativeWait, result.monolithicWait,
            "Cooperative hop wait should be strictly lower than a monolithic 30-query block")
    }
}
