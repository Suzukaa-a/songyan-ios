import Foundation
import Network
import os

public struct VoiceDownloadProgress: Sendable, Equatable {
    public let downloadedBytes: Int64
    public let totalBytes: Int64

    public init(downloadedBytes: Int64, totalBytes: Int64) {
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
    }

    public var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1)
    }
}

public struct VoiceManifestFile: Sendable, Equatable {
    public let name: String
    public let bytes: Int64
    public let sha256: String

    public init(name: String, bytes: Int64, sha256: String) {
        self.name = name
        self.bytes = bytes
        self.sha256 = sha256
    }
}

public enum VoiceModelDownloader {
    public enum Failure: Error, Sendable {
        case invalidManifest
        case sizeMismatch
        case unsupportedEditor
        case insufficientStorage(needed: Int64)
    }

    public static let defaultBaseURL = URL(
        string: "https://huggingface.co/Suzukaa-a/songyan-asr/resolve/main/")!

    static let maxMetadataBytes = 65_536
    static let spareBytes: Int64 = 64 << 20

    static let attributionNotice =
        """
        Songyan Offline Voice Model Pack (Suzukaa-a/songyan-asr)
        Acoustic model fine-tuned and quantized from FireRedTeam/FireRedASR2-AED.
        Licensed under GNU Affero General Public License v3.0 only (AGPL-3.0-only).
        """

    private struct RawManifest: Decodable {
        struct Entry: Decodable {
            let bytes: Int64
            let sha256: String
        }
        let files: [String: Entry]
    }

    public static func parseManifest(_ data: Data) throws -> [VoiceManifestFile] {
        guard let raw = try? JSONDecoder().decode(RawManifest.self, from: data) else {
            throw Failure.invalidManifest
        }
        var parsed: [VoiceManifestFile] = []
        for (name, entry) in raw.files {
            guard let limit = VoicePackageFormat.modelLimits[name], entry.bytes > 0, entry.bytes <= limit else {
                throw Failure.invalidManifest
            }
            let digest = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else {
                throw Failure.invalidManifest
            }
            parsed.append(VoiceManifestFile(name: name, bytes: entry.bytes, sha256: digest))
        }
        let names = Set(parsed.map(\.name))
        guard VoicePackageFormat.requiredModelFiles.isSubset(of: names) else {
            throw Failure.invalidManifest
        }
        // Fetch smaller auxiliary files first so failures surface quickly.
        return parsed.sorted {
            if $0.bytes != $1.bytes { return $0.bytes < $1.bytes }
            return $0.name < $1.name
        }
    }
}

/// Downloads small voice files in the foreground and hands `mandarin.syad` to a background `URLSession`.
/// Host App only; never call from the keyboard extension.
public final class VoiceModelDownloadCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let backgroundSessionIdentifier = "app.songyan.ime.voice-model-download"
    public static let shared = VoiceModelDownloadCoordinator()

    public enum Event: Sendable {
        case progress(VoiceDownloadProgress)
        case readyToPromote
        case failed(Error)
    }

    private struct TaskMeta {
        let bytes: Int64
        let sha256: String
        let smallBytes: Int64
        var encoded: String { "\(bytes):\(sha256):\(smallBytes)" }

        init(bytes: Int64, sha256: String, smallBytes: Int64) {
            (self.bytes, self.sha256, self.smallBytes) = (bytes, sha256, smallBytes)
        }

        init?(description: String?) {
            guard let p = description?.split(separator: ":"), p.count == 3,
                let bytes = Int64(p[0]), bytes > 0,
                p[1].count == 64, p[1].allSatisfy({ $0.isHexDigit }),
                let smallBytes = Int64(p[2]), smallBytes >= 0
            else { return nil }
            (self.bytes, self.sha256, self.smallBytes) = (bytes, String(p[1]).lowercased(), smallBytes)
        }
    }

    private enum ForegroundTransfer: Sendable {
        case license
        case auxiliary(index: Int, spec: VoiceManifestFile)
    }

    private enum ForegroundResult: Sendable {
        case license(Data)
        case auxiliary(VoiceManifestFile, RecipeFileResource)
    }

    private final class ForegroundProgressTracker: Sendable {
        private struct State {
            var receivedByIndex: [Int64]
            var totalReceived: Int64 = 0
            var highestReported: Int64 = 0
        }

        private let state: OSAllocatedUnfairLock<State>

        init(count: Int) {
            state = OSAllocatedUnfairLock(
                initialState: State(receivedByIndex: Array(repeating: 0, count: count)))
        }

        func record(index: Int, received: Int64) -> Int64 {
            state.withLock { state in
                let clamped = max(0, received)
                let updated = max(state.receivedByIndex[index], clamped)
                let delta = updated - state.receivedByIndex[index]
                state.receivedByIndex[index] = updated
                state.totalReceived += delta
                if state.totalReceived > state.highestReported {
                    state.highestReported = state.totalReceived
                }
                return state.highestReported
            }
        }
    }

    private struct State: @unchecked Sendable {
        var session: URLSession?
        var stagingDirectory: URL?
        var onEvent: (@Sendable (Event) -> Void)?
        var activeTask: URLSessionDownloadTask?
        var preparationTransport: HTTPSResourceTransport?
        var backgroundCompletionHandler: (@Sendable () -> Void)?
        var ignoredTaskIDs: Set<Int> = []
        var startAttempt = 0
        var preparing = false
        var cancelled = false
        var readyReported = false
        var failedReported = false
        var lastReportedBytes: Int64 = -1
    }

    private let sessionFactory: @Sendable (URLSessionDelegate, OperationQueue) -> URLSession
    private let metadataConfiguration: @Sendable (Bool) -> URLSessionConfiguration
    private let pendingTasks: @Sendable (URLSession) async -> [URLSessionTask]
    private let delegateQueue: OperationQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    public override convenience init() {
        self.init(sessionFactory: { delegate, queue in
            let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
            config.waitsForConnectivity = true
            return URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        })
    }

    internal init(
        sessionFactory: @escaping @Sendable (URLSessionDelegate, OperationQueue) -> URLSession,
        metadataConfiguration: @escaping @Sendable (Bool) -> URLSessionConfiguration = { allowExpensive in
            let config = URLSessionConfiguration.ephemeral
            config.allowsExpensiveNetworkAccess = allowExpensive
            return config
        },
        pendingTasks: @escaping @Sendable (URLSession) async -> [URLSessionTask] = { await $0.allTasks }
    ) {
        self.sessionFactory = sessionFactory
        self.metadataConfiguration = metadataConfiguration
        self.pendingTasks = pendingTasks
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        self.delegateQueue = queue
        super.init()
    }

    public static func isCurrentNetworkExpensive() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let resumed = OSAllocatedUnfairLock(initialState: false)
            monitor.pathUpdateHandler = { path in
                let first = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard first else { return }
                monitor.cancel()
                continuation.resume(returning: path.isExpensive)
            }
            monitor.start(queue: DispatchQueue(label: "app.songyan.ime.voice-network-check"))
        }
    }

    public func configure(stagingDirectory: URL, onEvent: @escaping @Sendable (Event) -> Void) {
        state.withLock {
            $0.stagingDirectory = stagingDirectory
            $0.onEvent = onEvent
        }
    }

    public func handleBackgroundSessionEvents(completionHandler: @escaping @Sendable () -> Void) {
        state.withLock { $0.backgroundCompletionHandler = completionHandler }
        _ = ensureSession()
    }

    public func start(
        in stagingDirectory: URL, baseURL: URL = VoiceModelDownloader.defaultBaseURL,
        allowExpensiveNetwork: Bool = false
    ) async throws {
        let transport = HTTPSResourceTransport(configuration: metadataConfiguration(allowExpensiveNetwork))
        defer { transport.invalidate() }

        let (prior, priorTransport, attempt) = state.withLock {
            state -> (URLSessionDownloadTask?, HTTPSResourceTransport?, Int) in
            let prior = state.activeTask
            if let prior { state.ignoredTaskIDs.insert(prior.taskIdentifier) }
            let priorTransport = state.preparationTransport
            state.activeTask = nil
            state.preparationTransport = transport
            state.stagingDirectory = stagingDirectory
            state.startAttempt &+= 1
            state.preparing = true
            state.cancelled = false
            state.readyReported = false
            state.failedReported = false
            state.lastReportedBytes = -1
            return (prior, priorTransport, state.startAttempt)
        }
        prior?.cancel()
        priorTransport?.invalidate()
        defer {
            state.withLock { state in
                if state.startAttempt == attempt {
                    state.preparing = false
                    state.preparationTransport = nil
                }
            }
        }

        let files = try VoiceModelDownloader.parseManifest(
            await transport.read(
                baseURL.appendingPathComponent("manifest.json"), maximumBytes: VoiceModelDownloader.maxMetadataBytes))
        let total = files.reduce(Int64(0)) { $0 + $1.bytes }
        let free = try stagingDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let free, free < total + VoiceModelDownloader.spareBytes {
            throw VoiceModelDownloader.Failure.insufficientStorage(needed: total + VoiceModelDownloader.spareBytes)
        }
        guard let largeSpec = files.first(where: { $0.name == VoicePackageFormat.acousticModel }) else {
            throw VoiceModelDownloader.Failure.invalidManifest
        }

        let auxiliaryFiles = files.filter { $0.name != VoicePackageFormat.acousticModel }
        let foregroundTransfers: [ForegroundTransfer] =
            [.license] + auxiliaryFiles.enumerated().map { .auxiliary(index: $0.offset, spec: $0.element) }
        let progressTracker = ForegroundProgressTracker(count: auxiliaryFiles.count)
        reportProgress(downloaded: 0, total: total, force: true)

        let foregroundResults: [ForegroundResult]
        do {
            foregroundResults = try await mapConcurrently(
                foregroundTransfers, maxConcurrency: transport.maxConcurrentTransfers
            ) { [self] transfer -> ForegroundResult in
                switch transfer {
                case .license:
                    let license = try await transport.read(
                        baseURL.appendingPathComponent("LICENSE"), maximumBytes: VoiceModelDownloader.maxMetadataBytes)
                    guard !license.isEmpty else { throw VoiceModelDownloader.Failure.sizeMismatch }
                    return .license(license)
                case .auxiliary(let index, let spec):
                    let asset = try await RecipeFileResource.download(
                        from: baseURL.appendingPathComponent(spec.name), directory: stagingDirectory,
                        maximumBytes: Int(spec.bytes), expectedSHA256: spec.sha256, transport: transport
                    ) { [self] received in
                        let aggregated = progressTracker.record(index: index, received: min(received, spec.bytes))
                        self.reportProgress(downloaded: aggregated, total: total)
                    }
                    guard Int64(asset.size) == spec.bytes else { throw VoiceModelDownloader.Failure.sizeMismatch }
                    if spec.name == VoicePackageFormat.editor, try !VoicePackageFormat.isSupportedEditor(asset.url) {
                        throw VoiceModelDownloader.Failure.unsupportedEditor
                    }
                    return .auxiliary(spec, asset)
                }
            }
        } catch {
            if Task.isCancelled || state.withLock({ $0.cancelled || $0.startAttempt != attempt }) {
                throw CancellationError()
            }
            throw error
        }

        try Task.checkCancellation()
        guard state.withLock({ !$0.cancelled && $0.startAttempt == attempt }) else {
            throw CancellationError()
        }

        for result in foregroundResults {
            switch result {
            case .license(let license):
                try license.write(to: stagingDirectory.appendingPathComponent("MODEL_LICENSE"), options: .atomic)
                try Data(VoiceModelDownloader.attributionNotice.utf8).write(
                    to: stagingDirectory.appendingPathComponent("NOTICE"), options: .atomic)
            case .auxiliary(let spec, let asset):
                let target = stagingDirectory.appendingPathComponent(spec.name)
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.moveItem(at: asset.url, to: target)
            }
        }

        let completed = auxiliaryFiles.reduce(Int64(0)) { $0 + $1.bytes }

        try Task.checkCancellation()
        let largeURL = baseURL.appendingPathComponent(largeSpec.name)
        try HTTPSResourceReader.validate(largeURL)
        var request = URLRequest(url: largeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.allowsExpensiveNetworkAccess = allowExpensiveNetwork

        let task = ensureSession().downloadTask(with: request)
        task.taskDescription = TaskMeta(bytes: largeSpec.bytes, sha256: largeSpec.sha256, smallBytes: completed).encoded
        guard
            state.withLock({ state -> Bool in
                guard !state.cancelled, state.startAttempt == attempt else { return false }
                state.activeTask = task
                state.preparing = false
                state.preparationTransport = nil
                return true
            })
        else {
            state.withLock { $0.ignoredTaskIDs.insert(task.taskIdentifier) }
            task.cancel()
            throw CancellationError()
        }
        reportProgress(downloaded: completed, total: total, force: true)
        task.resume()
    }

    public func reconnect() async {
        for case let task as URLSessionDownloadTask in await pendingTasks(ensureSession())
        where task.state == .running || task.state == .suspended {
            guard let meta = TaskMeta(description: task.taskDescription) else { continue }
            if state.withLock({ state -> Bool in
                guard !state.cancelled, !state.readyReported, !state.preparing,
                    !state.ignoredTaskIDs.contains(task.taskIdentifier)
                else { return false }
                state.activeTask = task
                return true
            }) {
                reportProgress(
                    downloaded: meta.smallBytes + task.countOfBytesReceived,
                    total: meta.smallBytes + meta.bytes, force: true)
            }
            return
        }
        if let finished = state.withLock({ $0.stagingDirectory })?
            .appendingPathComponent(VoicePackageFormat.acousticModel),
            FileManager.default.fileExists(atPath: finished.path)
        {
            emitReadyOnce(for: nil)
        }
    }

    public func cancel() {
        let (active, transport) = state.withLock {
            state -> (URLSessionDownloadTask?, HTTPSResourceTransport?) in
            let active = state.activeTask
            if let active { state.ignoredTaskIDs.insert(active.taskIdentifier) }
            let transport = state.preparationTransport
            state.preparationTransport = nil
            state.startAttempt &+= 1
            state.preparing = false
            (state.cancelled, state.readyReported, state.failedReported) = (true, false, false)
            state.activeTask = nil
            return (active, transport)
        }
        active?.cancel()
        transport?.invalidate()
    }

    internal func invalidate() {
        state.withLock { state -> URLSession? in
            let current = state.session
            (state.session, state.activeTask) = (nil, nil)
            return current
        }?.invalidateAndCancel()
    }

    private func ensureSession() -> URLSession {
        state.withLock { state in
            if let existing = state.session { return existing }
            let created = sessionFactory(self, delegateQueue)
            state.session = created
            return created
        }
    }

    private func reportProgress(downloaded: Int64, total: Int64, force: Bool = false) {
        let step = max(total / 200, 1)
        let handler = state.withLock { state -> (@Sendable (Event) -> Void)? in
            guard !state.cancelled, !state.readyReported else { return nil }
            if !force && downloaded < state.lastReportedBytes { return nil }
            let due =
                force || state.lastReportedBytes < 0 || downloaded >= state.lastReportedBytes + step
                || downloaded == total
            guard due else { return nil }
            state.lastReportedBytes = downloaded
            return state.onEvent
        }
        handler?(.progress(VoiceDownloadProgress(downloadedBytes: downloaded, totalBytes: total)))
    }

    private static func isCurrentTask(_ task: URLSessionTask, in state: State) -> Bool {
        guard !state.cancelled, !state.preparing, !state.ignoredTaskIDs.contains(task.taskIdentifier) else {
            return false
        }
        if let active = state.activeTask { return active === task }
        return true
    }

    private func emitReadyOnce(for task: URLSessionTask?) {
        state.withLock { state -> (@Sendable (Event) -> Void)? in
            guard !state.cancelled, !state.preparing, !state.readyReported else { return nil }
            if let task, !Self.isCurrentTask(task, in: state) { return nil }
            (state.readyReported, state.activeTask) = (true, nil)
            return state.onEvent
        }?(.readyToPromote)
    }

    private func emitFailureOnce(_ error: Error, for task: URLSessionTask) {
        state.withLock { state -> (@Sendable (Event) -> Void)? in
            guard Self.isCurrentTask(task, in: state), !state.readyReported, !state.failedReported else { return nil }
            (state.failedReported, state.activeTask) = (true, nil)
            return state.onEvent
        }?(.failed(error))
    }

    public func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard state.withLock({ Self.isCurrentTask(downloadTask, in: $0) }),
            let meta = TaskMeta(description: downloadTask.taskDescription)
        else { return }
        reportProgress(downloaded: meta.smallBytes + totalBytesWritten, total: meta.smallBytes + meta.bytes)
    }

    public func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        let (allowed, stagingDirectory) = state.withLock { state -> (Bool, URL?) in
            (Self.isCurrentTask(downloadTask, in: state) && !state.readyReported, state.stagingDirectory)
        }
        guard allowed else { return }
        guard let meta = TaskMeta(description: downloadTask.taskDescription), let stagingDirectory else {
            emitFailureOnce(VoiceModelDownloader.Failure.invalidManifest, for: downloadTask)
            return
        }
        do {
            if let responseURL = downloadTask.response?.url { try HTTPSResourceReader.validate(responseURL) }
            if let currentURL = downloadTask.currentRequest?.url { try HTTPSResourceReader.validate(currentURL) }
            guard let http = downloadTask.response as? HTTPURLResponse else { throw RecipeInstallError.http(0) }
            guard (200...299).contains(http.statusCode) else { throw RecipeInstallError.http(http.statusCode) }
            let checked = try RecipeFileResource.reference(
                at: location, maximumBytes: Int(meta.bytes), expectedSHA256: meta.sha256)
            guard Int64(checked.size) == meta.bytes else { throw VoiceModelDownloader.Failure.sizeMismatch }
            guard state.withLock({ Self.isCurrentTask(downloadTask, in: $0) && !$0.readyReported }) else { return }
            let destination = stagingDirectory.appendingPathComponent(VoicePackageFormat.acousticModel)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            reportProgress(downloaded: meta.smallBytes + meta.bytes, total: meta.smallBytes + meta.bytes, force: true)
            emitReadyOnce(for: downloadTask)
        } catch {
            emitFailureOnce(error, for: downloadTask)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let handler = state.withLock { state -> (@Sendable (Event) -> Void)? in
            guard Self.isCurrentTask(task, in: state) else { return nil }
            if state.activeTask === task { state.activeTask = nil }
            guard error != nil, !state.readyReported, !state.failedReported else { return nil }
            state.failedReported = true
            return state.onEvent
        }
        if let error { handler?(.failed(error)) }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let handler = state.withLock({ state -> (@Sendable () -> Void)? in
            let current = state.backgroundCompletionHandler
            state.backgroundCompletionHandler = nil
            return current
        }) {
            DispatchQueue.main.async { handler() }
        }
    }
}
