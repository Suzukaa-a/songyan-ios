import Foundation
import KeyboardCore
import PackageManager

/// Import a scheme from URL: generic direct-link HTTPS ZIP download.
///
/// - Only downloads to a temporary file: HTTPS, no embedded credentials, redirects may not downgrade, actual bytes
///   are limited by the file-import ZIP budget (also accumulated when the length is unknown), cancellable, temp files
///   cleaned with their directory. It does not install, read active, or download recipe-declared resources;
///   recognition/install goes through `SchemeImportCenter.accept`, the same flow as file picking.
/// - Progress is a byte count (percentage only with a trusted total); when the address is edited and resubmitted, the old
///   result is discarded by generation comparison and never overwrites the new draft.
///
/// Relation to PackageManager: reuses its public `BoundedHTTPSDownloader`, `HTTPSResourceReader`,
/// and `RecipeResourceBudget.archiveFile` constant so redirect, byte-cap, and cancellation rules
/// stay identical across recipe, scheme, and model transfers.
@MainActor
final class SchemeURLDownloadService: ObservableObject {
    static let shared = SchemeURLDownloadService()

    /// Progress (byte counts; when the total is unknown or untrusted, total is nil and only downloaded bytes are reported).
    struct Progress: Equatable {
        var downloadedBytes: Int64
        var totalBytes: Int64?
    }

    enum DownloadError: LocalizedError {
        case emptyAddress
        case notHTTPS
        case notZIP

        var errorDescription: String? {
            switch self {
            case .emptyAddress: return String(localized: "请输入 ZIP 文件链接。")
            case .notHTTPS: return String(localized: "请输入以 https 开头的链接。")
            case .notZIP:
                return String(
                    localized:
                        "链接未指向 ZIP 文件。请填写 ZIP 下载链接或 GitHub 仓库地址（例如 https://github.com/用户/仓库）。"
                )
            }
        }
    }

    @Published private(set) var isDownloading = false
    @Published private(set) var progress: Progress?
    @Published private(set) var lastError: String?

    /// Successful download result: the local ZIP file plus source info. The view passes it on to SchemeImportCenter.
    struct Result: Sendable {
        let localFileURL: URL
        /// The raw address the user entered.
        let requestedURL: URL
        /// The final address of the response (after redirects; equals the original if none).
        let finalURL: URL
        let byteCount: Int64
        let lease: DownloadLease
        var additionalFileURLs: [URL] = []
        var recommendation: RecommendedSchemeSource? = nil
        var localFileURLs: [URL] { [localFileURL] + additionalFileURLs }
    }

    final class DownloadLease: Sendable {
        private let directory: URL
        init(directory: URL) { self.directory = directory }
        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    private var requestGeneration = 0

    /// Temp directory: one subdirectory per download; deleting it cleans up everything from that download.
    private static var stagingRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("scheme-url-downloads", isDirectory: true)
    }

    /// Pre-submit address gate: empty address, non-HTTPS, or embedded credentials are rejected before any request.
    /// ZIP is not judged by URL suffix (valid ZIPs with query parameters or no suffix are allowed).
    nonisolated static func preflight(_ address: String) -> DownloadError? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .emptyAddress }
        guard let url = URL(string: trimmed), HTTPSResourceReader.isValidURL(url) else {
            return .notHTTPS
        }
        return nil
    }

    func normalizedURL(from address: String) -> URL? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), HTTPSResourceReader.isValidURL(url) else { return nil }
        return Self.githubArchiveURL(for: url) ?? url
    }

    /// Users often paste a GitHub repository page URL (`github.com/<owner>/<repo>[/tree/<ref>]`);
    /// rewrite it to that repository's ZIP download URL; any other address returns nil.
    nonisolated static func githubArchiveURL(for url: URL) -> URL? {
        guard let host = url.host?.lowercased(), host == "github.com" || host == "www.github.com" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 2 || (parts.count >= 4 && parts[2] == "tree") else { return nil }
        let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        let ref = parts.count >= 4 ? parts[3...].joined(separator: "/") : "HEAD"
        var components = URLComponents()
        components.scheme = "https"
        components.host = "codeload.github.com"
        components.path = "/\(parts[0])/\(repo)/zip/\(ref)"
        return components.url
    }

    /// Failure of a download, carrying the same text `lastError` shows.
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var downloadTask: Task<Result, Error>?

    /// Download a direct ZIP link. Resubmitting supersedes the previous request, which then throws
    /// `CancellationError` (the address changed, so the old result must not overwrite the new draft);
    /// user cancel is not a failure.
    func download(address: String) async throws -> Result {
        guard Self.preflight(address) == nil, let url = normalizedURL(from: address) else {
            let message = (Self.preflight(address) ?? .notHTTPS).errorDescription ?? String(localized: "地址无效。")
            lastError = message
            throw Failure(message: message)
        }
        requestGeneration += 1
        let generation = requestGeneration
        lastError = nil
        downloadTask?.cancel()
        isDownloading = true
        progress = Progress(downloadedBytes: 0, totalBytes: nil)
        let staging = Self.stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let task = Task { [weak self] in
            if let source = RecommendedSchemeSource.catalog.first(where: { $0.url == url }) {
                return try await Self.performBatch(source: source, staging: staging) { downloaded in
                    Task { @MainActor in
                        guard let self, self.requestGeneration == generation else { return }
                        self.progress = Progress(
                            downloadedBytes: downloaded, totalBytes: source.byteCountHint)
                    }
                }
            }
            return try await Self.perform(url: url, staging: staging) { downloaded, total in
                Task { @MainActor in
                    guard let self, self.requestGeneration == generation else { return }
                    self.progress = Progress(downloadedBytes: downloaded, totalBytes: total)
                }
            }
        }
        downloadTask = task
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard requestGeneration == generation else {
                try? FileManager.default.removeItem(at: staging)
                throw CancellationError()
            }
            isDownloading = false
            progress = nil
            return result
        } catch {
            try? FileManager.default.removeItem(at: staging)
            guard requestGeneration == generation else { throw CancellationError() }
            isDownloading = false
            progress = nil
            if error is CancellationError { throw error }
            let message = Self.describe(error)
            lastError = message
            throw Failure(message: message)
        }
    }

    /// Cancel the current download; cancel is not a failure.
    func cancel() {
        requestGeneration += 1
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        progress = nil
    }

    /// Map network and protocol errors to natural Chinese messages (shows the actual reason plus retry).
    nonisolated private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut: return String(localized: "连接超时，请检查网络后重试。")
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                NSURLErrorDNSLookupFailed:
                return String(localized: "无法连接服务器，请检查地址和网络。")
            case NSURLErrorNetworkConnectionLost: return String(localized: "网络连接中断，请重试。")
            case NSURLErrorNotConnectedToInternet: return String(localized: "无网络连接，请检查你的网络设置。")
            case NSURLErrorBadServerResponse, NSURLErrorHTTPTooManyRedirects:
                return String(localized: "服务器响应异常，请确认链接指向可下载的 ZIP 文件。")
            default: break
            }
        }
        if let download = error as? TransportError {
            switch download {
            case .redirectDowngrade: return String(localized: "链接被重定向至非 HTTPS 地址，已停止下载。")
            case .http(let code):
                return String(localized: "服务器返回错误（HTTP \(code)），请确认链接是否有效后重试。")
            case .tooLarge: return String(localized: "文件超出可导入的大小限制（1.5 GB）。")
            case .notZIP:
                return DownloadError.notZIP.errorDescription ?? String(localized: "链接未指向 ZIP 文件。")
            }
        }
        return String(localized: "下载未完成：\(error.localizedDescription)")
    }

    // MARK: - Transfer (URLSession downloadTask writes to disk + progress/budget/redirect validation)

    private enum TransportError: LocalizedError {
        case redirectDowngrade
        case http(Int)
        case tooLarge
        case notZIP
    }

    nonisolated private static func mapDownloaderFailure(_ failure: BoundedHTTPSDownloader.Failure) -> Error {
        switch failure {
        case .unsafeRedirect:
            return TransportError.redirectDowngrade
        case .tooLarge:
            return TransportError.tooLarge
        case .saveFailed(let detail):
            return Failure(message: detail)
        case .incomplete:
            return URLError(.badServerResponse)
        }
    }

    nonisolated private static func performBatch(
        source: RecommendedSchemeSource,
        staging: URL,
        maximumTotalBytes: Int = RecipeResourceBudget.archiveFile,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> Result {
        guard !source.archives.isEmpty else { throw URLError(.badURL) }
        let lease = DownloadLease(directory: staging)
        var requests: [BoundedHTTPSDownloader.Request] = []
        requests.reserveCapacity(source.archives.count)
        for (index, archive) in source.archives.enumerated() {
            let archiveStaging = staging.appendingPathComponent("archive-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: archiveStaging, withIntermediateDirectories: true)
            let landing = archiveStaging.appendingPathComponent("scheme-\(UUID().uuidString).zip")
            requests.append(BoundedHTTPSDownloader.Request(url: archive.url, destination: landing))
        }
        let responses: [URLResponse]
        do {
            responses = try await BoundedHTTPSDownloader.downloadBatch(
                requests: requests,
                maximumTotalBytes: maximumTotalBytes,
                progress: progress)
        } catch let failure as BoundedHTTPSDownloader.Failure {
            throw Self.mapDownloaderFailure(failure)
        }
        try Task.checkCancellation()
        guard responses.count == requests.count else { throw URLError(.badServerResponse) }
        var results: [Result] = []
        results.reserveCapacity(requests.count)
        var totalSize: Int64 = 0
        for (request, response) in zip(requests, responses) {
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw TransportError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            guard let final = response.url, HTTPSResourceReader.isValidURL(final) else {
                throw TransportError.redirectDowngrade
            }
            // ZIP magic-number check (not URL suffix): HTML repo pages etc. get direct-link guidance.
            guard try Self.startsWithZipMagic(request.destination) else { throw TransportError.notZIP }
            let size = (try? request.destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size >= 0, totalSize <= Int64(maximumTotalBytes) - Int64(size) else {
                throw TransportError.tooLarge
            }
            totalSize += Int64(size)
            results.append(
                Result(
                    localFileURL: request.destination, requestedURL: request.url, finalURL: final,
                    byteCount: Int64(size), lease: lease))
        }
        var result = results[0]
        result.additionalFileURLs = results.dropFirst().map(\.localFileURL)
        result.recommendation = source
        return result
    }

    nonisolated private static func perform(
        url: URL, staging: URL, lease: DownloadLease? = nil,
        maximumBytes: Int = RecipeResourceBudget.archiveFile,
        progress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> Result {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let landing = staging.appendingPathComponent("scheme-\(UUID().uuidString).zip")
        let response: URLResponse
        do {
            response = try await BoundedHTTPSDownloader.download(
                from: url,
                to: landing,
                maximumBytes: maximumBytes,
                progress: progress)
        } catch let failure as BoundedHTTPSDownloader.Failure {
            throw Self.mapDownloaderFailure(failure)
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw TransportError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard let final = response.url, HTTPSResourceReader.isValidURL(final) else {
            throw TransportError.redirectDowngrade
        }
        // ZIP magic-number check (not URL suffix): HTML repo pages etc. get direct-link guidance.
        guard try Self.startsWithZipMagic(landing) else { throw TransportError.notZIP }
        let size = (try? landing.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maximumBytes else { throw TransportError.tooLarge }
        return Result(
            localFileURL: landing, requestedURL: url, finalURL: final,
            byteCount: Int64(size), lease: lease ?? DownloadLease(directory: staging))
    }

    /// Read the file header to check the ZIP magic (PK); file name and Content-Type are not trusted.
    nonisolated private static func startsWithZipMagic(_ file: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 2) ?? Data()
        return head.count == 2 && head[0] == 0x50 && head[1] == 0x4B
    }
}

extension RecommendedSchemeSource {
    var name: String { Bundle.main.localizedString(forKey: nameKey, value: nil, table: nil) }
    var detail: String { Bundle.main.localizedString(forKey: detailKey, value: nil, table: nil) }

    var licenseSummary: String {
        let names = archives.flatMap(\.licenses).map(\.name).reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        return String(
            format: Bundle.main.localizedString(forKey: "catalog.licenses.format", value: nil, table: nil),
            InterfacePunctuation.list(names))
    }

    var downloadSizeHint: String {
        String(
            format: Bundle.main.localizedString(forKey: "catalog.downloadSize.format", value: nil, table: nil),
            ByteCountFormatter.string(fromByteCount: byteCountHint, countStyle: .file))
    }
}
