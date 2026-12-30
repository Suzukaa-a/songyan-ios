import Foundation
import KeyboardCore
import PackageManager
import RimeBridge
import SwiftUI

/// Manages app-owned settings for the dedicated `songyan-pinyin` scheme package.
///
/// Only activates when the target package includes `songyan_pinyin`; writes settings through
/// `SchemeImportCenter.applyManagedPatch` into `songyan_app_settings.yaml` and managed `# Rx:`
/// wiring blocks without touching user-written rules in `<schema>.custom.yaml`.
@MainActor
final class SongyanPinyinSettingsCenter: ObservableObject {
    struct PendingTierDownload: Identifiable {
        enum Purpose: Equatable {
            case switchTier
            case repair(DegradedModelWarning.Kind)
        }

        let id = UUID()
        let tier: SongyanPinyinSettings.PerformanceTier
        let missingFiles: [SongyanPinyinSettings.PerformanceTier.RequiredModelFile]
        let localGrammarResourceToInstall: RecipeFileResource?
        let purpose: Purpose

        init(
            tier: SongyanPinyinSettings.PerformanceTier,
            missingFiles: [SongyanPinyinSettings.PerformanceTier.RequiredModelFile],
            localGrammarResourceToInstall: RecipeFileResource?,
            purpose: Purpose = .switchTier
        ) {
            self.tier = tier
            self.missingFiles = missingFiles
            self.localGrammarResourceToInstall = localGrammarResourceToInstall
            self.purpose = purpose
        }

        var totalApproxBytes: Int64 {
            missingFiles.reduce(0) { $0 + $1.approxBytes }
        }
    }

    struct DegradedModelWarning: Equatable {
        enum Kind: Equatable {
            case neural
            case grammar
        }

        let kind: Kind
        let fileName: String?
        let status: SongyanLMRuntime.ModelLoadStatus
        let action: SongyanLMRuntime.RecoveryAction
    }

    @Published private(set) var loading = true
    @Published private(set) var available = false
    @Published private(set) var saving = false
    @Published private(set) var saved: SongyanPinyinSettings = .default
    @Published var draft: SongyanPinyinSettings = .default
    @Published var displayedPerformanceTier: SongyanPinyinSettings.PerformanceTier = .off
    @Published var pendingDownload: PendingTierDownload?
    @Published private(set) var checkingTierFiles = false
    @Published private(set) var downloadingTier: SongyanPinyinSettings.PerformanceTier?
    @Published private(set) var applyingTier = false
    @Published private(set) var repairingModel = false
    @Published private(set) var clearingModels = false
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var downloadStatusText: String?
    @Published private(set) var managedModelsBytes: Int64 = 0
    @Published private(set) var upgradeAvailable = false
    @Published private(set) var activeNeuralModelName: String?
    @Published private(set) var runtimeReceipt: SongyanLMRuntime.RuntimeLoadReceipt?
    @Published private(set) var failingNeuralFileExists = true
    @Published private(set) var failingNeuralFileValid = true
    @Published private(set) var failingGrammarFileExists = true
    @Published private(set) var failingGrammarFileValid = true
    @Published private(set) var userOwned: Set<SongyanPinyinSettings.FeatureGroup> = []
    @Published private(set) var cantoneseLexiconSupported = false
    @Published private(set) var notice: String?
    @Published private(set) var failure: String?

    let packageID: String
    private var tierTask: Task<Void, Never>?

    init(packageID: String) {
        self.packageID = packageID
    }

    var tierBusy: Bool {
        checkingTierFiles || downloadingTier != nil || applyingTier || repairingModel || clearingModels
    }

    /// Non-nil when the active language or grammar model for `songyan-pinyin` is missing, fails
    /// local header validation, or failed to load in the latest keyboard runtime receipt.
    var degradedWarning: DegradedModelWarning? {
        let neuralReceipt = runtimeReceipt?.neural.flatMap {
            ($0.schemaID.isEmpty || SongyanPinyinScheme.allSchemaIDs.contains($0.schemaID)) ? $0 : nil
        }
        if saved.performanceTier != .off || activeNeuralModelName != nil {
            let failingName =
                Self.nonEmpty(neuralReceipt?.modelName)
                ?? Self.nonEmpty(activeNeuralModelName)
                ?? saved.performanceTier.lmModelFileName
            let isManaged =
                saved.performanceTier != .off
                && (failingName.map { SongyanPinyinSettings.PerformanceTier.isManagedNeuralFileName($0) } ?? false)
            if let status = SongyanLMRuntime.effectiveFailureStatus(
                receiptEntry: neuralReceipt,
                fileExists: failingNeuralFileExists,
                fileValid: failingNeuralFileValid
            ),
                let action = SongyanLMRuntime.recoveryAction(
                    status: status,
                    isManaged: isManaged,
                    fileExists: failingNeuralFileExists
                )
            {
                return DegradedModelWarning(
                    kind: .neural, fileName: failingName, status: status, action: action)
            }
        }
        let grammarReceipt = runtimeReceipt?.grammar.flatMap {
            ($0.schemaID.isEmpty || SongyanPinyinScheme.allSchemaIDs.contains($0.schemaID)) ? $0 : nil
        }
        let grammarName =
            Self.nonEmpty(grammarReceipt?.modelName) ?? saved.performanceTier.grammarModelFileName
        if grammarReceipt != nil || grammarName != nil {
            let isManaged =
                saved.performanceTier != .off
                && (grammarName.map { SongyanPinyinSettings.PerformanceTier.isManagedGrammarFileName($0) } ?? false)
            if let status = SongyanLMRuntime.effectiveFailureStatus(
                receiptEntry: grammarReceipt,
                fileExists: failingGrammarFileExists,
                fileValid: failingGrammarFileValid
            ),
                let action = SongyanLMRuntime.recoveryAction(
                    status: status,
                    isManaged: isManaged,
                    fileExists: failingGrammarFileExists
                )
            {
                return DegradedModelWarning(
                    kind: .grammar, fileName: grammarName, status: status, action: action)
            }
        }
        return nil
    }

    private nonisolated static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    var hasUnsavedChanges: Bool {
        var lhs = draft.normalized()
        var rhs = saved.normalized()
        lhs.performanceTier = .off
        rhs.performanceTier = .off
        lhs.neuralPrediction = true
        rhs.neuralPrediction = true
        return lhs != rhs
    }

    var canReset: Bool {
        var lhs = draft.normalized()
        var rhs = saved.normalized()
        lhs.performanceTier = .off
        rhs.performanceTier = .off
        lhs.neuralPrediction = true
        rhs.neuralPrediction = true
        return lhs != .default || rhs != .default
    }

    func load() async {
        guard !saving, !tierBusy else { return }
        loading = true
        failure = nil
        let center = SchemeImportCenter.shared
        await center.refresh()
        guard let item = center.installedPackages.first(where: { $0.id == packageID }),
            SongyanPinyinScheme.isSongyanPinyin(schemaIDs: item.schemas.map(\.id))
        else {
            loading = false
            available = false
            return
        }
        let schemaIDs = item.schemas.map(\.id)
        let snapshot = await Self.readSnapshot(packageID: packageID, schemaIDs: schemaIDs)
        let neuralDir = RimePaths.neuralModelsDirectory()
        let lmPrediction = await Task.detached(priority: .userInitiated) {
            SongyanLMRuntime.loadSettings(in: neuralDir).predictionEnabled
        }.value
        loading = false
        available = true
        var loaded = snapshot.settings.normalized()
        loaded.neuralPrediction = lmPrediction
        saved = loaded
        draft = loaded
        displayedPerformanceTier = saved.performanceTier
        userOwned = snapshot.userOwned
        cantoneseLexiconSupported = snapshot.cantoneseLexiconSupported
        await refreshManagedModelStorage()
        await migrateRetiredFuzzyIfNeeded(item.active)
    }

    func refreshManagedModelStorage() async {
        let currentPackageID = packageID
        let currentTier = saved.performanceTier
        let store = SchemeImportCenter.shared.manager(currentPackageID)
        let active = try? await store.activeInstallation()
        let neuralDir = RimePaths.neuralModelsDirectory()
        let result = await Task.detached(priority: .utility) {
            () -> (Int64, Bool, String?, SongyanLMRuntime.RuntimeLoadReceipt?, Bool, Bool, Bool, Bool) in
            let extraDirs = active.map { [$0.resourceURL] } ?? []
            let bytes = SongyanLMRuntime.managedStorageBytes(
                in: neuralDir,
                additionalDirectories: extraDirs,
                managedFileNames: SongyanPinyinSettings.PerformanceTier.allKnownManagedFileNames)
            let lmSettings = SongyanLMRuntime.loadSettings(in: neuralDir)
            let receipt = SongyanLMRuntime.loadRuntimeReceipt(in: neuralDir)
            let neuralReceipt = receipt?.neural.flatMap {
                ($0.schemaID.isEmpty || SongyanPinyinScheme.allSchemaIDs.contains($0.schemaID)) ? $0 : nil
            }
            let neuralName =
                Self.nonEmpty(neuralReceipt?.modelName)
                ?? Self.nonEmpty(lmSettings.activeModel)
                ?? currentTier.lmModelFileName
            let neuralExists: Bool
            let neuralValid: Bool
            if let neuralName {
                let neuralURL = neuralDir.appendingPathComponent(neuralName)
                neuralExists = FileManager.default.fileExists(atPath: neuralURL.path)
                neuralValid = neuralExists && SongyanLMRuntime.validateModelFile(at: neuralURL)
            } else {
                neuralExists = true
                neuralValid = true
            }
            let grammarReceipt = receipt?.grammar.flatMap {
                ($0.schemaID.isEmpty || SongyanPinyinScheme.allSchemaIDs.contains($0.schemaID)) ? $0 : nil
            }
            let grammarName =
                Self.nonEmpty(grammarReceipt?.modelName) ?? currentTier.grammarModelFileName
            // The keyboard loads the grammar from its own published copy, which can be damaged while
            // the installation's copy is fine.
            let published = (try? KeyboardRecipeStore.snapshot()).flatMap {
                $0.activation.packageID == currentPackageID ? $0.resources : nil
            }
            let grammarDirs =
                published.map { [$0] } ?? [active?.userDataURL, active?.resourceURL].compactMap { $0 }
            let grammarExists: Bool
            let grammarValid: Bool
            if let grammarName {
                if grammarDirs.isEmpty && grammarReceipt == nil {
                    grammarExists = true
                    grammarValid = true
                } else {
                    let grammarURL =
                        grammarDirs
                        .map { $0.appendingPathComponent(grammarName) }
                        .first { FileManager.default.fileExists(atPath: $0.path) }
                    grammarExists = grammarURL != nil
                    if let grammarURL {
                        grammarValid =
                            grammarName.lowercased().hasSuffix(".sygr")
                            ? SongyanLMRuntime.validateSygrFile(at: grammarURL)
                            : true
                    } else {
                        grammarValid = false
                    }
                }
            } else {
                grammarExists = grammarReceipt == nil
                grammarValid = grammarReceipt == nil
            }
            return (
                bytes,
                currentTier.hasManagedUpgradePending(activeModelName: lmSettings.activeModel),
                lmSettings.activeModel,
                receipt,
                neuralExists,
                neuralValid,
                grammarExists,
                grammarValid
            )
        }.value
        managedModelsBytes = result.0
        upgradeAvailable = result.1
        activeNeuralModelName = result.2
        runtimeReceipt = result.3
        failingNeuralFileExists = result.4
        failingNeuralFileValid = result.5
        failingGrammarFileExists = result.6
        failingGrammarFileValid = result.7
    }

    /// Asks the user (via `pendingDownload`, showing approximate size) before re-downloading only
    /// the failing managed file named in `degradedWarning`. Never overwrites a user-imported
    /// language model selection.
    func reDownloadDegradedModel() {
        guard available, !saving, !tierBusy,
            saved.performanceTier != .off,
            let warning = degradedWarning,
            warning.action == .downloadAgain
        else { return }
        let targetTier = saved.performanceTier
        guard let file = Self.managedFileToReDownload(for: warning, tier: targetTier) else { return }
        failure = nil
        notice = nil
        pendingDownload = PendingTierDownload(
            tier: targetTier,
            missingFiles: [file],
            localGrammarResourceToInstall: nil,
            purpose: .repair(warning.kind))
    }

    /// Clears the active failure receipt so the keyboard tries loading the model again on next
    /// open, without running a full Rime redeploy or altering selections.
    func retryDegradedModel() {
        guard available, !saving, !tierBusy, let warning = degradedWarning else { return }
        failure = nil
        notice = nil
        let kind = warning.kind
        let neuralDir = RimePaths.neuralModelsDirectory()
        tierTask?.cancel()
        tierTask = Task { [weak self] in
            guard let self else { return }
            await Task.detached(priority: .utility) {
                switch kind {
                case .neural:
                    _ = SongyanLMRuntime.clearNeuralFailure(in: neuralDir)
                case .grammar:
                    _ = SongyanLMRuntime.clearGrammarFailure(in: neuralDir)
                }
            }.value
            await self.refreshManagedModelStorage()
            self.notice = String(localized: "下次打开键盘时会重新加载模型。")
        }
    }

    private static func managedFileToReDownload(
        for warning: DegradedModelWarning,
        tier: SongyanPinyinSettings.PerformanceTier
    ) -> SongyanPinyinSettings.PerformanceTier.RequiredModelFile? {
        let expectedKind: SongyanPinyinSettings.PerformanceTier.RequiredModelFile.Kind =
            warning.kind == .grammar ? .grammar : .languageModel
        if let name = warning.fileName?.lowercased(),
            let exact = tier.requiredFiles.first(where: {
                $0.kind == expectedKind && $0.fileName.lowercased() == name
            })
        {
            return exact
        }
        return tier.requiredFiles.first(where: { $0.kind == expectedKind })
    }

    /// Checks and downloads updated managed model files for the currently selected non-`.off` tier.
    func requestUpgradeCurrentTier() {
        guard available, !saving, !tierBusy, saved.performanceTier != .off else { return }
        let targetTier = saved.performanceTier
        failure = nil
        notice = nil
        checkingTierFiles = true
        tierTask?.cancel()
        let currentPackageID = packageID
        tierTask = Task { [weak self] in
            guard let self else { return }
            let inspection = await Self.inspectLocalModels(for: targetTier, packageID: currentPackageID)
            guard !Task.isCancelled else {
                self.checkingTierFiles = false
                return
            }
            self.checkingTierFiles = false
            if inspection.missingFiles.isEmpty {
                await self.applyPerformanceTier(
                    targetTier, stagedGrammarResource: inspection.localGrammarResourceToInstall)
            } else {
                self.pendingDownload = PendingTierDownload(
                    tier: targetTier,
                    missingFiles: inspection.missingFiles,
                    localGrammarResourceToInstall: inspection.localGrammarResourceToInstall)
            }
        }
    }

    /// Removes all automatically downloaded managed models (neural models, language packs, and
    /// managed grammar files) without touching unrelated user-imported custom models.
    func clearManagedModels() async {
        guard available, !saving, !tierBusy else { return }
        clearingModels = true
        failure = nil
        notice = nil
        defer { clearingModels = false }

        if saved.performanceTier != .off {
            await applyPerformanceTier(.off, stagedGrammarResource: nil)
            if failure == nil {
                notice = String(localized: "已清除已下载模型。")
            }
            return
        }

        let neuralDir = RimePaths.neuralModelsDirectory()
        let store = SchemeImportCenter.shared.manager(packageID)
        let active = try? await store.activeInstallation()
        let hasInstalledManagedGrammar = await Task.detached(priority: .userInitiated) { () -> Bool in
            guard let resourceURL = active?.resourceURL else { return false }
            return SongyanPinyinSettings.PerformanceTier.knownManagedGrammarFileNames.contains { name in
                FileManager.default.fileExists(atPath: resourceURL.appendingPathComponent(name).path)
            }
        }.value

        if hasInstalledManagedGrammar {
            let imports = SchemeImportCenter.shared
            do {
                let outcome = try await imports.applySongyanPinyinSettings(
                    packageID: packageID,
                    settings: saved.normalized(),
                    removedResourcePaths: SongyanPinyinSettings.PerformanceTier.knownManagedGrammarFileNames)
                if outcome.installed != nil {
                    await imports.refresh()
                }
            } catch {
                HostLog.append("songyan pinyin clear managed grammar failed: \(error.localizedDescription)")
                failure = String(localized: "清除已下载模型失败，请重试。")
                return
            }
        }

        do {
            _ = try await Task.detached(priority: .userInitiated) {
                Self.clearManagedModelFailures(in: neuralDir)
                return try Self.pruneSupersededManagedModels(for: .off, in: neuralDir)
            }.value
            await refreshManagedModelStorage()
            notice = String(localized: "已清除已下载模型。")
        } catch {
            HostLog.append("songyan pinyin clear managed models failed: \(error.localizedDescription)")
            failure = String(localized: "清除已下载模型失败，请重试。")
        }
    }

    /// Rewrites settings that still carry a non-empty `fuzzy_algebra.__patch` from the retired
    /// fuzzy pinyin toggle, once per package. Both copies are checked because the engine reads the
    /// user-data copy first; installs and upgrades re-render the file and count as migrated.
    private func migrateRetiredFuzzyIfNeeded(_ active: ActiveRecipe) async {
        let key = Self.retiredFuzzyMigratedKey(packageID)
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let urls = [active.userDataURL, active.resourceURL].map {
            $0.appendingPathComponent(SongyanPinyinScheme.settingsFileName)
        }
        let hasLegacyFuzzy = await Task.detached(priority: .utility) {
            urls.contains { (try? String(contentsOf: $0, encoding: .utf8))?.contains("patch_fuzzy_") == true }
        }.value
        if hasLegacyFuzzy {
            await save(force: true, silent: true)
            guard failure == nil else { return }
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    private nonisolated static func retiredFuzzyMigratedKey(_ packageID: String) -> String {
        "songyanPinyin.retiredFuzzyMigrated.\(packageID)"
    }

    /// Records that `packageID`'s settings file was just written fresh, so the retired-fuzzy check
    /// never runs for it.
    nonisolated static func markRetiredFuzzyMigrated(packageID: String) {
        UserDefaults.standard.set(true, forKey: retiredFuzzyMigratedKey(packageID))
    }

    func resetDraftToDefaults() {
        guard !saving, available else { return }
        var reset = SongyanPinyinSettings.default
        reset.performanceTier = saved.performanceTier
        reset.neuralPrediction = saved.neuralPrediction
        draft = reset
        notice = nil
    }

    /// Toggles language-model next-word prediction immediately when a model tier is active.
    /// When `songyan_lm_predictor` is already wired in the compiled schema (the default for all
    /// active tiers), toggling only updates `SongyanLMRuntime.Settings.predictionEnabled` without
    /// triggering a full Rime redeploy.
    func setNeuralPrediction(_ enabled: Bool) {
        guard available, !saving, !tierBusy, enabled != saved.neuralPrediction else { return }
        failure = nil
        notice = nil
        tierTask?.cancel()
        tierTask = Task { [weak self] in
            guard let self else { return }
            self.saving = true
            defer { self.saving = false }
            let neuralDir = RimePaths.neuralModelsDirectory()
            let previousLMSettings = await Task.detached(priority: .userInitiated) {
                SongyanLMRuntime.loadSettings(in: neuralDir)
            }.value
            do {
                try await Task.detached(priority: .userInitiated) {
                    var updated = previousLMSettings
                    updated.predictionEnabled = enabled
                    try SongyanLMRuntime.saveSettings(updated, in: neuralDir)
                }.value
                var targetSettings = self.saved.normalized()
                targetSettings.neuralPrediction = enabled
                let needsWiring = await !Self.hasCompiledNeuralPredictor(packageID: self.packageID)
                if needsWiring {
                    let imports = SchemeImportCenter.shared
                    let outcome = try await imports.applySongyanPinyinSettings(
                        packageID: self.packageID,
                        settings: targetSettings,
                        syncNeuralWiring: true,
                        predictionEnabled: true)
                    if outcome.installed != nil {
                        await imports.refresh()
                        if let viewed = try? await SourcePublishedKeyboardProvider(source: .package(self.packageID))
                            .snapshot(),
                            viewed.activation?.packageID == self.packageID,
                            !viewed.roster.isEmpty
                        {
                            _ = try await imports.performReplaceKeyboards(
                                packageID: self.packageID,
                                requested: viewed.roster,
                                viewedActivation: viewed.activation,
                                viewedRoster: viewed.roster,
                                viewedSourceKey: viewed.sourceKey)
                        }
                    }
                }
                self.saved = targetSettings
                self.draft.neuralPrediction = enabled
                self.notice = String(localized: "设置已保存并生效。")
            } catch {
                await Task.detached(priority: .utility) {
                    try? SongyanLMRuntime.saveSettings(previousLMSettings, in: neuralDir)
                }.value
                HostLog.append("songyan pinyin prediction toggle failed: \(error.localizedDescription)")
                self.failure = String(localized: "未能保存，请重试。")
            }
        }
    }

    // MARK: - Performance tier (off / light / balance)

    /// Checks local disk first; applies immediately when all required models exist locally,
    /// otherwise asks the user before starting any network download.
    func requestPerformanceTier(_ tier: SongyanPinyinSettings.PerformanceTier) {
        guard available, !saving, !tierBusy else {
            displayedPerformanceTier = saved.performanceTier
            return
        }
        guard tier != saved.performanceTier else {
            displayedPerformanceTier = tier
            return
        }
        displayedPerformanceTier = tier
        failure = nil
        notice = nil

        if tier == .off {
            tierTask?.cancel()
            tierTask = Task { [weak self] in
                guard let self else { return }
                await self.applyPerformanceTier(.off, stagedGrammarResource: nil)
            }
            return
        }

        checkingTierFiles = true
        tierTask?.cancel()
        let currentPackageID = packageID
        tierTask = Task { [weak self] in
            guard let self else { return }
            let inspection = await Self.inspectLocalModels(for: tier, packageID: currentPackageID)
            guard !Task.isCancelled else {
                self.checkingTierFiles = false
                self.displayedPerformanceTier = self.saved.performanceTier
                return
            }
            self.checkingTierFiles = false
            if inspection.missingFiles.isEmpty {
                await self.applyPerformanceTier(
                    tier, stagedGrammarResource: inspection.localGrammarResourceToInstall)
            } else {
                self.pendingDownload = PendingTierDownload(
                    tier: tier,
                    missingFiles: inspection.missingFiles,
                    localGrammarResourceToInstall: inspection.localGrammarResourceToInstall)
            }
        }
    }

    func cancelPendingDownloadConfirmation() {
        pendingDownload = nil
        displayedPerformanceTier = saved.performanceTier
    }

    func confirmPendingDownload() {
        guard let pending = pendingDownload, !saving, !tierBusy else { return }
        pendingDownload = nil
        downloadingTier = pending.tier
        downloadProgress = 0
        downloadStatusText = String(localized: "正在准备下载…")
        failure = nil
        notice = nil

        tierTask?.cancel()
        tierTask = Task { [weak self] in
            guard let self else { return }
            await self.downloadAndApply(pending)
        }
    }

    func cancelTierDownload() {
        tierTask?.cancel()
        tierTask = nil
        checkingTierFiles = false
        downloadingTier = nil
        downloadProgress = nil
        downloadStatusText = nil
        if !applyingTier && !repairingModel {
            displayedPerformanceTier = saved.performanceTier
        }
    }

    func stopOngoingTasks() {
        tierTask?.cancel()
        tierTask = nil
    }

    private func downloadAndApply(_ pending: PendingTierDownload) async {
        defer {
            downloadingTier = nil
            downloadProgress = nil
            downloadStatusText = nil
        }
        let totalApprox = max(Int64(1), pending.totalApproxBytes)
        var completedApprox: Int64 = 0
        var stagedGrammarResource = pending.localGrammarResourceToInstall
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("songyan-tier-downloads", isDirectory: true)

        do {
            for file in pending.missingFiles {
                try Task.checkCancellation()
                let label = Self.friendlyModelName(for: file.fileName)
                downloadStatusText = String(localized: "正在下载 \(label)…")
                let previousBytes = completedApprox
                let tempFile = try await ModelFileDownloader.download(
                    from: file.url,
                    maximumBytes: RecipeResourceBudget.modelFile
                ) { [weak self] downloaded, expectedTotal in
                    let fileTotal = expectedTotal ?? file.approxBytes
                    let clampedFile = min(downloaded, max(fileTotal, downloaded))
                    let fileFraction = fileTotal > 0 ? Double(clampedFile) / Double(fileTotal) : 0
                    let overall =
                        (Double(previousBytes) + fileFraction * Double(file.approxBytes)) / Double(totalApprox)
                    Task { @MainActor [weak self] in
                        guard let self, self.downloadingTier == pending.tier else { return }
                        self.downloadProgress = min(max(overall, 0), 1)
                    }
                }
                defer { try? FileManager.default.removeItem(at: tempFile) }
                try Task.checkCancellation()

                switch file.kind {
                case .grammar:
                    let valid = await Task.detached(priority: .userInitiated) {
                        SongyanLMRuntime.validateSygrFile(at: tempFile)
                    }.value
                    guard valid else {
                        throw TierTransferError.invalidModel(
                            String(localized: "下载的语法模型文件无效，请重试。"))
                    }
                    stagedGrammarResource = try await Task.detached(priority: .userInitiated) {
                        try RecipeFileResource.snapshot(from: tempFile, directory: stagingDir)
                    }.value
                case .languageModel:
                    let valid = await Task.detached(priority: .userInitiated) {
                        SongyanLMRuntime.validateModelFile(at: tempFile)
                    }.value
                    guard valid else {
                        throw TierTransferError.invalidModel(
                            String(localized: "下载的语言模型文件无效，请重试。"))
                    }
                    try await Task.detached(priority: .userInitiated) {
                        try Self.storeNeuralModel(from: tempFile, canonicalFileName: file.fileName)
                    }.value
                }
                completedApprox += file.approxBytes
                downloadProgress = min(Double(completedApprox) / Double(totalApprox), 1)
            }
        } catch is CancellationError {
            displayedPerformanceTier = saved.performanceTier
            return
        } catch {
            HostLog.append("songyan pinyin tier download failed: \(error.localizedDescription)")
            failure =
                (error as? LocalizedError)?.errorDescription
                ?? String(localized: "模型下载未完成，请检查网络后重试。")
            displayedPerformanceTier = saved.performanceTier
            return
        }

        downloadingTier = nil
        downloadProgress = nil
        downloadStatusText = nil
        switch pending.purpose {
        case .switchTier:
            await applyPerformanceTier(pending.tier, stagedGrammarResource: stagedGrammarResource)
        case .repair(let kind):
            await applyRepairedModel(kind: kind, tier: pending.tier, stagedGrammarResource: stagedGrammarResource)
        }
    }

    /// Installs a single re-downloaded managed model without altering the user's tier,
    /// per-scheme grammar choices, or an imported active language model.
    private func applyRepairedModel(
        kind: DegradedModelWarning.Kind,
        tier: SongyanPinyinSettings.PerformanceTier,
        stagedGrammarResource: RecipeFileResource?
    ) async {
        repairingModel = true
        failure = nil
        notice = nil
        defer { repairingModel = false }

        let neuralDir = RimePaths.neuralModelsDirectory()
        switch kind {
        case .neural:
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    let updated = try Self.syncNeuralSettings(
                        for: tier, in: neuralDir, preserveImportedActiveModel: true)
                    SongyanLMRuntime.clearNeuralFailure(in: neuralDir)
                    return updated
                }.value
                await refreshManagedModelStorage()
                notice = String(localized: "下次打开键盘时会重新加载模型。")
            } catch {
                HostLog.append("songyan pinyin neural repair failed: \(error.localizedDescription)")
                failure = String(localized: "未能保存，请重试。")
            }
        case .grammar:
            let imports = SchemeImportCenter.shared
            do {
                let outcome = try await imports.applySongyanPinyinSettings(
                    packageID: packageID,
                    settings: saved.normalized(),
                    grammarFileResource: stagedGrammarResource,
                    syncNeuralWiring: false,
                    predictionEnabled: saved.neuralPrediction)
                if outcome.installed != nil {
                    await imports.refresh()
                    if let viewed = try? await SourcePublishedKeyboardProvider(source: .package(packageID))
                        .snapshot(),
                        viewed.activation?.packageID == packageID,
                        !viewed.roster.isEmpty
                    {
                        _ = try await imports.performReplaceKeyboards(
                            packageID: packageID,
                            requested: viewed.roster,
                            viewedActivation: viewed.activation,
                            viewedRoster: viewed.roster,
                            viewedSourceKey: viewed.sourceKey)
                    }
                }
                await Task.detached(priority: .utility) {
                    _ = SongyanLMRuntime.clearGrammarFailure(in: neuralDir)
                }.value
                await refreshManagedModelStorage()
                notice = String(localized: "下次打开键盘时会重新加载模型。")
            } catch {
                HostLog.append("songyan pinyin grammar repair failed: \(error.localizedDescription)")
                failure =
                    (error as? UserKeyboardPublicationError)?.localizedDescription
                    ?? String(localized: "未能保存，请重试。")
            }
        }
    }

    private func applyPerformanceTier(
        _ tier: SongyanPinyinSettings.PerformanceTier,
        stagedGrammarResource: RecipeFileResource?
    ) async {
        applyingTier = true
        failure = nil
        notice = nil
        defer { applyingTier = false }

        var targetSettings = saved.normalized()
        targetSettings.performanceTier = tier

        let neuralDir = RimePaths.neuralModelsDirectory()
        let previousLMSettings = await Task.detached(priority: .userInitiated) {
            SongyanLMRuntime.loadSettings(in: neuralDir)
        }.value

        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try Self.syncNeuralSettings(for: tier, in: neuralDir)
            }.value
        } catch {
            HostLog.append("songyan pinyin tier neural settings failed: \(error.localizedDescription)")
            failure = String(localized: "无法切换档位，请重试。")
            displayedPerformanceTier = saved.performanceTier
            return
        }

        let removedGrammarPaths = SongyanPinyinSettings.PerformanceTier.knownManagedGrammarFileNames
            .subtracting(tier.requiredFileNames(for: .grammar))
        let imports = SchemeImportCenter.shared
        do {
            guard await imports.restoreGrammarDefaults(packageID: packageID) else {
                throw UserKeyboardPublicationError.unavailable(
                    imports.error ?? String(localized: "未能切换档位，请重试。"))
            }
            // Wire `songyan_lm_predictor` whenever a neural tier is active so toggling post-commit
            // prediction later is an instant runtime flag flip without another full Rime redeploy.
            let outcome = try await imports.applySongyanPinyinSettings(
                packageID: packageID,
                settings: targetSettings,
                grammarFileResource: stagedGrammarResource,
                removedResourcePaths: removedGrammarPaths,
                syncNeuralWiring: true,
                predictionEnabled: tier != .off)
            if outcome.installed != nil {
                await imports.refresh()
                if let viewed = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot(),
                    viewed.activation?.packageID == packageID,
                    !viewed.roster.isEmpty
                {
                    _ = try await imports.performReplaceKeyboards(
                        packageID: packageID,
                        requested: viewed.roster,
                        viewedActivation: viewed.activation,
                        viewedRoster: viewed.roster,
                        viewedSourceKey: viewed.sourceKey)
                    notice = String(localized: "已切换到「\(Self.tierTitle(tier))」并生效。")
                } else {
                    notice = String(localized: "已切换到「\(Self.tierTitle(tier))」，切换到松烟拼音后生效。")
                }
            }
            // Reclaim superseded managed files and clear managed model failures only after
            // deployment succeeds so rollback stays intact.
            await Task.detached(priority: .utility) {
                if tier == .off {
                    Self.clearManagedModelFailures(in: neuralDir)
                } else {
                    SongyanLMRuntime.clearNeuralFailure(in: neuralDir)
                    SongyanLMRuntime.clearGrammarFailure(in: neuralDir)
                }
                _ = try? Self.pruneSupersededManagedModels(for: tier, in: neuralDir)
            }.value
            saved = targetSettings
            draft.performanceTier = tier
            displayedPerformanceTier = tier
            if let item = imports.installedPackages.first(where: { $0.id == packageID }) {
                let refreshed = await Self.readSnapshot(
                    packageID: packageID, schemaIDs: item.schemas.map(\.id))
                userOwned = refreshed.userOwned
            }
            await refreshManagedModelStorage()
        } catch {
            // Roll back neural model settings if package deployment failed.
            await Task.detached(priority: .utility) {
                try? SongyanLMRuntime.saveSettings(previousLMSettings, in: neuralDir)
            }.value
            HostLog.append("songyan pinyin tier apply failed: \(error.localizedDescription)")
            failure =
                (error as? UserKeyboardPublicationError)?.localizedDescription
                ?? String(localized: "未能切换档位，请重试。")
            displayedPerformanceTier = saved.performanceTier
        }
    }

    // MARK: - Save non-tier preferences

    func save(force: Bool = false, silent: Bool = false) async {
        guard !saving, !tierBusy, available, force || hasUnsavedChanges else { return }
        saving = true
        failure = nil
        if !silent { notice = nil }
        defer { saving = false }
        var targetSettings = draft.normalized()
        targetSettings.performanceTier = saved.performanceTier
        targetSettings.neuralPrediction = saved.neuralPrediction
        let imports = SchemeImportCenter.shared
        do {
            let outcome = try await imports.applySongyanPinyinSettings(
                packageID: packageID,
                settings: targetSettings)
            if outcome.installed != nil {
                await imports.refresh()
                // Republish active keyboards if this package is currently in use.
                if let viewed = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot(),
                    viewed.activation?.packageID == packageID,
                    !viewed.roster.isEmpty
                {
                    _ = try await imports.performReplaceKeyboards(
                        packageID: packageID,
                        requested: viewed.roster,
                        viewedActivation: viewed.activation,
                        viewedRoster: viewed.roster,
                        viewedSourceKey: viewed.sourceKey)
                    if !silent {
                        notice = String(localized: "设置已保存并生效。")
                    }
                } else if !silent {
                    notice = String(localized: "设置已保存，切换到松烟拼音后生效。")
                }
            }
            saved = targetSettings
            draft = targetSettings
            displayedPerformanceTier = targetSettings.performanceTier
            if let item = imports.installedPackages.first(where: { $0.id == packageID }) {
                let refreshed = await Self.readSnapshot(
                    packageID: packageID, schemaIDs: item.schemas.map(\.id))
                userOwned = refreshed.userOwned
            }
        } catch {
            HostLog.append("songyan pinyin settings save failed: \(error.localizedDescription)")
            failure =
                (error as? UserKeyboardPublicationError)?.localizedDescription
                ?? String(localized: "未能保存，请重试。")
        }
    }

    // MARK: - Labels

    static func tierTitle(_ tier: SongyanPinyinSettings.PerformanceTier) -> String {
        switch tier {
        case .off: return String(localized: "关闭")
        case .light: return String(localized: "轻量")
        case .balance: return String(localized: "均衡")
        }
    }

    static func tierSummary(_ tier: SongyanPinyinSettings.PerformanceTier) -> String {
        switch tier {
        case .off:
            return String(localized: "仅用词库打字，不加载模型，内存占用最低。")
        case .light:
            return String(localized: "开启整句语法与轻量语言模型，兼顾流畅度与内存。")
        case .balance:
            return String(localized: "使用进阶语言模型，停顿瞬间补充更准的整句候选。")
        }
    }

    static func friendlyModelName(for fileName: String) -> String {
        let lower = fileName.lowercased()
        switch lower {
        case SongyanPinyinSettings.PerformanceTier.grammar12mFileName:
            return String(localized: "松烟语法模型")
        case SongyanPinyinSettings.PerformanceTier.lm18mFileName,
            SongyanPinyinSettings.PerformanceTier.lm30mFileName:
            return String(localized: "松烟语言模型")
        default:
            if lower.hasSuffix(".sylm") {
                return String(localized: "松烟语言模型")
            }
            return fileName
        }
    }

    static func downloadConfirmationMessage(for pending: PendingTierDownload) -> String {
        let names = InterfacePunctuation.list(
            pending.missingFiles.map { friendlyModelName(for: $0.fileName) })
        let sizeText = ByteCountFormatter.string(fromByteCount: pending.totalApproxBytes, countStyle: .file)
        switch pending.purpose {
        case .switchTier:
            return String(localized: "切换到「\(tierTitle(pending.tier))」需要下载\(names)（约 \(sizeText)），是否现在下载？")
        case .repair:
            return String(localized: "重新下载\(names)（约 \(sizeText)），是否现在下载？")
        }
    }

    private static func hasCompiledNeuralPredictor(packageID: String) async -> Bool {
        let store = SchemeImportCenter.shared.manager(packageID)
        let active = try? await store.activeInstallation()
        return await Task.detached(priority: .userInitiated) {
            guard let active else { return false }
            let compiled = active.userDataURL
                .appendingPathComponent("build")
                .appendingPathComponent("songyan_pinyin.schema.yaml")
            guard let text = try? String(contentsOf: compiled, encoding: .utf8) else { return false }
            return text.contains("songyan_lm_predictor")
        }.value
    }

    // MARK: - Local inspection & storage helpers (off main actor)

    private struct LocalModelInspection: Sendable {
        let missingFiles: [SongyanPinyinSettings.PerformanceTier.RequiredModelFile]
        let localGrammarResourceToInstall: RecipeFileResource?
    }

    private static func inspectLocalModels(
        for tier: SongyanPinyinSettings.PerformanceTier,
        packageID: String
    ) async -> LocalModelInspection {
        let store = SchemeImportCenter.shared.manager(packageID)
        let active = try? await store.activeInstallation()
        let neuralDir = RimePaths.neuralModelsDirectory()
        return await Task.detached(priority: .userInitiated) {
            var missing: [SongyanPinyinSettings.PerformanceTier.RequiredModelFile] = []
            var localGrammarToInstall: RecipeFileResource?

            for file in tier.requiredFiles {
                switch file.kind {
                case .grammar:
                    if let resourceURL = active?.resourceURL.appendingPathComponent(file.fileName),
                        SongyanLMRuntime.validateSygrFile(at: resourceURL)
                    {
                        continue
                    }
                    let fallbackURL = neuralDir.appendingPathComponent(file.fileName)
                    if SongyanLMRuntime.validateSygrFile(at: fallbackURL),
                        let resource = try? RecipeFileResource.reference(at: fallbackURL)
                    {
                        localGrammarToInstall = resource
                        continue
                    }
                    missing.append(file)
                case .languageModel:
                    if Self.findStoredNeuralModel(fileName: file.fileName, in: neuralDir) != nil {
                        continue
                    }
                    missing.append(file)
                }
            }
            return LocalModelInspection(
                missingFiles: missing,
                localGrammarResourceToInstall: localGrammarToInstall)
        }.value
    }

    private nonisolated static func clearManagedModelFailures(in dir: URL) {
        guard let receipt = SongyanLMRuntime.loadRuntimeReceipt(in: dir) else { return }
        if let neuralName = receipt.neural?.modelName,
            SongyanPinyinSettings.PerformanceTier.knownManagedNeuralFileNames.contains(neuralName.lowercased())
        {
            SongyanLMRuntime.clearNeuralFailure(in: dir)
        }
        if let grammarName = receipt.grammar?.modelName,
            SongyanPinyinSettings.PerformanceTier.knownManagedGrammarFileNames.contains(grammarName.lowercased())
        {
            SongyanLMRuntime.clearGrammarFailure(in: dir)
        }
    }

    private nonisolated static func findStoredNeuralModel(fileName: String, in dir: URL) -> URL? {
        let lower = fileName.lowercased()
        let settings = SongyanLMRuntime.loadSettings(in: dir)
        // Match only stored managed filenames, never `displayName`, so user-imported models
        // that share the same filename stay independent.
        if let existing = settings.models.first(where: { $0.name.lowercased() == lower }) {
            let candidate = dir.appendingPathComponent(existing.name)
            if SongyanLMRuntime.validateModelFile(at: candidate) {
                return candidate
            }
        }
        let direct = dir.appendingPathComponent(fileName)
        if SongyanLMRuntime.validateModelFile(at: direct) {
            return direct
        }
        return nil
    }

    @discardableResult
    private nonisolated static func pruneSupersededManagedModels(
        for tier: SongyanPinyinSettings.PerformanceTier,
        in dir: URL
    ) throws -> SongyanLMRuntime.PruneResult {
        try SongyanLMRuntime.pruneManagedModels(
            in: dir,
            managedModelFileNames: SongyanPinyinSettings.PerformanceTier.knownManagedNeuralFileNames,
            keepingModelFileNames: tier.requiredFileNames(for: .languageModel),
            managedGrammarFileNames: SongyanPinyinSettings.PerformanceTier.knownManagedGrammarFileNames,
            keepingGrammarFileNames: tier.requiredFileNames(for: .grammar))
    }

    private nonisolated static func storeNeuralModel(from source: URL, canonicalFileName: String) throws {
        let dir = RimePaths.neuralModelsDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(canonicalFileName)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        let size = (attrs[.size] as? Int64) ?? 0

        var settings = SongyanLMRuntime.loadSettings(in: dir)
        let lower = canonicalFileName.lowercased()
        // Never delete or replace user-imported files (which use UUID-based `name`), even when
        // their `displayName` matches `canonicalFileName`.
        settings.models.removeAll { $0.name.lowercased() == lower }
        settings.models.append(
            SongyanLMRuntime.StoredModel(name: canonicalFileName, displayName: canonicalFileName, size: size))
        try SongyanLMRuntime.saveSettings(settings, in: dir)
    }

    private nonisolated static func syncNeuralSettings(
        for tier: SongyanPinyinSettings.PerformanceTier,
        in dir: URL,
        preserveImportedActiveModel: Bool = false
    ) throws -> SongyanLMRuntime.Settings {
        var settings = SongyanLMRuntime.loadSettings(in: dir)
        if preserveImportedActiveModel,
            let active = settings.activeModel,
            !active.isEmpty,
            !SongyanPinyinSettings.PerformanceTier.isManagedNeuralFileName(active)
        {
            return settings
        }
        guard let targetFileName = tier.lmModelFileName else {
            if let active = settings.activeModel,
                SongyanPinyinSettings.PerformanceTier.knownManagedNeuralFileNames.contains(active.lowercased())
            {
                settings.activeModel = nil
                try SongyanLMRuntime.saveSettings(settings, in: dir)
            }
            return settings
        }
        let lower = targetFileName.lowercased()
        if let entry = settings.models.first(where: {
            $0.name.lowercased() == lower
                && SongyanLMRuntime.validateModelFile(at: dir.appendingPathComponent($0.name))
        }) {
            settings.activeModel = entry.name
            try SongyanLMRuntime.saveSettings(settings, in: dir)
            return settings
        }
        let direct = dir.appendingPathComponent(targetFileName)
        guard SongyanLMRuntime.validateModelFile(at: direct) else {
            throw TierTransferError.invalidModel(String(localized: "缺少语言模型文件，请重试。"))
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: direct.path)
        let size = (attrs[.size] as? Int64) ?? 0
        settings.models.append(
            SongyanLMRuntime.StoredModel(name: targetFileName, displayName: targetFileName, size: size))
        settings.activeModel = targetFileName
        try SongyanLMRuntime.saveSettings(settings, in: dir)
        return settings
    }

    private struct LoadedSnapshot: Sendable {
        let settings: SongyanPinyinSettings
        let userOwned: Set<SongyanPinyinSettings.FeatureGroup>
        let cantoneseLexiconSupported: Bool
    }

    private static func readSnapshot(packageID: String, schemaIDs: [String]) async -> LoadedSnapshot {
        let store = SchemeImportCenter.shared.manager(packageID)
        let active = try? await store.activeInstallation()
        return await Task.detached(priority: .userInitiated) {
            guard let active else {
                return LoadedSnapshot(settings: .default, userOwned: [], cantoneseLexiconSupported: false)
            }
            let yueDictURL = active.resourceURL.appendingPathComponent(
                "\(SongyanPinyinPatchContract.dictionaryCantonese).dict.yaml")
            let yueSupported = FileManager.default.fileExists(atPath: yueDictURL.path)
            let settingsURL = active.resourceURL.appendingPathComponent(SongyanPinyinScheme.settingsFileName)
            let userSettingsURL = active.userDataURL.appendingPathComponent(SongyanPinyinScheme.settingsFileName)
            var parsed =
                [userSettingsURL, settingsURL]
                .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
                .compactMap(SongyanPinyinPatch.parseSettingsYAML)
                .first ?? .default
            if !yueSupported { parsed.cantoneseLexicon = false }
            var owned = Set<SongyanPinyinSettings.FeatureGroup>()
            for schemaID in SongyanPinyinScheme.targetSchemaIDs(in: schemaIDs) {
                let userCustom = active.userDataURL.appendingPathComponent("\(schemaID).custom.yaml")
                let sharedCustom = active.resourceURL.appendingPathComponent("\(schemaID).custom.yaml")
                let data = (try? Data(contentsOf: userCustom)) ?? (try? Data(contentsOf: sharedCustom))
                owned.formUnion(SongyanPinyinPatch.userOwnedFeatures(customYAML: data))
            }
            return LoadedSnapshot(settings: parsed, userOwned: owned, cantoneseLexiconSupported: yueSupported)
        }.value
    }
}

private enum TierTransferError: LocalizedError {
    case invalidModel(String)
    case redirectDowngrade
    case httpStatus(Int)
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .invalidModel(let message): return message
        case .redirectDowngrade: return String(localized: "下载链接被重定向到不安全的地址，已停止下载。")
        case .httpStatus(let code): return String(localized: "下载失败（状态码 \(code)），请重试。")
        case .tooLarge: return String(localized: "下载的文件超出大小限制。")
        }
    }
}

/// HTTPS-only streaming file downloader with progress and cancellation support for tier models.
private final class ModelFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let maximumBytes: Int
    private let onProgress: @Sendable (Int64, Int64?) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var task: URLSessionDownloadTask?
    private var problem: Error?
    private var cancelled = false
    private var landed = false

    private init(
        destination: URL,
        maximumBytes: Int,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) {
        self.destination = destination
        self.maximumBytes = maximumBytes
        self.onProgress = onProgress
    }

    static func download(
        from url: URL,
        maximumBytes: Int,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> URL {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("songyan-model-transfer", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let dest = stagingDir.appendingPathComponent(UUID().uuidString + ".download")
        let delegate = ModelFileDownloader(destination: dest, maximumBytes: maximumBytes, onProgress: onProgress)
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: url)
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private func start(task: URLSessionDownloadTask, continuation: CheckedContinuation<URL, Error>) {
        lock.lock()
        let alreadyCancelled = cancelled
        self.task = task
        self.continuation = continuation
        lock.unlock()
        if alreadyCancelled {
            task.cancel()
        } else {
            task.resume()
        }
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        let active = task
        lock.unlock()
        active?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard request.url?.scheme?.lowercased() == "https" else {
            lock.lock()
            problem = TierTransferError.redirectDowngrade
            lock.unlock()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > Int64(maximumBytes) {
            lock.lock()
            problem = TierTransferError.tooLarge
            lock.unlock()
            downloadTask.cancel()
            return
        }
        let total: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        onProgress(totalBytesWritten, total)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            lock.lock()
            problem = TierTransferError.httpStatus(http.statusCode)
            lock.unlock()
            return
        }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            lock.lock()
            landed = true
            lock.unlock()
        } catch {
            lock.lock()
            problem = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        self.task = nil
        let wasCancelled = cancelled
        let recordedProblem = problem
        let didLand = landed
        lock.unlock()

        if wasCancelled {
            try? FileManager.default.removeItem(at: destination)
            cont?.resume(throwing: CancellationError())
        } else if let recordedProblem {
            try? FileManager.default.removeItem(at: destination)
            cont?.resume(throwing: recordedProblem)
        } else if let error {
            try? FileManager.default.removeItem(at: destination)
            cont?.resume(throwing: error)
        } else if didLand {
            cont?.resume(returning: destination)
        } else {
            cont?.resume(throwing: URLError(.badServerResponse))
        }
    }
}

extension SchemeImportCenter {
    /// Applies dedicated `songyan-pinyin` settings transactionally via `applyManagedPatch`.
    /// When `syncNeuralWiring` is true, also wires or disables SongyanLM's filter/predictor components
    /// in the same deployment transaction so Rime deploys once atomically.
    func applySongyanPinyinSettings(
        packageID: String,
        settings: SongyanPinyinSettings,
        grammarFileResource: RecipeFileResource? = nil,
        removedResourcePaths: Set<String> = [],
        syncNeuralWiring: Bool = false,
        predictionEnabled: Bool = true
    ) async throws -> ManagedPatchResult {
        try await applyManagedPatch(
            packageID: packageID,
            message: String(localized: "正在保存…"),
            plan: { context in
                let defaultsURL = context.build.appendingPathComponent("default.yaml")
                let enabledIDs: [String]
                if let defaultsData = try? Data(contentsOf: defaultsURL) {
                    enabledIDs = TypoCorrection.enabledSchemaIDs(compiledDefault: defaultsData)
                } else {
                    enabledIDs = context.snapshot.files.keys
                        .filter { $0.hasSuffix(".schema.yaml") }
                        .map { String($0.dropLast(".schema.yaml".count)) }
                }
                let grammarFileName = grammarFileResource != nil ? settings.performanceTier.grammarModelFileName : nil
                guard
                    let recipe = try SongyanPinyinPatch.makeRecipe(
                        schemaIDs: enabledIDs,
                        installGrammarFileName: grammarFileName)
                else {
                    throw UserKeyboardPublicationError.unavailable(
                        String(localized: "只有松烟拼音支持这里的设置。"))
                }
                var effectiveSettings = settings
                if effectiveSettings.cantoneseLexicon,
                    context.snapshot.files["\(SongyanPinyinPatchContract.dictionaryCantonese).dict.yaml"] == nil
                {
                    effectiveSettings.cantoneseLexicon = false
                }
                let settingsData = Data(SongyanPinyinPatch.renderSettingsYAML(effectiveSettings).utf8)
                var resources: [String: RecipeFileResource] = [:]
                if let grammarFileName, let grammarFileResource {
                    resources[grammarFileName] = grammarFileResource
                }
                var additionalRecipes: [DeclarativeRecipe] = []
                let missingTypoWiring = SongyanPinyinScheme.typoRepairSchemaIDs.contains { id in
                    enabledIDs.contains(id)
                        && !(context.snapshot.files["\(id).custom.yaml"]
                            .flatMap { String(data: $0, encoding: .utf8) }?
                            .contains("songyan_lm_filter") ?? false)
                }
                if syncNeuralWiring || missingTypoWiring {
                    let targetSchemas = SongyanPinyinScheme.targetSchemaIDs(in: enabledIDs)
                    let wiringTargets = targetSchemas.isEmpty ? enabledIDs : targetSchemas
                    if !wiringTargets.isEmpty {
                        additionalRecipes.append(
                            try NeuralLanguageModelRecipe.make(
                                schemaIDs: wiringTargets,
                                enabled: settings.performanceTier != .off,
                                prediction: predictionEnabled,
                                keepFilterSchemaIDs: SongyanPinyinScheme.typoRepairSchemaIDs))
                    }
                }
                return ManagedPatchPlan(
                    recipe: recipe,
                    additionalRecipes: additionalRecipes,
                    resources: resources,
                    removedResourcePaths: removedResourcePaths,
                    extraFiles: [SongyanPinyinScheme.settingsFileName: settingsData],
                    change: settings)
            },
            verify: { _, enabledIDs, _, _ in
                guard SongyanPinyinScheme.isSongyanPinyin(schemaIDs: enabledIDs) else {
                    throw RecipeInstallError.deployment(String(localized: "只有松烟拼音支持这里的设置。"))
                }
            })
    }
}
