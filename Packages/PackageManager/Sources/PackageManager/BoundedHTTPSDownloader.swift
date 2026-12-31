import Foundation
import os

/// Shared bounded HTTPS file download entry point with redirect validation, dual byte caps,
/// progress reporting, and cancellation propagation.
public enum BoundedHTTPSDownloader {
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
}

/// Package-internal `URLSessionDownloadDelegate` backing both `BoundedHTTPSDownloader.download`
/// and `RecipeFileResource.download` (for stall resume on a shared `HTTPSResourceTransport`).
final class BoundedHTTPSDownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private let destination: URL
    private let maximumBytes: Int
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
        progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }
    ) {
        self.destination = destination
        self.maximumBytes = maximumBytes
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
        let shouldReport = state.withLock { state -> Bool in
            guard !state.cancelled, state.failure == nil else { return false }
            state.received = totalBytesWritten
            return true
        }
        guard shouldReport else { return }
        let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        progress(totalBytesWritten, expected)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let shouldSkip = state.withLock { $0.cancelled || $0.failure != nil }
        guard !shouldSkip else { return }
        if let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize),
            Int64(size) > Int64(maximumBytes)
        {
            fail(.tooLarge)
            return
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
