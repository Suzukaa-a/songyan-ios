import CryptoKit
import Darwin
import Foundation

/// Owns one ephemeral `HTTPSResourceTransport` for a complete source-acquisition batch
/// (order expansion, explicit source fetches, and dependency resolution).
/// Never a global singleton; callers invalidate the batch when acquisition finishes or cancels.
public final class RimeSourceAcquisitionBatch: Sendable {
    public static let defaultMaxConcurrentTransfers = 6

    let transport: HTTPSResourceTransport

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

    public func expand(_ target: String) async throws -> [RimeSourceOrder] {
        try await RimeSourceOrder.expand(target, transport: transport)
    }

    public func fetch(
        _ order: RimeSourceOrder,
        sourceBudget: Int = RecipeResourceBudget.sourceTotal,
        modelBudget: Int = RecipeResourceBudget.modelTotal,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> AcquiredRimeSource {
        try await AcquiredRimeSource.fetch(
            order, sourceBudget: sourceBudget, modelBudget: modelBudget,
            progress: progress, transport: transport)
    }

    /// Fetches all explicit source orders with bounded concurrency while preserving
    /// the caller's original order and enforcing combined source and model budgets.
    public func fetch(
        _ orders: [RimeSourceOrder],
        sourceBudget: Int = RecipeResourceBudget.sourceTotal,
        modelBudget: Int = RecipeResourceBudget.modelTotal,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> [AcquiredRimeSource] {
        let budget = BatchResourceBudget(sourceBudget: sourceBudget, modelBudget: modelBudget)
        let transport = self.transport
        return try await mapConcurrently(orders, maxConcurrency: transport.maxConcurrentTransfers) { order in
            try await AcquiredRimeSource.fetch(
                order, budget: budget, progress: progress, transport: transport)
        }
    }

    public func acquireDependencies(
        for explicit: [AcquiredRimeSource],
        existingFiles: [String: Data] = [:],
        sharedOpenCCDirectory: URL? = nil,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> [AcquiredRimeSource] {
        try await RimeSourceDependencies.acquire(
            for: explicit, existingFiles: existingFiles,
            sharedOpenCCDirectory: sharedOpenCCDirectory,
            progress: progress, transport: transport)
    }
}

public struct AcquiredRimeSource: Sendable {
    public let order: RimeSourceOrder
    public let revision: String
    public let files: [String: Data]
    public let models: [String: RecipeFileResource]
    public let recipe: DeclarativeRecipe
    public internal(set) var isDependency: Bool = false
    public var archivePrefix: String { "source-repositories/" + order.repository + "/" }
    public var externalResources: [RecipeExternalResource] { recipe.downloads }

    public static func fetch(
        _ order: RimeSourceOrder,
        sourceBudget: Int = RecipeResourceBudget.sourceTotal,
        modelBudget: Int = RecipeResourceBudget.modelTotal,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> Self {
        let transport = HTTPSResourceTransport()
        defer { transport.invalidate() }
        return try await fetch(
            order, sourceBudget: sourceBudget, modelBudget: modelBudget,
            progress: progress, transport: transport)
    }

    /// Batch entry point: `transport` is reused for the metadata reads and every file of
    /// this source (and, via `RimeSourceDependencies.acquire`, the whole dependency closure)
    /// instead of creating one ephemeral session per file.
    static func fetch(
        _ order: RimeSourceOrder,
        sourceBudget: Int,
        modelBudget: Int,
        progress: @escaping @Sendable (String) -> Void,
        transport: HTTPSResourceTransport
    ) async throws -> Self {
        let budget = BatchResourceBudget(sourceBudget: sourceBudget, modelBudget: modelBudget)
        return try await fetch(order, budget: budget, progress: progress, transport: transport)
    }

    static func fetch(
        _ order: RimeSourceOrder,
        budget: BatchResourceBudget,
        progress: @escaping @Sendable (String) -> Void,
        transport: HTTPSResourceTransport
    ) async throws -> Self {
        struct Commit: Decodable { let sha: String }
        struct Tree: Decodable {
            struct Entry: Decodable {
                let path: String
                let mode: String
                let type: String
                let size: Int?
            }
            let truncated: Bool
            let tree: [Entry]
        }
        let escaped = (order.ref ?? "HEAD").addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let commitURL = URL(string: "https://api.github.com/repos/\(order.repository)/commits/\(escaped)")!
        let commit = try JSONDecoder().decode(
            Commit.self, from: await transport.read(commitURL, maximumBytes: 8 * 1024 * 1024))
        guard commit.sha.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil else {
            throw RecipeInstallError.invalidResource(PackageText.string("source.error.versionUnavailable"))
        }
        progress("\(order.repository) @ \(commit.sha.prefix(10))")
        let treeURL = URL(
            string: "https://api.github.com/repos/\(order.repository)/git/trees/\(commit.sha)?recursive=1")!
        let tree = try JSONDecoder().decode(
            Tree.self, from: await transport.read(treeURL, maximumBytes: 8 * 1024 * 1024))
        guard !tree.truncated, tree.tree.count <= 20_000 else {
            throw RecipeInstallError.invalidResource(PackageText.string("source.error.treeTruncated"))
        }
        if let unsupported = tree.tree.first(where: { $0.type == "commit" || $0.mode == "120000" }) {
            throw RecipeInstallError.invalidResource(
                PackageText.format("source.error.submoduleOrSymlink", order.repository + "/" + unsupported.path))
        }
        let entries = tree.tree.filter { entry in
            guard entry.type == "blob" else { return false }
            let path = entry.path.lowercased()
            return SchemeSourceCheck.isRuntimeSourceFile(entry.path)
                || path == "license" || path == "copying" || path == "build/.gitkeep"
        }
        var sizes: [String: Int] = [:]
        for entry in entries {
            guard SchemeSourceCheck.safe(entry.path), let size = entry.size else {
                throw RecipeInstallError.invalidResource(PackageText.format("source.error.invalidEntry", entry.path))
            }
            // Generated artifacts are never fetched into the original resource pool.
            if entry.path.hasPrefix("build/") && entry.path != "build/.gitkeep" { continue }
            sizes[entry.path] = size
        }
        var files: [String: Data] = [:], models: [String: RecipeFileResource] = [:]
        let selectedPath = order.recipe.isEmpty ? "recipe.yaml" : order.recipe + ".recipe.yaml"
        var selected: DeclarativeRecipe?
        if let size = sizes[selectedPath] {
            let url = URL(
                string: "https://raw.githubusercontent.com/\(order.repository)/\(commit.sha)/\(selectedPath)")!
            let bytes = try await transport.read(url, maximumBytes: size)
            selected = try DeclarativeRecipe(path: selectedPath, source: bytes)
            if !order.recipe.isEmpty, selected?.declaredName != order.recipe {
                throw RecipeInstallError.invalidResource(
                    PackageText.format("source.error.recipeMismatch", selectedPath))
            }
            files[selectedPath] = bytes
        }
        if let selected {
            sizes = sizes.filter { path, _ in
                !RecipeResourceBudget.isModel(path)
                    || selected.installPatterns.contains { fnmatch($0, path, FNM_PATHNAME) == 0 }
            }
        }
        try RecipeResourceBudget.validate(sizes)
        let requiredSourceBytes = sizes.filter { !RecipeResourceBudget.isModel($0.key) }.values.reduce(0, +)
        let requiredModelBytes = sizes.filter { RecipeResourceBudget.isModel($0.key) }.values.reduce(0, +)
        try budget.reserve(sourceBytes: requiredSourceBytes, modelBytes: requiredModelBytes)

        struct DownloadSpec: Sendable {
            let path: String
            let size: Int
        }
        enum DownloadedEntry: Sendable {
            case file(String, Data)
            case model(String, RecipeFileResource)
        }
        let downloadSpecs = sizes.keys.sorted().compactMap { path -> DownloadSpec? in
            guard files[path] == nil else { return nil }
            if RecipeResourceBudget.isModel(path), let selected,
                !selected.installPatterns.contains(where: { fnmatch($0, path, FNM_PATHNAME) == 0 })
            {
                return nil
            }
            return DownloadSpec(path: path, size: sizes[path]!)
        }
        let repository = order.repository
        let revision = commit.sha
        let downloaded = try await mapConcurrently(
            downloadSpecs, maxConcurrency: transport.maxConcurrentTransfers
        ) { spec -> DownloadedEntry in
            let path = spec.path
            let expectedSize = spec.size
            let escapedPath = path.split(separator: "/").map {
                String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
            }.joined(separator: "/")
            let url = URL(
                string: "https://raw.githubusercontent.com/\(repository)/\(revision)/\(escapedPath)")!
            progress(PackageText.format("source.progress.downloading", repository, path))
            if RecipeResourceBudget.isModel(path) {
                let resource = try await RecipeFileResource.download(
                    from: url, directory: FileManager.default.temporaryDirectory,
                    maximumBytes: expectedSize, transport: transport)
                guard resource.size == expectedSize else {
                    throw RecipeInstallError.invalidResource(
                        PackageText.format("source.error.modelSizeMismatch", path))
                }
                let handle = try FileHandle(forReadingFrom: resource.url)
                defer { try? handle.close() }
                let head = try handle.read(upToCount: 128) ?? Data()
                guard !head.starts(with: Data("version https://git-lfs.github.com/spec/".utf8)) else {
                    throw RecipeInstallError.invalidResource(PackageText.format("source.error.gitLFS", path))
                }
                return .model(path, resource)
            } else {
                let data = try await transport.read(url, maximumBytes: expectedSize)
                guard data.count == expectedSize,
                    !data.starts(with: Data("version https://git-lfs.github.com/spec/".utf8))
                else {
                    throw RecipeInstallError.invalidResource(PackageText.format("source.error.sizeOrGitLFS", path))
                }
                return .file(path, data)
            }
        }
        for entry in downloaded {
            switch entry {
            case .file(let path, let data):
                files[path] = data
            case .model(let path, let resource):
                models[path] = resource
            }
        }
        let recipePath = order.recipe.isEmpty ? "recipe.yaml" : order.recipe + ".recipe.yaml"
        let recipe: DeclarativeRecipe
        if let source = files[recipePath] {
            recipe = try DeclarativeRecipe(path: recipePath, source: source)
        } else if !order.recipe.isEmpty {
            throw RecipeInstallError.invalidResource(
                PackageText.format("source.error.recipeMissing", order.repository + "/" + recipePath))
        } else {
            // Match install_files_from_package, including its exclusion of user custom.
            var paths = sizes.keys.filter { path in
                if !path.contains("/") {
                    return path.hasSuffix(".txt") || path.hasSuffix(".gram") || RecipeResourceBudget.isDatabase(path)
                        || (path.hasSuffix(".yaml") && path != "recipe.yaml" && !path.hasSuffix(".custom.yaml")
                            && !path.hasSuffix(".recipe.yaml"))
                }
                return path.hasPrefix("opencc/") && path.split(separator: "/").count == 2
                    && [".json", ".ocd", ".txt"].contains(where: path.hasSuffix)
            }.sorted()
            guard !paths.isEmpty else {
                throw RecipeInstallError.invalidResource(
                    PackageText.format("source.error.defaultRecipeMissing", order.repository))
            }
            // Plum's legacy root-file glob is a seed, not a complete modern
            // source package: dictionaries and @* Lua modules can live in subdirectories.
            // Prefer this repository's actual bytes before looking for external providers.
            paths = try SchemeSourceCheck.expandingLocalDependencies(paths, inventory: files)
            let selectedFiles = files.filter { paths.contains($0.key) }
            let requiredModels = SchemeGrammarRequirements.paths(in: selectedFiles).filter { models[$0] == nil }
            let downloads = requiredModels.compactMap { path -> String? in
                guard let url = SchemeGrammarRequirements.suggestedURL(for: path) else { return nil }
                paths.append(path)
                return "  - \(path)::\(url.absoluteString)\n"
            }
            let text =
                "recipe:\n  description: " + PackageText.string("recipe.description.sourceDependencies") + "\n"
                + (downloads.isEmpty ? "" : "download_files:\n" + downloads.joined())
                + "install_files:\n" + paths.sorted().map { "  - " + $0 + "\n" }.joined()
            recipe = try DeclarativeRecipe(path: "keyboard-default.recipe.yaml", source: Data(text.utf8))
        }
        return Self(order: order, revision: commit.sha, files: files, models: models, recipe: recipe)
    }
}
