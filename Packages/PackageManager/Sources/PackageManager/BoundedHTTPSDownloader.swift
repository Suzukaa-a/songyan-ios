import Foundation
import os

/// Shared bounded HTTPS file download entry point with redirect validation, dual byte caps,
/// progress reporting, and cancellation propagation.
public enum BoundedHTTPSDownloader {
    public static let defaultMaxConcurrentTransfers = HTTPSResourceTransport.defaultMaxConcurrentTransfers

    public struct Request: Sendable, Equatable {
        public let url: URL
        public let destination: URL

        public init(url: URL, destination: URL) {
            self.url = url
            self.destination = destination
        }
    }

    public enum Failure: Error, Sendable, Equatable {
        case unsafeRedirect
        case tooLarge
        case saveFailed(String)
        case incomplete
    }

    static func standaloneConfiguration() -> URLSessionConfiguration {
        .ephemeral
    }

    /// Standalone ephemeral `URLSession` download for callers that do not manage their own session.
    /// Keeps `.ephemeral`'s system default (`waitsForConnectivity == false`) so offline requests fail immediately.
    public static func download(
        from url: URL,
        to destination: URL,
        maximumBytes: Int,
        progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }
    ) async throws -> URLResponse {
        try await download(
            from: url,
            to: destination,
            maximumBytes: maximumBytes,
            configuration: standaloneConfiguration(),
            progress: progress)
    }

    /// Package-internal overload allowing offline `URLProtocol` testing via custom `URLSessionConfiguration`.
    static func download(
        from url: URL,
        to destination: URL,
        maximumBytes: Int,
        configuration: URLSessionConfiguration,
        progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }
    ) async throws -> URLResponse {
        try Task.checkCancellation()
        guard maximumBytes >= 0 else { throw Failure.tooLarge }
        guard HTTPSResourceReader.isValidURL(url) else { throw Failure.unsafeRedirect }
        let downloader = BoundedHTTPSDownloadDelegate(
            destination: destination,
            maximumBytes: maximumBytes,
            progress: progress)
        let session = URLSession(configuration: configuration, delegate: nil, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await downloader.transfer {
            session.downloadTask(with: url)
        }
    }

    /// Downloads multiple HTTPS resources concurrently over one shared ephemeral `URLSession`.
    /// Preserves request order, enforces a combined byte budget, and emits monotonically non-decreasing byte totals.
    public static func downloadBatch(
        requests: [Request],
        maximumTotalBytes: Int,
        maxConcurrentTransfers: Int = defaultMaxConcurrentTransfers,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> [URLResponse] {
        try await downloadBatch(
            requests: requests,
            maximumTotalBytes: maximumTotalBytes,
            maxConcurrentTransfers: maxConcurrentTransfers,
            configuration: standaloneConfiguration(),
            progress: progress)
    }

    /// Package-internal batch overload allowing offline `URLProtocol` testing via custom `URLSessionConfiguration`.
    static func downloadBatch(
        requests: [Request],
        maximumTotalBytes: Int,
        maxConcurrentTransfers: Int = defaultMaxConcurrentTransfers,
        configuration: URLSessionConfiguration,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> [URLResponse] {
        try Task.checkCancellation()
        guard maximumTotalBytes >= 0 else { throw Failure.tooLarge }
        guard !requests.isEmpty else { return [] }
        for request in requests {
            guard HTTPSResourceReader.isValidURL(request.url) else { throw Failure.unsafeRedirect }
        }
        let transport = HTTPSResourceTransport(
            configuration: configuration,
            maxConcurrentTransfers: maxConcurrentTransfers)
        defer { transport.invalidate() }
        let tracker = BatchDownloadTracker(count: requests.count, maximumTotalBytes: maximumTotalBytes)
        let indexed = requests.enumerated().map { IndexedRequest(index: $0.offset, request: $0.element) }
        do {
            return try await mapConcurrently(indexed, maxConcurrency: transport.maxConcurrentTransfers) { item in
                try Task.checkCancellation()
                return try await transport.withTransferPermit {
                    try Task.checkCancellation()
                    let downloader = BoundedHTTPSDownloadDelegate(
                        destination: item.request.destination,
                        maximumBytes: maximumTotalBytes,
                        budgetCheck: { written, expected in
                            tracker.record(index: item.index, written: written, expected: expected)
                        },
                        progress: { _, _ in
                            progress(tracker.highestReported)
                        })
                    return try await downloader.transfer {
                        transport.makeDownloadTask(url: item.request.url)
                    }
                }
            }
        } catch {
            for request in requests {
                try? FileManager.default.removeItem(at: request.destination)
            }
            throw error
        }
    }

    private struct IndexedRequest: Sendable {
        let index: Int
        let request: Request
    }
}

/// Thread-safe combined byte tracker for `BoundedHTTPSDownloader.downloadBatch`.
/// Enforces `maximumTotalBytes` across concurrent transfers without holding the lock during I/O.
private final class BatchDownloadTracker: Sendable {
    private struct State {
        var writtenByIndex: [Int64]
        var reservedByIndex: [Int64]
        var totalWritten: Int64 = 0
        var totalReserved: Int64 = 0
        var highestReported: Int64 = 0
        var budgetExceeded = false
    }

    private let maximumTotalBytes: Int64
    private let state: OSAllocatedUnfairLock<State>

    var highestReported: Int64 { state.withLock { $0.highestReported } }

    init(count: Int, maximumTotalBytes: Int) {
        self.maximumTotalBytes = Int64(maximumTotalBytes)
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                writtenByIndex: Array(repeating: 0, count: count),
                reservedByIndex: Array(repeating: 0, count: count)))
    }

    func record(index: Int, written: Int64, expected: Int64?) -> Bool {
        state.withLock { state in
            guard !state.budgetExceeded else { return false }
            let clampedWritten = max(0, written)
            let clampedExpected = expected.map { max(0, $0) } ?? 0
            let newWritten = max(state.writtenByIndex[index], clampedWritten)
            let newReserved = max(state.reservedByIndex[index], max(newWritten, clampedExpected))
            let otherWritten = state.totalWritten - state.writtenByIndex[index]
            let otherReserved = state.totalReserved - state.reservedByIndex[index]
            guard newWritten <= maximumTotalBytes - otherWritten,
                newReserved <= maximumTotalBytes - otherReserved
            else {
                state.budgetExceeded = true
                return false
            }
            let candidateWritten = otherWritten + newWritten
            let candidateReserved = otherReserved + newReserved
            state.writtenByIndex[index] = newWritten
            state.reservedByIndex[index] = newReserved
            state.totalWritten = candidateWritten
            state.totalReserved = candidateReserved
            if candidateWritten > state.highestReported {
                state.highestReported = candidateWritten
            }
            return true
        }
    }
}

/// Package-internal `URLSessionDownloadDelegate` backing `BoundedHTTPSDownloader.download`,
/// `BoundedHTTPSDownloader.downloadBatch`, and `RecipeFileResource.download`.
final class BoundedHTTPSDownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private let destination: URL
    private let maximumBytes: Int
    private let budgetCheck: (@Sendable (Int64, Int64?) -> Bool)?
    private let progress: @Sendable (Int64, Int64?) -> Void

    private struct State {
        var failure: BoundedHTTPSDownloader.Failure?
        var cancelled = false
        var received: Int64 = 0
        var landed = false
        var task: URLSessionDownloadTask?
        var continuation: CheckedContinuation<URLResponse, Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Structured failure recorded by the delegate, if any.
    var failure: BoundedHTTPSDownloader.Failure? { state.withLock { $0.failure } }

    /// Bytes written to disk so far, including any bytes from a resumed download.
    var receivedBytes: Int64 { state.withLock { $0.received } }

    init(
        destination: URL,
        maximumBytes: Int,
        budgetCheck: (@Sendable (Int64, Int64?) -> Bool)? = nil,
        progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }
    ) {
        self.destination = destination
        self.maximumBytes = maximumBytes
        self.budgetCheck = budgetCheck
        self.progress = progress
    }

    private func fail(_ value: BoundedHTTPSDownloader.Failure) {
        state.withLock { if $0.failure == nil { $0.failure = value } }
    }

    /// Runs a caller-supplied `URLSessionDownloadTask`, attaching `self` as `task.delegate`.
    func transfer(makeTask: () -> URLSessionDownloadTask) async throws -> URLResponse {
        try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { continuation in
                    // Unchecked only because `makeTask` is not @Sendable; it runs synchronously here.
                    let task = state.withLockUnchecked { state -> URLSessionDownloadTask? in
                        guard !state.cancelled else { return nil }
                        state.continuation = continuation
                        let task = makeTask()
                        // The session has no session-level delegate, so the per-task delegate carries
                        // redirect validation, cancellation, and progress for this download only.
                        task.delegate = self
                        state.task = task
                        return task
                    }
                    guard let task else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    task.resume()
                }
            },
            onCancel: {
                cancel()
            })
    }

    func cancel() {
        let task = state.withLock { state in
            state.cancelled = true
            return state.task
        }
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, HTTPSResourceReader.isValidURL(url) else {
            fail(.unsafeRedirect)
            // Refusing the redirect alone leaves URLSession waiting for the original
            // request until the timeout; cancel so the refusal completes immediately.
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > Int64(maximumBytes) || totalBytesExpectedToWrite > Int64(maximumBytes) {
            fail(.tooLarge)
            downloadTask.cancel()
            return
        }
        let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        let shouldReport = state.withLock { state -> Bool in
            guard !state.cancelled, state.failure == nil else { return false }
            state.received = totalBytesWritten
            return true
        }
        guard shouldReport else { return }
        if let budgetCheck, !budgetCheck(totalBytesWritten, expected) {
            fail(.tooLarge)
            downloadTask.cancel()
            return
        }
        progress(totalBytesWritten, expected)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let shouldSkip = state.withLock { $0.cancelled || $0.failure != nil }
        guard !shouldSkip else { return }
        if let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
            if Int64(size) > Int64(maximumBytes) {
                fail(.tooLarge)
                return
            }
            if let budgetCheck, !budgetCheck(Int64(size), nil) {
                fail(.tooLarge)
                return
            }
        }
        // URLSession removes `location` as soon as this callback returns; move synchronously.
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            state.withLock { $0.landed = true }
        } catch {
            fail(.saveFailed(error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, cancelled, failure, landed) = state.withLock { state in
            let continuation = state.continuation
            state.continuation = nil
            state.task = nil
            return (continuation, state.cancelled, state.failure, state.landed)
        }
        if cancelled {
            if landed { try? FileManager.default.removeItem(at: destination) }
            continuation?.resume(throwing: CancellationError())
        } else if let failure {
            if landed { try? FileManager.default.removeItem(at: destination) }
            continuation?.resume(throwing: failure)
        } else if let error {
            if landed { try? FileManager.default.removeItem(at: destination) }
            continuation?.resume(throwing: error)
        } else if landed, let response = task.response {
            continuation?.resume(returning: response)
        } else {
            if landed { try? FileManager.default.removeItem(at: destination) }
            continuation?.resume(throwing: BoundedHTTPSDownloader.Failure.incomplete)
        }
    }
}
