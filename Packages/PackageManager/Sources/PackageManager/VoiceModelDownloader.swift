import Foundation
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

/// Manages persistent staging state for resumable voice model downloads inside `VoiceModels/staging`.
/// Only verified files are placed at the root of `directory`; in-flight metadata, temporary files,
/// and `NSURLSessionDownloadTaskResumeData` live under `.voice-staging/` and are removed before promotion.
struct VoiceDownloadStaging: Sendable {
    struct MetadataState: Codable, Sendable, Equatable {
        var baseURL: String
        var verifiedSHA256: [String: String]
        var resumeBytes: [String: Int64]

        init(baseURL: String, verifiedSHA256: [String: String] = [:], resumeBytes: [String: Int64] = [:]) {
            self.baseURL = baseURL
            self.verifiedSHA256 = verifiedSHA256
            self.resumeBytes = resumeBytes
        }
    }

    let directory: URL

    var manifestURL: URL { directory.appendingPathComponent("manifest.json") }
    var metadataDirectory: URL { directory.appendingPathComponent(".voice-staging", isDirectory: true) }
    var stateURL: URL { metadataDirectory.appendingPathComponent("state.json") }
    var resumeDirectory: URL { metadataDirectory.appendingPathComponent("resume", isDirectory: true) }
    var tempDirectory: URL { metadataDirectory.appendingPathComponent("tmp", isDirectory: true) }

    func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: resumeDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    func loadManifest() -> [VoiceManifestFile]? {
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? VoiceModelDownloader.parseManifest(data)
    }

    func saveManifest(_ data: Data, baseURL: URL) throws {
        try ensureDirectories()
        try data.write(to: manifestURL, options: .atomic)
        var state = loadState() ?? MetadataState(baseURL: baseURL.absoluteString)
        state.baseURL = baseURL.absoluteString
        try saveState(state)
    }

    func loadState() -> MetadataState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(MetadataState.self, from: data)
    }

    func saveState(_ state: MetadataState) throws {
        try ensureDirectories()
        let data = try JSONEncoder().encode(state)
        try data.write(to: stateURL, options: .atomic)
    }

    func resumeDataURL(for fileName: String) -> URL {
        resumeDirectory.appendingPathComponent("\(fileName).resume")
    }

    func loadResumeData(for fileName: String) -> Data? {
        let url = resumeDataURL(for: fileName)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return data
    }

    func saveResumeData(_ data: Data, for fileName: String, receivedBytes: Int64, baseURL: URL) throws {
        guard !data.isEmpty else { return }
        try ensureDirectories()
        try data.write(to: resumeDataURL(for: fileName), options: .atomic)
        var state = loadState() ?? MetadataState(baseURL: baseURL.absoluteString)
        state.resumeBytes[fileName] = max(receivedBytes, state.resumeBytes[fileName] ?? 0)
        try saveState(state)
    }

    func removeResumeData(for fileName: String) {
        try? FileManager.default.removeItem(at: resumeDataURL(for: fileName))
        if var state = loadState(), state.resumeBytes.removeValue(forKey: fileName) != nil {
            try? saveState(state)
        }
    }

    func markVerified(_ spec: VoiceManifestFile, baseURL: URL) throws {
        try? FileManager.default.removeItem(at: resumeDataURL(for: spec.name))
        var state = loadState() ?? MetadataState(baseURL: baseURL.absoluteString)
        state.verifiedSHA256[spec.name] = spec.sha256
        state.resumeBytes.removeValue(forKey: spec.name)
        try saveState(state)
    }

    func verifiedFileNames(
        from manifest: [VoiceManifestFile],
        verifyUnrecordedHashes: Bool,
        baseURL: URL
    ) -> Set<String> {
        let fm = FileManager.default
        var state = loadState() ?? MetadataState(baseURL: baseURL.absoluteString)
        var stateChanged = false
        var verified = Set<String>()
        for spec in manifest {
            let fileURL = directory.appendingPathComponent(spec.name)
            guard fm.fileExists(atPath: fileURL.path),
                let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                let size = attrs[.size] as? NSNumber,
                size.int64Value == spec.bytes
            else {
                continue
            }
            if state.verifiedSHA256[spec.name] == spec.sha256 {
                verified.insert(spec.name)
                continue
            }
            guard verifyUnrecordedHashes else {
                verified.insert(spec.name)
                continue
            }
            let validHash =
                (try? RecipeFileResource.reference(
                    at: fileURL, maximumBytes: Int(spec.bytes), expectedSHA256: spec.sha256)) != nil
            let validEditor =
                spec.name != VoicePackageFormat.editor
                || ((try? VoicePackageFormat.isSupportedEditor(fileURL)) ?? false)
            if validHash && validEditor {
                state.verifiedSHA256[spec.name] = spec.sha256
                state.resumeBytes.removeValue(forKey: spec.name)
                stateChanged = true
                verified.insert(spec.name)
            } else {
                try? fm.removeItem(at: fileURL)
            }
        }
        if stateChanged {
            try? saveState(state)
        }
        return verified
    }

    func hasLicenseFiles() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: directory.appendingPathComponent("MODEL_LICENSE").path)
            && fm.fileExists(atPath: directory.appendingPathComponent("NOTICE").path)
    }

    func stagedProgress(manifest: [VoiceManifestFile]? = nil) -> VoiceDownloadProgress? {
        guard let files = manifest ?? loadManifest() else { return nil }
        let total = files.reduce(Int64(0)) { $0 + $1.bytes }
        guard total > 0 else { return nil }
        let state = loadState()
        let baseURL = state.flatMap { URL(string: $0.baseURL) } ?? VoiceModelDownloader.defaultBaseURL
        let verified = verifiedFileNames(from: files, verifyUnrecordedHashes: false, baseURL: baseURL)
        var downloaded: Int64 = 0
        for spec in files {
            if verified.contains(spec.name) {
                downloaded += spec.bytes
            } else if loadResumeData(for: spec.name) != nil {
                let saved = state?.resumeBytes[spec.name] ?? 0
                downloaded += min(max(saved, 0), spec.bytes)
            }
        }
        return VoiceDownloadProgress(downloadedBytes: min(downloaded, total), totalBytes: total)
    }

    func cleanMetadataForPromotion() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: metadataDirectory.path) {
            try fm.removeItem(at: metadataDirectory)
        }
        if fm.fileExists(atPath: manifestURL.path) {
            try fm.removeItem(at: manifestURL)
        }
    }

    func discardAll() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        try fm.removeItem(at: directory)
    }
}

/// Coordinates resumable background `URLSession` voice model downloads using a session-level
/// `URLSessionDownloadDelegate`. Host App only; never invoke from the keyboard extension.
public final class VoiceModelDownloadCoordinator: Sendable {
    public static let backgroundSessionIdentifier = "app.songyan.ime.voice-model-download"
    public static let shared = VoiceModelDownloadCoordinator()

    public enum Event: Sendable {
        case progress(VoiceDownloadProgress)
        case readyToPromote
        case paused(VoiceDownloadProgress)
        case cancelled(discarded: Bool)
        case failed(Error)
    }

    public static func backgroundConfiguration(
        identifier: String = backgroundSessionIdentifier
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        return configuration
    }

    private struct State {
        var session: URLSession?
        var delegate: SessionDelegate?
        var stagingDirectory: URL?
        var baseURL: URL = VoiceModelDownloader.defaultBaseURL
        var onEvent: (@Sendable (Event) -> Void)?
        var backgroundCompletionHandler: (@Sendable () -> Void)?
        var manifest: [VoiceManifestFile] = []
        var verifiedBytes: Int64 = 0
        var totalBytes: Int64 = 0
        var lastReportedBytes: Int64 = -1
        var activeTask: URLSessionDownloadTask?
        var activeSpec: VoiceManifestFile?
        var activeStartedFromResumeData = false
        var activeLastReceivedBytes: Int64 = 0
        var taskProblem: String?
        var downloadedFiles: [Int: URL] = [:]
        var prepareTask: Task<Void, Never>?
        var preparing = false
        var pausing = false
        var discarding = false
    }

    private let makeSessionConfiguration: @Sendable () -> URLSessionConfiguration
    private let makeMetadataConfiguration: @Sendable () -> URLSessionConfiguration
    private let sessionIdentifier: String
    private let delegateQueue: OperationQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    public convenience init() {
        self.init(
            sessionIdentifier: Self.backgroundSessionIdentifier,
            makeSessionConfiguration: { Self.backgroundConfiguration() },
            makeMetadataConfiguration: { .ephemeral })
    }

    internal init(
        sessionIdentifier: String = VoiceModelDownloadCoordinator.backgroundSessionIdentifier,
        makeSessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration,
        makeMetadataConfiguration: @escaping @Sendable () -> URLSessionConfiguration
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.makeSessionConfiguration = makeSessionConfiguration
        self.makeMetadataConfiguration = makeMetadataConfiguration
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        self.delegateQueue = queue
    }

    /// Reads any resumable staged progress on disk without starting a network session.
    public static func stagedProgress(in stagingDirectory: URL) -> VoiceDownloadProgress? {
        VoiceDownloadStaging(directory: stagingDirectory).stagedProgress()
    }

    /// Configures the staging directory and event callback, instantiating the background session
    /// so pending tasks from an earlier launch reconnect immediately.
    public func configure(
        stagingDirectory: URL,
        baseURL: URL = VoiceModelDownloader.defaultBaseURL,
        onEvent: @escaping @Sendable (Event) -> Void
    ) {
        state.withLock {
            $0.stagingDirectory = stagingDirectory
            $0.baseURL = baseURL
            $0.onEvent = onEvent
        }
        _ = ensureSession()
    }

    /// Stores the system background URLSession completion handler and ensures the session is active.
    public func handleBackgroundSessionEvents(
        identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        guard identifier == sessionIdentifier else {
            DispatchQueue.main.async { completionHandler() }
            return
        }
        state.withLock { $0.backgroundCompletionHandler = completionHandler }
        _ = ensureSession()
    }

    /// Reconnects any in-flight background download task after app launch, or reports staged progress.
    public func reconnectPendingTasks() async {
        let session = ensureSession()
        let tasks = await session.allTasks
        let stagingDirectory = state.withLock { $0.stagingDirectory }
        guard let stagingDirectory else { return }
        let staging = VoiceDownloadStaging(directory: stagingDirectory)
        let baseURL = state.withLock { $0.baseURL }

        if let downloadTask = tasks.compactMap({ $0 as? URLSessionDownloadTask }).first(where: {
            $0.state == .running || $0.state == .suspended
        }), let manifest = staging.loadManifest() {
            let taskName = downloadTask.taskDescription ?? downloadTask.originalRequest?.url?.lastPathComponent
            let spec = manifest.first { $0.name == taskName }
            let verified = staging.verifiedFileNames(
                from: manifest, verifyUnrecordedHashes: false, baseURL: baseURL)
            let verifiedBytes = manifest.filter { verified.contains($0.name) }.reduce(Int64(0)) { $0 + $1.bytes }
            let total = manifest.reduce(Int64(0)) { $0 + $1.bytes }
            let received = max(downloadTask.countOfBytesReceived, 0)
            state.withLock {
                $0.manifest = manifest
                $0.verifiedBytes = verifiedBytes
                $0.totalBytes = total
                $0.activeTask = downloadTask
                $0.activeSpec = spec
                $0.activeLastReceivedBytes = received
                $0.pausing = false
                $0.discarding = false
            }
            let current = min(verifiedBytes + received, total)
            emit(.progress(VoiceDownloadProgress(downloadedBytes: current, totalBytes: total)))
            return
        }

        guard let manifest = staging.loadManifest() else { return }
        let verified = staging.verifiedFileNames(from: manifest, verifyUnrecordedHashes: false, baseURL: baseURL)
        if verified.count == manifest.count && staging.hasLicenseFiles() {
            do {
                try staging.cleanMetadataForPromotion()
                emit(.readyToPromote)
            } catch {
                emit(.failed(error))
            }
        } else if let progress = staging.stagedProgress(manifest: manifest) {
            emit(.paused(progress))
        }
    }

    /// Starts a new download or resumes an interrupted one using persisted staging files and resume data.
    public func startOrResume(
        in stagingDirectory: URL,
        baseURL: URL = VoiceModelDownloader.defaultBaseURL
    ) {
        let shouldStart = state.withLock { state -> Bool in
            state.stagingDirectory = stagingDirectory
            state.baseURL = baseURL
            if state.preparing || state.activeTask != nil {
                return false
            }
            state.preparing = true
            state.pausing = false
            state.discarding = false
            state.taskProblem = nil
            return true
        }
        guard shouldStart else { return }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.prepareAndStart(in: stagingDirectory, baseURL: baseURL)
        }
        state.withLock { $0.prepareTask = task }
    }

    /// Pauses an active transfer by producing resume data and preserving all staged files.
    public func pause() {
        let (activeTask, activeSpec, prepareTask, stagingDirectory, baseURL, lastReceived) = state.withLock { state in
            state.pausing = true
            let info = (
                state.activeTask, state.activeSpec, state.prepareTask, state.stagingDirectory, state.baseURL,
                state.activeLastReceivedBytes
            )
            state.prepareTask = nil
            state.preparing = false
            return info
        }
        prepareTask?.cancel()
        if let activeTask {
            activeTask.cancel { [weak self] resumeData in
                guard let self, let resumeData, !resumeData.isEmpty, let stagingDirectory, let activeSpec else {
                    return
                }
                let staging = VoiceDownloadStaging(directory: stagingDirectory)
                try? staging.saveResumeData(
                    resumeData, for: activeSpec.name, receivedBytes: lastReceived, baseURL: baseURL)
            }
        } else if let stagingDirectory, let progress = Self.stagedProgress(in: stagingDirectory) {
            emit(.paused(progress))
        }
    }

    /// Cancels the active transfer. Pass `discardStaging: true` to delete partial staged files.
    public func cancel(discardStaging: Bool) {
        guard discardStaging else {
            pause()
            return
        }
        let (activeTask, prepareTask, stagingDirectory) = state.withLock { state in
            state.discarding = true
            state.pausing = false
            let info = (state.activeTask, state.prepareTask, state.stagingDirectory)
            state.activeTask = nil
            state.activeSpec = nil
            state.prepareTask = nil
            state.preparing = false
            state.downloadedFiles.removeAll()
            return info
        }
        prepareTask?.cancel()
        activeTask?.cancel()
        if let stagingDirectory {
            try? VoiceDownloadStaging(directory: stagingDirectory).discardAll()
        }
        emit(.cancelled(discarded: true))
    }

    /// Releases the underlying `URLSession` (for test teardown and one-shot calls).
    internal func invalidate() {
        let session = state.withLock { state -> URLSession? in
            let session = state.session
            state.session = nil
            state.delegate = nil
            state.activeTask = nil
            state.prepareTask?.cancel()
            state.prepareTask = nil
            return session
        }
        session?.invalidateAndCancel()
    }

    /// Runs a download to completion as an async throwing call (used by `VoiceModelDownloader.download` and tests).
    internal func runToCompletion(
        in stagingDirectory: URL,
        baseURL: URL = VoiceModelDownloader.defaultBaseURL,
        onProgress: @escaping @Sendable (VoiceDownloadProgress) -> Void
    ) async throws {
        let box = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: nil)
        try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    box.withLock { $0 = continuation }
                    self.configure(stagingDirectory: stagingDirectory, baseURL: baseURL) { event in
                        switch event {
                        case .progress(let progress):
                            onProgress(progress)
                        case .readyToPromote:
                            box.withLock { cont in
                                let current = cont
                                cont = nil
                                return current
                            }?.resume()
                        case .paused, .cancelled:
                            box.withLock { cont in
                                let current = cont
                                cont = nil
                                return current
                            }?.resume(throwing: CancellationError())
                        case .failed(let error):
                            box.withLock { cont in
                                let current = cont
                                cont = nil
                                return current
                            }?.resume(throwing: error)
                        }
                    }
                    self.startOrResume(in: stagingDirectory, baseURL: baseURL)
                }
            },
            onCancel: {
                self.pause()
            })
    }

    // MARK: - Internal transfer flow

    private func ensureSession() -> URLSession {
        state.withLock { state in
            if let existing = state.session { return existing }
            let delegate = SessionDelegate(owner: self)
            let session = URLSession(
                configuration: makeSessionConfiguration(), delegate: delegate, delegateQueue: delegateQueue)
            state.delegate = delegate
            state.session = session
            return session
        }
    }

    private func emit(_ event: Event) {
        let handler = state.withLock { $0.onEvent }
        handler?(event)
    }

    private func prepareAndStart(in stagingDirectory: URL, baseURL: URL) async {
        let staging = VoiceDownloadStaging(directory: stagingDirectory)
        let transport = HTTPSResourceTransport(configuration: makeMetadataConfiguration())
        defer { transport.invalidate() }

        do {
            try staging.ensureDirectories()
            let manifest: [VoiceManifestFile]
            if let existing = staging.loadManifest() {
                manifest = existing
            } else {
                let rawManifest = try await transport.read(
                    baseURL.appendingPathComponent("manifest.json"),
                    maximumBytes: VoiceModelDownloader.maxMetadataBytes)
                manifest = try VoiceModelDownloader.parseManifest(rawManifest)
                try staging.saveManifest(rawManifest, baseURL: baseURL)
            }

            try Task.checkCancellation()
            let verified = staging.verifiedFileNames(
                from: manifest, verifyUnrecordedHashes: true, baseURL: baseURL)
            let total = manifest.reduce(Int64(0)) { $0 + $1.bytes }
            let verifiedBytes = manifest.filter { verified.contains($0.name) }.reduce(Int64(0)) { $0 + $1.bytes }
            let remaining = max(total - verifiedBytes, 0)

            let free = try stagingDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
            if let free, free < remaining + VoiceModelDownloader.spareBytes {
                throw VoiceModelDownloader.Failure.insufficientStorage(
                    needed: remaining + VoiceModelDownloader.spareBytes)
            }

            if !staging.hasLicenseFiles() {
                let license = try await transport.read(
                    baseURL.appendingPathComponent("LICENSE"),
                    maximumBytes: VoiceModelDownloader.maxMetadataBytes)
                guard !license.isEmpty else { throw VoiceModelDownloader.Failure.sizeMismatch }
                try license.write(to: stagingDirectory.appendingPathComponent("MODEL_LICENSE"), options: .atomic)
                try Data(VoiceModelDownloader.attributionNotice.utf8).write(
                    to: stagingDirectory.appendingPathComponent("NOTICE"), options: .atomic)
            }

            try Task.checkCancellation()
            let aborted = state.withLock { state -> Bool in
                state.preparing = false
                state.prepareTask = nil
                guard !state.pausing && !state.discarding else { return true }
                state.manifest = manifest
                state.verifiedBytes = verifiedBytes
                state.totalBytes = total
                state.lastReportedBytes = -1
                return false
            }
            guard !aborted else { return }

            try enqueueNextFile(manifest: manifest, staging: staging, baseURL: baseURL)
        } catch is CancellationError {
            state.withLock {
                $0.preparing = false
                $0.prepareTask = nil
            }
        } catch {
            state.withLock {
                $0.preparing = false
                $0.prepareTask = nil
            }
            emit(.failed(error))
        }
    }

    private func enqueueNextFile(
        manifest: [VoiceManifestFile],
        staging: VoiceDownloadStaging,
        baseURL: URL,
        forceFreshForFile: String? = nil
    ) throws {
        let verified = staging.verifiedFileNames(
            from: manifest, verifyUnrecordedHashes: false, baseURL: baseURL)
        let total = manifest.reduce(Int64(0)) { $0 + $1.bytes }
        let verifiedBytes = manifest.filter { verified.contains($0.name) }.reduce(Int64(0)) { $0 + $1.bytes }

        guard let next = manifest.first(where: { !verified.contains($0.name) }) else {
            state.withLock {
                $0.verifiedBytes = total
                $0.activeTask = nil
                $0.activeSpec = nil
            }
            emit(.progress(VoiceDownloadProgress(downloadedBytes: total, totalBytes: total)))
            try staging.cleanMetadataForPromotion()
            emit(.readyToPromote)
            return
        }

        let fileURL = baseURL.appendingPathComponent(next.name)
        try HTTPSResourceReader.validate(fileURL)
        let session = ensureSession()
        let resumeData = forceFreshForFile == next.name ? nil : staging.loadResumeData(for: next.name)
        let task: URLSessionDownloadTask
        if let resumeData {
            task = session.downloadTask(withResumeData: resumeData)
        } else {
            let request = URLRequest(
                url: fileURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            task = session.downloadTask(with: request)
        }
        task.taskDescription = next.name

        let savedBytes = resumeData != nil ? (staging.loadState()?.resumeBytes[next.name] ?? 0) : 0
        state.withLock {
            $0.manifest = manifest
            $0.verifiedBytes = verifiedBytes
            $0.totalBytes = total
            $0.activeTask = task
            $0.activeSpec = next
            $0.activeStartedFromResumeData = (resumeData != nil)
            $0.activeLastReceivedBytes = savedBytes
            $0.taskProblem = nil
            $0.pausing = false
            $0.discarding = false
        }
        reportProgress(downloadedBytes: min(verifiedBytes + savedBytes, total), totalBytes: total, force: true)
        task.resume()
    }

    private func reportProgress(downloadedBytes: Int64, totalBytes: Int64, force: Bool = false) {
        let step = max(totalBytes / 200, 1)
        let due = state.withLock { state -> Bool in
            if force || state.lastReportedBytes < 0 || downloadedBytes >= state.lastReportedBytes + step
                || downloadedBytes == totalBytes || downloadedBytes < state.lastReportedBytes
            {
                state.lastReportedBytes = downloadedBytes
                return true
            }
            return false
        }
        if due {
            emit(.progress(VoiceDownloadProgress(downloadedBytes: downloadedBytes, totalBytes: totalBytes)))
        }
    }

    // MARK: - Delegate event handlers (invoked on serial delegateQueue)

    fileprivate func handleRedirect(
        task: URLSessionTask,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, (try? HTTPSResourceReader.validate(url)) != nil else {
            state.withLock {
                if $0.taskProblem == nil {
                    $0.taskProblem = PackageText.string("download.error.unsafeRedirect")
                }
            }
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    fileprivate func handleWriteData(
        downloadTask: URLSessionDownloadTask,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let info = state.withLock { state -> (spec: VoiceManifestFile?, verified: Int64, total: Int64) in
            let spec = state.activeSpec ?? state.manifest.first { $0.name == downloadTask.taskDescription }
            state.activeLastReceivedBytes = max(totalBytesWritten, 0)
            return (spec, state.verifiedBytes, state.totalBytes)
        }
        if let spec = info.spec,
            totalBytesWritten > spec.bytes || totalBytesExpectedToWrite > spec.bytes
        {
            state.withLock {
                if $0.taskProblem == nil {
                    $0.taskProblem = PackageText.string("download.error.tooLarge")
                }
            }
            downloadTask.cancel()
            return
        }
        if info.total > 0 {
            let current = min(info.verified + max(totalBytesWritten, 0), info.total)
            reportProgress(downloadedBytes: current, totalBytes: info.total)
        }
    }

    fileprivate func handleFinishDownloading(downloadTask: URLSessionDownloadTask, location: URL) {
        let stagingDirectory = state.withLock { $0.stagingDirectory }
        guard let stagingDirectory else { return }
        let staging = VoiceDownloadStaging(directory: stagingDirectory)
        do {
            try staging.ensureDirectories()
            let destination = staging.tempDirectory.appendingPathComponent(UUID().uuidString + ".part")
            try FileManager.default.moveItem(at: location, to: destination)
            state.withLock { $0.downloadedFiles[downloadTask.taskIdentifier] = destination }
        } catch {
            state.withLock {
                if $0.taskProblem == nil {
                    $0.taskProblem = PackageText.format("download.error.saveFailed", error.localizedDescription)
                }
            }
        }
    }

    fileprivate func handleComplete(task: URLSessionTask, error: Error?) {
        let snapshot = state.withLock { state in
            let downloaded = state.downloadedFiles.removeValue(forKey: task.taskIdentifier)
            let isCurrent = state.activeTask?.taskIdentifier == task.taskIdentifier
            let spec =
                (isCurrent ? state.activeSpec : nil)
                ?? state.manifest.first { $0.name == task.taskDescription }
            let result = (
                downloaded: downloaded,
                spec: spec,
                manifest: state.manifest,
                stagingDirectory: state.stagingDirectory,
                baseURL: state.baseURL,
                problem: state.taskProblem,
                pausing: state.pausing,
                discarding: state.discarding,
                startedFromResumeData: state.activeStartedFromResumeData,
                lastReceived: state.activeLastReceivedBytes
            )
            if isCurrent {
                state.activeTask = nil
                state.activeSpec = nil
                state.taskProblem = nil
            }
            return result
        }

        defer {
            if let downloaded = snapshot.downloaded {
                try? FileManager.default.removeItem(at: downloaded)
            }
        }

        guard let stagingDirectory = snapshot.stagingDirectory else { return }
        let staging = VoiceDownloadStaging(directory: stagingDirectory)

        if snapshot.discarding {
            return
        }

        if snapshot.pausing {
            if let nsError = error as NSError?,
                let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                !resumeData.isEmpty,
                let spec = snapshot.spec
            {
                try? staging.saveResumeData(
                    resumeData, for: spec.name, receivedBytes: snapshot.lastReceived, baseURL: snapshot.baseURL)
            }
            if let progress = staging.stagedProgress() {
                emit(.paused(progress))
            } else {
                emit(.cancelled(discarded: false))
            }
            return
        }

        let manifest = snapshot.manifest.isEmpty ? (staging.loadManifest() ?? []) : snapshot.manifest
        let spec =
            snapshot.spec
            ?? manifest.first {
                $0.name == (task.taskDescription ?? task.originalRequest?.url?.lastPathComponent)
            }

        if let problem = snapshot.problem {
            if let spec { staging.removeResumeData(for: spec.name) }
            emit(.failed(RecipeInstallError.invalidResource(problem)))
            return
        }

        if let error {
            let nsError = error as NSError
            if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                !resumeData.isEmpty,
                let spec
            {
                try? staging.saveResumeData(
                    resumeData, for: spec.name, receivedBytes: snapshot.lastReceived, baseURL: snapshot.baseURL)
                emit(.failed(error))
                return
            }
            if snapshot.startedFromResumeData, let spec, !manifest.isEmpty {
                staging.removeResumeData(for: spec.name)
                do {
                    try enqueueNextFile(
                        manifest: manifest, staging: staging, baseURL: snapshot.baseURL,
                        forceFreshForFile: spec.name)
                    return
                } catch {
                    emit(.failed(error))
                    return
                }
            }
            emit(.failed(error))
            return
        }

        guard let spec, let downloaded = snapshot.downloaded else {
            emit(.failed(RecipeInstallError.invalidResource(PackageText.string("download.error.incomplete"))))
            return
        }

        do {
            guard let http = task.response as? HTTPURLResponse else {
                throw RecipeInstallError.http(0)
            }
            if let responseURL = http.url {
                try HTTPSResourceReader.validate(responseURL)
            } else {
                throw RecipeInstallError.invalidResource(PackageText.string("download.error.unsafeRedirect"))
            }
            if let currentURL = task.currentRequest?.url {
                try HTTPSResourceReader.validate(currentURL)
            }
            guard (200...299).contains(http.statusCode) else {
                if snapshot.startedFromResumeData && (http.statusCode == 416 || http.statusCode == 412) {
                    staging.removeResumeData(for: spec.name)
                    try enqueueNextFile(
                        manifest: manifest, staging: staging, baseURL: snapshot.baseURL,
                        forceFreshForFile: spec.name)
                    return
                }
                throw RecipeInstallError.http(http.statusCode)
            }

            let checked = try RecipeFileResource.reference(
                at: downloaded, maximumBytes: Int(spec.bytes), expectedSHA256: spec.sha256)
            guard Int64(checked.size) == spec.bytes else {
                throw VoiceModelDownloader.Failure.sizeMismatch
            }
            if spec.name == VoicePackageFormat.editor, try !VoicePackageFormat.isSupportedEditor(downloaded) {
                throw VoiceModelDownloader.Failure.unsupportedEditor
            }

            let target = stagingDirectory.appendingPathComponent(spec.name)
            let fm = FileManager.default
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: downloaded, to: target)
            try staging.markVerified(spec, baseURL: snapshot.baseURL)

            try enqueueNextFile(manifest: manifest, staging: staging, baseURL: snapshot.baseURL)
        } catch {
            staging.removeResumeData(for: spec.name)
            emit(.failed(error))
        }
    }

    fileprivate func handleFinishBackgroundEvents() {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            let handler = state.backgroundCompletionHandler
            state.backgroundCompletionHandler = nil
            return handler
        }
        if let handler {
            DispatchQueue.main.async { handler() }
        }
    }

    /// Session-level delegate required for iOS background `URLSession` transfers.
    private final class SessionDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
        private let ownerBox: OSAllocatedUnfairLock<WeakOwner>

        private struct WeakOwner: Sendable {
            weak var coordinator: VoiceModelDownloadCoordinator?
        }

        init(owner: VoiceModelDownloadCoordinator) {
            self.ownerBox = OSAllocatedUnfairLock(initialState: WeakOwner(coordinator: owner))
        }

        private var owner: VoiceModelDownloadCoordinator? {
            ownerBox.withLock { $0.coordinator }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let owner else {
                completionHandler(nil)
                return
            }
            owner.handleRedirect(task: task, newRequest: request, completionHandler: completionHandler)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            owner?.handleWriteData(
                downloadTask: downloadTask,
                totalBytesWritten: totalBytesWritten,
                totalBytesExpectedToWrite: totalBytesExpectedToWrite)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            owner?.handleFinishDownloading(downloadTask: downloadTask, location: location)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.handleComplete(task: task, error: error)
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            owner?.handleFinishBackgroundEvents()
        }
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

    /// Downloads the files listed in `manifest.json` into `directory` via `VoiceModelDownloadCoordinator`
    /// with persistent staging, HTTPS-only redirect guards, and SHA-256 verification.
    /// Host App only; never call from the keyboard extension.
    public static func download(
        into directory: URL,
        baseURL: URL = defaultBaseURL,
        onProgress: @escaping @Sendable (VoiceDownloadProgress) -> Void
    ) async throws {
        let coordinator = VoiceModelDownloadCoordinator(
            makeSessionConfiguration: { .ephemeral },
            makeMetadataConfiguration: { .ephemeral })
        defer { coordinator.invalidate() }
        try await coordinator.runToCompletion(in: directory, baseURL: baseURL, onProgress: onProgress)
    }
}
