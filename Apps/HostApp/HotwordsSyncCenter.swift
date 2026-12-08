import BackgroundTasks
import Foundation
import KeyboardCore
import PackageManager
import RimeBridge
import SwiftUI

/// Manages manual and opt-in background synchronization of Songyan Pinyin's rolling community
/// hotwords dictionary (`dicts/songyan_hotwords.dict.yaml`).
///
/// Security & privacy invariants:
/// - Lives strictly in `HostApp` (`PackageManager` is never linked into `KeyboardExtension`).
/// - Automatic background sync is OFF by default and only enabled after explicit user confirmation.
/// - Verifies hybrid `CryptoKit.MLDSA65` + `CryptoKit.Curve25519` (iOS 26+) or `CryptoKit.Curve25519`
///   (iOS 17–25) over the canonical JSON manifest, plus gzip & dict SHA-256 and entry count, before
///   applying atomically through `SchemeImportCenter.applyManagedPatch`.
@MainActor
final class HotwordsSyncCenter: ObservableObject {
    static let shared = HotwordsSyncCenter()
    static let backgroundTaskID = "app.songyan.ime.hotwords-refresh"
    private static var backgroundRegistered = false
    private static let foregroundThrottleSeconds: TimeInterval = 24 * 60 * 60

    struct PersistedState: Codable, Equatable, Sendable {
        var enabled: Bool = true
        var autoSyncEnabled: Bool = false
        var updatedAt: String?
        var entryCount: Int = 0
        var dictSha256: String?
        var enDictSha256: String?
        var etag: String?
        var lastCheckedAt: Date?
    }

    @Published private(set) var state = PersistedState()
    @Published private(set) var hasSongyanPinyin = false
    @Published private(set) var syncing = false
    @Published private(set) var notice: String?
    @Published private(set) var errorMessage: String?

    private var loaded = false
    private var stateVersion: UInt64 = 0
    private var foregroundSyncTask: Task<Void, Never>?

    private init() {}

    @MainActor
    private final class BackgroundTaskFinisher {
        private var completed = false
        private let task: BGTask

        init(_ task: BGTask) {
            self.task = task
        }

        func finish(success: Bool) {
            guard !completed else { return }
            completed = true
            task.setTaskCompleted(success: success)
        }
    }

    nonisolated static var storageDirectory: URL {
        HostStorePaths.applicationSupport.appendingPathComponent("Hotwords", isDirectory: true)
    }

    nonisolated static var stateFileURL: URL {
        storageDirectory.appendingPathComponent("state.json")
    }

    nonisolated static var cachedDictURL: URL {
        storageDirectory.appendingPathComponent("songyan_hotwords.dict.yaml")
    }

    nonisolated static var cachedEnDictURL: URL {
        storageDirectory.appendingPathComponent("songyan_en_hotwords.dict.yaml")
    }

    nonisolated static var bundledBackupURL: URL {
        storageDirectory.appendingPathComponent("songyan_hotwords_bundled_backup.dict.yaml")
    }

    nonisolated static var bundledEnBackupURL: URL {
        storageDirectory.appendingPathComponent("songyan_en_hotwords_bundled_backup.dict.yaml")
    }

    private nonisolated static let ioQueue = DispatchQueue(label: "app.songyan.ime.hotwords.io")

    static func registerBackgroundTask() {
        guard !backgroundRegistered else { return }
        // Runs on main queue per BGTaskScheduler + Swift 6 isolation; expirationHandler may come
        // from any queue and immediately signals completion on main actor so a non-preemptible C++
        // Rime deploy never triggers iOS's background expiration SIGKILL.
        backgroundRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: .main) {
            task in
            let finisher = BackgroundTaskFinisher(task)
            let work = Task { @MainActor in
                let center = HotwordsSyncCenter.shared
                await center.refresh()
                var ok = true
                if !Task.isCancelled && center.state.autoSyncEnabled && center.state.enabled && center.hasSongyanPinyin
                {
                    ok = await center.syncNow(manual: false)
                }
                center.scheduleBackgroundRefresh()
                finisher.finish(success: ok && !Task.isCancelled)
            }
            task.expirationHandler = { @Sendable in
                work.cancel()
                Task { @MainActor in
                    HotwordsSyncCenter.shared.scheduleBackgroundRefresh()
                    finisher.finish(success: false)
                }
            }
        }
    }

    private func loadInitialStateIfNeeded() async {
        guard !loaded else { return }
        let versionBefore = stateVersion
        let loadedState = await Self.readPersistedStateAsync()
        if !loaded && stateVersion == versionBefore {
            state = loadedState
            loaded = true
        }
    }

    func refresh() async {
        let versionBefore = stateVersion
        let loadedState = await Self.readPersistedStateAsync()
        if !syncing && stateVersion == versionBefore {
            state = loadedState
            loaded = true
        }
        let packageIDs = await SchemeImportCenter.shared.installedSongyanPinyinPackageIDs()
        hasSongyanPinyin = !packageIDs.isEmpty
    }

    func sceneChanged(_ phase: ScenePhase) {
        if phase == .active {
            foregroundSyncTask?.cancel()
            foregroundSyncTask = Task {
                await refresh()
                guard !Task.isCancelled, hasSongyanPinyin else { return }
                if !state.enabled {
                    await reconcileDisabledPackagesIfNeeded()
                    return
                }
                guard state.autoSyncEnabled else { return }
                let stale =
                    state.lastCheckedAt.map {
                        Date().timeIntervalSince($0) >= Self.foregroundThrottleSeconds
                    } ?? true
                if stale {
                    await syncNow(manual: false)
                }
            }
        } else if phase == .background {
            foregroundSyncTask?.cancel()
            foregroundSyncTask = nil
            scheduleBackgroundRefresh()
        }
    }

    func setAutoSync(_ enabled: Bool) {
        guard state.autoSyncEnabled != enabled else { return }
        stateVersion &+= 1
        state.autoSyncEnabled = enabled
        loaded = true
        let snapshot = state
        Self.ioQueue.async { Self.writePersistedState(snapshot) }
        if enabled {
            scheduleBackgroundRefresh()
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
        }
    }

    func scheduleBackgroundRefresh() {
        guard Self.backgroundRegistered else { return }
        guard state.autoSyncEnabled, state.enabled, hasSongyanPinyin else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
            return
        }
        // Use BGProcessingTaskRequest (multi-minute budget + network requirement) instead of
        // BGAppRefreshTaskRequest (30 s wall-clock cap) so compiling a 67 MB Rime dictionary
        // never hits background expiration SIGKILL.
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 12 * 60 * 60)
        do { try BGTaskScheduler.shared.submit(request) } catch
        { /* Foreground throttled refresh remains available when background processing is disabled. */  }
    }

    func setEnabled(_ enabled: Bool) async {
        guard !syncing else { return }
        syncing = true
        notice = nil
        errorMessage = nil
        defer { syncing = false }

        await loadInitialStateIfNeeded()
        guard state.enabled != enabled else { return }

        let dictData: Data?
        let enDictData: Data?
        if !enabled {
            dictData = HotwordsContract.emptyStubDict()
            enDictData = HotwordsContract.emptyEnStubDict()
        } else {
            let loadedDicts = await Self.readRestorableDictsAsync()
            dictData = loadedDicts.zh
            enDictData = loadedDicts.en
        }

        do {
            var republishError: (any Error)?
            if let dictData {
                let applyOutcome = try await applyDictToSongyanPackages(
                    dictData,
                    enDictData: enDictData,
                    backupBundledIfDisabling: !enabled
                )
                republishError = applyOutcome.republishError
            }
            // Once applyManagedPatch has committed on disk, persist state.enabled even if
            // republishing to KeyboardExtension failed so UI never disagrees with disk state.
            stateVersion &+= 1
            state.enabled = enabled
            let snapshot = state
            await Self.writePersistedStateAsync(snapshot)
            if !enabled {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
            } else if state.autoSyncEnabled {
                scheduleBackgroundRefresh()
            }
            if let republishError {
                errorMessage = republishError.localizedDescription
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func syncNow(manual: Bool = true) async -> Bool {
        guard !syncing else { return false }
        syncing = true
        notice = nil
        errorMessage = nil
        defer { syncing = false }

        await loadInitialStateIfNeeded()
        guard state.enabled else { return true }

        let anchors = HotwordsContract.defaultTrustAnchors
        guard anchors.isConfigured else {
            if manual {
                errorMessage = String(localized: "当前版本尚未启用热词库在线同步。")
            }
            return false
        }

        let schemeCenter = SchemeImportCenter.shared
        let packageIDs = await schemeCenter.installedSongyanPinyinPackageIDs()
        hasSongyanPinyin = !packageIDs.isEmpty
        guard !packageIDs.isEmpty else {
            if manual {
                errorMessage = String(localized: "请先安装输入方案")
            }
            return false
        }

        let cached = await Self.readCachedDictsAsync()
        let hasCompleteDualCache =
            cached.zh != nil && cached.en != nil && state.dictSha256 != nil && state.enDictSha256 != nil
        let currentSha = cached.zh != nil ? state.dictSha256 : nil
        let currentEnSha = cached.en != nil ? state.enDictSha256 : nil
        // Never send a cached ETag from a pre-English-hotwords sync (enDictSha256 == nil):
        // otherwise a 304 Not Modified would prevent upgrading from zh-only (130) to zh+en (226).
        let currentEtag = hasCompleteDualCache ? state.etag : nil
        let fetchResult = await Self.fetchVerifiedHotwords(
            baseURLs: HotwordsContract.defaultBaseURLs,
            anchors: anchors,
            currentDictSha256: currentSha,
            currentEnDictSha256: currentEnSha,
            currentEtag: currentEtag,
            currentUpdatedAt: state.updatedAt
        )

        let now = Date()
        switch fetchResult {
        case .notModified(let etag):
            // Reconcile if the user upgraded/re-imported a Songyan Pinyin package or a prior
            // keyboard publication failed while the cached dictionaries are already up to date.
            if let cachedZh = cached.zh,
                let expectedZhSha = state.dictSha256
            {
                let status = await Self.packageHotwordsStatus(
                    packageIDs: packageIDs,
                    expectedZhSha: expectedZhSha,
                    expectedEnSha: state.enDictSha256
                )
                do {
                    switch status {
                    case .upToDate:
                        break
                    case .needsRepublishOnly(let staleIDs):
                        for id in staleIDs {
                            try await schemeCenter.republishCurrentKeyboardsIfActive(
                                packageID: id,
                                message: String(localized: "正在更新热词库…")
                            )
                        }
                    case .needsPatch:
                        let outcome = try await applyDictToSongyanPackages(
                            cachedZh,
                            enDictData: cached.en,
                            backupBundledIfDisabling: false
                        )
                        if let republishError = outcome.republishError {
                            throw republishError
                        }
                    }
                } catch {
                    if manual {
                        errorMessage = error.localizedDescription
                    }
                    return false
                }
            }
            stateVersion &+= 1
            state.etag = etag ?? state.etag
            state.lastCheckedAt = now
            let snapshot = state
            await Self.writePersistedStateAsync(snapshot)
            if manual {
                notice = String(localized: "热词库已是最新")
            }
            return true

        case .updated(let payload, let etag):
            do {
                let applyOutcome = try await applyDictToSongyanPackages(
                    payload.dictData,
                    enDictData: payload.enDictData,
                    backupBundledIfDisabling: false
                )
                // Always persist synced dicts & metadata once the package installation succeeded
                // so a transient republish error can be reconciled without re-downloading.
                stateVersion &+= 1
                state.updatedAt = payload.manifest.updatedAt
                state.entryCount = payload.manifest.totalEntryCount
                state.dictSha256 = payload.manifest.dictSha256
                state.enDictSha256 = payload.manifest.enDictSha256
                state.etag = applyOutcome.republishError == nil ? (etag ?? state.etag) : nil
                state.lastCheckedAt = now
                let snapshot = state
                let bytes = payload.dictData
                let enBytes = payload.enDictData
                await Self.writeSyncedDictAsync(bytes, enDictData: enBytes, state: snapshot)
                if let republishError = applyOutcome.republishError {
                    if manual {
                        errorMessage = republishError.localizedDescription
                    }
                    return false
                }
                if manual {
                    notice = String(localized: "热词库已更新（\(payload.manifest.totalEntryCount) 条）")
                }
                return true
            } catch {
                if manual {
                    errorMessage = error.localizedDescription
                }
                return false
            }

        case .failed(let kind):
            if manual {
                switch kind {
                case .verify:
                    errorMessage = String(localized: "热词库签名校验未通过，已放弃本次更新。")
                case .network:
                    errorMessage = String(localized: "无法获取热词库更新，请稍后再试。")
                }
            }
            return false
        }
    }

    /// Re-applies 0-entry disabled stubs if a package upgrade/re-import overwrote them with
    /// populated bundled hotwords while the user has hotwords turned OFF.
    private func reconcileDisabledPackagesIfNeeded() async {
        guard !Task.isCancelled, !syncing, !state.enabled else { return }
        let packageIDs = await SchemeImportCenter.shared.installedSongyanPinyinPackageIDs()
        guard !Task.isCancelled, !packageIDs.isEmpty else { return }
        let hasActiveEntries = await Self.anyPackageHasNonEmptyHotwords(packageIDs: packageIDs)
        // Re-check cancellation, lock, and enabled state atomically on @MainActor after awaits.
        guard !Task.isCancelled, hasActiveEntries, !syncing, !state.enabled else { return }
        syncing = true
        defer { syncing = false }
        _ = try? await applyDictToSongyanPackages(
            HotwordsContract.emptyStubDict(),
            enDictData: HotwordsContract.emptyEnStubDict(),
            backupBundledIfDisabling: true
        )
    }

    private struct ApplyPackagesOutcome {
        let republishError: (any Error)?
    }

    private func applyDictToSongyanPackages(
        _ dictData: Data,
        enDictData: Data?,
        backupBundledIfDisabling: Bool
    ) async throws -> ApplyPackagesOutcome {
        let schemeCenter = SchemeImportCenter.shared
        let packageIDs = await schemeCenter.installedSongyanPinyinPackageIDs()
        hasSongyanPinyin = !packageIDs.isEmpty
        guard !packageIDs.isEmpty else {
            throw RecipeInstallError.invalidResource(String(localized: "请先安装输入方案"))
        }
        var firstRepublishError: (any Error)?
        for packageID in packageIDs {
            let outcome = try await schemeCenter.applyManagedPatchAndRepublishIfCurrent(
                packageID: packageID,
                message: String(localized: "正在更新热词库…"),
                plan: { context in
                    let schemaIDs = context.snapshot.files.keys
                        .filter { $0.hasSuffix(".schema.yaml") }
                        .map { String($0.dropLast(".schema.yaml".count)) }
                    guard SongyanPinyinScheme.isSongyanPinyin(schemaIDs: schemaIDs) else {
                        return nil
                    }
                    if backupBundledIfDisabling {
                        if !FileManager.default.fileExists(atPath: Self.cachedDictURL.path),
                            let existing = context.snapshot.files[HotwordsContract.dictRelativePath],
                            HotwordsContract.countDictEntries(existing) > 0
                        {
                            Self.writeBundledBackup(existing)
                        }
                        if !FileManager.default.fileExists(atPath: Self.cachedEnDictURL.path),
                            let existingEn = context.snapshot.files[HotwordsContract.enDictRelativePath],
                            HotwordsContract.countDictEntries(existingEn) > 0
                        {
                            Self.writeBundledEnBackup(existingEn)
                        }
                    }
                    var extras: [String: Data] = [HotwordsContract.dictRelativePath: dictData]
                    if let enDictData {
                        extras[HotwordsContract.enDictRelativePath] = enDictData
                    }
                    // Backward-compatibility bridge for Songyan Pinyin packages (<= v1.0.5) whose root
                    // dictionary YAMLs do not yet list `- dicts/songyan_hotwords` or `- dicts/songyan_en_hotwords`.
                    for dictName in ["songyan_pinyin.dict.yaml", "songyan_pinyin_yue.dict.yaml"] {
                        guard let raw = context.snapshot.files[dictName],
                            let text = String(data: raw, encoding: .utf8),
                            !text.contains("dicts/songyan_hotwords")
                        else { continue }
                        let patched = Self.injectHotwordsImport(into: text)
                        if patched != text, let patchedData = patched.data(using: .utf8) {
                            extras[dictName] = patchedData
                        }
                    }
                    if enDictData != nil,
                        let rawEn = context.snapshot.files["songyan_en.dict.yaml"],
                        let enText = String(data: rawEn, encoding: .utf8),
                        !enText.contains("dicts/songyan_en_hotwords")
                    {
                        let patchedEn = Self.injectEnHotwordsImport(into: enText)
                        if patchedEn != enText, let patchedEnData = patchedEn.data(using: .utf8) {
                            extras["songyan_en.dict.yaml"] = patchedEnData
                        }
                    }
                    // Every file in `extras` (including v1.0.5 bridge root dicts) must be listed in
                    // `install_files`; otherwise DeclarativeRecipePlan silently drops it.
                    guard
                        let recipe = try HotwordsContract.makeRecipe(
                            schemaIDs: schemaIDs,
                            installPaths: Array(extras.keys)
                        )
                    else {
                        return nil
                    }
                    return ManagedPatchPlan<Int>(
                        recipe: recipe,
                        extraFiles: extras,
                        change: dictData.count + (enDictData?.count ?? 0)
                    )
                },
                verify: { (_: RimeEngine, _: [String], _: RecipeDeployment, _: Int) in }
            )
            if firstRepublishError == nil, let err = outcome.republishError {
                firstRepublishError = err
            }
        }
        return ApplyPackagesOutcome(republishError: firstRepublishError)
    }

    private enum PackageHotwordsStatus {
        case upToDate
        case needsRepublishOnly([String])
        case needsPatch
    }

    /// Checks off-main-actor whether every installed Songyan Pinyin package already holds the
    /// expected hotwords dictionaries (with root imports) and whether any active keyboard
    /// publication for that package is already on the latest installed generation.
    private static func packageHotwordsStatus(
        packageIDs: [String],
        expectedZhSha: String,
        expectedEnSha: String?
    ) async -> PackageHotwordsStatus {
        let schemeCenter = SchemeImportCenter.shared
        var needsRepublish: [String] = []
        for packageID in packageIDs {
            let store = schemeCenter.manager(packageID)
            guard let active = try? await store.activeInstallation() else { return .needsPatch }
            let filesMatch = await Task.detached(priority: .utility) { () -> Bool in
                let zhURL = active.resourceURL.appendingPathComponent(HotwordsContract.dictRelativePath)
                guard let zhData = try? Data(contentsOf: zhURL),
                    HotwordsContract.sha256Hex(zhData).caseInsensitiveCompare(expectedZhSha) == .orderedSame
                else {
                    return false
                }
                for rootName in ["songyan_pinyin.dict.yaml", "songyan_pinyin_yue.dict.yaml"] {
                    let rootURL = active.resourceURL.appendingPathComponent(rootName)
                    if let rootText = try? String(contentsOf: rootURL, encoding: .utf8),
                        !rootText.contains("dicts/songyan_hotwords")
                    {
                        return false
                    }
                }
                if let expectedEnSha {
                    let enURL = active.resourceURL.appendingPathComponent(HotwordsContract.enDictRelativePath)
                    guard let enData = try? Data(contentsOf: enURL),
                        HotwordsContract.sha256Hex(enData).caseInsensitiveCompare(expectedEnSha) == .orderedSame
                    else {
                        return false
                    }
                    let enRootURL = active.resourceURL.appendingPathComponent("songyan_en.dict.yaml")
                    if let enRootText = try? String(contentsOf: enRootURL, encoding: .utf8),
                        !enRootText.contains("dicts/songyan_en_hotwords")
                    {
                        return false
                    }
                }
                return true
            }.value
            if !filesMatch { return .needsPatch }

            guard let viewed = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot() else {
                needsRepublish.append(packageID)
                continue
            }
            if viewed.isCurrent,
                let activation = viewed.activation,
                activation.revision != active.installation.revision
                    || activation.hostInstallationGeneration != active.installation.generation
            {
                needsRepublish.append(packageID)
            }
        }
        return needsRepublish.isEmpty ? .upToDate : .needsRepublishOnly(needsRepublish)
    }

    private static func anyPackageHasNonEmptyHotwords(packageIDs: [String]) async -> Bool {
        let schemeCenter = SchemeImportCenter.shared
        for packageID in packageIDs {
            guard let active = try? await schemeCenter.manager(packageID).activeInstallation() else { continue }
            let nonEmpty = await Task.detached(priority: .utility) { () -> Bool in
                for rel in [HotwordsContract.dictRelativePath, HotwordsContract.enDictRelativePath] {
                    let url = active.resourceURL.appendingPathComponent(rel)
                    if let data = try? Data(contentsOf: url), HotwordsContract.countDictEntries(data) > 0 {
                        return true
                    }
                }
                return false
            }.value
            if nonEmpty { return true }
        }
        return false
    }

    private nonisolated static func injectHotwordsImport(into dictYaml: String) -> String {
        let lines = dictYaml.components(separatedBy: "\n")
        var out: [String] = []
        var inserted = false
        for line in lines {
            out.append(line)
            if !inserted, line.trimmingCharacters(in: .whitespacesAndNewlines) == "- dicts/songyan_extend" {
                out.append("  - dicts/songyan_hotwords")
                inserted = true
            }
        }
        return out.joined(separator: "\n")
    }

    private nonisolated static func injectEnHotwordsImport(into dictYaml: String) -> String {
        let lines = dictYaml.components(separatedBy: "\n")
        var out: [String] = []
        var inserted = false
        for line in lines {
            out.append(line)
            if !inserted, line.trimmingCharacters(in: .whitespacesAndNewlines) == "- dicts/songyan_en" {
                out.append("  - dicts/songyan_en_hotwords")
                inserted = true
            }
        }
        return out.joined(separator: "\n")
    }

    // MARK: - HTTPS Fetch + Hybrid Verification (off main actor)

    private enum FetchFailureKind: Sendable {
        case network
        case verify
    }

    private enum FetchResult: Sendable {
        case notModified(etag: String?)
        case updated(payload: HotwordsContract.VerifiedPayload, etag: String?)
        case failed(FetchFailureKind)
    }

    private final class HTTPSRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if request.url?.scheme?.lowercased() == "https" {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    private nonisolated static func downloadBounded(
        session: URLSession,
        request: URLRequest,
        maxBytes: Int,
        delegate: HTTPSRedirectGuard
    ) async throws -> (Data, HTTPURLResponse) {
        let (bytes, resp) = try await session.bytes(for: request, delegate: delegate)
        guard let http = resp as? HTTPURLResponse,
            http.url?.scheme?.lowercased() == "https"
        else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 304 {
            return (Data(), http)
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw URLError(.dataLengthExceedsMaximum)
        }
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
        }
        for try await byte in bytes {
            if data.count >= maxBytes {
                throw URLError(.dataLengthExceedsMaximum)
            }
            data.append(byte)
        }
        return (data, http)
    }

    private nonisolated static func fetchVerifiedHotwords(
        baseURLs: [String],
        anchors: HotwordsContract.TrustAnchors,
        currentDictSha256: String?,
        currentEnDictSha256: String?,
        currentEtag: String?,
        currentUpdatedAt: String? = nil
    ) async -> FetchResult {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.waitsForConnectivity = false
        let redirectGuard = HTTPSRedirectGuard()
        let session = URLSession(configuration: config, delegate: redirectGuard, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var lastFailure: FetchFailureKind = .network
        for rawBase in baseURLs {
            if Task.isCancelled { return .failed(.network) }
            let base = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let manifestURL = URL(string: "\(base)/\(HotwordsContract.manifestFilename)"),
                manifestURL.scheme?.lowercased() == "https"
            else { continue }

            var manifestReq = URLRequest(url: manifestURL)
            manifestReq.setValue("Songyan-iOS-Hotwords/1.0", forHTTPHeaderField: "User-Agent")
            if let currentEtag, !currentEtag.isEmpty {
                manifestReq.setValue(currentEtag, forHTTPHeaderField: "If-None-Match")
            }

            let manifestData: Data
            let manifestHTTP: HTTPURLResponse
            do {
                (manifestData, manifestHTTP) = try await downloadBounded(
                    session: session,
                    request: manifestReq,
                    maxBytes: HotwordsContract.maxManifestBytes,
                    delegate: redirectGuard
                )
            } catch {
                lastFailure = .network
                continue
            }

            let etag = manifestHTTP.value(forHTTPHeaderField: "ETag")
            if manifestHTTP.statusCode == 304 {
                return .notModified(etag: etag ?? currentEtag)
            }
            guard (200...299).contains(manifestHTTP.statusCode) else {
                lastFailure = .network
                continue
            }

            let manifest: HotwordsContract.Manifest
            do {
                manifest = try HotwordsContract.parseAndVerifyManifest(manifestData, anchors: anchors)
            } catch {
                lastFailure = .verify
                continue
            }

            if let currentUpdated = currentUpdatedAt.flatMap(HotwordsContract.parseUpdatedAt),
                let incomingUpdated = HotwordsContract.parseUpdatedAt(manifest.updatedAt),
                incomingUpdated < currentUpdated
            {
                lastFailure = .verify
                continue
            }

            let zhUnchanged =
                currentDictSha256.map {
                    $0.caseInsensitiveCompare(manifest.dictSha256) == .orderedSame
                } ?? false
            let enUnchanged: Bool
            if let expectedEnSha = manifest.enDictSha256 {
                enUnchanged =
                    currentEnDictSha256.map {
                        $0.caseInsensitiveCompare(expectedEnSha) == .orderedSame
                    } ?? false
            } else {
                enUnchanged = true
            }
            if zhUnchanged && enUnchanged {
                return .notModified(etag: etag ?? currentEtag)
            }

            guard let payloadURL = URL(string: "\(base)/\(manifest.file)"),
                payloadURL.scheme?.lowercased() == "https"
            else {
                lastFailure = .verify
                continue
            }
            var payloadReq = URLRequest(url: payloadURL)
            payloadReq.setValue("Songyan-iOS-Hotwords/1.0", forHTTPHeaderField: "User-Agent")

            let gzData: Data
            let payloadHTTP: HTTPURLResponse
            do {
                (gzData, payloadHTTP) = try await downloadBounded(
                    session: session,
                    request: payloadReq,
                    maxBytes: HotwordsContract.maxGzipBytes,
                    delegate: redirectGuard
                )
            } catch {
                lastFailure = .network
                continue
            }

            guard (200...299).contains(payloadHTTP.statusCode) else {
                lastFailure = .network
                continue
            }

            var enGzData: Data?
            if let enFile = manifest.enFile {
                guard let enURL = URL(string: "\(base)/\(enFile)"),
                    enURL.scheme?.lowercased() == "https"
                else {
                    lastFailure = .verify
                    continue
                }
                var enReq = URLRequest(url: enURL)
                enReq.setValue("Songyan-iOS-Hotwords/1.0", forHTTPHeaderField: "User-Agent")
                let rawEnData: Data
                let enHTTP: HTTPURLResponse
                do {
                    (rawEnData, enHTTP) = try await downloadBounded(
                        session: session,
                        request: enReq,
                        maxBytes: HotwordsContract.maxGzipBytes,
                        delegate: redirectGuard
                    )
                } catch {
                    lastFailure = .network
                    continue
                }
                guard (200...299).contains(enHTTP.statusCode) else {
                    lastFailure = .network
                    continue
                }
                enGzData = rawEnData
            }

            do {
                let verified = try HotwordsContract.verifyDownload(
                    manifestJSONData: manifestData,
                    gzipData: gzData,
                    anchors: anchors,
                    enGzipData: enGzData
                )
                return .updated(payload: verified, etag: etag)
            } catch {
                lastFailure = .verify
                continue
            }
        }
        return .failed(lastFailure)
    }

    // MARK: - Persistence (off main actor, serialized on ioQueue)

    private nonisolated static func readPersistedStateAsync() async -> PersistedState {
        await withCheckedContinuation { cont in
            ioQueue.async {
                cont.resume(returning: readPersistedStateUnlocked())
            }
        }
    }

    private nonisolated static func readPersistedStateUnlocked() -> PersistedState {
        guard let data = try? Data(contentsOf: stateFileURL),
            let decoded = try? JSONDecoder().decode(PersistedState.self, from: data)
        else { return PersistedState() }
        return decoded
    }

    private nonisolated static func readCachedDictsAsync() async -> (zh: Data?, en: Data?) {
        await withCheckedContinuation { cont in
            ioQueue.async {
                let zh = try? Data(contentsOf: cachedDictURL)
                let en = try? Data(contentsOf: cachedEnDictURL)
                cont.resume(returning: (zh, en))
            }
        }
    }

    private nonisolated static func readRestorableDictsAsync() async -> (zh: Data?, en: Data?) {
        await withCheckedContinuation { cont in
            ioQueue.async {
                let zh = (try? Data(contentsOf: cachedDictURL)) ?? (try? Data(contentsOf: bundledBackupURL))
                let en = (try? Data(contentsOf: cachedEnDictURL)) ?? (try? Data(contentsOf: bundledEnBackupURL))
                cont.resume(returning: (zh, en))
            }
        }
    }

    private nonisolated static func writePersistedStateAsync(_ state: PersistedState) async {
        await withCheckedContinuation { cont in
            ioQueue.async {
                writePersistedState(state)
                cont.resume()
            }
        }
    }

    private nonisolated static func writeSyncedDictAsync(
        _ dictData: Data,
        enDictData: Data?,
        state: PersistedState
    ) async {
        await withCheckedContinuation { cont in
            ioQueue.async {
                writeSyncedDict(dictData, enDictData: enDictData, state: state)
                cont.resume()
            }
        }
    }

    private nonisolated static func writeBundledBackup(_ dictData: Data) {
        ioQueue.sync {
            let fm = FileManager.default
            try? fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            try? dictData.write(to: bundledBackupURL, options: .atomic)
        }
    }

    private nonisolated static func writeBundledEnBackup(_ dictData: Data) {
        ioQueue.sync {
            let fm = FileManager.default
            try? fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            try? dictData.write(to: bundledEnBackupURL, options: .atomic)
        }
    }

    private nonisolated static func writePersistedState(_ state: PersistedState) {
        let fm = FileManager.default
        try? fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateFileURL, options: .atomic)
    }

    private nonisolated static func writeSyncedDict(
        _ dictData: Data,
        enDictData: Data?,
        state: PersistedState
    ) {
        let fm = FileManager.default
        try? fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        try? dictData.write(to: cachedDictURL, options: .atomic)
        if let enDictData {
            try? enDictData.write(to: cachedEnDictURL, options: .atomic)
        } else if fm.fileExists(atPath: cachedEnDictURL.path) {
            try? fm.removeItem(at: cachedEnDictURL)
        }
        writePersistedState(state)
    }
}
