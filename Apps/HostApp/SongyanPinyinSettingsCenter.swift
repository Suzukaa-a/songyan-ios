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
        let id = UUID()
        let tier: SongyanPinyinSettings.PerformanceTier
        let missingFiles: [SongyanPinyinSettings.PerformanceTier.RequiredModelFile]
        let localGrammarResourceToInstall: RecipeFileResource?

        var totalApproxBytes: Int64 {
            missingFiles.reduce(0) { $0 + $1.approxBytes }
        }
    }

    static let defaultDebounceNanoseconds: UInt64 = 600_000_000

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
    @Published private(set) var clearingModels = false
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var downloadStatusText: String?
    @Published private(set) var managedModelsBytes: Int64 = 0
    @Published private(set) var upgradeAvailable = false
    @Published private(set) var userOwned: Set<SongyanPinyinSettings.FeatureGroup> = []
    @Published private(set) var cantoneseLexiconSupported = false
    @Published private(set) var notice: String?
    @Published private(set) var failure: String?
    @Published private(set) var canRetrySave = false

    let packageID: String
    private let debounceNanoseconds: UInt64
    private var tierTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var pendingOperation: Task<Void, Never>?
    private var lastFailedSettings: SongyanPinyinSettings?

    init(packageID: String, debounceNanoseconds: UInt64 = defaultDebounceNanoseconds) {
        self.packageID = packageID
        self.debounceNanoseconds = debounceNanoseconds
    }

    var tierBusy: Bool {
        checkingTierFiles || downloadingTier != nil || applyingTier || clearingModels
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
        canRetrySave = false
        lastFailedSettings = nil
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
        let result = await Task.detached(priority: .utility) { () -> (Int64, Bool) in
            let extraDirs = active.map { [$0.resourceURL] } ?? []
            let bytes = SongyanLMRuntime.managedStorageBytes(
                in: neuralDir,
                additionalDirectories: extraDirs,
                managedFileNames: SongyanPinyinSettings.PerformanceTier.allKnownManagedFileNames)
            let lmSettings = SongyanLMRuntime.loadSettings(in: neuralDir)
            return (bytes, currentTier.hasManagedUpgradePending(activeModelName: lmSettings.activeModel))
        }.value
        managedModelsBytes = result.0
        upgradeAvailable = result.1
    }

    /// Checks and downloads updated managed model files for the currently selected non-`.off` tier.
    func requestUpgradeCurrentTier() {
        guard available, !saving, !tierBusy, saved.performanceTier != .off else { return }
        let targetTier = saved.performanceTier
        failure = nil
        notice = nil
        canRetrySave = false
        lastFailedSettings = nil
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
        guard available, !tierBusy else { return }
        debounceTask?.cancel()
        debounceTask = nil
        clearingModels = true
        failure = nil
        notice = nil
        canRetrySave = false
        lastFailedSettings = nil
        defer { clearingModels = false }

        await enqueueOperation { [weak self] in
            guard let self else { return }
            await self.performFlushIfNeeded()
            await self.performClearManagedModels()
        }
    }

    private func performClearManagedModels() async {
        if saved.performanceTier != .off {
            await performApplyPerformanceTier(.off, stagedGrammarResource: nil)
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
                try Self.pruneSupersededManagedModels(for: .off, in: neuralDir)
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

    /// Toggles language-model next-word prediction immediately when a model tier is active.
    /// When `songyan_lm_predictor` is already wired in the compiled schema (the default for all
    /// active tiers), toggling only updates `SongyanLMRuntime.Settings.predictionEnabled` without
    /// triggering a full Rime redeploy.
    func setNeuralPrediction(_ enabled: Bool) {
        guard available, !tierBusy, enabled != saved.neuralPrediction else { return }
        debounceTask?.cancel()
        debounceTask = nil
        failure = nil
        notice = nil
        canRetrySave = false
        lastFailedSettings = nil
        tierTask?.cancel()
        tierTask = Task { [weak self] in
            guard let self else { return }
            await self.enqueueOperation { [weak self] in
                guard let self else { return }
                await self.performFlushIfNeeded()
                await self.performSetNeuralPrediction(enabled)
            }
        }
    }

    private func performSetNeuralPrediction(_ enabled: Bool) async {
        saving = true
        defer { saving = false }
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
            var targetSettings = saved.normalized()
            targetSettings.neuralPrediction = enabled
            let needsWiring = await !Self.hasCompiledNeuralPredictor(packageID: packageID)
            if needsWiring {
                let imports = SchemeImportCenter.shared
                let outcome = try await imports.applySongyanPinyinSettings(
                    packageID: packageID,
                    settings: targetSettings,
                    syncNeuralWiring: true,
                    predictionEnabled: true)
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
            }
            saved = targetSettings
            draft.neuralPrediction = enabled
            notice = String(localized: "设置已保存并生效。")
        } catch {
            await Task.detached(priority: .utility) {
                try? SongyanLMRuntime.saveSettings(previousLMSettings, in: neuralDir)
            }.value
            HostLog.append("songyan pinyin prediction toggle failed: \(error.localizedDescription)")
            failure = String(localized: "未能保存，请重试。")
        }
    }

    // MARK: - Performance tier (off / light / balance)

    /// Checks local disk first; applies immediately when all required models exist locally,
    /// otherwise asks the user before starting any network download.
    func requestPerformanceTier(_ tier: SongyanPinyinSettings.PerformanceTier) {
        guard available, !tierBusy else {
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
        canRetrySave = false
        lastFailedSettings = nil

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
        canRetrySave = false
        lastFailedSettings = nil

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
        if !applyingTier {
            displayedPerformanceTier = saved.performanceTier
        }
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
        await applyPerformanceTier(pending.tier, stagedGrammarResource: stagedGrammarResource)
    }

    private func applyPerformanceTier(
        _ tier: SongyanPinyinSettings.PerformanceTier,
        stagedGrammarResource: RecipeFileResource?
    ) async {
        debounceTask?.cancel()
        debounceTask = nil
        await enqueueOperation { [weak self] in
            guard let self else { return }
            await self.performFlushIfNeeded()
            await self.performApplyPerformanceTier(tier, stagedGrammarResource: stagedGrammarResource)
        }
    }

    private func performApplyPerformanceTier(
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
            // Reclaim superseded managed files only after deployment succeeds so rollback stays intact.
            await Task.detached(priority: .utility) {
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

    // MARK: - Immediate non-tier setters & debounced auto-save

    func setScriptMode(_ mode: SongyanPinyinSettings.ScriptMode) {
        updateDraft { $0.scriptMode = mode }
    }

    func setTaiwanPhrases(_ enabled: Bool) {
        updateDraft { $0.taiwanPhrases = enabled }
    }

    func setFullShape(_ enabled: Bool) {
        updateDraft { $0.fullShape = enabled }
    }

    func setEnglishMixed(_ enabled: Bool) {
        updateDraft { $0.englishMixed = enabled }
    }

    func setEmojiEnabled(_ enabled: Bool) {
        updateDraft { $0.emojiEnabled = enabled }
    }

    func setCantoneseLexicon(_ enabled: Bool) {
        updateDraft { $0.cantoneseLexicon = enabled }
    }

    func setPunctuationMode(_ mode: SongyanPinyinSettings.PunctuationMode) {
        updateDraft { $0.punctuationMode = mode }
    }

    func setPairedPunctuationStyle(_ style: SongyanPinyinSettings.PairedPunctuationStyle) {
        updateDraft { $0.pairedPunctuationStyle = style }
    }

    func setQuickDateTime(_ enabled: Bool) {
        updateDraft { $0.quickDateTime = enabled }
    }

    func resetToDefaults() async {
        guard available, !tierBusy else { return }
        debounceTask?.cancel()
        debounceTask = nil
        var reset = SongyanPinyinSettings.default
        reset.performanceTier = saved.performanceTier
        reset.neuralPrediction = saved.neuralPrediction
        draft = reset
        failure = nil
        notice = nil
        canRetrySave = false
        lastFailedSettings = nil
        await enqueueOperation { [weak self] in
            guard let self else { return }
            await self.performSave(force: true, silent: false, targetOverride: reset)
        }
    }

    func retryLastSave() async {
        guard available, !tierBusy, let target = lastFailedSettings else { return }
        debounceTask?.cancel()
        debounceTask = nil
        draft = target
        await enqueueOperation { [weak self] in
            guard let self else { return }
            await self.performSave(force: true, silent: false, targetOverride: target)
        }
    }

    func save(force: Bool = false, silent: Bool = false) async {
        guard available, !tierBusy, force || hasUnsavedChanges else { return }
        debounceTask?.cancel()
        debounceTask = nil
        await enqueueOperation { [weak self] in
            guard let self else { return }
            await self.performSave(force: force, silent: silent)
        }
    }

    func stopOngoingTasks() {
        debounceTask?.cancel()
        debounceTask = nil
        tierTask?.cancel()
        tierTask = nil

        guard available, hasUnsavedChanges else { return }
        var targetSettings = draft.normalized()
        targetSettings.performanceTier = saved.performanceTier
        targetSettings.neuralPrediction = saved.neuralPrediction
        saved = targetSettings
        draft = targetSettings
        let currentPackageID = packageID
        let previous = pendingOperation
        let flushTask = Task.detached(priority: .userInitiated) {
            await previous?.value
            await Self.persistDetachedSettings(packageID: currentPackageID, settings: targetSettings)
        }
        pendingOperation = flushTask
    }

    private func updateDraft(_ mutate: (inout SongyanPinyinSettings) -> Void) {
        guard available, !tierBusy else { return }
        var updated = draft
        mutate(&updated)
        draft = updated.normalized()
        failure = nil
        notice = nil
        canRetrySave = false
        lastFailedSettings = nil
        scheduleDebouncedSave()
    }

    private func scheduleDebouncedSave() {
        debounceTask?.cancel()
        debounceTask = nil
        guard hasUnsavedChanges else { return }
        let delay = debounceNanoseconds
        debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.debounceTask = nil
            await self.enqueueOperation { [weak self] in
                guard let self else { return }
                await self.performSave(force: false, silent: false)
            }
        }
    }

    private func enqueueOperation(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = pendingOperation
        let next = Task { @MainActor in
            await previous?.value
            await operation()
        }
        pendingOperation = next
        await next.value
    }

    private func performFlushIfNeeded() async {
        guard available, hasUnsavedChanges else { return }
        await performSave(force: false, silent: true)
    }

    private func performSave(
        force: Bool = false,
        silent: Bool = false,
        targetOverride: SongyanPinyinSettings? = nil
    ) async {
        guard available else { return }
        let targetSettings: SongyanPinyinSettings
        if let override = targetOverride {
            var normalized = override.normalized()
            normalized.performanceTier = saved.performanceTier
            normalized.neuralPrediction = saved.neuralPrediction
            targetSettings = normalized
        } else {
            guard force || hasUnsavedChanges else { return }
            var normalized = draft.normalized()
            normalized.performanceTier = saved.performanceTier
            normalized.neuralPrediction = saved.neuralPrediction
            targetSettings = normalized
        }
        saving = true
        failure = nil
        canRetrySave = false
        if !silent { notice = nil }
        defer { saving = false }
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
            lastFailedSettings = nil
            if !hasUnsavedChanges || targetOverride != nil {
                draft = targetSettings
            } else {
                draft.performanceTier = targetSettings.performanceTier
                draft.neuralPrediction = targetSettings.neuralPrediction
            }
            displayedPerformanceTier = targetSettings.performanceTier
            if let item = imports.installedPackages.first(where: { $0.id == packageID }) {
                let refreshed = await Self.readSnapshot(
                    packageID: packageID, schemaIDs: item.schemas.map(\.id))
                userOwned = refreshed.userOwned
            }
        } catch {
            HostLog.append("songyan pinyin settings save failed: \(error.localizedDescription)")
            lastFailedSettings = targetSettings
            draft = saved
            canRetrySave = true
            failure =
                (error as? UserKeyboardPublicationError)?.localizedDescription
                ?? String(localized: "未能保存，请重试。")
        }
    }

    private static func persistDetachedSettings(
        packageID: String,
        settings: SongyanPinyinSettings
    ) async {
        let imports = SchemeImportCenter.shared
        do {
            let outcome = try await imports.applySongyanPinyinSettings(
                packageID: packageID,
                settings: settings)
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
                }
            }
        } catch {
            HostLog.append("songyan pinyin settings exit flush failed: \(error.localizedDescription)")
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
        let names = pending.missingFiles.map { friendlyModelName(for: $0.fileName) }.joined(separator: "、")
        let sizeText = ByteCountFormatter.string(fromByteCount: pending.totalApproxBytes, countStyle: .file)
        return String(localized: "切换到「\(tierTitle(pending.tier))」需要下载\(names)（约 \(sizeText)），是否现在下载？")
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

    private nonisolated static func findStoredNeuralModel(fileName: String, in dir: URL) -> URL? {
        let lower = fileName.lowercased()
        let settings = SongyanLMRuntime.loadSettings(in: dir)
        if let existing = settings.models.first(where: {
            $0.displayName.lowercased() == lower || $0.name.lowercased() == lower
        }) {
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
        for old in settings.models
        where (old.displayName.lowercased() == lower || old.name.lowercased() == lower)
            && old.name != canonicalFileName
        {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(old.name))
        }
        settings.models.removeAll {
            $0.displayName.lowercased() == lower || $0.name.lowercased() == lower
        }
        settings.models.append(
            SongyanLMRuntime.StoredModel(name: canonicalFileName, displayName: canonicalFileName, size: size))
        try SongyanLMRuntime.saveSettings(settings, in: dir)
    }

    private nonisolated static func syncNeuralSettings(
        for tier: SongyanPinyinSettings.PerformanceTier,
        in dir: URL
    ) throws -> SongyanLMRuntime.Settings {
        var settings = SongyanLMRuntime.loadSettings(in: dir)
        guard let targetFileName = tier.lmModelFileName else {
            settings.activeModel = nil
            try SongyanLMRuntime.saveSettings(settings, in: dir)
            return settings
        }
        let lower = targetFileName.lowercased()
        if let entry = settings.models.first(where: {
            ($0.displayName.lowercased() == lower || $0.name.lowercased() == lower)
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
