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

/// Manages staging files inside `VoiceModels/staging`.
/// Verified model files, `MODEL_LICENSE`, and `NOTICE` live at `directory` root; staging metadata
/// and `mandarin.syad` resume data live under `.voice-staging/` until `VoiceStore.promoteStaging()`
/// removes `.voice-staging/` after promotion succeeds.
struct VoiceDownloadStaging: Sendable {
    let directory: URL

    var metadataDirectory: URL { directory.appendingPathComponent(".voice-staging", isDirectory: true) }
    var manifestURL: URL { metadataDirectory.appendingPathComponent("manifest.json") }
    var resumeDataURL: URL {
        metadataDirectory.appendingPathComponent("\(VoicePackageFormat.acousticModel).resume")
    }
    var allowExpensiveMarkerURL: URL { metadataDirectory.appendingPathComponent("allow-expensive") }
    var tempDirectory: URL { metadataDirectory.appendingPathComponent("tmp", isDirectory: true) }

    func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    func discardContents() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) {
            for item in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try fm.removeItem(at: item)
            }
        }
        try ensureDirectories()
    }

    func discardAll() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        try fm.removeItem(at: directory)
    }

    func loadManifest() -> [VoiceManifestFile]? {
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? VoiceModelDownloader.parseManifest(data)
    }

    var allowsExpensiveNetwork: Bool {
        FileManager.default.fileExists(atPath: allowExpensiveMarkerURL.path)
    }

    func saveManifest(_ data: Data, allowExpensiveNetwork: Bool) throws {
        try ensureDirectories()
        try data.write(to: manifestURL, options: .atomic)
        let fm = FileManager.default
        if allowExpensiveNetwork {
            try Data().write(to: allowExpensiveMarkerURL, options: .atomic)
        } else if fm.fileExists(atPath: allowExpensiveMarkerURL.path) {
            try fm.removeItem(at: allowExpensiveMarkerURL)
        }
    }

    func loadResumeData() -> Data? {
        guard let data = try? Data(contentsOf: resumeDataURL), !data.isEmpty else { return nil }
        return data
    }

    func saveResumeData(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try ensureDirectories()
        try data.write(to: resumeDataURL, options: .atomic)
    }

    func removeResumeData() {
        try? FileManager.default.removeItem(at: resumeDataURL)
    }

    /// Reads resumed byte count directly from `NSURLSessionDownloadTaskResumeData` so progress
    /// remains accurate after a cold relaunch when in-memory counters start at 0.
    static func resumeBytes(from resumeData: Data, fallback: Int64 = 0) -> Int64 {
        if let plist = try? PropertyListSerialization.propertyList(from: resumeData, format: nil) as? [String: Any],
            let number = plist["NSURLSessionResumeBytesReceived"] as? NSNumber,
            number.int64Value > 0
        {
            return number.int64Value
        }
        return max(fallback, 0)
    }

    func hasMatchingSize(_ spec: VoiceManifestFile) -> Bool {
        let url = directory.appendingPathComponent(spec.name)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = attrs[.size] as? NSNumber
        else { return false }
        return size.int64Value == spec.bytes
    }

    func isVerified(_ spec: VoiceManifestFile) -> Bool {
        guard hasMatchingSize(spec) else { return false }
        let url = directory.appendingPathComponent(spec.name)
        let validHash =
            (try? RecipeFileResource.reference(
                at: url, maximumBytes: Int(spec.bytes), expectedSHA256: spec.sha256)) != nil
        let validEditor =
            spec.name != VoicePackageFormat.editor
            || ((try? VoicePackageFormat.isSupportedEditor(url)) ?? false)
        if validHash && validEditor {
            return true
        }
        try? FileManager.default.removeItem(at: url)
        return false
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
        var downloaded: Int64 = 0
        for spec in files {
            if hasMatchingSize(spec) {
                downloaded += spec.bytes
            } else if spec.name == VoicePackageFormat.acousticModel, let resumeData = loadResumeData() {
                downloaded += min(Self.resumeBytes(from: resumeData), spec.bytes)
            }
        }
        return VoiceDownloadProgress(downloadedBytes: min(downloaded, total), totalBytes: total)
    }
}

/// Coordinates voice model downloads: manifest, license, and small files download in the foreground
/// via `HTTPSResourceTransport` / `RecipeFileResource.download`, while only the 682 MB
/// `mandarin.syad` runs on a background `URLSession` with persisted resume data.
/// Host App only; never invoke from the keyboard extension.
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
        var smallFilesBytes: Int64 = 0
        var totalBytes: Int64 = 0
        var lastReportedBytes: Int64 = -1
        var activeTask: URLSessionDownloadTask?
        var activeStartedFromResumeData = false
        var activeAllowExpensiveNetwork = false
        var taskProblem: String?
        var downloadedFile: URL?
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

    public static func stagedProgress(in stagingDirectory: URL) -> VoiceDownloadProgress? {
        VoiceDownloadStaging(directory: stagingDirectory).stagedProgress()
    }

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

    /// Reconnects an in-flight `mandarin.syad` background task after relaunch, promotes if all
    /// staged files are already complete, or reports paused progress on disk.
    public func reconnectPendingTasks() async {
        let session = ensureSession()
        let tasks = await session.allTasks
        guard let stagingDirectory = state.withLock({ $0.stagingDirectory }) else { return }
        let staging = VoiceDownloadStaging(directory: stagingDirectory)
        guard let manifest = staging.loadManifest() else { return }
        let total = manifest.reduce(Int64(0)) { $0 + $1.bytes }
        let smallBytes = manifest
            .filter { $0.name != VoicePackageFormat.acousticModel && staging.hasMatchingSize($0) }
            .reduce(Int64(0)) { $0 + $1.bytes }

        if let downloadTask = tasks.compactMap({ $0 as? URLSessionDownloadTask }).first(where: {
            $0.state == .running || $0.state == .suspended
        }) {
            let resumeSaved = staging.loadResumeData().map { VoiceDownloadStaging.resumeBytes(from: $0) } ?? 0
            let received = max(downloadTask.countOfBytesReceived, resumeSaved)
            state.withLock {
                $0.manifest = manifest
                $0.smallFilesBytes = smallBytes
                $0.totalBytes = total
                $0.activeTask = downloadTask
                $0.activeAllowExpensiveNetwork = staging.allowsExpensiveNetwork
                $0.pausing = false
                $0.discarding = false
            }
            let current = min(smallBytes + received, total)
            emit(.progress(VoiceDownloadProgress(downloadedBytes: current, totalBytes: total)))
            return
        }

        if manifest.allSatisfy({ staging.hasMatchingSize($0) }) && staging.hasLicenseFiles() {
            emit(.readyToPromote)
        } else if let progress = staging.stagedProgress(manifest: manifest) {
            emit(.paused(progress))
        }
    }

    /// Starts or resumes a download. Always fetches `manifest.json` and discards staging if the
    /// upstream model changed. Disallows expensive networks unless `allowExpensiveNetwork` is true.
    public func startOrResume(
        in stagingDirectory: URL,
        baseURL: URL = VoiceModelDownloader.defaultBaseURL,
        allowExpensiveNetwork: Bool = false
    ) {
        let shouldStart = state.withLock { state -> Bool in
            state.stagingDirectory = stagingDirectory
            state.baseURL = baseURL
            guard !state.preparing && state.activeTask == nil else { return false }
            state.preparing = true
            state.pausing = false
            state.discarding = false
            state.taskProblem = nil
            return true
        }
        guard shouldStart else { return }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.prepareAndStart(
                in: stagingDirectory, baseURL: baseURL, allowExpensiveNetwork: allowExpensiveNetwork)
        }
        state.withLock { $0.prepareTask = task }
    }

    /// Pauses an active transfer, preserving staged files and `mandarin.syad` resume data.
    public func pause() {
        let snapshot = state.withLock { state -> (Bool, URLSessionDownloadTask?, Task<Void, Never>?, URL?) in
            guard state.preparing || state.activeTask != nil else { return (false, nil, nil, nil) }
            state.pausing = true
            let info = (true, state.activeTask, state.prepareTask, state.stagingDirectory)
            state.prepareTask = nil
            state.preparing = false
            return info
        }
        guard snapshot.0 else { return }
        snapshot.2?.cancel()
        if let activeTask = snapshot.1 {
            let stagingDirectory = snapshot.3
            activeTask.cancel { resumeData in
                guard let resumeData, !resumeData.isEmpty, let stagingDirectory else { return }
                try? VoiceDownloadStaging(directory: stagingDirectory).saveResumeData(resumeData)
            }
        } else if let stagingDirectory = snapshot.3,
            let progress = Self.stagedProgress(in: stagingDirectory),
            progress.totalBytes > 0
        {
            emit(.paused(progress))
        } else {
            emit(.cancelled(discarded: false))
        }
    }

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
            state.prepareTask = nil
            state.preparing = false
            state.downloadedFile = nil
            return info
        }
        prepareTask?.cancel()
        activeTask?.cancel()
        if let stagingDirectory {
            try? VoiceDownloadStaging(directory: stagingDirectory).discardAll()
        }
        emit(.cancelled(discarded: true))
    }

    internal func invalidate() {
        let session = state.withLock { state -> URLSession? in
            let session = state.session
            state.session = nil
            state.delegate = nil
            state.activeTask = nil
            state.prepareTask?.cancel()
            state.prepareTask = nil
            state.preparing = false
            return session
        }
        session?.invalidateAndCancel()
    }

    /// Resets in-memory state while keeping the underlying `URLSession` alive for relaunch tests.
    internal func simulateRelaunchResetForTesting() {
        state.withLock {
            $0.manifest = []
            $0.smallFilesBytes = 0
            $0.totalBytes = 0
            $0.lastReportedBytes = -1
            $0.activeTask = nil
            $0.activeStartedFromResumeData = false
            $0.taskProblem = nil
            $0.preparing = false
            $0.pausing = false
            $0.discarding = false
        }
    }

    // MARK: - Transfer flow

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

    private func prepareAndStart(in stagingDirectory: URL, baseURL: URL, allowExpensiveNetwork: Bool) async {
        let staging = VoiceDownloadStaging(directory: stagingDirectory)
        let metadataConfig = makeMetadataConfiguration()
        metadataConfig.allowsExpensiveNetworkAccess = allowExpensiveNetwork
        let transport = HTTPSResourceTransport(configuration: metadataConfig)
        defer { transport.invalidate() }

        do {
            try staging.ensureDirectories()
            let rawManifest = try await transport.read(
                baseURL.appendingPathComponent("manifest.json"),
                maximumBytes: VoiceModelDownloader.maxMetadataBytes)
            let manifest = try VoiceModelDownloader.parseManifest(rawManifest)
            try Task.checkCancellation()

            let previousManifest = staging.loadManifest()
            let previousAllowExpensive = staging.allowsExpensiveNetwork
            if previousManifest != manifest {
                try staging.discardContents()
            }
            try staging.saveManifest(rawManifest, allowExpensiveNetwork: allowExpensiveNetwork)

            let total = manifest.reduce(Int64(0)) { $0 + $1.bytes }
            let smallFiles = manifest.filter { $0.name != VoicePackageFormat.acousticModel }
            let largeSpec = manifest.first { $0.name == VoicePackageFormat.acousticModel }
            let verifiedSmall = Set(smallFiles.filter { staging.isVerified($0) }.map(\.name))
            let largeAlreadyVerified = largeSpec.map { staging.isVerified($0) } ?? true

            var completedBytes = smallFiles
                .filter { verifiedSmall.contains($0.name) }
                .reduce(Int64(0)) { $0 + $1.bytes }
            let remaining = max(total - completedBytes - (largeAlreadyVerified ? (largeSpec?.bytes ?? 0) : 0), 0)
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

            reportProgress(downloadedBytes: completedBytes, totalBytes: total, force: true)
            for spec in smallFiles where !verifiedSmall.contains(spec.name) {
                try Task.checkCancellation()
                let base = completedBytes
                let asset = try await RecipeFileResource.download(
                    from: baseURL.appendingPathComponent(spec.name),
                    directory: staging.tempDirectory,
                    maximumBytes: Int(spec.bytes),
                    expectedSHA256: spec.sha256,
                    transport: transport
                ) { [weak self] bytes in
                    self?.reportProgress(downloadedBytes: min(base + bytes, total), totalBytes: total)
                }
                guard Int64(asset.size) == spec.bytes else { throw VoiceModelDownloader.Failure.sizeMismatch }
                if spec.name == VoicePackageFormat.editor, try !VoicePackageFormat.isSupportedEditor(asset.url) {
                    throw VoiceModelDownloader.Failure.unsupportedEditor
                }
                let target = stagingDirectory.appendingPathComponent(spec.name)
                let fm = FileManager.default
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: asset.url, to: target)
                completedBytes += spec.bytes
            }

            try Task.checkCancellation()
            let aborted = state.withLock { state -> Bool in
                state.preparing = false
                state.prepareTask = nil
                guard !state.pausing && !state.discarding else { return true }
                state.manifest = manifest
                state.smallFilesBytes = completedBytes
                state.totalBytes = total
                state.lastReportedBytes = -1
                return false
            }
            guard !aborted else { return }

            guard let largeSpec, !largeAlreadyVerified else {
                emit(.progress(VoiceDownloadProgress(downloadedBytes: total, totalBytes: total)))
                emit(.readyToPromote)
                return
            }

            let canReuseResume = previousManifest == manifest && previousAllowExpensive == allowExpensiveNetwork
            if !canReuseResume { staging.removeResumeData() }
            try enqueueLargeModel(
                spec: largeSpec,
                manifest: manifest,
                smallFilesBytes: completedBytes,
                totalBytes: total,
                staging: staging,
                baseURL: baseURL,
                allowExpensiveNetwork: allowExpensiveNetwork,
                forceFresh: !canReuseResume)
        } catch is CancellationError {
            let alreadyNotified = state.withLock { state -> Bool in
                state.preparing = false
                state.prepareTask = nil
                return state.pausing || state.discarding
            }
            if !alreadyNotified { emit(.cancelled(discarded: false)) }
        } catch {
            let alreadyNotified = state.withLock { state -> Bool in
                state.preparing = false
                state.prepareTask = nil
                return state.pausing || state.discarding
            }
            if !alreadyNotified { emit(.failed(error)) }
        }
    }

    private func enqueueLargeModel(
        spec: VoiceManifestFile,
        manifest: [VoiceManifestFile],
        smallFilesBytes: Int64,
        totalBytes: Int64,
        staging: VoiceDownloadStaging,
        baseURL: URL,
        allowExpensiveNetwork: Bool,
        forceFresh: Bool = false
    ) throws {
        let fileURL = baseURL.appendingPathComponent(spec.name)
        try HTTPSResourceReader.validate(fileURL)
        let session = ensureSession()
        let resumeData = forceFresh ? nil : staging.loadResumeData()
        let task: URLSessionDownloadTask
        let savedBytes: Int64
        if let resumeData {
            task = session.downloadTask(withResumeData: resumeData)
            savedBytes = VoiceDownloadStaging.resumeBytes(from: resumeData)
        } else {
            var request = URLRequest(url: fileURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            request.allowsExpensiveNetworkAccess = allowExpensiveNetwork
            task = session.downloadTask(with: request)
            savedBytes = 0
        }
        task.taskDescription = spec.name

        state.withLock {
            $0.manifest = manifest
            $0.smallFilesBytes = smallFilesBytes
            $0.totalBytes = totalBytes
            $0.activeTask = task
            $0.activeStartedFromResumeData = (resumeData != nil)
            $0.activeAllowExpensiveNetwork = allowExpensiveNetwork
            $0.taskProblem = nil
            $0.pausing = false
            $0.discarding = false
        }
        reportProgress(
            downloadedBytes: min(smallFilesBytes + savedBytes, totalBytes), totalBytes: totalBytes, force: true)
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

    // MARK: - Delegate handlers (serial delegateQueue)

    fileprivate func handleRedirect(
        task: URLSessionTask,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, (try? HTTPSResourceReader.validate(url)) != nil else {
            state.withLock {
                if $0.taskProblem == nil { $0.taskProblem = PackageText.string("download.error.unsafeRedirect") }
            }
            task.cancel()
            completionHandler(nil)
            return
        }
        var forwarded = request
        forwarded.allowsExpensiveNetworkAccess = state.withLock { $0.activeAllowExpensiveNetwork }
        completionHandler(forwarded)
    }

    fileprivate func handleWriteData(
        downloadTask: URLSessionDownloadTask,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let info = state.withLock { state -> (limit: Int64?, small: Int64, total: Int64) in
            let spec = state.manifest.first { $0.name == VoicePackageFormat.acousticModel }
            return (spec?.bytes, state.smallFilesBytes, state.totalBytes)
        }
        if let limit = info.limit, totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            state.withLock {
                if $0.taskProblem == nil { $0.taskProblem = PackageText.string("download.error.tooLarge") }
            }
            downloadTask.cancel()
            return
        }
        if info.total > 0 {
            let current = min(info.small + max(totalBytesWritten, 0), info.total)
            reportProgress(downloadedBytes: current, totalBytes: info.total)
        }
    }

    fileprivate func handleFinishDownloading(location: URL) {
        guard let stagingDirectory = state.withLock({ $0.stagingDirectory }) else { return }
        let staging = VoiceDownloadStaging(directory: stagingDirectory)
        do {
            try staging.ensureDirectories()
            let destination = staging.tempDirectory.appendingPathComponent(UUID().uuidString + ".part")
            try FileManager.default.moveItem(at: location, to: destination)
            state.withLock { $0.downloadedFile = destination }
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
            let downloaded = state.downloadedFile
            state.downloadedFile = nil
            let isCurrent = state.activeTask?.taskIdentifier == task.taskIdentifier
            let result = (
                downloaded: downloaded,
                manifest: state.manifest,
                smallFilesBytes: state.smallFilesBytes,
                totalBytes: state.totalBytes,
                stagingDirectory: state.stagingDirectory,
                baseURL: state.baseURL,
                problem: state.taskProblem,
                pausing: state.pausing,
                discarding: state.discarding,
                startedFromResumeData: state.activeStartedFromResumeData,
                allowExpensiveNetwork: state.activeAllowExpensiveNetwork
            )
            if isCurrent {
                state.activeTask = nil
                state.taskProblem = nil
            }
            return result
        }

        defer {
            if let downloaded = snapshot.downloaded { try? FileManager.default.removeItem(at: downloaded) }
        }
        guard let stagingDirectory = snapshot.stagingDirectory, !snapshot.discarding else { return }
        let staging = VoiceDownloadStaging(directory: stagingDirectory)

        if snapshot.pausing {
            if let nsError = error as NSError?,
                let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                !resumeData.isEmpty
            {
                try? staging.saveResumeData(resumeData)
            }
            if let progress = staging.stagedProgress(), progress.totalBytes > 0 {
                emit(.paused(progress))
            } else {
                emit(.cancelled(discarded: false))
            }
            return
        }

        let manifest = snapshot.manifest.isEmpty ? (staging.loadManifest() ?? []) : snapshot.manifest
        let spec = manifest.first { $0.name == VoicePackageFormat.acousticModel }
        let totalBytes = snapshot.totalBytes > 0 ? snapshot.totalBytes : manifest.reduce(Int64(0)) { $0 + $1.bytes }
        let smallBytes =
            snapshot.totalBytes > 0
            ? snapshot.smallFilesBytes
            : manifest.filter { $0.name != VoicePackageFormat.acousticModel }.reduce(Int64(0)) { $0 + $1.bytes }

        if let problem = snapshot.problem {
            staging.removeResumeData()
            emit(.failed(RecipeInstallError.invalidResource(problem)))
            return
        }

        if let error {
            if let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                !resumeData.isEmpty
            {
                try? staging.saveResumeData(resumeData)
                emit(.failed(error))
                return
            }
            if snapshot.startedFromResumeData, let spec, !manifest.isEmpty {
                staging.removeResumeData()
                do {
                    try enqueueLargeModel(
                        spec: spec, manifest: manifest, smallFilesBytes: smallBytes, totalBytes: totalBytes,
                        staging: staging, baseURL: snapshot.baseURL,
                        allowExpensiveNetwork: snapshot.allowExpensiveNetwork, forceFresh: true)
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
            guard let http = task.response as? HTTPURLResponse else { throw RecipeInstallError.http(0) }
            guard let responseURL = http.url else {
                throw RecipeInstallError.invalidResource(PackageText.string("download.error.unsafeRedirect"))
            }
            try HTTPSResourceReader.validate(responseURL)
            if let currentURL = task.currentRequest?.url { try HTTPSResourceReader.validate(currentURL) }
            guard (200...299).contains(http.statusCode) else {
                if snapshot.startedFromResumeData && (http.statusCode == 416 || http.statusCode == 412) {
                    staging.removeResumeData()
                    try enqueueLargeModel(
                        spec: spec, manifest: manifest, smallFilesBytes: smallBytes, totalBytes: totalBytes,
                        staging: staging, baseURL: snapshot.baseURL,
                        allowExpensiveNetwork: snapshot.allowExpensiveNetwork, forceFresh: true)
                    return
                }
                throw RecipeInstallError.http(http.statusCode)
            }

            let checked = try RecipeFileResource.reference(
                at: downloaded, maximumBytes: Int(spec.bytes), expectedSHA256: spec.sha256)
            guard Int64(checked.size) == spec.bytes else { throw VoiceModelDownloader.Failure.sizeMismatch }

            let target = stagingDirectory.appendingPathComponent(spec.name)
            let fm = FileManager.default
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: downloaded, to: target)
            staging.removeResumeData()

            emit(.progress(VoiceDownloadProgress(downloadedBytes: totalBytes, totalBytes: totalBytes)))
            emit(.readyToPromote)
        } catch {
            staging.removeResumeData()
            emit(.failed(error))
        }
    }

    fileprivate func handleFinishBackgroundEvents() {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            let current = state.backgroundCompletionHandler
            state.backgroundCompletionHandler = nil
            return current
        }
        if let handler { DispatchQueue.main.async { handler() } }
    }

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
            owner?.handleFinishDownloading(location: location)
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
}
