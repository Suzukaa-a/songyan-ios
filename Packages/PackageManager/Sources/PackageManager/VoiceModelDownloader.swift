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
        case waitingForConnectivity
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

    private struct State: @unchecked Sendable {
        var session: URLSession?
        var stagingDirectory: URL?
        var onEvent: (@Sendable (Event) -> Void)?
        var activeTask: URLSessionDownloadTask?
        var backgroundCompletionHandler: (@Sendable () -> Void)?
        var ignoredTaskIDs: Set<Int> = []
        var startAttempt = 0
        var preparing = false
        var waitingForConnectivity = false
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
            config.waitsForConnectivity = !allowExpensive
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
        let (prior, attempt) = state.withLock { state -> (URLSessionDownloadTask?, Int) in
            let prior = state.activeTask
            if let prior { state.ignoredTaskIDs.insert(prior.taskIdentifier) }
            state.activeTask = nil
            state.stagingDirectory = stagingDirectory
            state.startAttempt &+= 1
            state.preparing = true
            state.waitingForConnectivity = false
            state.cancelled = false
            state.readyReported = false
            state.failedReported = false
            state.lastReportedBytes = -1
            return (prior, state.startAttempt)
        }
        prior?.cancel()
        defer {
            state.withLock { state in
                if state.startAttempt == attempt { state.preparing = false }
            }
        }

        let transport = HTTPSResourceTransport(configuration: metadataConfiguration(allowExpensiveNetwork))
        defer { transport.invalidate() }

        let files = try VoiceModelDownloader.parseManifest(
            await transport.read(
                baseURL.appendingPathComponent("manifest.json"), maximumBytes: VoiceModelDownloader.maxMetadataBytes))
        let total = files.reduce(Int64(0)) { $0 + $1.bytes }
        let free = try stagingDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let free, free < total + VoiceModelDownloader.spareBytes {
            throw VoiceModelDownloader.Failure.insufficientStorage(needed: total + VoiceModelDownloader.spareBytes)
        }
        let license = try await transport.read(
            baseURL.appendingPathComponent("LICENSE"), maximumBytes: VoiceModelDownloader.maxMetadataBytes)
        guard !license.isEmpty else { throw VoiceModelDownloader.Failure.sizeMismatch }
        try license.write(to: stagingDirectory.appendingPathComponent("MODEL_LICENSE"), options: .atomic)
        try Data(VoiceModelDownloader.attributionNotice.utf8).write(
            to: stagingDirectory.appendingPathComponent("NOTICE"), options: .atomic)

        guard let largeSpec = files.first(where: { $0.name == VoicePackageFormat.acousticModel }) else {
            throw VoiceModelDownloader.Failure.invalidManifest
        }
        var completed: Int64 = 0
        reportProgress(downloaded: 0, total: total, force: true)
        for spec in files where spec.name != VoicePackageFormat.acousticModel {
            let base = completed
            let asset = try await RecipeFileResource.download(
                from: baseURL.appendingPathComponent(spec.name), directory: stagingDirectory,
                maximumBytes: Int(spec.bytes), expectedSHA256: spec.sha256, transport: transport
            ) { [self] received in self.reportProgress(downloaded: base + received, total: total) }
            guard Int64(asset.size) == spec.bytes else { throw VoiceModelDownloader.Failure.sizeMismatch }
            let target = stagingDirectory.appendingPathComponent(spec.name)
            try FileManager.default.moveItem(at: asset.url, to: target)
            if spec.name == VoicePackageFormat.editor, try !VoicePackageFormat.isSupportedEditor(target) {
                throw VoiceModelDownloader.Failure.unsupportedEditor
            }
            completed += spec.bytes
        }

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
        let tasks = await pendingTasks(ensureSession())
        var attached: (URLSessionDownloadTask, TaskMeta)?
        var cancelledTasks: [URLSessionDownloadTask] = []
        state.withLock { state in
            for case let task as URLSessionDownloadTask in tasks
            where task.state == .running || task.state == .suspended {
                guard let meta = TaskMeta(description: task.taskDescription) else { continue }
                if state.cancelled {
                    state.ignoredTaskIDs.insert(task.taskIdentifier)
                    cancelledTasks.append(task)
                    continue
                }
                guard attached == nil, !state.readyReported, !state.preparing,
                    !state.ignoredTaskIDs.contains(task.taskIdentifier)
                else { continue }
                state.activeTask = task
                attached = (task, meta)
            }
        }
        for task in cancelledTasks {
            task.cancel()
        }
        if let (task, meta) = attached {
            reportProgress(
                downloaded: meta.smallBytes + task.countOfBytesReceived,
                total: meta.smallBytes + meta.bytes, force: true)
            return
        }
        guard cancelledTasks.isEmpty else { return }
        if let finished = state.withLock({ $0.cancelled ? nil : $0.stagingDirectory })?
            .appendingPathComponent(VoicePackageFormat.acousticModel),
            FileManager.default.fileExists(atPath: finished.path)
        {
            emitReadyOnce(for: nil)
        }
    }

    public func cancel() {
        let (active, attempt) = state.withLock { state -> (URLSessionDownloadTask?, Int) in
            let active = state.activeTask
            if let active { state.ignoredTaskIDs.insert(active.taskIdentifier) }
            state.startAttempt &+= 1
            state.preparing = false
            state.waitingForConnectivity = false
            (state.cancelled, state.readyReported, state.failedReported) = (true, false, false)
            state.activeTask = nil
            return (active, state.startAttempt)
        }
        active?.cancel()
        Task { [weak self] in
            await self?.cancelPendingTasks(forAttempt: attempt)
        }
    }

    private func cancelPendingTasks(forAttempt attempt: Int) async {
        guard state.withLock({ $0.cancelled && $0.startAttempt == attempt }) else { return }
        let tasks = await pendingTasks(ensureSession())
        let matching = state.withLock { state -> [URLSessionDownloadTask] in
            guard state.cancelled, state.startAttempt == attempt else { return [] }
            var toCancel: [URLSessionDownloadTask] = []
            for case let task as URLSessionDownloadTask in tasks
            where task.state == .running || task.state == .suspended {
                guard TaskMeta(description: task.taskDescription) != nil else { continue }
                state.ignoredTaskIDs.insert(task.taskIdentifier)
                toCancel.append(task)
            }
            return toCancel
        }
        for task in matching {
            task.cancel()
        }
    }

    internal func invalidate() {
        state.withLock { state -> URLSession? in
            let current = state.session
            state.startAttempt &+= 1
            state.cancelled = false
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
            let resumed = state.waitingForConnectivity
            let due =
                force || resumed || state.lastReportedBytes < 0 || downloaded >= state.lastReportedBytes + step
                || downloaded == total || downloaded < state.lastReportedBytes
            guard due else { return nil }
            state.waitingForConnectivity = false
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
            state.waitingForConnectivity = false
            (state.readyReported, state.activeTask) = (true, nil)
            return state.onEvent
        }?(.readyToPromote)
    }

    private func emitFailureOnce(_ error: Error, for task: URLSessionTask) {
        state.withLock { state -> (@Sendable (Event) -> Void)? in
            guard Self.isCurrentTask(task, in: state), !state.readyReported, !state.failedReported else { return nil }
            state.waitingForConnectivity = false
            (state.failedReported, state.activeTask) = (true, nil)
            return state.onEvent
        }?(.failed(error))
    }

    public func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        let handler = state.withLock { state -> (@Sendable (Event) -> Void)? in
            guard Self.isCurrentTask(task, in: state), !state.readyReported, !state.failedReported else { return nil }
            state.waitingForConnectivity = true
            return state.onEvent
        }
        handler?(.waitingForConnectivity)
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
