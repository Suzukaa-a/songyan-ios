import CryptoKit
import Foundation
import KeyboardCore
import OSLog
import PackageManager
import RimeBridge
import SwiftUI

extension SchemeImportCenter {
    // MARK: - Externally supplied resources (models etc.)

    struct DownloadedModelSource: Codable, Sendable {
        let sha256: String
        let url: URL
    }

    /// Keep provenance across a plain ZIP install as well as recipe installs. A URL belongs to
    /// the exact downloaded bytes, so replacing a model cannot inherit a stale download address.
    func recordModelSources(packageID: String, models: [String: RecipeFileResource]) {
        let file = Self.storeRoot.appendingPathComponent(packageID).appendingPathComponent("model-sources.json")
        do {
            var records =
                FileManager.default.fileExists(atPath: file.path)
                ? try JSONDecoder().decode([String: DownloadedModelSource].self, from: Data(contentsOf: file)) : [:]
            records = records.filter { models[$0.key]?.sha256 == $0.value.sha256 }
            for (path, model) in models {
                if let url = providedResourceURLs[path] {
                    records[path] = DownloadedModelSource(sha256: model.sha256, url: url)
                }
            }
            try JSONEncoder().encode(records).write(to: file, options: .atomic)
        } catch {
            userNotice = String(localized: "输入方案已安装，但没能记住模型的下载地址。恢复备份时需要重新添加这个模型。")
        }
    }

    /// Private staging for captured/downloaded external resources. Snapshots live here until
    /// the plan's install copies them into a generation; never inside a package store slot.
    static var modelStagingDirectory: URL {
        HostStorePaths.applicationSupport.appendingPathComponent("RecipeModelStaging", isDirectory: true)
    }

    /// User picked a local file for a declared download requirement. The security-scoped lease
    /// starts synchronously here and is held until the async capture finishes (the snapshot is
    /// then process-readable and independent of the picker URL). The key is the recipe-declared
    /// `requirement.path`, not the picked filename; the actual SHA/size fix the real identity.
    /// Declared-model requirements keep file references (`*.gram`; the reference itself holds a temp-file lease).
    /// Ordinary resources use bounded bytes. Replacing an entry releases the old reference's staging lease; never delete files by hand.
    func provideExternalResource(_ url: URL, requirementPath: String) {
        guard !busy else {
            message = String(localized: "另一项操作正在进行，请稍后再试。")
            return
        }
        invalidatePlannedRecipeForResourceEdit()
        let isModel = RecipeResourceBudget.isModel(requirementPath)
        let expectsDatabase = Prediction.isDatabasePath(requirementPath)
        let ext = url.pathExtension.lowercased()
        let validModelExt = expectsDatabase ? (ext == "db") : (ext == "gram" || ext == "sygr")
        if isModel, !validModelExt {
            HostLog.append("external resource type mismatch: \(requirementPath) <- \(url.lastPathComponent)")
            error =
                expectsDatabase
                ? String(localized: "需要联想词库文件（.db）。")
                : String(localized: "需要语法模型文件（.sygr 或 .gram）。")
            return
        }
        busy = true
        error = nil
        preparingExternalResource = true
        HostLog.append("reading external resource: \(requirementPath)")
        message = String(localized: "正在读取文件…")
        // The lease must start in this picker callback, before any suspension point.
        let scoped = url.isFileURL && url.startAccessingSecurityScopedResource()
        sourceTask = Task {
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
                busy = false
                preparingExternalResource = false
            }
            do {
                if isModel {
                    let asset = try await RecipeFileResource.capture(
                        from: url, directory: Self.modelStagingDirectory,
                        maximumBytes: RecipeResourceBudget.maximumFileBytes(requirementPath))
                    try Task.checkCancellation()
                    if requirementPath.hasSuffix(".sygr"), !SongyanLMRuntime.validateSygrFile(at: asset.url) {
                        throw RecipeInstallError.invalidResource(String(localized: "所选文件不是可用的语法模型（.sygr）。"))
                    }
                    providedOrdinaryResources[requirementPath] = nil
                    providedDownloadFiles[requirementPath] = asset
                    providedResourceURLs[requirementPath] = nil
                    message = String(localized: "已添加文件（\(HostStorePaths.fileSizeText(asset.size))）。")
                } else {
                    // Ordinary resources are read as bounded immutable bytes on a background task; the SHA/size identity
                    // is pinned from those same bytes, and cancel is forwarded to the reader.
                    let maximumBytes = RecipeResourceBudget.maximumFileBytes(requirementPath)
                    let remainingTotal =
                        RecipeResourceBudget.sourceTotal
                        - providedOrdinaryResources.values.reduce(0) { $0 + $1.size }
                    let budget = providedOrdinaryResources
                    let sourceURL = url
                    let task = Task.detached(priority: .userInitiated) { () throws -> ProvidedOrdinaryResource in
                        let info = try sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        guard info.isSymbolicLink != true, info.isRegularFile == true else {
                            throw RecipeInstallError.invalidResource(
                                String(localized: "文件类型不支持：\(sourceURL.lastPathComponent)"))
                        }
                        let resource = try RecipePackageManager.readLocalOrdinaryResource(
                            sourceURL,
                            maximumBytes: min(maximumBytes, max(remainingTotal, 0)))
                        var sizes = budget.mapValues(\.size)
                        sizes[requirementPath] = resource.size
                        try RecipeResourceBudget.validate(sizes)
                        return resource
                    }
                    let resource: ProvidedOrdinaryResource
                    do {
                        resource = try await withTaskCancellationHandler(
                            operation: { try await task.value },
                            onCancel: { task.cancel() })
                    }
                    try Task.checkCancellation()
                    providedDownloadFiles[requirementPath] = nil
                    providedOrdinaryResources[requirementPath] = resource
                    providedResourceURLs[requirementPath] = nil
                    message = String(localized: "已添加文件（\(HostStorePaths.fileSizeText(resource.size))）。")
                }
            } catch is CancellationError {
                message = String(localized: "已取消。")
            } catch {
                report(error)
                message = nil
            }
        }
    }

    /// Explicit user-requested acquisition from the requirement's own declared HTTPS URL.
    /// Not a default download and not tied to any preset: nothing happens without this tap,
    /// and the destination bytes are fixed by the actual SHA recorded in the plan receipt.
    /// Models are downloaded to disk as file references via URLSession; ordinary resources are collected as immutable bytes within budget
    /// with the SHA/size identity pinned in the same background fetch; the MainActor only publishes the identity.
    func downloadExternalResource(_ requirement: RecipeExternalResource) {
        guard !busy else {
            message = String(localized: "另一项操作正在进行，请稍后。")
            return
        }
        invalidatePlannedRecipeForResourceEdit()
        busy = true
        error = nil
        preparingExternalResource = true
        HostLog.append("downloading external resource: \(requirement.path)")
        message = String(localized: "正在下载…")
        let isModel = RecipeResourceBudget.isModel(requirement.path)
        sourceTask = Task {
            defer {
                busy = false
                preparingExternalResource = false
            }
            do {
                if isModel {
                    let asset = try await RecipeFileResource.download(
                        from: requirement.url, directory: Self.modelStagingDirectory,
                        maximumBytes: RecipeResourceBudget.maximumFileBytes(requirement.path))
                    try Task.checkCancellation()
                    providedOrdinaryResources[requirement.path] = nil
                    providedDownloadFiles[requirement.path] = asset
                    providedResourceURLs[requirement.path] = requirement.url
                    message = String(localized: "已下载（\(HostStorePaths.fileSizeText(asset.size))）。")
                } else {
                    let resource = try await RecipePackageManager.fetchOrdinaryResource(
                        requirement.url,
                        maximumBytes: RecipeResourceBudget.maximumFileBytes(requirement.path))
                    var sizes = providedOrdinaryResources.mapValues(\.size)
                    sizes[requirement.path] = resource.size
                    try RecipeResourceBudget.validate(sizes)
                    try Task.checkCancellation()
                    providedDownloadFiles[requirement.path] = nil
                    providedOrdinaryResources[requirement.path] = resource
                    providedResourceURLs[requirement.path] = requirement.url
                    message = String(localized: "已下载（\(HostStorePaths.fileSizeText(resource.size))）。")
                }
            } catch is CancellationError {
                message = String(localized: "已取消。")
            } catch {
                report(error)
                message = nil
            }
        }
    }

    /// Downloads all uncached external resources concurrently through a shared batch transport,
    /// validates combined ordinary resource budgets, and commits all results atomically on `@MainActor`.
    @discardableResult
    func downloadExternalResources(
        _ requirements: [RecipeExternalResource],
        batch: HTTPSResourceBatch? = nil
    ) -> Task<Void, Never>? {
        guard !busy else {
            message = String(localized: "另一项操作正在进行，请稍后。")
            return nil
        }
        var seenPaths = Set<String>()
        var pending: [RecipeExternalResource] = []
        for requirement in requirements.reversed() {
            guard seenPaths.insert(requirement.path).inserted else { continue }
            if RecipeResourceBudget.isModel(requirement.path), providedDownloadFiles[requirement.path] != nil {
                continue
            }
            pending.append(requirement)
        }
        pending.reverse()
        guard !pending.isEmpty else {
            let noop = Task {}
            sourceTask = noop
            return noop
        }
        invalidatePlannedRecipeForResourceEdit()
        busy = true
        error = nil
        preparingExternalResource = true
        HostLog.append("downloading external resources: \(pending.count)")
        message = String(localized: "正在下载…")
        let modelDirectory = Self.modelStagingDirectory
        let modelRequests = pending.compactMap { requirement -> HTTPSResourceBatch.FileDownloadRequest? in
            guard RecipeResourceBudget.isModel(requirement.path) else { return nil }
            return HTTPSResourceBatch.FileDownloadRequest(
                path: requirement.path,
                url: requirement.url,
                maximumBytes: RecipeResourceBudget.maximumFileBytes(requirement.path))
        }
        let ordinaryRequests = pending.filter { !RecipeResourceBudget.isModel($0.path) }
        let ordinaryPaths = Set(ordinaryRequests.map(\.path))
        let retainedOrdinaryBytes = providedOrdinaryResources
            .filter { !ordinaryPaths.contains($0.key) }
            .values
            .reduce(0) { $0 + $1.size }
        let remainingOrdinaryBudget = max(0, RecipeResourceBudget.sourceTotal - retainedOrdinaryBytes)
        let pendingRequirements = pending
        let step = Task {
            defer {
                busy = false
                preparingExternalResource = false
            }
            let ownedBatch = batch == nil ? HTTPSResourceBatch() : nil
            defer { ownedBatch?.invalidate() }
            let activeBatch = batch ?? ownedBatch!
            do {
                async let downloadedModels = activeBatch.downloadFiles(
                    modelRequests, directory: modelDirectory)
                async let downloadedOrdinary = activeBatch.fetchOrdinaryResources(
                    ordinaryRequests, sourceBudget: remainingOrdinaryBudget)
                let (fetchedModels, fetchedOrdinary) = try await (downloadedModels, downloadedOrdinary)
                var sizes = providedOrdinaryResources.mapValues(\.size)
                for (path, resource) in fetchedOrdinary {
                    sizes[path] = resource.size
                }
                try RecipeResourceBudget.validate(sizes)
                try Task.checkCancellation()
                var totalBytes = 0
                for requirement in pendingRequirements {
                    if let asset = fetchedModels[requirement.path] {
                        providedOrdinaryResources[requirement.path] = nil
                        providedDownloadFiles[requirement.path] = asset
                        providedResourceURLs[requirement.path] = requirement.url
                        totalBytes += asset.size
                    } else if let resource = fetchedOrdinary[requirement.path] {
                        providedDownloadFiles[requirement.path] = nil
                        providedOrdinaryResources[requirement.path] = resource
                        providedResourceURLs[requirement.path] = requirement.url
                        totalBytes += resource.size
                    }
                }
                message = String(localized: "已下载（\(HostStorePaths.fileSizeText(totalBytes))）。")
            } catch is CancellationError {
                message = String(localized: "已取消。")
            } catch {
                report(error)
                message = nil
            }
        }
        sourceTask = step
        return step
    }

    /// Remove a provided resource. Data entries drop with the dictionary; file-reference
    /// entries release their temporary snapshot lease. Fails soft; planning simply
    /// goes back to requiring the resource explicitly. Removing invalidates a pending
    /// plan — the old plan was built against different resource bytes.
    func removeProvidedExternalResource(requirementPath: String) {
        guard busy == false else { return }
        invalidatePlannedRecipeForResourceEdit()
        providedOrdinaryResources[requirementPath] = nil
        providedDownloadFiles[requirementPath] = nil
        providedResourceURLs[requirementPath] = nil
    }

    /// Any external resource add/remove/replace immediately revokes the current plan.
    private func invalidatePlannedRecipeForResourceEdit() {
        sourcePlan = nil
        // A resource add/remove/replace is a new user action, not a "retry of the last chosen operation"; clear the captured retry intent
        // so a retry after a failed resource preparation does not replay an earlier install action.
        retryState.succeeded()
        guard plannedRecipe != nil else { return }
        plannedRecipe = nil
        plannedDiagnostics = [String(localized: "文件已更改，请重新检查。")]
    }

    /// After the root recipe selection, its parameters or the stages change, the old plan no longer matches the current input; revoke it immediately.
    func invalidatePlannedRecipeForRootChange() {
        guard plannedRecipe != nil else { return }
        plannedRecipe = nil
        plannedDiagnostics = [String(localized: "选项已更改，请重新检查。")]
    }

    /// Reset recipe-planning state, dropping provided external resources (the staging
    /// snapshots are re-creatable from their sources; nothing here is user learning data).
    func resetRecipePlanningState() {
        plannedRecipe = nil
        plannedDiagnostics = []
        recipes = []
        recipeDiscoveryErrors = []
        providedDownloadFiles = [:]
        providedResourceURLs = [:]
        providedOrdinaryResources = [:]
    }
}
