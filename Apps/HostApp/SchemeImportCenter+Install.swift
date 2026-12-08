import CryptoKit
import Foundation
import KeyboardCore
import OSLog
import PackageManager
import RimeBridge
import SwiftUI
import UIKit

extension SchemeImportCenter {
    func beginSourceImport() {
        guard !busy else { return }
        declinePackageLearning()
        prepared = nil
        preparedSourceURL = nil
        lastInstalledPackageID = nil
        installedWorkspace = nil
        error = nil
        message = nil
        userNotice = nil
        diagnostics = []
        retryState.succeeded()
        resetRecipePlanningState()
    }

    func accept(
        _ urls: [URL], sourceURL: URL? = nil, recommendation: RecommendedSchemeSource? = nil,
        onFinished: (() -> Void)? = nil
    ) {
        guard !busy else {
            message = String(localized: "上一项导入还没完成，请稍后再选择文件。")
            onFinished?()
            return
        }
        guard !urls.isEmpty else {
            onFinished?()
            return
        }
        let capture = ImportCapture(target: nil, sourceURL: sourceURL, recommendation: recommendation)
        Task {
            defer { onFinished?() }
            await prepareRecognizedImport(urls, capture: capture)
        }
    }

    /// Fixed context of one import attempt: the installed package it updates (nil = new install) and
    /// the source URL recorded with it, resolved once so later center state cannot retarget it.
    struct ImportCapture {
        let target: InstalledPackage?
        let sourceURL: URL?
        let recommendation: RecommendedSchemeSource?

        init(target: InstalledPackage?, sourceURL: URL?, recommendation: RecommendedSchemeSource? = nil) {
            self.target = target
            self.sourceURL = sourceURL
            self.recommendation = recommendation
        }
    }

    /// Recognition phase shared by `accept` and the direct update: reads the chosen files, and for an
    /// update also proves the package identity from the files themselves (`updatingInstallation`).
    /// `busy` is cleared once the result is in `prepared`, so an update can install right after.
    @discardableResult
    func prepareRecognizedImport(_ urls: [URL], capture: ImportCapture) async -> Bool {
        guard !busy else {
            message = String(localized: "上一项导入还没完成，请稍后再选择文件。")
            return false
        }
        let leases = urls.map { ($0, $0.startAccessingSecurityScopedResource()) }
        declinePackageLearning()
        busy = true
        error = nil
        prepared = nil
        preparedSourceURL = capture.sourceURL
        diagnostics = []
        userNotice = nil
        lastInstalledPackageID = nil
        lastMissingFeatures = []
        retryState.succeeded()
        resetRecipePlanningState()
        message =
            urls.count == 1 || capture.recommendation != nil
            ? String(localized: "正在读取…")
            : String(localized: "正在读取 \(urls.count) 个文件…")
        defer {
            busy = false
            for (url, scoped) in leases where scoped { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let reader = manager("inspection")
            // ZIP extraction/directory reads are heavy IO: run on a background serial queue, with the security-scope lease held until the read completes.
            // A synchronous package read would block the MainActor, so await the background result explicitly.
            let picked = urls
            let recommendation = capture.recommendation
            // Importing a scheme that is already installed replaces it: the same main input method
            // means the same scheme, so newer files become a new version of that package instead of
            // a second copy. Learning data and the recorded download address stay with it.
            let known = installedPackages.map {
                InstalledSchemeIdentity(id: $0.id, name: $0.name, entrySchemaID: $0.active.installation.schemaID)
            }
            let installedResources = Dictionary(
                installedPackages.map { ($0.id, $0.active.resourceURL) }, uniquingKeysWith: { first, _ in first })
            let explicit = capture.target.map {
                InstalledSchemeIdentity(
                    id: $0.id, name: $0.name,
                    entrySchemaID: $0.active.installation.schemaID)
            }
            // A package may use files another installed package provides, as a desktop Rime shares
            // one folder between packages, dependency packages first; the one being updated does not
            // lend its own old files.
            let lenders = lenders(excluding: explicit?.id)
            let provide = RecipePackageManager.providedFiles(from: lenders)
            let packageName = Self.packageName(from: capture.sourceURL)
            let result = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<PreparedSchemeImport, Error>) in
                DispatchQueue(label: "scheme-import.read", qos: .userInitiated).async {
                    continuation.resume(
                        with: Result {
                            let imported =
                                if let recommendation {
                                    try reader.prepareRecommended(recommendation, archiveURLs: picked)
                                } else {
                                    try reader.prepareSync(picked, packageName: packageName, provide: provide)
                                }
                            let existing =
                                explicit
                                ?? known.first { $0.id == imported.declaration.id }
                                ?? SchemeReimport.replacing(
                                    entrySchemaID: imported.manifest.schemaID,
                                    importedID: imported.declaration.id, installed: known)
                            guard let existing else { return imported }
                            let update = try imported.updatingInstallation(id: existing.id, name: existing.name)
                            // Grammar models the user added to the installed version are not in the
                            // new files; an update keeps them.
                            guard let location = installedResources[existing.id],
                                let record = try? RecipePackageManager.readInstalledRecipeSources(resources: location)
                            else { return update }
                            return try update.carryingModels(from: record)
                        })
                }
            }
            prepared = result
            diagnostics =
                result.diagnostics
                + result.schemaIDs.map {
                    String(localized: "包含输入方式：\($0)")
                }
            message = nil
        } catch {
            fail(.nothingCommitted, error)
            diagnostics = [error.localizedDescription]
            message = nil
            if capture.sourceURL != nil { preparedSourceURL = nil }
        }
        return prepared != nil
    }

    /// The package name a link implies: a GitHub repository's name, else the address's file name.
    /// A downloaded file's own name is a temporary one, so it names nothing.
    nonisolated private static func packageName(from url: URL?) -> String? {
        guard let url else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        if let host = url.host?.lowercased(), ["github.com", "www.github.com", "codeload.github.com"].contains(host),
            parts.count >= 2
        {
            return parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        }
        return parts.last
    }

    private static var builtinInstall: Task<Void, Never>?

    /// Installs and activates the bundled Songyan Pinyin scheme on first launch (and updates it
    /// in-place on app upgrade). Runs once per launch and retries on a later foreground cycle if
    /// interrupted before completion. Never installs the legacy debug built-in pinyin package.
    func installBuiltinPackage() -> Task<Void, Never> {
        if let run = Self.builtinInstall { return run }
        let run = Task {
            let bundledCompleted = await installBundledSongyanPinyinIfNeeded()
            if !bundledCompleted {
                Self.builtinInstall = nil
            }
        }
        Self.builtinInstall = run
        return run
    }

    /// URL of the CI-bundled `songyan-pinyin.zip` inside `HostApp.app`, when present.
    nonisolated static var bundledSongyanPinyinURL: URL? {
        Bundle.main.url(forResource: "songyan-pinyin", withExtension: "zip")
    }

    /// Computes SHA-256 hex digest of a file off the main actor.
    nonisolated private static func fileSHA256Hex(_ url: URL) -> String? {
        guard let stream = InputStream(url: url) else { return nil }
        stream.open()
        defer { stream.close() }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            hasher.update(data: Data(buffer[0..<count]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Installs and activates the CI-bundled `songyan-pinyin.zip` offline on first launch (and
    /// updates it on app upgrade if the user still has it installed). Respects user deletion: once
    /// a marker exists, removing `songyan-pinyin` will not silently reinstall it on subsequent runs.
    /// Returns `true` when up to date or successfully processed, `false` if skipped/failed so a
    /// subsequent foreground cycle can retry.
    @discardableResult
    private func installBundledSongyanPinyinIfNeeded() async -> Bool {
        preparingBundledScheme = true
        defer { preparingBundledScheme = false }
        // Always clean up any legacy debug built-in package directory left over from earlier builds.
        let legacyBuiltin = Self.storeRoot.appendingPathComponent(ProductionInputAvailability.builtinPackageID)
        await Task.detached(priority: .utility) {
            if FileManager.default.fileExists(atPath: legacyBuiltin.path) {
                try? FileManager.default.removeItem(at: legacyBuiltin)
            }
        }.value

        guard let zipURL = Self.bundledSongyanPinyinURL,
            let recommendation = RecommendedSchemeSource.catalog.first(where: { $0.id == "songyan-pinyin" })
        else { return true }
        let marker = Self.storeRoot.appendingPathComponent(".bundled-songyan-pinyin-sha256")
        let (digest, recorded) = await Task.detached(priority: .userInitiated) {
            (
                Self.fileSHA256Hex(zipURL),
                try? String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }.value
        guard let digest, recorded != digest else { return true }

        // Keep the host app alive across Settings switches while unpacking and publishing.
        var backgroundTaskID = UIBackgroundTaskIdentifier.invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "InstallBundledSongyanPinyin") {
            let id = backgroundTaskID
            backgroundTaskID = .invalid
            if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
        }
        defer {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }

        await refresh()
        // Query PackageStore directly so a coalesced `refresh()` cannot present an empty
        // `installedPackages` array and mistakenly record user deletion on an app upgrade.
        let diskSongyanIDs = await installedSongyanPinyinPackageIDs()
        let existingSongyan = installedPackages.first {
            SongyanPinyinScheme.isSongyanPinyin(schemaIDs: $0.schemas.map(\.id))
        }
        // If a previous bundled version was already processed and the user explicitly deleted
        // Songyan Pinyin, record the new digest and do not resurrect it.
        if recorded != nil, diskSongyanIDs.isEmpty {
            await Task.detached { try? Data(digest.utf8).write(to: marker, options: .atomic) }.value
            return true
        }
        // A concurrent `refresh()` superseded ours before `installedPackages` caught up; retry next cycle.
        if !diskSongyanIDs.isEmpty, existingSongyan == nil {
            return false
        }
        guard !busy else { return false }

        let existingIdentity = existingSongyan.map {
            InstalledSchemeIdentity(id: $0.id, name: $0.name, entrySchemaID: $0.active.installation.schemaID)
        }
        let installedResources = Dictionary(
            installedPackages.map { ($0.id, $0.active.resourceURL) }, uniquingKeysWith: { first, _ in first })
        let reader = manager("bundled-songyan-pinyin")

        busy = true
        message = existingSongyan != nil ? String(localized: "正在更新…") : String(localized: "正在安装…")
        let prepared: PreparedSchemeImport
        let expectedGeneration: String?
        do {
            prepared = try await Task.detached(priority: .userInitiated) {
                let imported = try reader.prepareRecommended(recommendation, archiveURLs: [zipURL])
                // Always target the existing Songyan Pinyin package in-place even if its ID matches
                // `imported.declaration.id` or its active entry schema is a double-pinyin variant.
                guard let existing = existingIdentity else { return imported }
                let updated = try imported.updatingInstallation(id: existing.id, name: existing.name)
                guard let location = installedResources[existing.id],
                    let record = try? RecipePackageManager.readInstalledRecipeSources(resources: location)
                else { return updated }
                return try updated.carryingModels(from: record)
            }.value
            expectedGeneration =
                installedPackages.first { $0.id == prepared.declaration.id }?.active.installation
                .generation
        } catch {
            busy = false
            message = nil
            HostLog.append("bundled songyan-pinyin prepare failed: \(error.localizedDescription)")
            return false
        }

        let targetID = prepared.declaration.id
        do {
            let store = manager(targetID)
            _ = try await EngineOwnershipCoordinator.shared.withExclusive {
                try await store.installSchemeImport(prepared, expectedGeneration: expectedGeneration) { deployment in
                    try await Self.verifyRecipeDeployment(
                        deployment, packageID: targetID, packageName: prepared.declaration.name
                    ).receipt
                }
            }
            _ = saveSource(recommendation.url, packageID: targetID)
        } catch {
            busy = false
            message = nil
            HostLog.append("bundled songyan-pinyin install failed: \(error.localizedDescription)")
            return false
        }
        busy = false
        message = nil
        await refresh()

        // Activate automatically on first install (nothing published yet, or still on the internal
        // built-in fallback), or republish keyboards when upgrading an already-active Songyan Pinyin.
        // Only write the completion marker AFTER activation/republish succeeds so an interrupted
        // Settings switch retries cleanly instead of stranding the user with an inactive package.
        let baseline = try? await AppliedSelectionLoader.loadWriteBaseline()
        let isUnconfiguredOrBuiltin =
            baseline == nil || baseline?.recipeEnabled != true
            || baseline?.packageID == ProductionInputAvailability.builtinPackageID
        if isUnconfiguredOrBuiltin {
            do {
                _ = try await useInputScheme(packageID: targetID)
            } catch {
                HostLog.append("bundled songyan-pinyin auto-activate failed: \(error.localizedDescription)")
                return false
            }
        } else if let shared = baseline, shared.recipeEnabled, shared.kind == .userScheme,
            shared.packageID == targetID, !shared.keyboards.isEmpty
        {
            do {
                _ = try await performReplaceKeyboards(packageID: targetID, requested: shared.keyboards)
            } catch {
                HostLog.append("bundled songyan-pinyin republish failed: \(error.localizedDescription)")
                return false
            }
        }
        await Task.detached {
            try? FileManager.default.createDirectory(
                at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(digest.utf8).write(to: marker, options: .atomic)
        }.value
        return true
    }

    func install() {
        guard !busy, let sourcePrepared = prepared else { return }
        // The recognized list of installed packages is already refreshed when this page appears, so
        // its generation is the baseline this update started from: a change made meanwhile (another
        // device, another screen, a deletion) is reported by the store instead of being overwritten.
        // A package with no current installation passes nil and installs as a first install.
        let baseline =
            (installedPackages.map { ($0.id, $0.active) } + dependencyPackages.map { ($0.id, $0.active) })
            .first { $0.0 == sourcePrepared.declaration.id }?.1.installation.generation
        Task { await performInstall(sourcePrepared, expectedGeneration: baseline) }
    }

    /// Install transaction of the recognized import, shared by `install` (file picker) and the direct
    /// update. `expectedGeneration` is the generation installed before this attempt: the store lock
    /// compares it before writing anything, so an installation changed meanwhile is reported instead
    /// of being overwritten. A first install passes nil. The committed revision is returned, or nil
    /// when nothing was committed.
    @discardableResult
    func performInstall(_ sourcePrepared: PreparedSchemeImport, expectedGeneration: String?) async -> String? {
        guard let revision = await installPrepared(sourcePrepared, expectedGeneration: expectedGeneration) else {
            return nil
        }
        // What this package brings may be what the package in use lacks.
        let shown = (lastInstalledPackageID, lastMissingFeatures, lastInstallReplacedVersion)
        await completeActivePackage(after: sourcePrepared.declaration.id)
        (lastInstalledPackageID, lastMissingFeatures, lastInstallReplacedVersion) = shown
        return revision
    }

    func installPrepared(
        _ sourcePrepared: PreparedSchemeImport, expectedGeneration: String?
    ) async -> String? {
        guard !busy else { return nil }
        retryState.begin(.installRecognizedImport)
        let prepared: PreparedSchemeImport
        do {
            // A scheme that is already installed keeps the grammar models it was given: they live
            // in its own source record, not in a new download. Without them an update of a scheme
            // that needs a model would be refused as if the download were incomplete.
            var models = providedDownloadFiles
            if let installed = try? await manager(sourcePrepared.declaration.id).activeInstallation(),
                let record = try? RecipePackageManager.readInstalledRecipeSources(resources: installed.resourceURL)
            {
                for (path, resource) in record.fileResources where models[path] == nil {
                    models[path] = resource
                }
            }
            prepared = try sourcePrepared.preparingModels(models)
        } catch {
            fail(.nothingCommitted, error)
            return nil
        }
        busy = true
        error = nil
        defer { busy = false }
        let sourceURLAtInstall = preparedSourceURL
        message = String(localized: "正在安装…")
        do {
            let manager = manager(prepared.declaration.id)
            let installed: InstalledRecipe
            if prepared.isDependencyPackage {
                installed = try await manager.installDependencyPackage(
                    prepared, expectedGeneration: expectedGeneration)
            } else {
                installed = try await EngineOwnershipCoordinator.shared.withExclusive {
                    try await manager.installSchemeImport(prepared, expectedGeneration: expectedGeneration) {
                        deployment in
                        try await Self.verifyRecipeDeployment(
                            deployment, packageID: prepared.declaration.id,
                            packageName: nil,
                            postValidation: { engine, enabled in
                                // Author-declared bindings must type their sample candidate on the live engine.
                                for binding in prepared.declaration.bindings where enabled.contains(binding.schemaID) {
                                    try engine.validateSchemaForActivation(schemaID: binding.schemaID)
                                    engine.clearComposition()
                                    for key in binding.code {
                                        guard let event = RimeKey(character: key) else {
                                            throw RecipeInstallError.deployment(String(localized: "输入码不是有效按键"))
                                        }
                                        _ = try engine.processKey(event)
                                    }
                                    let state = engine.state()
                                    guard
                                        let index = state.candidates.firstIndex(where: { $0.text == binding.candidate }
                                        ),
                                        engine.selectCandidate(index)?.commitText == binding.candidate
                                    else {
                                        throw RecipeInstallError.deployment(
                                            String(
                                                localized:
                                                    "试打后没有出现预期的候选词：输入方式「\(binding.schemaID)」，键盘布局「\(binding.layout)」，输入码「\(binding.code)」"
                                            )
                                        )
                                    }
                                }
                            }
                        ).receipt
                    }
                }
            }
            lastInstallReplacedVersion =
                installedPackages.contains { $0.id == prepared.declaration.id }
                || dependencyPackages.contains { $0.id == prepared.declaration.id }
            recordModelSources(packageID: prepared.declaration.id, models: prepared.fileResources)
            self.prepared = nil
            preparedSourceURL = nil
            lastInstalledPackageID = prepared.declaration.id
            lastMissingFeatures = prepared.missingFeatures
            retryState.succeeded()
            // A file update keeps the download address an earlier import recorded, so later updates
            // can still fetch from it. A Rime source origin cannot survive an install that did not
            // come from that source, so it is cleared and the scheme counts as a local file again.
            let sourceWarning: String?
            if let sourceURLAtInstall {
                sourceWarning = saveSource(sourceURLAtInstall, packageID: prepared.declaration.id)
            } else if Self.recordedSourceTarget(packageID: prepared.declaration.id) != nil {
                sourceWarning = saveSource(nil, packageID: prepared.declaration.id)
            } else {
                sourceWarning = nil
            }
            diagnostics = []
            message = sourceWarning
            await refresh()
            await offerPackageLearning(for: prepared)
            return installed.revision
        } catch {
            fail(.nothingCommitted, error)
            message = nil
            return nil
        }
    }
}
