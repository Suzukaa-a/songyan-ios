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
/// - Installing or upgrading Songyan Pinyin carries the current hotwords state into the package
///   (`carryingHotwords(into:)`); every foreground re-checks installed packages without the network.
@MainActor
final class HotwordsSyncCenter: ObservableObject {
    static let shared = HotwordsSyncCenter()
    static let backgroundTaskID = "app.songyan.ime.hotwords-refresh"
    private static var backgroundRegistered = false
    private static let foregroundThrottleSeconds: TimeInterval = 24 * 60 * 60

    @Published private(set) var state = HotwordsSyncState()
    @Published private(set) var hasSongyanPinyin = false
    @Published private(set) var syncing = false
    @Published private(set) var notice: String?
    @Published private(set) var errorMessage: String?

    private var loaded = false
    private var packagesLoaded = false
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

    private nonisolated static var cache: HotwordsCacheStore { HotwordsCacheStore(directory: storageDirectory) }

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
                let packageIDs = await center.refresh()
                var ok = true
                if !Task.isCancelled && center.state.autoSyncEnabled && center.state.enabled && !packageIDs.isEmpty {
                    ok = await center.syncNow(manual: false, packageIDs: packageIDs)
                }
                await center.scheduleBackgroundRefresh()
                finisher.finish(success: ok && !Task.isCancelled)
            }
            task.expirationHandler = { @Sendable in
                work.cancel()
                Task { @MainActor in
                    finisher.finish(success: false)
                    await HotwordsSyncCenter.shared.scheduleBackgroundRefresh()
                }
            }
        }
    }

    private func loadInitialStateIfNeeded() async {
        guard !loaded else { return }
        let versionBefore = stateVersion
        let loadedState = await Self.readStateAsync()
        if !loaded && stateVersion == versionBefore {
            state = loadedState
            loaded = true
        }
    }

    /// Re-reads the state and the installed Songyan Pinyin packages; returns their IDs.
    @discardableResult
    func refresh() async -> [String] {
        let versionBefore = stateVersion
        let loadedState = await Self.readStateAsync()
        if !syncing && stateVersion == versionBefore {
            state = loadedState
            loaded = true
        }
        let packageIDs = await SchemeImportCenter.shared.installedSongyanPinyinPackageIDs()
        hasSongyanPinyin = !packageIDs.isEmpty
        packagesLoaded = true
        return packageIDs
    }

    func sceneChanged(_ phase: ScenePhase) {
        if phase == .active {
            foregroundSyncTask?.cancel()
            foregroundSyncTask = Task {
                let packageIDs = await refresh()
                guard !Task.isCancelled, !packageIDs.isEmpty else { return }
                // An install that is still running carries the hotwords itself; checking before it
                // commits would patch the old installation and race it for the scheme lock.
                await SchemeImportCenter.bundledInstallInFlight?.value
                let cacheUnusable = await reconcileOnForeground(packageIDs: packageIDs)
                guard !Task.isCancelled, state.enabled, state.autoSyncEnabled else { return }
                let stale =
                    cacheUnusable
                    || state.lastCheckedAt.map {
                        Date().timeIntervalSince($0) >= Self.foregroundThrottleSeconds
                    } ?? true
                if stale {
                    await syncNow(manual: false, packageIDs: packageIDs)
                }
            }
        } else if phase == .background {
            foregroundSyncTask?.cancel()
            foregroundSyncTask = nil
            Task { await scheduleBackgroundRefresh() }
        }
    }

    /// Every in-memory change goes through here so the version bump that guards `refresh()` and
    /// `loadInitialStateIfNeeded()` against stale disk reads is never forgotten.
    private func adopt(_ next: HotwordsSyncState) {
        stateVersion &+= 1
        state = next
        loaded = true
    }

    /// Writes `next` and adopts it only once it is on disk, so the UI never shows a state a
    /// relaunch would lose.
    private func commit(_ next: HotwordsSyncState) async throws {
        try await Self.onIOQueue { try Self.cache.writeState(next) }
        adopt(next)
    }

    func setAutoSync(_ enabled: Bool) {
        guard state.autoSyncEnabled != enabled else { return }
        var changed = state
        changed.autoSyncEnabled = enabled
        let next = changed
        // The switch follows the tap at once; a failed write puts it back and says why.
        let previous = state
        adopt(next)
        Task {
            do {
                try await Self.onIOQueue { try Self.cache.writeState(next) }
            } catch {
                if state == next { adopt(previous) }
                errorMessage = HostUserError.message(for: error, context: .hotwordsSettingSave)
                return
            }
            if enabled {
                await scheduleBackgroundRefresh()
            } else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
            }
        }
    }

    /// Submits the background check unless one is already pending, so each trip to the background
    /// does not push the earliest start another 12 hours away.
    func scheduleBackgroundRefresh() async {
        guard Self.backgroundRegistered else { return }
        await loadInitialStateIfNeeded()
        if !packagesLoaded { await refresh() }
        guard state.autoSyncEnabled, state.enabled, hasSongyanPinyin else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
            return
        }
        let pending = await BGTaskScheduler.shared.pendingTaskRequests()
        guard !pending.contains(where: { $0.identifier == Self.backgroundTaskID }) else { return }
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
        let needsDownload = await setEnabledLocked(enabled)
        // Nothing synced or shipped to turn back on: fetch it now, as the user just asked for it.
        if needsDownload, errorMessage == nil {
            await syncNow(manual: true)
        }
    }

    /// Returns true when hotwords were turned on with no dictionary to install.
    private func setEnabledLocked(_ enabled: Bool) async -> Bool {
        syncing = true
        notice = nil
        errorMessage = nil
        defer { syncing = false }

        await loadInitialStateIfNeeded()
        guard state.enabled != enabled else { return false }

        let dictData: Data?
        let enDictData: Data?
        if !enabled {
            dictData = HotwordsContract.emptyStubDict()
            enDictData = HotwordsContract.emptyEnStubDict()
        } else {
            let snapshot = state
            let loadedDicts = await Self.onIOQueue { Self.cache.restorableDicts(for: snapshot) }
            dictData = loadedDicts.zh
            enDictData = loadedDicts.en
        }

        do {
            var republishError: (any Error)?
            if let dictData {
                let packageIDs = await SchemeImportCenter.shared.installedSongyanPinyinPackageIDs()
                hasSongyanPinyin = !packageIDs.isEmpty
                guard !packageIDs.isEmpty else {
                    throw RecipeInstallError.invalidResource(String(localized: "请先安装输入方案"))
                }
                republishError = try await applyDictToSongyanPackages(
                    packageIDs,
                    dictData: dictData,
                    enDictData: enDictData,
                    backupBundledIfDisabling: !enabled
                )
            }
            // Once applyManagedPatch has committed on disk, persist state.enabled even if
            // republishing to KeyboardExtension failed so UI never disagrees with disk state.
            var next = state
            next.enabled = enabled
            next.verified = [:]
            try await commit(next)
            if !enabled {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
            } else if state.autoSyncEnabled {
                await scheduleBackgroundRefresh()
            }
            if let republishError {
                errorMessage = HostUserError.message(for: republishError, context: .hotwordsToggle)
            }
            return enabled && dictData == nil
        } catch {
            errorMessage = HostUserError.message(for: error, context: .hotwordsToggle)
            return false
        }
    }

    @discardableResult
    func syncNow(manual: Bool = true, packageIDs knownPackageIDs: [String]? = nil) async -> Bool {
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

        let packageIDs: [String]
        if let knownPackageIDs {
            packageIDs = knownPackageIDs
        } else {
            packageIDs = await SchemeImportCenter.shared.installedSongyanPinyinPackageIDs()
        }
        hasSongyanPinyin = !packageIDs.isEmpty
        guard !packageIDs.isEmpty else {
            if manual {
                errorMessage = String(localized: "请先安装输入方案")
            }
            return false
        }

        let snapshot = state
        let cached = await Self.onIOQueue { Self.cache.hasCache(for: snapshot) }
        let floor = await rollbackFloor(packageIDs: packageIDs)
        // Never send a cached ETag from a pre-English-hotwords sync (enDictSha256 == nil):
        // otherwise a 304 Not Modified would prevent upgrading from zh-only (130) to zh+en (226).
        let fetchResult = await Self.fetchVerifiedHotwords(
            baseURLs: HotwordsContract.defaultBaseURLs,
            anchors: anchors,
            storedZhSha: state.dictSha256,
            storedEnSha: state.enDictSha256,
            cached: cached,
            currentEtag: cached && state.enDictSha256 != nil ? state.etag : nil,
            floor: floor
        )

        let now = Date()
        switch fetchResult {
        case .notModified(let etag, let serverUpdatedAt):
            // Reconcile if the user upgraded/re-imported a Songyan Pinyin package or a prior
            // keyboard publication failed while the cached dictionaries are already up to date.
            do {
                if try await reconcilePackages(packageIDs) == .cacheUnusable {
                    // The cached copy no longer matches what the state names: download it again
                    // rather than reinstalling bytes nobody verified.
                    let refetched = await Self.fetchVerifiedHotwords(
                        baseURLs: HotwordsContract.defaultBaseURLs,
                        anchors: anchors,
                        storedZhSha: state.dictSha256,
                        storedEnSha: state.enDictSha256,
                        cached: false,
                        currentEtag: nil,
                        floor: floor
                    )
                    guard case .updated(let payload, let etag) = refetched else {
                        return report(refetched, manual: manual)
                    }
                    return await install(payload, etag: etag, packageIDs: packageIDs, manual: manual, now: now)
                }
                try await commit(state.recordingNotModified(etag: etag, serverUpdatedAt: serverUpdatedAt, now: now))
            } catch {
                if manual {
                    errorMessage = HostUserError.message(for: error, context: .hotwordsSync)
                }
                return false
            }
            if manual {
                notice = String(localized: "热词库已是最新")
            }
            return true

        case .notNewer:
            do {
                var next = state
                next.lastCheckedAt = now
                try await commit(next)
            } catch {
                if manual {
                    errorMessage = HostUserError.message(for: error, context: .hotwordsSync)
                }
                return false
            }
            if manual {
                notice = String(localized: "热词库已是最新")
            }
            return true

        case .updated(let payload, let etag):
            return await install(payload, etag: etag, packageIDs: packageIDs, manual: manual, now: now)

        case .failed:
            return report(fetchResult, manual: manual)
        }
    }

    private func report(_ result: FetchResult, manual: Bool) -> Bool {
        guard manual else { return false }
        switch result {
        case .failed(.verify):
            errorMessage = String(localized: "热词库签名校验未通过，已放弃本次更新。")
        default:
            errorMessage = String(localized: "无法获取热词库更新，请稍后再试。")
        }
        return false
    }

    /// Installs a verified download into every package, then stores it: dictionaries first,
    /// state last, so the state never names files that failed to write.
    private func install(
        _ payload: HotwordsContract.VerifiedPayload, etag: String?, packageIDs: [String], manual: Bool, now: Date
    ) async -> Bool {
        // A manifest without English empties the English dictionary instead of keeping the old one.
        let enDictData = payload.enDictData ?? HotwordsContract.emptyEnStubDict()
        do {
            let republishError = try await applyDictToSongyanPackages(
                packageIDs,
                dictData: payload.dictData,
                enDictData: enDictData,
                backupBundledIfDisabling: false
            )
            // Always persist synced dicts & metadata once the package installation succeeded
            // so a transient republish error can be reconciled without re-downloading.
            let next = state.recordingUpdate(
                payload.manifest, enDictSha256: HotwordsContract.sha256Hex(enDictData), etag: etag,
                published: republishError == nil, now: now)
            let zh = payload.dictData
            try await Self.onIOQueue { try Self.cache.writeSynced(zh: zh, en: enDictData, state: next) }
            adopt(next)
            if let republishError {
                if manual {
                    errorMessage = HostUserError.message(for: republishError, context: .hotwordsSync)
                }
                return false
            }
            if manual {
                notice = String(localized: "热词库已更新（\(payload.manifest.totalEntryCount) 条）")
            }
            return true
        } catch {
            if manual {
                errorMessage = HostUserError.message(for: error, context: .hotwordsSync)
            }
            return false
        }
    }

    /// Without the network, brings installed packages in line with the state on every foreground:
    /// republishes keyboards left on an older installation, reinstalls the synced dictionaries or
    /// the empty ones. Returns true when the synced cache turned out unusable.
    private func reconcileOnForeground(packageIDs: [String]) async -> Bool {
        guard !Task.isCancelled, !syncing else { return false }
        await loadInitialStateIfNeeded()
        syncing = true
        defer { syncing = false }
        do {
            return try await reconcilePackages(packageIDs) == .cacheUnusable
        } catch {
            HostLog.append("hotwords reconcile failed: \(error.localizedDescription)")
            return false
        }
    }

    private enum ReconcileOutcome {
        case done
        case cacheUnusable
    }

    /// The caller holds `syncing`.
    private func reconcilePackages(_ packageIDs: [String]) async throws -> ReconcileOutcome {
        guard let expectation = state.expectation else { return .done }
        let status = await Self.packageHotwordsStatus(
            packageIDs: packageIDs, expectation: expectation, verified: state.verified)
        if status.verified != state.verified, !status.needsPatch {
            var next = state
            next.verified = status.verified
            // Only a shortcut for the next check: losing it costs one more hash, never correctness.
            try? await commit(next)
        }
        if status.needsPatch {
            let dicts: (zh: Data, en: Data?)
            if state.enabled {
                let snapshot = state
                let cached = await Self.onIOQueue { Self.cache.verifiedDicts(for: snapshot) }
                guard let zh = cached.zh else { return .cacheUnusable }
                dicts = (zh, cached.en)
            } else {
                dicts = (HotwordsContract.emptyStubDict(), HotwordsContract.emptyEnStubDict())
            }
            if let republishError = try await applyDictToSongyanPackages(
                packageIDs, dictData: dicts.zh, enDictData: dicts.en, backupBundledIfDisabling: !state.enabled)
            {
                throw republishError
            }
            return .done
        }
        for id in status.staleIDs {
            try await SchemeImportCenter.shared.republishCurrentKeyboardsIfActive(
                packageID: id,
                message: String(localized: "正在更新热词库…")
            )
        }
        return .done
    }

    /// The date a download must be newer than: the last synced one, else the date of the
    /// dictionary the installed package shipped with. `fromState` tells a rejected manifest apart:
    /// older than what was synced is suspicious, older than what shipped is merely not newer.
    private func rollbackFloor(packageIDs: [String]) async -> (date: Date, fromState: Bool)? {
        if let synced = state.updatedAt.flatMap(HotwordsContract.parseUpdatedAt) {
            return (synced, true)
        }
        var shipped: Date?
        for packageID in packageIDs {
            guard let active = try? await SchemeImportCenter.shared.manager(packageID).activeInstallation()
            else { continue }
            let url = active.resourceURL.appendingPathComponent(HotwordsContract.dictRelativePath)
            let date = await Task.detached(priority: .utility) { () -> Date? in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                return (try? handle.read(upToCount: 4096)).flatMap { HotwordsContract.versionDate(dictHeader: $0) }
            }.value
            if let date, shipped.map({ date > $0 }) ?? true { shipped = date }
        }
        return shipped.map { ($0, false) }
    }

    /// Installs the dictionaries into every package in [packageIDs]. Throws when installing fails;
    /// returns the first keyboard republish error, which leaves the installed files in place.
    private func applyDictToSongyanPackages(
        _ packageIDs: [String],
        dictData: Data,
        enDictData: Data?,
        backupBundledIfDisabling: Bool
    ) async throws -> (any Error)? {
        let schemeCenter = SchemeImportCenter.shared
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
                        try Self.backUpShippedDicts { context.snapshot.files[$0] }
                    }
                    let extras = HotwordsPackagePlan.files(zh: dictData, en: enDictData) {
                        context.snapshot.files[$0]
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
        return firstRepublishError
    }

    /// Saves the populated dictionaries a package shipped with before they are replaced by the
    /// empty ones, so turning hotwords back on has something to restore when nothing was synced.
    private nonisolated static func backUpShippedDicts(_ existing: (String) -> Data?) throws {
        try ioQueue.sync {
            let store = cache
            if !FileManager.default.fileExists(atPath: store.zhURL.path),
                let shipped = existing(HotwordsContract.dictRelativePath),
                HotwordsContract.countDictEntries(shipped) > 0
            {
                try store.writeBackup(shipped, english: false)
            }
            if !FileManager.default.fileExists(atPath: store.enURL.path),
                let shipped = existing(HotwordsContract.enDictRelativePath),
                HotwordsContract.countDictEntries(shipped) > 0
            {
                try store.writeBackup(shipped, english: true)
            }
        }
    }

    /// `prepared` with the current hotwords state written into it when it is Songyan Pinyin: the
    /// synced dictionaries while hotwords are on, the empty ones while they are off, plus the root
    /// imports an older package lacks. Installing or upgrading the package then needs no repair
    /// pass and no second deployment. Blocks on the hotwords IO queue; call off the main actor.
    nonisolated static func carryingHotwords(into prepared: PreparedSchemeImport) throws -> PreparedSchemeImport {
        guard SongyanPinyinScheme.isSongyanPinyin(schemaIDs: prepared.schemaIDs) else { return prepared }
        let existing: (String) -> Data? = { prepared.preparedBytes(for: $0) }
        let (state, synced) = ioQueue.sync {
            let state = cache.readState()
            let none: (zh: Data?, en: Data?) = (nil, nil)
            return (state, state.enabled ? cache.verifiedDicts(for: state) : none)
        }
        if !state.enabled {
            try backUpShippedDicts(existing)
            return try prepared.carryingFiles(
                HotwordsPackagePlan.files(
                    zh: HotwordsContract.emptyStubDict(), en: HotwordsContract.emptyEnStubDict(), existing: existing))
        }
        // Never synced, or the cache cannot be trusted: keep what the package ships; the next
        // sync downloads again.
        guard let zh = synced.zh else { return prepared }
        if let shipped = existing(HotwordsContract.dictRelativePath).flatMap(HotwordsContract.versionDate),
            let syncedAt = state.updatedAt.flatMap(HotwordsContract.parseUpdatedAt), shipped > syncedAt
        {
            // The package ships newer hotwords than the last sync: keep them, and forget the older
            // sync so the next check does not put it back.
            try ioQueue.sync { try cache.writeState(state.forgettingSync()) }
            Task { @MainActor in await HotwordsSyncCenter.shared.reloadState() }
            return prepared
        }
        return try prepared.carryingFiles(HotwordsPackagePlan.files(zh: zh, en: synced.en, existing: existing))
    }

    /// Adopts the state another writer just stored.
    private func reloadState() async {
        let stored = await Self.readStateAsync()
        if !syncing { adopt(stored) }
    }

    private struct PackageStatus {
        var needsPatch = false
        /// Packages whose keyboards in use are still on an older installation.
        var staleIDs: [String] = []
        var verified: [String: HotwordsVerifiedInstallation] = [:]
    }

    /// Checks whether every installed Songyan Pinyin package already holds `expectation` (with root
    /// imports) and whether any keyboard in use is on its latest installation. Dictionaries are
    /// read and hashed only for an installation not yet `verified` against the same expectation.
    private static func packageHotwordsStatus(
        packageIDs: [String],
        expectation: HotwordsPackageExpectation,
        verified: [String: HotwordsVerifiedInstallation]
    ) async -> PackageStatus {
        let schemeCenter = SchemeImportCenter.shared
        var status = PackageStatus()
        for packageID in packageIDs {
            guard let active = try? await schemeCenter.manager(packageID).activeInstallation() else {
                status.needsPatch = true
                return status
            }
            let record = HotwordsVerifiedInstallation(
                revision: active.installation.revision, generation: active.installation.generation,
                expectation: expectation)
            if verified[packageID] != record {
                let resources = active.resourceURL
                let filesMatch = await Task.detached(priority: .utility) {
                    HotwordsPackagePlan.matches(expectation) {
                        try? Data(contentsOf: resources.appendingPathComponent($0))
                    }
                }.value
                guard filesMatch else {
                    status.needsPatch = true
                    return status
                }
            }
            status.verified[packageID] = record

            guard let viewed = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot() else {
                status.staleIDs.append(packageID)
                continue
            }
            if viewed.isCurrent,
                let activation = viewed.activation,
                activation.revision != active.installation.revision
                    || activation.hostInstallationGeneration != active.installation.generation
            {
                status.staleIDs.append(packageID)
            }
        }
        return status
    }

    // MARK: - HTTPS Fetch + Hybrid Verification (off main actor)

    private enum FetchFailureKind: Sendable {
        case network
        case verify
    }

    private enum FetchResult: Sendable {
        /// The stored dictionaries are current; `updatedAt` is the server's date when it sent a manifest.
        case notModified(etag: String?, updatedAt: String?)
        /// Nothing newer than the dictionary the installed package shipped with.
        case notNewer
        case updated(payload: HotwordsContract.VerifiedPayload, etag: String?)
        case failed(FetchFailureKind)
    }

    /// One bounded HTTPS request: the body arrives in chunks and the request is cancelled as soon
    /// as it passes `maxBytes`; redirects are followed only to HTTPS.
    private final class BoundedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private let lock = NSLock()
        private var data = Data()
        private var overflow = false
        private var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        func run(session: URLSession, request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let task = session.dataTask(with: request)
            task.delegate = self
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lock.withLock { self.continuation = continuation }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(request.url?.scheme?.lowercased() == "https" ? request : nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if response.expectedContentLength > Int64(maxBytes) {
                lock.withLock { overflow = true }
                completionHandler(.cancel)
                return
            }
            if response.expectedContentLength > 0 {
                lock.withLock { data.reserveCapacity(Int(response.expectedContentLength)) }
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            let exceeded = lock.withLock {
                guard data.count + chunk.count <= maxBytes else {
                    overflow = true
                    return true
                }
                data.append(chunk)
                return false
            }
            if exceeded { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (continuation, body, overflowed) = lock.withLock {
                let pending = self.continuation
                self.continuation = nil
                return (pending, data, overflow)
            }
            guard let continuation else { return }
            if overflowed {
                continuation.resume(throwing: URLError(.dataLengthExceedsMaximum))
            } else if let error {
                continuation.resume(throwing: error)
            } else if let http = task.response as? HTTPURLResponse, http.url?.scheme?.lowercased() == "https" {
                continuation.resume(returning: (http.statusCode == 304 ? Data() : body, http))
            } else {
                continuation.resume(throwing: URLError(.badServerResponse))
            }
        }
    }

    private nonisolated static func downloadBounded(
        session: URLSession,
        request: URLRequest,
        maxBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        try await BoundedDownload(maxBytes: maxBytes).run(session: session, request: request)
    }

    private nonisolated static func fetchVerifiedHotwords(
        baseURLs: [String],
        anchors: HotwordsContract.TrustAnchors,
        storedZhSha: String?,
        storedEnSha: String?,
        cached: Bool,
        currentEtag: String?,
        floor: (date: Date, fromState: Bool)?
    ) async -> FetchResult {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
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
                    maxBytes: HotwordsContract.maxManifestBytes
                )
            } catch {
                lastFailure = .network
                continue
            }

            let etag = manifestHTTP.value(forHTTPHeaderField: "ETag")
            if manifestHTTP.statusCode == 304 {
                return .notModified(etag: etag ?? currentEtag, updatedAt: nil)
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

            switch HotwordsContract.fetchDecision(
                manifest: manifest, storedZhSha: storedZhSha, storedEnSha: storedEnSha, cached: cached,
                floor: floor?.date)
            {
            case .upToDate:
                return .notModified(etag: etag ?? currentEtag, updatedAt: manifest.updatedAt)
            case .rollback:
                if floor?.fromState == false { return .notNewer }
                lastFailure = .verify
                continue
            case .download:
                break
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
                    maxBytes: HotwordsContract.maxGzipBytes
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
                        maxBytes: HotwordsContract.maxGzipBytes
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

    /// Runs [work] on the serial hotwords IO queue, off the main actor.
    private nonisolated static func onIOQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            ioQueue.async { cont.resume(returning: work()) }
        }
    }

    private nonisolated static func onIOQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws
        -> T
    {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async { cont.resume(with: Result { try work() }) }
        }
    }

    private nonisolated static func readStateAsync() async -> HotwordsSyncState {
        await onIOQueue { cache.readState() }
    }
}
