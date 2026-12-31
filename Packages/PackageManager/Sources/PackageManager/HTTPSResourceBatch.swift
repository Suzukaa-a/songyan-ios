import Foundation

/// Owns one ephemeral `HTTPSResourceTransport` for a multi-file batch operation
/// (configuration restore, external resource downloads, or model resolution).
/// Never a global singleton: callers create one per batch and call `invalidate()`
/// when the batch finishes or cancels.
public final class HTTPSResourceBatch: Sendable {
    public static let defaultMaxConcurrentTransfers = HTTPSResourceTransport.defaultMaxConcurrentTransfers

    /// Describes one disk-backed file download (for example, a grammar model or prediction database).
    public struct FileDownloadRequest: Sendable, Equatable {
        public let path: String
        public let url: URL
        public let maximumBytes: Int
        public let expectedSHA256: String?

        public init(
            path: String,
            url: URL,
            maximumBytes: Int = RecipeResourceBudget.modelFile,
            expectedSHA256: String? = nil
        ) {
            self.path = path
            self.url = url
            self.maximumBytes = maximumBytes
            self.expectedSHA256 = expectedSHA256
        }
    }

    let transport: HTTPSResourceTransport

    public var maxConcurrentTransfers: Int {
        transport.maxConcurrentTransfers
    }

    public init(maxConcurrentTransfers: Int = defaultMaxConcurrentTransfers) {
        transport = HTTPSResourceTransport(maxConcurrentTransfers: maxConcurrentTransfers)
    }

    init(
        configuration: URLSessionConfiguration,
        maxConcurrentTransfers: Int = defaultMaxConcurrentTransfers
    ) {
        transport = HTTPSResourceTransport(
            configuration: configuration, maxConcurrentTransfers: maxConcurrentTransfers)
    }

    deinit {
        transport.invalidate()
    }

    public func invalidate() {
        transport.invalidate()
    }

    /// Fetches one ordinary (non-model) HTTPS resource through this batch's shared transport.
    public func fetchBytes(_ url: URL, maximumBytes: Int = RecipeResourceBudget.sourceFile) async throws -> Data {
        try await transport.read(url, maximumBytes: min(max(maximumBytes, 0), RecipeResourceBudget.sourceFile))
    }

    /// Fetches one ordinary HTTPS resource and pins its SHA-256 identity off the main actor.
    public func fetchOrdinaryResource(
        _ url: URL, maximumBytes: Int = RecipeResourceBudget.sourceFile
    ) async throws -> ProvidedOrdinaryResource {
        let data = try await fetchBytes(url, maximumBytes: maximumBytes)
        try Task.checkCancellation()
        return .capturing(data)
    }

    /// Downloads one disk-backed model file through this batch's shared transport.
    public func downloadFile(
        from url: URL,
        directory: URL,
        maximumBytes: Int = RecipeResourceBudget.modelFile,
        expectedSHA256: String? = nil,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> RecipeFileResource {
        try await RecipeFileResource.download(
            from: url, directory: directory, maximumBytes: maximumBytes,
            expectedSHA256: expectedSHA256, transport: transport, progress: progress)
    }

    /// Fetches multiple ordinary HTTPS resources with bounded concurrency while enforcing
    /// per-file and combined `RecipeResourceBudget.sourceTotal` limits. Preserves input order
    /// so duplicate paths keep last-writer-wins semantics.
    public func fetchBytes(
        _ resources: [RecipeExternalResource],
        maximumBytes: Int = RecipeResourceBudget.sourceFile,
        sourceBudget: Int = RecipeResourceBudget.sourceTotal
    ) async throws -> [String: Data] {
        guard !resources.isEmpty else { return [:] }
        let clampedLimit = min(max(maximumBytes, 0), RecipeResourceBudget.sourceFile)
        let budget = BatchResourceBudget(sourceBudget: sourceBudget)
        let transport = self.transport
        let downloaded = try await mapConcurrently(
            resources, maxConcurrency: transport.maxConcurrentTransfers
        ) { resource -> (String, Data) in
            let perFileLimit = min(clampedLimit, RecipeResourceBudget.maximumFileBytes(resource.path))
            let data = try await transport.read(resource.url, maximumBytes: perFileLimit)
            try Task.checkCancellation()
            try budget.reserve(sourceBytes: data.count, modelBytes: 0)
            return (resource.path, data)
        }
        var results: [String: Data] = [:]
        results.reserveCapacity(downloaded.count)
        for (path, data) in downloaded {
            results[path] = data
        }
        return results
    }

    /// Fetches multiple ordinary HTTPS resources with bounded concurrency, pinning each
    /// payload's SHA-256 identity off the main actor while enforcing per-file and combined
    /// `RecipeResourceBudget.sourceTotal` limits. Preserves input order (last-writer-wins).
    public func fetchOrdinaryResources(
        _ resources: [RecipeExternalResource],
        maximumBytes: Int = RecipeResourceBudget.sourceFile,
        sourceBudget: Int = RecipeResourceBudget.sourceTotal
    ) async throws -> [String: ProvidedOrdinaryResource] {
        guard !resources.isEmpty else { return [:] }
        let clampedLimit = min(max(maximumBytes, 0), RecipeResourceBudget.sourceFile)
        let budget = BatchResourceBudget(sourceBudget: sourceBudget)
        let transport = self.transport
        let downloaded = try await mapConcurrently(
            resources, maxConcurrency: transport.maxConcurrentTransfers
        ) { resource -> (String, ProvidedOrdinaryResource) in
            let perFileLimit = min(clampedLimit, RecipeResourceBudget.maximumFileBytes(resource.path))
            let data = try await transport.read(resource.url, maximumBytes: perFileLimit)
            try Task.checkCancellation()
            try budget.reserve(sourceBytes: data.count, modelBytes: 0)
            return (resource.path, ProvidedOrdinaryResource.capturing(data))
        }
        var results: [String: ProvidedOrdinaryResource] = [:]
        results.reserveCapacity(downloaded.count)
        for (path, resource) in downloaded {
            results[path] = resource
        }
        return results
    }

    /// Downloads multiple disk-backed model files with bounded concurrency through this batch's
    /// shared transport while enforcing the combined `RecipeResourceBudget.modelTotal` limit.
    /// Preserves input order (last-writer-wins).
    public func downloadFiles(
        _ requests: [FileDownloadRequest],
        directory: URL,
        modelBudget: Int = RecipeResourceBudget.modelTotal,
        progress: @escaping @Sendable (String, Int64) -> Void = { _, _ in }
    ) async throws -> [String: RecipeFileResource] {
        guard !requests.isEmpty else { return [:] }
        let budget = BatchResourceBudget(modelBudget: modelBudget)
        let transport = self.transport
        let downloaded = try await mapConcurrently(
            requests, maxConcurrency: transport.maxConcurrentTransfers
        ) { request -> (String, RecipeFileResource) in
            let path = request.path
            let asset = try await RecipeFileResource.download(
                from: request.url, directory: directory, maximumBytes: request.maximumBytes,
                expectedSHA256: request.expectedSHA256, transport: transport,
                progress: { bytes in progress(path, bytes) })
            try Task.checkCancellation()
            try budget.reserve(sourceBytes: 0, modelBytes: asset.size)
            return (path, asset)
        }
        var results: [String: RecipeFileResource] = [:]
        results.reserveCapacity(downloaded.count)
        for (path, asset) in downloaded {
            results[path] = asset
        }
        return results
    }
}
