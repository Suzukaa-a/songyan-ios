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
        backgroundRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: .main) {
            task in
            let work = Task { @MainActor in
                let center = HotwordsSyncCenter.shared
                await center.refresh()
                var ok = true
                if center.state.autoSyncEnabled && center.state.enabled && center.hasSongyanPinyin {
                    ok = await center.syncNow(manual: false)
                }
                center.scheduleBackgroundRefresh()
                task.setTaskCompleted(success: ok)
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
        Self.ioQueue.async { Self.writePersistedState(snapshot) }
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
        let enDictData: Data?
        if !enabled {
            dictData = HotwordsContract.emptyStubDict()
            enDictData = HotwordsContract.emptyEnStubDict()
        } else {
            let loadedDicts = await Task.detached(priority: .utility) { () -> (Data?, Data?) in
                let zh =
                    (try? Data(contentsOf: Self.cachedDictURL))
                    ?? (try? Data(contentsOf: Self.bundledBackupURL))
                let en =
                    (try? Data(contentsOf: Self.cachedEnDictURL))
                    ?? (try? Data(contentsOf: Self.bundledEnBackupURL))
                return (zh, en)
            }.value
            dictData = loadedDicts.0
            enDictData = loadedDicts.1
        }

        do {
            if let dictData {
                try await applyDictToSongyanPackages(
                    dictData,
                    enDictData: enDictData,
                    backupBundledIfDisabling: !enabled
                )
            }
            state.enabled = enabled
            let snapshot = state
            await Self.writePersistedStateAsync(snapshot)
            if !enabled {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
            } else if state.autoSyncEnabled {
                scheduleBackgroundRefresh()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func syncNow(manual: Bool = true) async -> Bool {
        guard !syncing else { return false }
        if !loaded { await refresh() }
        guard state.enabled else { return true }
        syncing = true
        notice = nil
        errorMessage = nil
        defer { syncing = false }

        let anchors = HotwordsContract.defaultTrustAnchors
        guard anchors.isConfigured else {
            if manual {
                errorMessage = String(localized: "当前版本尚未启用热词库在线同步。")
            }
            return false
        }

        let hasCachedFile = FileManager.default.fileExists(atPath: Self.cachedDictURL.path)
        let hasCachedEnFile = FileManager.default.fileExists(atPath: Self.cachedEnDictURL.path)
        let enIntact = state.enDictSha256 == nil || hasCachedEnFile
        let currentSha = hasCachedFile ? state.dictSha256 : nil
        let currentEnSha = hasCachedEnFile ? state.enDictSha256 : nil
        let currentEtag = (hasCachedFile && enIntact) ? state.etag : nil
        let fetchResult = await Self.fetchVerifiedHotwords(
            baseURLs: HotwordsContract.defaultBaseURLs,
            anchors: anchors,
            currentDictSha256: currentSha,
            currentEnDictSha256: currentEnSha,
            currentEtag: currentEtag
        )

        let now = Date()
        switch fetchResult {
        case .notModified(let etag):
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
                try await applyDictToSongyanPackages(
                    payload.dictData,
                    enDictData: payload.enDictData,
                    backupBundledIfDisabling: false
                )
                state.updatedAt = payload.manifest.updatedAt
                state.entryCount = payload.manifest.totalEntryCount
                state.dictSha256 = payload.manifest.dictSha256
                state.enDictSha256 = payload.manifest.enDictSha256
                state.etag = etag ?? state.etag
                state.lastCheckedAt = now
                let snapshot = state
                let bytes = payload.dictData
                let enBytes = payload.enDictData
                await Self.writeSyncedDictAsync(bytes, enDictData: enBytes, state: snapshot)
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

    private func applyDictToSongyanPackages(
        _ dictData: Data,
        enDictData: Data?,
        backupBundledIfDisabling: Bool
    ) async throws {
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
                    guard
                        let recipe = try HotwordsContract.makeRecipe(
                            schemaIDs: schemaIDs,
                            includeEnglish: enDictData != nil
                        )
                    else {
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
                    return ManagedPatchPlan<Int>(
                        recipe: recipe,
                        extraFiles: extras,
                        change: dictData.count + (enDictData?.count ?? 0)
                    )
                },
                verify: { (_: RimeEngine, _: [String], _: RecipeDeployment, _: Int) in }
            )
        }
    }

    private nonisolated static func injectHotwordsImport(into dictYaml: String) -> String {
        let lines = dictYaml.components(separatedBy: "\n")
        var out: [String] = []
        var inserted = false
        for line in lines {
            out.append(line)
            if !inserted, line.trimmingCharacters(in: .whitespaces) == "- dicts/songyan_extend" {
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
            if !inserted, line.trimmingCharacters(in: .whitespaces) == "- dicts/songyan_en" {
                out.append("  - dicts/songyan_en_hotwords")
                inserted = true
            }
        }
        return out.joined(separator: "\n")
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
        currentEtag: String?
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

    private nonisolated static func readPersistedState() -> PersistedState {
        ioQueue.sync {
            guard let data = try? Data(contentsOf: stateFileURL),
                let decoded = try? JSONDecoder().decode(PersistedState.self, from: data)
            else { return PersistedState() }
            return decoded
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
