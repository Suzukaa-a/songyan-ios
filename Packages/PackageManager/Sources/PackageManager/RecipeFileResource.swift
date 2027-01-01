import CryptoKit
import Foundation

/// Disk budgets, not claims about the engine's resident memory. Models are never loaded as Data.
public enum RecipeResourceBudget {
    public static let sourceTotal = 256 * 1024 * 1024
    public static let sourceFile = 128 * 1024 * 1024
    public static let modelFile = 512 * 1024 * 1024
    public static let voiceModelFile = 768 * 1024 * 1024
    public static let modelTotal = 1024 * 1024 * 1024
    public static let archiveFile = 1536 * 1024 * 1024
    public static let bufferBytes = 1024 * 1024
    /// Large binary resources passed by file reference, never loaded as Data: grammar models
    /// (`*.gram` / `*.sygr`) and root-level databases (`*.db`).
    public static func isModel(_ path: String) -> Bool {
        path == SongyanPinyinScheme.spellingIndex || path.hasSuffix(".gram") || path.hasSuffix(".sygr")
            || isDatabase(path)
    }
    /// A root-level `*.db`, which schemes ship for librime-predict. The engine has no such plugin, so the
    /// file travels with its package unread: nothing may require, inspect or refuse it.
    static func isDatabase(_ path: String) -> Bool {
        path.hasSuffix(".db") && path.count > 3 && !path.contains("/") && !path.hasPrefix(".")
    }
    public static func maximumFileBytes(_ path: String) -> Int { isModel(path) ? modelFile : sourceFile }

    /// One catalogue entry can be assembled from several archives; their combined compressed size
    /// shares the single-archive cap. Checked before any archive is parsed so a large second file
    /// is refused before it is copied or unpacked.
    public static func validateArchives(_ sizes: [Int64]) throws {
        guard sizes.allSatisfy({ $0 >= 0 && $0 <= Int64(archiveFile) }),
            sizes.reduce(0, +) <= Int64(archiveFile)
        else {
            throw RecipeInstallError.invalidResource(
                PackageText.string("file.error.archiveBudget"))
        }
    }
    public static func validate(_ sizes: [String: Int]) throws {
        try validate(sizes, logicalPath: { $0 })
    }

    /// Only source catalogs add this namespace; ordinary installed nested *.db
    /// files must not be reclassified as root databases.
    static func sourceArchiveLogicalPath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "source-repositories" else { return path }
        return parts.dropFirst(3).joined(separator: "/")
    }

    static func validate(_ sizes: [String: Int], logicalPath: (String) -> String) throws {
        var sources = 0, models = 0
        guard sizes.count <= 2000 else {
            throw RecipeInstallError.invalidResource(PackageText.string("file.error.tooManyFiles"))
        }
        for (path, size) in sizes {
            guard SchemeSourceCheck.safe(path) else { throw RecipeInstallError.invalidResource(path) }
            let logical = logicalPath(path)
            guard size >= 0, size <= maximumFileBytes(logical) else {
                throw RecipeInstallError.invalidResource(PackageText.format("file.error.singleTooLarge", path))
            }
            if isModel(logical) { models += size } else { sources += size }
        }
        guard sources <= sourceTotal, models <= modelTotal else {
            throw RecipeInstallError.invalidResource(PackageText.string("schemeImport.error.totalTooLarge"))
        }
    }
}

/// Reference to immutable, process-readable bytes. Capture a user-selected file while its security
/// lease is held, or reference an existing immutable installation. The hash is taken once, when the bytes are first read.
public struct RecipeFileResource: Sendable {
    public let url: URL
    public let size: Int
    public let sha256: String
    private let lease: TemporaryResourceLease?
    /// Wraps a file whose identity is already known (recorded at capture); nothing is hashed.
    init(url: URL, size: Int, sha256: String) {
        self.url = url
        self.size = size
        self.sha256 = sha256
        lease = nil
    }
    private init(url: URL, size: Int, sha256: String, lease: TemporaryResourceLease) {
        self.url = url
        self.size = size
        self.sha256 = sha256
        self.lease = lease
    }

    public static func reference(
        at url: URL, maximumBytes: Int = RecipeResourceBudget.modelFile,
        expectedSHA256: String? = nil
    ) throws -> RecipeFileResource {
        let result = try stream(url, to: nil, maximumBytes: maximumBytes)
        guard expectedSHA256 == nil || expectedSHA256 == result.sha256 else {
            throw RecipeInstallError.invalidResource(
                PackageText.format("file.error.checksumMismatch", url.lastPathComponent))
        }
        return RecipeFileResource(url: url, size: result.size, sha256: result.sha256)
    }

    public static func snapshot(
        from source: URL, directory: URL, maximumBytes: Int = RecipeResourceBudget.modelFile,
        expectedSHA256: String? = nil
    ) throws -> RecipeFileResource {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(UUID().uuidString + ".resource")
        let lease = TemporaryResourceLease(destination)
        let result = try stream(source, to: destination, maximumBytes: maximumBytes)
        guard expectedSHA256 == nil || expectedSHA256 == result.sha256 else {
            throw RecipeInstallError.invalidResource(
                PackageText.format("file.error.checksumMismatch", source.lastPathComponent))
        }
        return RecipeFileResource(url: destination, size: result.size, sha256: result.sha256, lease: lease)
    }

    /// Picker-friendly off-main capture. Caller keeps the security-scoped lease until this await
    /// finishes. Cancellation propagates to the blockwise worker before the lease can be released.
    public static func capture(
        from source: URL, directory: URL, maximumBytes: Int = RecipeResourceBudget.modelFile,
        expectedSHA256: String? = nil
    ) async throws -> RecipeFileResource {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try snapshot(from: source, directory: directory, maximumBytes: maximumBytes, expectedSHA256: expectedSHA256)
        }
        let result = try await withTaskCancellationHandler(
            operation: { try await task.value }, onCancel: { task.cancel() })
        try Task.checkCancellation()
        return result
    }

    /// Takes over a finished download. Hashing in place and moving keeps the peak disk use at one
    /// copy; a voice model is most of a gigabyte.
    private static func adopt(
        _ temporary: URL, directory: URL, maximumBytes: Int, expectedSHA256: String?
    ) async throws -> RecipeFileResource {
        let task = Task.detached(priority: .userInitiated) {
            let checked = try reference(at: temporary, maximumBytes: maximumBytes, expectedSHA256: expectedSHA256)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(UUID().uuidString + ".resource")
            let lease = TemporaryResourceLease(destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            return RecipeFileResource(url: destination, size: checked.size, sha256: checked.sha256, lease: lease)
        }
        return try await withTaskCancellationHandler(
            operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private static let maximumStalls = 5

    /// Explicit user-requested acquisition. URLSession writes to disk; no response-body Data is made.
    /// `maximumBytes` is a hard cap enforced both from the declared length and from the
    /// running byte count, so a missing/lying `Content-Length` cannot fill the disk.
    /// `transport` lets a batch reuse one ephemeral session; `nil` creates and releases one
    /// for this single download. The transport is never invalidated here: the caller owns it
    /// and may still be using it for the rest of the batch. Cancellation cancels the transfer,
    /// and the partial temporary file is removed before any resource is published. A dropped
    /// connection, including one iOS closed while the app was suspended, continues where it stopped
    /// when the server supports that.
    public static func download(
        from url: URL, directory: URL, maximumBytes: Int = RecipeResourceBudget.modelFile,
        expectedSHA256: String? = nil,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> RecipeFileResource {
        let transport = HTTPSResourceTransport()
        defer { transport.invalidate() }
        return try await download(
            from: url, directory: directory, maximumBytes: maximumBytes,
            expectedSHA256: expectedSHA256, transport: transport, progress: progress)
    }

    /// Batch variant of `download(from:directory:maximumBytes:expectedSHA256:progress:)`.
    /// Package-internal because `HTTPSResourceTransport` is not part of the public surface.
    static func download(
        from url: URL, directory: URL, maximumBytes: Int = RecipeResourceBudget.modelFile,
        expectedSHA256: String? = nil, transport: HTTPSResourceTransport,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> RecipeFileResource {
        guard maximumBytes >= 0, maximumBytes <= RecipeResourceBudget.voiceModelFile else {
            throw RecipeInstallError.invalidResource(PackageText.string("file.error.invalidSizeArgument"))
        }
        try HTTPSResourceReader.validate(url)
        var resumeData: Data?
        var received: Int64 = 0
        var stalls = 0
        while true {
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".model-download")
            let downloader = BoundedHTTPSDownloadDelegate(
                destination: temporary, maximumBytes: maximumBytes,
                progress: { written, _ in progress(written) })
            do {
                try Task.checkCancellation()
                let response = try await transport.withTransferPermit {
                    try Task.checkCancellation()
                    return try await downloader.transfer {
                        transport.makeDownloadTask(url: url, resuming: resumeData)
                    }
                }
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                    response.url?.scheme == "https"
                else {
                    throw RecipeInstallError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
                }
                let asset = try await adopt(
                    temporary, directory: directory, maximumBytes: maximumBytes, expectedSHA256: expectedSHA256)
                try Task.checkCancellation()
                return asset
            } catch let failure as BoundedHTTPSDownloader.Failure {
                try? FileManager.default.removeItem(at: temporary)
                if Task.isCancelled { throw CancellationError() }
                throw Self.mapDownloadFailure(failure)
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                if Task.isCancelled { throw CancellationError() }
                if let failure = downloader.failure { throw Self.mapDownloadFailure(failure) }
                guard let next = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data else {
                    throw error
                }
                stalls = downloader.receivedBytes > received ? 1 : stalls + 1
                guard stalls <= maximumStalls else { throw error }
                received = max(received, downloader.receivedBytes)
                resumeData = next
                try await Task.sleep(for: .seconds(stalls * stalls))
            }
        }
    }

    private static func mapDownloadFailure(_ failure: BoundedHTTPSDownloader.Failure) -> RecipeInstallError {
        switch failure {
        case .unsafeRedirect:
            return .invalidResource(PackageText.string("download.error.unsafeRedirect"))
        case .tooLarge:
            return .invalidResource(PackageText.string("download.error.tooLarge"))
        case .saveFailed(let detail):
            return .invalidResource(PackageText.format("download.error.saveFailed", detail))
        case .incomplete:
            return .invalidResource(PackageText.string("download.error.incomplete"))
        }
    }

    /// Copies without hashing again: the identity was fixed when the file was captured.
    func copy(to destination: URL, maximumBytes: Int) throws {
        let input = try BoundedLocalFile(url, maximumBytes: maximumBytes)
        guard input.size == size else {
            throw RecipeInstallError.invalidResource(
                PackageText.format("file.error.changedWhilePreparing", url.lastPathComponent))
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try input.copy(to: destination)
    }

    private static func stream(_ source: URL, to destination: URL?, maximumBytes: Int) throws -> (
        size: Int, sha256: String
    ) {
        guard maximumBytes >= 0, maximumBytes <= RecipeResourceBudget.voiceModelFile else {
            throw RecipeInstallError.invalidResource(PackageText.string("file.error.invalidSizeArgument"))
        }
        let input = try BoundedLocalFile(source, maximumBytes: maximumBytes)
        var output: FileHandle?
        var created = false
        var completed = false
        defer {
            try? output?.close()
            if created && !completed, let destination { try? FileManager.default.removeItem(at: destination) }
        }
        if let destination {
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw RecipeInstallError.invalidResource(
                    PackageText.format("file.error.destinationExists", destination.path))
            }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                throw RecipeInstallError.invalidResource(destination.path)
            }
            created = true
            output = try FileHandle(forWritingTo: destination)
        }
        defer { try? output?.close() }
        var hash = SHA256(), count = 0
        try input.consume { chunk in
            count += chunk.count
            hash.update(data: chunk)
            try output?.write(contentsOf: chunk)
        }
        try output?.synchronize()
        completed = true
        return (count, hash.finalize().hex)
    }
}

/// Only UUID files created by snapshot are owned. References to installed/user files never delete.
private final class TemporaryResourceLease: Sendable {
    let url: URL
    init(_ url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url) }
}

public struct RecipeWorkspaceSnapshot: Sendable {
    public let files: [String: Data]
    public let fileResources: [String: RecipeFileResource]
    public let userCustomFiles: [String: Data]
    public init(
        files: [String: Data], fileResources: [String: RecipeFileResource], userCustomFiles: [String: Data] = [:]
    ) {
        self.files = files
        self.fileResources = fileResources
        self.userCustomFiles = userCustomFiles
    }
}
