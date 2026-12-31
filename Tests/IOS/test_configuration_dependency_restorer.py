"""ConfigurationDependencyRestorer and SchemeImportCenter batch restore probe.

Splices the production `resolveModels`, `restoreScheme`, and `downloadExternalResources`
methods from HostApp, compiles them against scripted test doubles, and verifies:
- `resolveModels` downloads missing models concurrently, skips matching cached models,
  rejects mismatched sha256 or bytes, and honors the injected `download` closure.
- `restoreScheme` executes zero network requests while `EngineOwnershipCoordinator.shared.withExclusive`
  is active, shares one `HTTPSResourceBatch` across all stages, and preserves duplicate-path
  last-writer-wins order for `ordinaryDownloads`.
- `downloadExternalResources` fetches uncached resources concurrently, validates combined
  ordinary budgets, and commits atomically on `@MainActor`.
"""
import sys
import unittest

from swift_probe import ROOT, compile_swift, run, scratch_directory, section

RESTORER = "Apps/HostApp/ConfigurationDependencyRestorer.swift"
EXTERNAL = "Apps/HostApp/SchemeImportCenter+ExternalResources.swift"


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Swift")
class ConfigurationDependencyRestorerTests(unittest.TestCase):
    def test_parallel_restore_and_exclusive_lease_isolation(self):
        restorer_text = (ROOT / RESTORER).read_text(encoding="utf-8")
        restore_scheme = section(
            restorer_text,
            "    private static func restoreScheme(",
            "\n    private static func publish(",
        )
        external_text = (ROOT / EXTERNAL).read_text(encoding="utf-8")
        download_batch = section(
            external_text,
            "    /// Downloads all uncached external resources concurrently",
            "\n    /// Remove a provided resource.",
        )

        for label, block in (("restoreScheme/resolveModels", restore_scheme), ("downloadExternalResources", download_batch)):
            if "func " not in block:
                raise AssertionError("production block not found: " + label)

        harness = (
            SOURCE
            .replace("// RESTORE_AND_RESOLVE", restore_scheme)
            .replace("// DOWNLOAD_EXTERNAL_RESOURCES", download_batch)
        )
        with scratch_directory("configuration-dependency-restorer") as directory:
            generated = directory / "ConfigurationDependencyRestorerProbe.swift"
            generated.write_text(harness, encoding="utf-8")
            binary = compile_swift(directory, [generated], library=True)
            print(run([str(binary)]), end="")


SOURCE = r'''
import Foundation
import os

// MARK: - Minimal HostApp / PackageManager doubles for the production restore & batch methods

enum BackupFailure: Error, LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

enum RecipeInstallError: Error, LocalizedError {
    case invalidResource(String)
    case busy
    var errorDescription: String? {
        switch self {
        case .invalidResource(let text): return text
        case .busy: return "busy"
        }
    }
}

enum HostLog { static func append(_ line: String) {} }

enum HostStorePaths {
    static func fileSizeText(_ bytes: Int) -> String { "\(bytes) B" }
}

enum ProductionInputAvailability {
    static func isRetiredPackage(_ id: String) -> Bool { false }
}

struct RecipeExternalResource: Codable, Equatable, Sendable {
    let path: String
    let url: URL
}

struct ProvidedOrdinaryResource: Sendable, Equatable {
    let data: Data
    let sha256: String
    var size: Int { data.count }
    static func capturing(_ data: Data) -> ProvidedOrdinaryResource {
        ProvidedOrdinaryResource(data: data, sha256: "sha-\(data.count)-\(String(decoding: data, as: UTF8.self))")
    }
}

struct RecipeFileResource: Sendable, Equatable {
    let url: URL
    let size: Int
    let sha256: String
}

enum RecipeResourceBudget {
    static let sourceTotal = 256
    static let sourceFile = 128
    static let modelFile = 512
    static let modelTotal = 1024
    static func isModel(_ path: String) -> Bool {
        path.hasSuffix(".gram") || path.hasSuffix(".sygr") || path.hasSuffix(".db")
    }
    static func maximumFileBytes(_ path: String) -> Int { isModel(path) ? modelFile : sourceFile }
    static func validate(_ sizes: [String: Int]) throws {
        let total = sizes.values.reduce(0, +)
        guard total <= sourceTotal else {
            throw RecipeInstallError.invalidResource("totalTooLarge")
        }
    }
}

struct InstalledRecipe: Sendable {
    let generation: String
    let revision: String
}

struct ActiveRecipe: Sendable {
    let installation: InstalledRecipe
    let resourceURL: URL
    let userDataURL: URL
}

struct RecipeWorkspaceSnapshot: Sendable {
    let files: [String: Data]
    let fileResources: [String: RecipeFileResource]
    let userCustomFiles: [String: Data]
}

struct InstalledRecipeSources: Sendable {
    let files: [String: Data]
    let fileResources: [String: RecipeFileResource]
}

struct AcquiredRimeSource: Sendable {
    let models: [String: RecipeFileResource]
    let externalResources: [RecipeExternalResource]
}

struct RecipePlanReceipt: Sendable {
    let recipePath: String
    let rx: String
    let arguments: [String]
    let providedResourceSHA256: [String: String]
    let sourceRevision: String
}

struct DeclarativeRecipe: Sendable {
    let path: String
    let declaredName: String?
    let downloads: [RecipeExternalResource]
    let installPatterns: [String]
    let source: Data

    init(path: String, source: Data) throws {
        self.path = path
        self.declaredName = path
        self.source = source
        let text = String(decoding: source, as: UTF8.self)
        var parsedDownloads: [RecipeExternalResource] = []
        var patterns: [String] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") && trimmed.contains("::") {
                let body = trimmed.dropFirst(2)
                let parts = body.components(separatedBy: "::")
                if parts.count == 2, let url = URL(string: parts[1]) {
                    parsedDownloads.append(RecipeExternalResource(path: parts[0], url: url))
                }
            } else if trimmed.hasPrefix("- ") {
                patterns.append(String(trimmed.dropFirst(2)))
            }
        }
        self.downloads = parsedDownloads
        self.installPatterns = patterns
    }
}

struct DeclarativeRecipePlan: Sendable {
    let expectedGeneration: String
    var capturedDownloads: [String: Data] = [:]

    init(
        recipe: DeclarativeRecipe, packageReference: String, selectedRecipe: String,
        arguments: [String], packageFiles: [String: Data], existingFiles: [String: Data],
        sourceRevision: String, expectedGeneration: String,
        packageFileResources: [String: RecipeFileResource],
        existingFileResources: [String: RecipeFileResource],
        userCustomBaseline: [String: Data],
        sharedOpenCCDirectory: URL?
    ) throws {
        self.expectedGeneration = expectedGeneration
    }

    func appending(
        recipe: DeclarativeRecipe, packageReference: String, selectedRecipe: String,
        arguments: [String], packageFiles: [String: Data],
        providedDownloads: [String: Data] = [:],
        expectedDownloadSHA256: [String: String] = [:],
        sourceRevision: String,
        packageFileResources: [String: RecipeFileResource] = [:],
        providedDownloadFiles: [String: RecipeFileResource] = [:]
    ) throws -> DeclarativeRecipePlan {
        var copy = self
        for (k, v) in providedDownloads { copy.capturedDownloads[k] = v }
        return copy
    }
}

struct PreparedSchemeImport: Sendable {
    let schemaIDs: Set<String> = []
    let fileResources: [String: RecipeFileResource] = [:]
    func updatingInstallation(id: String, name: String) throws -> PreparedSchemeImport { self }
    func preparingModels(_ models: [String: RecipeFileResource]) throws -> PreparedSchemeImport { self }
}

enum HotwordsSyncCenter {
    static func carryingHotwords(into importValue: PreparedSchemeImport) throws -> PreparedSchemeImport { importValue }
}

final class SchemeURLDownloadService {
    static let shared = SchemeURLDownloadService()
    struct Result {
        let localFileURLs: [URL]
        let recommendation: String?
    }
    func download(address: String) async throws -> Result {
        throw BackupFailure.message("unused")
    }
}

struct ConfigurationBackupDependencies: Sendable {
    struct Model: Sendable {
        let path: String
        let sha256: String
        let bytes: Int
        let url: URL?
    }
    struct Scheme: Sendable {
        let id: String
        let name: String
        let entry: String
        let revision: String
        let url: URL?
        let target: String?
        let builtin: Bool
        let models: [Model]
        let recipes: [RecipePlanReceipt]
        let customizations: [String: Data]
    }
}

// MARK: - Probe instrumentation (engine lease & batch transport tracking)

final class ProbeState: Sendable {
    struct Snapshot {
        var exclusiveActive = false
        var networkCallsDuringExclusive = 0
        var batchIDsUsed: [Int] = []
        var nextBatchID = 1
        var activeDownloads = 0
        var peakDownloads = 0
        var installedPlans: [DeclarativeRecipePlan] = []
        var shouldFailURL: URL?
        var simulatedResponses: [URL: Data] = [:]
        var simulatedDelaysMs: [URL: Int] = [:]
        var activeInstallation: ActiveRecipe?
        var nextActiveInstallationAfterNetwork: ActiveRecipe?
        var installedSources = InstalledRecipeSources(files: [:], fileResources: [:])
        var workspaceSnapshot = RecipeWorkspaceSnapshot(files: [:], fileResources: [:], userCustomFiles: [:])
    }

    static let shared = ProbeState()
    let lock = OSAllocatedUnfairLock(initialState: Snapshot())

    func reset() {
        lock.withLock { $0 = Snapshot() }
    }
}

final class EngineOwnershipCoordinator: Sendable {
    static let shared = EngineOwnershipCoordinator()

    func withExclusive<T>(_ operation: () async throws -> T) async throws -> T {
        ProbeState.shared.lock.withLock { $0.exclusiveActive = true }
        defer { ProbeState.shared.lock.withLock { $0.exclusiveActive = false } }
        return try await operation()
    }
}

final class HTTPSResourceBatch: Sendable {
    static let defaultMaxConcurrentTransfers = 6

    struct FileDownloadRequest: Sendable, Equatable {
        let path: String
        let url: URL
        let maximumBytes: Int
        let expectedSHA256: String?
        init(path: String, url: URL, maximumBytes: Int = RecipeResourceBudget.modelFile, expectedSHA256: String? = nil) {
            self.path = path
            self.url = url
            self.maximumBytes = maximumBytes
            self.expectedSHA256 = expectedSHA256
        }
    }

    let id: Int
    let maxConcurrentTransfers: Int

    init(maxConcurrentTransfers: Int = defaultMaxConcurrentTransfers) {
        self.maxConcurrentTransfers = max(1, maxConcurrentTransfers)
        self.id = ProbeState.shared.lock.withLock { state in
            let current = state.nextBatchID
            state.nextBatchID += 1
            return current
        }
    }

    func invalidate() {}

    private func fetchSimulated(_ url: URL) async throws -> Data {
        let (delayMs, data, shouldFail) = ProbeState.shared.lock.withLock { state -> (Int, Data?, Bool) in
            if state.exclusiveActive { state.networkCallsDuringExclusive += 1 }
            state.batchIDsUsed.append(self.id)
            state.activeDownloads += 1
            if state.activeDownloads > state.peakDownloads { state.peakDownloads = state.activeDownloads }
            return (state.simulatedDelaysMs[url] ?? 20, state.simulatedResponses[url], state.shouldFailURL == url)
        }
        defer {
            ProbeState.shared.lock.withLock { state in
                state.activeDownloads -= 1
                if let replacement = state.nextActiveInstallationAfterNetwork {
                    state.activeInstallation = replacement
                    state.nextActiveInstallationAfterNetwork = nil
                }
            }
        }
        try await Task.sleep(for: .milliseconds(delayMs))
        try Task.checkCancellation()
        if shouldFail { throw RecipeInstallError.invalidResource("simulated-failure") }
        guard let data else { throw RecipeInstallError.invalidResource("missing-fixture: \(url)") }
        return data
    }

    func fetchBytes(
        _ resources: [RecipeExternalResource],
        maximumBytes: Int = RecipeResourceBudget.sourceFile,
        sourceBudget: Int = RecipeResourceBudget.sourceTotal
    ) async throws -> [String: Data] {
        guard !resources.isEmpty else { return [:] }
        let ordered = try await withThrowingTaskGroup(of: (Int, String, Data).self) { group in
            for (index, resource) in resources.enumerated() {
                group.addTask { (index, resource.path, try await self.fetchSimulated(resource.url)) }
            }
            var buffer = Array<(String, Data)?>(repeating: nil, count: resources.count)
            while let (index, path, data) = try await group.next() {
                buffer[index] = (path, data)
            }
            return buffer.map { $0! }
        }
        var result: [String: Data] = [:]
        for (path, data) in ordered { result[path] = data }
        return result
    }

    func fetchOrdinaryResources(
        _ resources: [RecipeExternalResource],
        maximumBytes: Int = RecipeResourceBudget.sourceFile,
        sourceBudget: Int = RecipeResourceBudget.sourceTotal
    ) async throws -> [String: ProvidedOrdinaryResource] {
        let raw = try await fetchBytes(resources, maximumBytes: maximumBytes, sourceBudget: sourceBudget)
        let total = raw.values.reduce(0) { $0 + $1.count }
        guard total <= sourceBudget else { throw RecipeInstallError.invalidResource("sourceBudgetExceeded") }
        return raw.mapValues { ProvidedOrdinaryResource.capturing($0) }
    }

    func downloadFiles(
        _ requests: [FileDownloadRequest],
        directory: URL,
        modelBudget: Int = RecipeResourceBudget.modelTotal
    ) async throws -> [String: RecipeFileResource] {
        guard !requests.isEmpty else { return [:] }
        let ordered = try await withThrowingTaskGroup(of: (Int, String, RecipeFileResource).self) { group in
            for (index, req) in requests.enumerated() {
                group.addTask {
                    let data = try await self.fetchSimulated(req.url)
                    let file = RecipeFileResource(
                        url: directory.appendingPathComponent(req.path),
                        size: data.count,
                        sha256: "sha-\(data.count)-\(String(decoding: data, as: UTF8.self))")
                    return (index, req.path, file)
                }
            }
            var buffer = Array<(String, RecipeFileResource)?>(repeating: nil, count: requests.count)
            while let (index, path, file) = try await group.next() {
                buffer[index] = (path, file)
            }
            return buffer.map { $0! }
        }
        var result: [String: RecipeFileResource] = [:]
        for (path, file) in ordered { result[path] = file }
        return result
    }
}

struct RecipeDeployment: Sendable { let userDataURL: URL }
struct VerificationResult: Sendable { let receipt: String = "ok" }

actor RecipePackageManager {
    func activeInstallation() async throws -> ActiveRecipe? {
        ProbeState.shared.lock.withLock { $0.activeInstallation }
    }
    nonisolated func prepareRecommended(_ recommendation: String, archiveURLs: [URL]) throws -> PreparedSchemeImport {
        PreparedSchemeImport()
    }
    nonisolated func prepareSync(_ archiveURLs: [URL]) throws -> PreparedSchemeImport {
        PreparedSchemeImport()
    }
    func installSchemeImport(
        _ ready: PreparedSchemeImport, expectedGeneration: String?,
        deploy: @Sendable (RecipeDeployment) async throws -> String
    ) async throws -> String { "ok" }
    func installRecipePlan(
        _ plan: DeclarativeRecipePlan, packageID: String, schemaID: String,
        deploy: @Sendable (RecipeDeployment) async throws -> String
    ) async throws -> String {
        ProbeState.shared.lock.withLock { $0.installedPlans.append(plan) }
        return "ok"
    }
}

@MainActor
final class SchemeImportCenter {
    static let shared = SchemeImportCenter()
    static var modelStagingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("probe-model-staging", isDirectory: true)
    }

    var busy = false
    var error: String?
    var message: String?
    var preparingExternalResource = false
    var acquiredSources: [AcquiredRimeSource] = []
    var providedDownloadFiles: [String: RecipeFileResource] = [:]
    var providedOrdinaryResources: [String: ProvidedOrdinaryResource] = [:]
    var providedResourceURLs: [String: URL] = [:]
    var sourceTask: Task<Void, Never>?
    var sourcePlanInvalidated = false

    func reset() {
        busy = false
        error = nil
        message = nil
        preparingExternalResource = false
        acquiredSources = []
        providedDownloadFiles = [:]
        providedOrdinaryResources = [:]
        providedResourceURLs = [:]
        sourceTask = nil
        sourcePlanInvalidated = false
    }

    func manager(_ id: String) -> RecipePackageManager { RecipePackageManager() }
    func refresh() async {}
    func saveSource(_ url: URL?, packageID: String) -> String? { nil }
    func invalidatePlannedRecipeForResourceEdit() { sourcePlanInvalidated = true }
    func report(_ err: Error) { error = err.localizedDescription }

    func acquireSource(_ target: String, updatingPackageID: String? = nil) -> Task<Void, Never>? {
        Task {}
    }
    func checkSourcePlan(entrySchemaID: String) -> Task<Void, Never>? {
        Task {}
    }
    func installSourcePlan() -> Task<Void, Never>? {
        Task {}
    }
    func waitForSourceStep(_ step: Task<Void, Never>?) async -> Bool {
        guard let step else {
            error = "busy"
            return false
        }
        await step.value
        return !Task.isCancelled
    }

    static func readInstalledSources(resources: URL) async throws -> InstalledRecipeSources {
        ProbeState.shared.lock.withLock { $0.installedSources }
    }
    static func readWorkspaceSnapshot(resources: URL, userConfiguration: URL) async throws -> RecipeWorkspaceSnapshot {
        ProbeState.shared.lock.withLock { $0.workspaceSnapshot }
    }
    static func verifyRecipeDeployment(_ deployment: RecipeDeployment, packageID: String, packageName: String) async throws -> VerificationResult {
        VerificationResult()
    }

// DOWNLOAD_EXTERNAL_RESOURCES
}

@MainActor
enum ConfigurationDependencyRestorer {
// RESTORE_AND_RESOLVE

    static func runRestoreSchemeForProbe(_ scheme: ConfigurationBackupDependencies.Scheme) async throws {
        try await restoreScheme(scheme)
    }
}

// MARK: - Assertions

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct Runner {
    static func main() async {
        do {
            try await testResolveModelsConcurrentAndValidation()
            try await testRestoreSchemeZeroNetworkInExclusiveAndSharedBatch()
            try await testRestoreSchemeDetectsGenerationChange()
            try await testDownloadExternalResourcesAtomicAndBudgeted()
            print("ok: all ConfigurationDependencyRestorer probe cases passed")
        } catch {
            fputs("FAIL: unexpected error: \(error)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    static func testResolveModelsConcurrentAndValidation() async throws {
        let cachedData = Data("cached-model".utf8)
        let cachedSHA = "sha-\(cachedData.count)-cached-model"
        let cachedFile = RecipeFileResource(url: URL(fileURLWithPath: "/tmp/cached.gram"), size: cachedData.count, sha256: cachedSHA)

        let modelA = ConfigurationBackupDependencies.Model(
            path: "a.gram", sha256: "sha-6-modelA", bytes: 6, url: URL(string: "https://example.com/a.gram")!)
        let modelB = ConfigurationBackupDependencies.Model(
            path: "b.gram", sha256: "sha-6-modelB", bytes: 6, url: URL(string: "https://example.com/b.gram")!)
        let modelC = ConfigurationBackupDependencies.Model(
            path: "c.gram", sha256: "sha-6-modelC", bytes: 6, url: URL(string: "https://example.com/c.gram")!)
        let cachedRecord = ConfigurationBackupDependencies.Model(
            path: "cached.gram", sha256: cachedSHA, bytes: cachedData.count, url: URL(string: "https://example.com/cached.gram")!)

        let tracker = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, urls: [URL]()))
        let resolved = try await ConfigurationDependencyRestorer.resolveModels(
            [cachedRecord, modelA, modelB, modelC],
            available: ["cached.gram": cachedFile],
            download: { url in
                tracker.withLock { state in
                    state.active += 1
                    if state.active > state.peak { state.peak = state.active }
                    state.urls.append(url)
                }
                defer { tracker.withLock { $0.active -= 1 } }
                try await Task.sleep(for: .milliseconds(40))
                let stem = url.deletingPathExtension().lastPathComponent
                let payload = "model" + stem.uppercased()
                return RecipeFileResource(
                    url: URL(fileURLWithPath: "/tmp/\(stem).gram"),
                    size: payload.utf8.count,
                    sha256: "sha-\(payload.utf8.count)-\(payload)")
            })

        let stats = tracker.withLock { $0 }
        expect(stats.urls.count == 3, "cached model must be skipped; downloaded \(stats.urls.count)")
        expect(stats.peak >= 2, "missing models must download concurrently; peak was \(stats.peak)")
        expect(resolved["cached.gram"] == cachedFile, "cached model must be preserved")
        expect(resolved["a.gram"]?.sha256 == modelA.sha256, "modelA must be resolved")
        expect(resolved["b.gram"]?.sha256 == modelB.sha256, "modelB must be resolved")
        expect(resolved["c.gram"]?.sha256 == modelC.sha256, "modelC must be resolved")

        // Mismatched sha256 must fail.
        do {
            _ = try await ConfigurationDependencyRestorer.resolveModels(
                [modelA], available: [:],
                download: { _ in RecipeFileResource(url: URL(fileURLWithPath: "/tmp/bad.gram"), size: 6, sha256: "wrong") })
            expect(false, "mismatched sha256 must be rejected")
        } catch is BackupFailure {}

        // Mismatched byte count must fail.
        do {
            _ = try await ConfigurationDependencyRestorer.resolveModels(
                [modelA], available: [:],
                download: { _ in RecipeFileResource(url: URL(fileURLWithPath: "/tmp/bad.gram"), size: 99, sha256: modelA.sha256) })
            expect(false, "mismatched bytes must be rejected")
        } catch is BackupFailure {}
    }

    @MainActor
    static func testRestoreSchemeZeroNetworkInExclusiveAndSharedBatch() async throws {
        ProbeState.shared.reset()
        SchemeImportCenter.shared.reset()

        let urlModel = URL(string: "https://example.com/m1.gram")!
        let urlExt = URL(string: "https://example.com/ext.yaml")!
        let urlDupOld = URL(string: "https://example.com/dup-old.yaml")!
        let urlDupNew = URL(string: "https://example.com/dup-new.yaml")!
        let urlExtra = URL(string: "https://example.com/extra.yaml")!

        let modelBytes = Data("model-1".utf8)
        let extBytes = Data("ext-data".utf8)
        let dupOldBytes = Data("old-value".utf8)
        let dupNewBytes = Data("new-value".utf8)
        let extraBytes = Data("extra-val".utf8)

        let recipe1 = Data("download_files:\n  - shared.yaml::\(urlDupOld.absoluteString)\ninstall_files:\n  - shared.yaml\n".utf8)
        let recipe2 = Data("download_files:\n  - shared.yaml::\(urlDupNew.absoluteString)\n  - extra.yaml::\(urlExtra.absoluteString)\ninstall_files:\n  - shared.yaml\n".utf8)

        ProbeState.shared.lock.withLock { state in
            state.activeInstallation = ActiveRecipe(
                installation: InstalledRecipe(generation: "gen-1", revision: "rev-old"),
                resourceURL: URL(fileURLWithPath: "/tmp/res"),
                userDataURL: URL(fileURLWithPath: "/tmp/user"))
            state.installedSources = InstalledRecipeSources(
                files: ["r1.recipe.yaml": recipe1, "r2.recipe.yaml": recipe2],
                fileResources: [:])
            state.simulatedResponses = [
                urlModel: modelBytes,
                urlExt: extBytes,
                urlDupOld: dupOldBytes,
                urlDupNew: dupNewBytes,
                urlExtra: extraBytes,
            ]
            // Make dup-old finish slower than dup-new to verify last-writer-wins order.
            state.simulatedDelaysMs = [
                urlModel: 20,
                urlExt: 20,
                urlDupOld: 60,
                urlDupNew: 10,
                urlExtra: 30,
            ]
        }

        SchemeImportCenter.shared.acquiredSources = [
            AcquiredRimeSource(
                models: [:],
                externalResources: [
                    RecipeExternalResource(path: "m1.gram", url: urlModel),
                    RecipeExternalResource(path: "ext.yaml", url: urlExt),
                ])
        ]

        let scheme = ConfigurationBackupDependencies.Scheme(
            id: "pkg-1", name: "Pkg", entry: "demo", revision: "rev-new",
            url: nil, target: "owner/repo", builtin: false,
            models: [
                ConfigurationBackupDependencies.Model(
                    path: "m1.gram",
                    sha256: "sha-\(modelBytes.count)-model-1",
                    bytes: modelBytes.count,
                    url: urlModel)
            ],
            recipes: [
                RecipePlanReceipt(recipePath: "r1.recipe.yaml", rx: "r1", arguments: [], providedResourceSHA256: [:], sourceRevision: "rev-new"),
                RecipePlanReceipt(recipePath: "r2.recipe.yaml", rx: "r2", arguments: [], providedResourceSHA256: [:], sourceRevision: "rev-new"),
            ],
            customizations: [:])

        try await ConfigurationDependencyRestorer.runRestoreSchemeForProbe(scheme)

        let snapshot = ProbeState.shared.lock.withLock { $0 }
        expect(snapshot.networkCallsDuringExclusive == 0, "zero network requests may run inside withExclusive; got \(snapshot.networkCallsDuringExclusive)")
        expect(snapshot.batchIDsUsed.count == 5, "expected 5 network downloads (1 model + 1 external + 3 recipe); got \(snapshot.batchIDsUsed.count)")
        expect(Set(snapshot.batchIDsUsed).count == 1, "all downloads in restoreScheme must share one HTTPSResourceBatch; batch IDs: \(snapshot.batchIDsUsed)")
        expect(snapshot.installedPlans.count == 1, "expected 1 installed plan")
        expect(snapshot.installedPlans[0].capturedDownloads["shared.yaml"] == dupNewBytes, "duplicate-path last-writer-wins order must be preserved")
        expect(snapshot.installedPlans[0].capturedDownloads["extra.yaml"] == extraBytes, "extra recipe download must be present")
        expect(SchemeImportCenter.shared.providedOrdinaryResources["ext.yaml"]?.data == extBytes, "external resource must be committed")
    }

    @MainActor
    static func testRestoreSchemeDetectsGenerationChange() async throws {
        ProbeState.shared.reset()
        SchemeImportCenter.shared.reset()

        let urlRec = URL(string: "https://example.com/rec.yaml")!
        let recipe = Data("download_files:\n  - rec.yaml::\(urlRec.absoluteString)\ninstall_files:\n  - rec.yaml\n".utf8)

        ProbeState.shared.lock.withLock { state in
            state.activeInstallation = ActiveRecipe(
                installation: InstalledRecipe(generation: "gen-1", revision: "rev-1"),
                resourceURL: URL(fileURLWithPath: "/tmp/res"),
                userDataURL: URL(fileURLWithPath: "/tmp/user"))
            state.nextActiveInstallationAfterNetwork = ActiveRecipe(
                installation: InstalledRecipe(generation: "gen-2", revision: "rev-1"),
                resourceURL: URL(fileURLWithPath: "/tmp/res2"),
                userDataURL: URL(fileURLWithPath: "/tmp/user2"))
            state.installedSources = InstalledRecipeSources(files: ["r.recipe.yaml": recipe], fileResources: [:])
            state.simulatedResponses = [urlRec: Data("payload".utf8)]
        }

        let scheme = ConfigurationBackupDependencies.Scheme(
            id: "pkg-gen", name: "Pkg", entry: "demo", revision: "rev-1",
            url: nil, target: nil, builtin: false, models: [],
            recipes: [
                RecipePlanReceipt(recipePath: "r.recipe.yaml", rx: "r", arguments: [], providedResourceSHA256: [:], sourceRevision: "rev-1")
            ],
            customizations: [:])

        do {
            try await ConfigurationDependencyRestorer.runRestoreSchemeForProbe(scheme)
            expect(false, "generation change during network fetch must abort restoreScheme")
        } catch is BackupFailure {}
        let plans = ProbeState.shared.lock.withLock { $0.installedPlans.count }
        expect(plans == 0, "no plan may be installed after generation mismatch")
    }

    @MainActor
    static func testDownloadExternalResourcesAtomicAndBudgeted() async throws {
        ProbeState.shared.reset()
        SchemeImportCenter.shared.reset()

        let urlOK = URL(string: "https://example.com/ok.yaml")!
        let urlFail = URL(string: "https://example.com/fail.yaml")!
        let urlBig1 = URL(string: "https://example.com/big1.yaml")!
        let urlBig2 = URL(string: "https://example.com/big2.yaml")!

        ProbeState.shared.lock.withLock { state in
            state.simulatedResponses = [
                urlOK: Data("good".utf8),
                urlFail: Data("bad".utf8),
                urlBig1: Data(repeating: 0x41, count: 160),
                urlBig2: Data(repeating: 0x42, count: 160),
            ]
            state.shouldFailURL = urlFail
        }

        let center = SchemeImportCenter.shared
        // Atomic rollback on error: ok.yaml must NOT be committed when fail.yaml fails.
        _ = await center.waitForSourceStep(
            center.downloadExternalResources([
                RecipeExternalResource(path: "ok.yaml", url: urlOK),
                RecipeExternalResource(path: "fail.yaml", url: urlFail),
            ]))
        expect(center.error != nil, "failing batch must report error")
        expect(center.providedOrdinaryResources.isEmpty, "failed batch must commit zero partial entries")

        // Combined ordinary resource budget check: 160 + 160 > 256 must fail atomically.
        center.reset()
        ProbeState.shared.lock.withLock { $0.shouldFailURL = nil }
        _ = await center.waitForSourceStep(
            center.downloadExternalResources([
                RecipeExternalResource(path: "big1.yaml", url: urlBig1),
                RecipeExternalResource(path: "big2.yaml", url: urlBig2),
            ]))
        expect(center.error != nil, "over-budget ordinary batch must fail")
        expect(center.providedOrdinaryResources.isEmpty, "over-budget batch must commit zero entries")
    }
}
'''
