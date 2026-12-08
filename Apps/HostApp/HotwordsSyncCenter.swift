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
        var etag: String?
        var lastCheckedAt: Date?
    }

    @Published private(set) var state = PersistedState()
    @Published private(set) var hasSongyanPinyin = false
    @Published private(set) var syncing = false
    @Published private(set) var notice: String?
    @Published private(set) var errorMessage: String?

    private var loaded = false

    private init() {}

    nonisolated static var storageDirectory: URL {
        HostStorePaths.applicationSupport.appendingPathComponent("Hotwords", isDirectory: true)
    }

    nonisolated static var stateFileURL: URL {
        storageDirectory.appendingPathComponent("state.json")
    }

    nonisolated static var cachedDictURL: URL {
        storageDirectory.appendingPathComponent("songyan_hotwords.dict.yaml")
    }

    static func registerBackgroundTask() {
        guard !backgroundRegistered else { return }
        backgroundRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: .main) {
            task in
            let work = Task { @MainActor in
                let center = HotwordsSyncCenter.shared
                await center.refresh()
                if center.state.autoSyncEnabled && center.state.enabled && center.hasSongyanPinyin {
                    await center.syncNow(manual: false)
                }
                center.scheduleBackgroundRefresh()
                task.setTaskCompleted(success: center.errorMessage == nil)
            }
            task.expirationHandler = { @Sendable in work.cancel() }
        }
    }

    func refresh() async {
        let loadedState = await Task.detached(priority: .utility) { Self.readPersistedState() }.value
        state = loadedState
        loaded = true
        let schemeCenter = SchemeImportCenter.shared
        await schemeCenter.refresh()
        hasSongyanPinyin = !Self.songyanPinyinPackageIDs(in: schemeCenter.installedPackages).isEmpty
    }

    func sceneChanged(_ phase: ScenePhase) {
        if phase == .active {
            Task {
                await refresh()
                guard state.autoSyncEnabled, state.enabled, hasSongyanPinyin else { return }
                let stale =
                    state.lastCheckedAt.map {
                        Date().timeIntervalSince($0) >= Self.foregroundThrottleSeconds
                    } ?? true
                if stale {
                    await syncNow(manual: false)
                }
            }
        } else if phase == .background {
            scheduleBackgroundRefresh()
        }
    }

    func setAutoSync(_ enabled: Bool) {
        guard state.autoSyncEnabled != enabled else { return }
        state.autoSyncEnabled = enabled
        let snapshot = state
        Task.detached(priority: .utility) { Self.writePersistedState(snapshot) }
        if enabled {
            scheduleBackgroundRefresh()
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
        }
    }

    func scheduleBackgroundRefresh() {
        guard state.autoSyncEnabled, state.enabled, Self.backgroundRegistered else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 12 * 60 * 60)
        do { try BGTaskScheduler.shared.submit(request) } catch
        { /* Foreground throttled refresh remains available when background refresh is disabled. */  }
    }

    func setEnabled(_ enabled: Bool) async {
        guard !syncing else { return }
        if !loaded { await refresh() }
        guard state.enabled != enabled else { return }
        syncing = true
        notice = nil
        errorMessage = nil
        defer { syncing = false }

        let dictData: Data?
        if !enabled {
            dictData = HotwordsContract.emptyStubDict()
        } else {
            dictData = await Task.detached(priority: .utility) {
                try? Data(contentsOf: Self.cachedDictURL)
            }.value
        }

        do {
            if let dictData {
                try await applyDictToSongyanPackages(dictData)
            }
            state.enabled = enabled
            let snapshot = state
            await Task.detached(priority: .utility) { Self.writePersistedState(snapshot) }.value
            if !enabled {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
            } else if state.autoSyncEnabled {
                scheduleBackgroundRefresh()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func syncNow(manual: Bool = true) async {
        guard !syncing else { return }
        if !loaded { await refresh() }
        guard state.enabled else { return }
        syncing = true
        notice = nil
        errorMessage = nil
        defer { syncing = false }

        let anchors = HotwordsContract.defaultTrustAnchors
        guard anchors.isConfigured else {
            if manual {
                errorMessage = String(localized: "当前版本尚未启用热词库在线同步。")
            }
            return
        }

        let currentSha = state.dictSha256
        let currentEtag = state.etag
        let fetchResult = await Task.detached(priority: .utility) {
            await Self.fetchVerifiedHotwords(
                baseURLs: HotwordsContract.defaultBaseURLs,
                anchors: anchors,
                currentDictSha256: currentSha,
                currentEtag: currentEtag
            )
        }.value

        let now = Date()
        switch fetchResult {
        case .notModified(let etag):
            state.etag = etag ?? state.etag
            state.lastCheckedAt = now
            let snapshot = state
            await Task.detached(priority: .utility) { Self.writePersistedState(snapshot) }.value
            if manual {
                notice = String(localized: "热词库已是最新")
            }

        case .updated(let payload, let etag):
            do {
                try await applyDictToSongyanPackages(payload.dictData)
                state.updatedAt = payload.manifest.updatedAt
                state.entryCount = payload.manifest.entryCount
                state.dictSha256 = payload.manifest.dictSha256
                state.etag = etag ?? state.etag
                state.lastCheckedAt = now
                let snapshot = state
                let bytes = payload.dictData
                await Task.detached(priority: .utility) {
                    Self.writeSyncedDict(bytes, state: snapshot)
                }.value
                if manual {
                    notice = String(localized: "热词库已更新（\(payload.manifest.entryCount) 条）")
                }
            } catch {
                if manual {
                    errorMessage = error.localizedDescription
                }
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
        }
    }

    private func applyDictToSongyanPackages(_ dictData: Data) async throws {
        let schemeCenter = SchemeImportCenter.shared
        await schemeCenter.refresh()
        let packageIDs = Self.songyanPinyinPackageIDs(in: schemeCenter.installedPackages)
        for packageID in packageIDs {
            _ = try await schemeCenter.applyManagedPatch(
                packageID: packageID,
                message: String(localized: "正在更新热词库…"),
                plan: { context in
                    let schemaIDs = context.snapshot.files.keys
                        .filter { $0.hasSuffix(".schema.yaml") }
                        .map { String($0.dropLast(".schema.yaml".count)) }
                    guard let recipe = try HotwordsContract.makeRecipe(schemaIDs: schemaIDs) else {
                        return nil
                    }
                    return ManagedPatchPlan<Int>(
                        recipe: recipe,
                        extraFiles: [HotwordsContract.dictRelativePath: dictData],
                        change: dictData.count
                    )
                },
                verify: { (_: RimeEngine, _: [String], _: RecipeDeployment, _: Int) in }
            )
        }
    }

    private static func songyanPinyinPackageIDs(in packages: [SchemeImportCenter.InstalledPackage]) -> [String] {
        packages
            .filter { SongyanPinyinScheme.isSongyanPinyin(schemaIDs: $0.schemas.map(\.id)) }
            .map(\.id)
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

    private nonisolated static func fetchVerifiedHotwords(
        baseURLs: [String],
        anchors: HotwordsContract.TrustAnchors,
        currentDictSha256: String?,
        currentEtag: String?
    ) async -> FetchResult {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var lastFailure: FetchFailureKind = .network
        for rawBase in baseURLs {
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
                let (data, resp) = try await session.data(for: manifestReq)
                guard let http = resp as? HTTPURLResponse else { continue }
                manifestData = data
                manifestHTTP = http
            } catch {
                lastFailure = .network
                continue
            }

            let etag = manifestHTTP.value(forHTTPHeaderField: "ETag")
            if manifestHTTP.statusCode == 304 {
                return .notModified(etag: etag ?? currentEtag)
            }
            guard (200...299).contains(manifestHTTP.statusCode),
                manifestData.count <= HotwordsContract.maxManifestBytes
            else {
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

            if let currentDictSha256,
                currentDictSha256.caseInsensitiveCompare(manifest.dictSha256) == .orderedSame
            {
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
                let (data, resp) = try await session.data(for: payloadReq)
                guard let http = resp as? HTTPURLResponse else { continue }
                gzData = data
                payloadHTTP = http
            } catch {
                lastFailure = .network
                continue
            }

            guard (200...299).contains(payloadHTTP.statusCode),
                gzData.count <= HotwordsContract.maxGzipBytes
            else {
                lastFailure = .network
                continue
            }

            do {
                let verified = try HotwordsContract.verifyDownload(
                    manifestJSONData: manifestData,
                    gzipData: gzData,
                    anchors: anchors
                )
                return .updated(payload: verified, etag: etag)
            } catch {
                lastFailure = .verify
                continue
            }
        }
        return .failed(lastFailure)
    }

    // MARK: - Persistence (off main actor)

    private nonisolated static func readPersistedState() -> PersistedState {
        guard let data = try? Data(contentsOf: stateFileURL),
            let decoded = try? JSONDecoder().decode(PersistedState.self, from: data)
        else { return PersistedState() }
        return decoded
    }

    private nonisolated static func writePersistedState(_ state: PersistedState) {
        let fm = FileManager.default
        try? fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateFileURL, options: .atomic)
    }

    private nonisolated static func writeSyncedDict(_ dictData: Data, state: PersistedState) {
        let fm = FileManager.default
        try? fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        try? dictData.write(to: cachedDictURL, options: .atomic)
        writePersistedState(state)
    }
}
