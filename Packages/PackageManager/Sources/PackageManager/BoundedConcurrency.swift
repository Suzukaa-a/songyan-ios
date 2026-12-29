import Foundation
import os

/// Bounded async concurrency gate backed by `OSAllocatedUnfairLock`.
/// Supports cooperative task cancellation while waiting for a permit without
/// leaking continuations or double-resuming.
final class AsyncConcurrencyLimiter: Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var available: Int
        var waiters: [Waiter] = []
    }

    private enum AcquireOutcome {
        case cancelled
        case acquired
        case queued
    }

    let limit: Int
    private let state: OSAllocatedUnfairLock<State>

    init(limit: Int) {
        let clamped = max(1, limit)
        self.limit = clamped
        state = OSAllocatedUnfairLock(initialState: State(available: clamped))
    }

    func withPermit<T>(_ operation: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        let acquiredImmediately = state.withLock { state -> Bool in
            if state.available > 0 {
                state.available -= 1
                return true
            }
            return false
        }
        if acquiredImmediately { return }

        let waiterID = UUID()
        try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let outcome = state.withLock { state -> AcquireOutcome in
                        if Task.isCancelled { return .cancelled }
                        if state.available > 0 {
                            state.available -= 1
                            return .acquired
                        }
                        state.waiters.append(Waiter(id: waiterID, continuation: continuation))
                        return .queued
                    }
                    switch outcome {
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    case .acquired:
                        continuation.resume()
                    case .queued:
                        break
                    }
                }
            },
            onCancel: {
                let cancelled = state.withLock { state -> CheckedContinuation<Void, Error>? in
                    guard let index = state.waiters.firstIndex(where: { $0.id == waiterID }) else {
                        return nil
                    }
                    return state.waiters.remove(at: index).continuation
                }
                cancelled?.resume(throwing: CancellationError())
            })
    }

    private func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Error>? in
            if !state.waiters.isEmpty {
                return state.waiters.removeFirst().continuation
            }
            state.available += 1
            return nil
        }
        next?.resume()
    }
}

/// Runs `operation` for each element in `items` using a bounded `withThrowingTaskGroup`
/// worker pool of at most `maxConcurrency` active tasks, returning outputs in the exact
/// order of `items`. First error or cancellation tears down all sibling tasks.
func mapConcurrently<Item: Sendable, Output: Sendable>(
    _ items: [Item],
    maxConcurrency: Int,
    operation: @escaping @Sendable (Item) async throws -> Output
) async throws -> [Output] {
    guard !items.isEmpty else { return [] }
    let limit = max(1, min(maxConcurrency, items.count))
    return try await withThrowingTaskGroup(of: (Int, Output).self) { group in
        var nextIndex = 0
        for _ in 0..<limit {
            let index = nextIndex
            let item = items[index]
            nextIndex += 1
            group.addTask {
                try Task.checkCancellation()
                return (index, try await operation(item))
            }
        }
        var results = Array<Output?>(repeating: nil, count: items.count)
        while let (index, output) = try await group.next() {
            results[index] = output
            if nextIndex < items.count {
                try Task.checkCancellation()
                let index = nextIndex
                let item = items[index]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    return (index, try await operation(item))
                }
            }
        }
        return results.map { $0! }
    }
}

/// Thread-safe combined byte budget shared across concurrent repository fetches in one batch.
final class BatchResourceBudget: Sendable {
    private struct State {
        var remainingSource: Int
        var remainingModel: Int
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        sourceBudget: Int = RecipeResourceBudget.sourceTotal,
        modelBudget: Int = RecipeResourceBudget.modelTotal
    ) {
        state = OSAllocatedUnfairLock(
            initialState: State(remainingSource: sourceBudget, remainingModel: modelBudget))
    }

    func reserve(sourceBytes: Int, modelBytes: Int) throws {
        let allowed = state.withLock { state -> Bool in
            guard sourceBytes >= 0, modelBytes >= 0,
                sourceBytes <= state.remainingSource,
                modelBytes <= state.remainingModel
            else {
                return false
            }
            state.remainingSource -= sourceBytes
            state.remainingModel -= modelBytes
            return true
        }
        guard allowed else {
            throw RecipeInstallError.invalidResource(PackageText.string("source.error.totalTooLarge"))
        }
    }
}
