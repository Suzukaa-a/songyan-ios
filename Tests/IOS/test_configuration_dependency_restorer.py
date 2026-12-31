"""ConfigurationDependencyRestorer exclusive lease and generation-recheck probe.

Splices the production `restoreScheme` method from HostApp and verifies:
- `EngineOwnershipCoordinator.shared.withExclusive` is not held while recipe files download.
- A workspace generation change during the download is refused before installing the plan.
"""
import sys
import unittest

from swift_probe import ROOT, compile_swift, run, scratch_directory, section

RESTORER = "Apps/HostApp/ConfigurationDependencyRestorer.swift"


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Swift")
class ConfigurationDependencyRestorerTests(unittest.TestCase):
    def test_restore_releases_lease_during_download_and_refuses_changed_generation(self):
        text = (ROOT / RESTORER).read_text(encoding="utf-8")
        restore_scheme = section(
            text,
            "    private static func restoreScheme(",
            "\n    static func resolveModels(",
        )
        if "func restoreScheme(" not in restore_scheme:
            raise AssertionError("production restoreScheme not found")
        harness = SOURCE.replace("// RESTORE_SCHEME", restore_scheme)
        with scratch_directory("configuration-dependency-restorer") as directory:
            generated = directory / "ConfigurationDependencyRestorerProbe.swift"
            generated.write_text(harness, encoding="utf-8")
            binary = compile_swift(directory, [generated], library=True)
            print(run([str(binary)]), end="")


SOURCE = r'''
import Foundation

enum BackupFailure: Error { case message(String) }
enum RecipeInstallError: Error { case busy }
enum ProductionInputAvailability { static func isRetiredPackage(_ id: String) -> Bool { false } }
struct RecipeExternalResource: Sendable { let path: String; let url: URL }
struct RecipeFileResource: Sendable { let url: URL; let size: Int; let sha256: String }
struct InstalledRecipe: Sendable { let generation: String; let revision: String }
struct ActiveRecipe: Sendable { let installation: InstalledRecipe; let resourceURL: URL; let userDataURL: URL }
struct RecipeWorkspaceSnapshot: Sendable {
    let files: [String: Data]; let fileResources: [String: RecipeFileResource]; let userCustomFiles: [String: Data]
}
struct InstalledRecipeSources: Sendable { let files: [String: Data]; let fileResources: [String: RecipeFileResource] }
struct AcquiredRimeSource: Sendable {
    let models: [String: RecipeFileResource]; let externalResources: [RecipeExternalResource]
}
struct RecipePlanReceipt: Sendable {
    let recipePath: String; let rx: String; let arguments: [String]
    let providedResourceSHA256: [String: String]; let sourceRevision: String
}
struct Deployment: Sendable { let userDataURL: URL }
struct DeploymentVerification: Sendable { let receipt: String }
enum RecipeResourceBudget {
    static let sourceFile = 1024
    static func isModel(_ path: String) -> Bool { path.hasSuffix(".gram") }
}

struct DeclarativeRecipe: Sendable {
    let path: String; let declaredName: String?; let downloads: [RecipeExternalResource]; let installPatterns: [String]
    init(path: String, source: Data) throws {
        self.path = path
        self.declaredName = path
        var dl: [RecipeExternalResource] = []
        var patterns: [String] = []
        for line in String(decoding: source, as: UTF8.self).split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") && trimmed.contains("::") {
                let parts = trimmed.dropFirst(2).components(separatedBy: "::")
                if parts.count == 2, let url = URL(string: parts[1]) {
                    dl.append(RecipeExternalResource(path: parts[0], url: url))
                }
            } else if trimmed.hasPrefix("- ") {
                patterns.append(String(trimmed.dropFirst(2)))
            }
        }
        self.downloads = dl
        self.installPatterns = patterns
    }
}

struct DeclarativeRecipePlan: Sendable {
    let expectedGeneration: String
    var downloads: [String: Data] = [:]
    init(
        recipe: DeclarativeRecipe, packageReference: String, selectedRecipe: String, arguments: [String],
        packageFiles: [String: Data], existingFiles: [String: Data], sourceRevision: String,
        expectedGeneration: String, packageFileResources: [String: RecipeFileResource],
        existingFileResources: [String: RecipeFileResource], userCustomBaseline: [String: Data],
        sharedOpenCCDirectory: URL?
    ) throws { self.expectedGeneration = expectedGeneration }
    func appending(
        recipe: DeclarativeRecipe, packageReference: String, selectedRecipe: String, arguments: [String],
        packageFiles: [String: Data], providedDownloads: [String: Data] = [:],
        expectedDownloadSHA256: [String: String] = [:], sourceRevision: String,
        packageFileResources: [String: RecipeFileResource] = [:],
        providedDownloadFiles: [String: RecipeFileResource] = [:]
    ) throws -> DeclarativeRecipePlan {
        var copy = self
        copy.downloads.merge(providedDownloads) { _, new in new }
        return copy
    }
}

struct PreparedSchemeImport: Sendable {
    let fileResources: [String: RecipeFileResource] = [:]
    let schemaIDs: Set<String> = []
    func updatingInstallation(id: String, name: String) throws -> PreparedSchemeImport { self }
    func preparingModels(_ models: [String: RecipeFileResource]) throws -> PreparedSchemeImport { self }
}
enum HotwordsSyncCenter { static func carryingHotwords(into p: PreparedSchemeImport) throws -> PreparedSchemeImport { p } }
final class SchemeURLDownloadService {
    static let shared = SchemeURLDownloadService()
    struct Result: Sendable { let localFileURLs: [URL] = []; let recommendation: String? = nil }
    func download(address: String) async throws -> Result { Result() }
}

enum ConfigurationBackupDependencies {
    struct Model: Sendable { let path: String; let url: URL?; let sha256: String; let bytes: Int }
    struct Scheme: Sendable {
        let id: String; let name: String; let entry: String; let revision: String; let builtin: Bool
        let url: URL?; let target: String?; let models: [Model]; let recipes: [RecipePlanReceipt]
        let customizations: [String: Data]
    }
}

@MainActor
final class EngineOwnershipCoordinator {
    static let shared = EngineOwnershipCoordinator()
    var leaseHeld = false
    func withExclusive<T>(_ body: @MainActor () async throws -> T) async throws -> T {
        leaseHeld = true
        defer { leaseHeld = false }
        return try await body()
    }
}

@MainActor
final class RecipePackageManager {
    static var onFetch: (@MainActor (URL) -> Void)?
    static var fetchLeaseStates: [Bool] = []
    var generation = "gen-1"
    var installedPlans: [DeclarativeRecipePlan] = []

    func activeInstallation() async throws -> ActiveRecipe? {
        ActiveRecipe(
            installation: InstalledRecipe(generation: generation, revision: "rev-1"),
            resourceURL: URL(fileURLWithPath: "/tmp/res"), userDataURL: URL(fileURLWithPath: "/tmp/user"))
    }
    nonisolated func prepareRecommended(_ r: String, archiveURLs: [URL]) throws -> PreparedSchemeImport {
        PreparedSchemeImport()
    }
    nonisolated func prepareSync(_ urls: [URL]) throws -> PreparedSchemeImport { PreparedSchemeImport() }
    func installSchemeImport(
        _ p: PreparedSchemeImport, expectedGeneration: String?,
        verify: @MainActor (Deployment) async throws -> String
    ) async throws {}
    func installRecipePlan(
        _ plan: DeclarativeRecipePlan, packageID: String, schemaID: String,
        verify: @MainActor (Deployment) async throws -> String
    ) async throws {
        installedPlans.append(plan)
        _ = try await verify(Deployment(userDataURL: URL(fileURLWithPath: "/tmp/user")))
    }
    static func fetchHTTPBytes(_ url: URL, maximumBytes: Int) async throws -> Data {
        fetchLeaseStates.append(EngineOwnershipCoordinator.shared.leaseHeld)
        onFetch?(url)
        return Data("bytes:\(url.lastPathComponent)".utf8)
    }
}

@MainActor
final class SchemeImportCenter {
    static let shared = SchemeImportCenter()
    static var installedSources = InstalledRecipeSources(files: [:], fileResources: [:])
    var busy = false
    var error: String?
    var acquiredSources: [AcquiredRimeSource] = []
    var providedDownloadFiles: [String: RecipeFileResource] = [:]
    var sourceTask: Task<Void, Never>?
    var packageManager = RecipePackageManager()

    func manager(_ id: String) -> RecipePackageManager { packageManager }
    func waitForSourceStep(_ task: Task<Void, Never>?) async -> Bool { true }
    func acquireSource(_ target: String, updatingPackageID: String) -> Task<Void, Never>? { nil }
    func downloadExternalResource(_ requirement: RecipeExternalResource) {}
    func checkSourcePlan(entrySchemaID: String) -> Task<Void, Never>? { nil }
    func installSourcePlan() -> Task<Void, Never>? { nil }
    func saveSource(_ url: URL?, packageID: String) -> Bool { true }
    func refresh() async {}
    static func readInstalledSources(resources: URL) async throws -> InstalledRecipeSources { installedSources }
    static func readWorkspaceSnapshot(resources: URL, userConfiguration: URL) async throws -> RecipeWorkspaceSnapshot {
        RecipeWorkspaceSnapshot(files: [:], fileResources: [:], userCustomFiles: [:])
    }
    static func verifyRecipeDeployment(
        _ deployment: Deployment, packageID: String, packageName: String
    ) async throws -> DeploymentVerification { DeploymentVerification(receipt: "ok") }
}

@MainActor
enum ConfigurationDependencyRestorer {
    // RESTORE_SCHEME

    static func resolveModels(
        _ records: [ConfigurationBackupDependencies.Model], available: [String: RecipeFileResource]
    ) async throws -> [String: RecipeFileResource] { available }

    static func runRestore(_ scheme: ConfigurationBackupDependencies.Scheme) async throws {
        try await restoreScheme(scheme)
    }
}

@main
@MainActor
struct Probe {
    static func expect(_ condition: Bool, _ message: String) {
        if !condition { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    static func main() async throws {
        let recipeYAML = "download_files:\n  - extra.yaml::https://example.com/extra.yaml\ninstall_files:\n  - extra.yaml\n"
        SchemeImportCenter.installedSources = InstalledRecipeSources(
            files: ["extras.recipe.yaml": Data(recipeYAML.utf8)], fileResources: [:])
        let scheme = ConfigurationBackupDependencies.Scheme(
            id: "pkg", name: "Pkg", entry: "entry", revision: "rev-1", builtin: false,
            url: nil, target: nil, models: [],
            recipes: [RecipePlanReceipt(
                recipePath: "extras.recipe.yaml", rx: "pkg:extras", arguments: [],
                providedResourceSHA256: [:], sourceRevision: "rev-1")],
            customizations: [:])

        // 1. Download runs outside the exclusive engine lease and installs with expected generation.
        let manager = SchemeImportCenter.shared.packageManager
        manager.generation = "gen-1"
        manager.installedPlans = []
        RecipePackageManager.fetchLeaseStates = []
        RecipePackageManager.onFetch = nil

        try await ConfigurationDependencyRestorer.runRestore(scheme)
        expect(RecipePackageManager.fetchLeaseStates == [false], "lease must not be held during fetch")
        expect(manager.installedPlans.count == 1, "plan should install when generation is unchanged")
        expect(manager.installedPlans[0].expectedGeneration == "gen-1", "expectedGeneration mismatch")
        expect(
            manager.installedPlans[0].downloads["extra.yaml"] == Data("bytes:extra.yaml".utf8),
            "fetched download must be passed to plan")

        // 2. Generation changing during download must be refused before installing.
        manager.generation = "gen-1"
        manager.installedPlans = []
        RecipePackageManager.fetchLeaseStates = []
        RecipePackageManager.onFetch = { _ in manager.generation = "gen-2" }

        var refused = false
        do {
            try await ConfigurationDependencyRestorer.runRestore(scheme)
        } catch is BackupFailure {
            refused = true
        }
        expect(RecipePackageManager.fetchLeaseStates == [false], "lease must not be held during fetch")
        expect(refused, "changed generation must be refused with BackupFailure")
        expect(manager.installedPlans.isEmpty, "plan must not install after generation change")
        print("OK")
    }
}
'''

if __name__ == "__main__":
    unittest.main()
