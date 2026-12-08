import Foundation

/// The dictionaries a Songyan Pinyin package should hold for the user's hotwords choice.
public struct HotwordsPackageExpectation: Codable, Equatable, Sendable {
    public let zhSha256: String
    /// Nil when only the Chinese dictionary is managed (a sync from before English hotwords).
    public let enSha256: String?

    public init(zhSha256: String, enSha256: String?) {
        self.zhSha256 = zhSha256
        self.enSha256 = enSha256
    }

    /// The empty dictionaries that stand in while hotwords are off.
    public static let disabled = HotwordsPackageExpectation(
        zhSha256: HotwordsContract.sha256Hex(HotwordsContract.emptyStubDict()),
        enSha256: HotwordsContract.sha256Hex(HotwordsContract.emptyEnStubDict()))
}

/// One package installation already checked against an expectation, so a later check can skip
/// re-reading and re-hashing its dictionaries while neither side has changed.
public struct HotwordsVerifiedInstallation: Codable, Equatable, Sendable {
    public let revision: String
    public let generation: String
    public let expectation: HotwordsPackageExpectation

    public init(revision: String, generation: String, expectation: HotwordsPackageExpectation) {
        self.revision = revision
        self.generation = generation
        self.expectation = expectation
    }
}

/// Persisted hotwords sync state (`Hotwords/state.json` in the host app).
public struct HotwordsSyncState: Codable, Equatable, Sendable {
    public var enabled = true
    public var autoSyncEnabled = false
    public var updatedAt: String?
    public var entryCount = 0
    public var dictSha256: String?
    public var enDictSha256: String?
    public var etag: String?
    public var lastCheckedAt: Date?
    /// Package installations known to hold `expectation`, keyed by package ID.
    public var verified: [String: HotwordsVerifiedInstallation] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case enabled, autoSyncEnabled, updatedAt, entryCount, dictSha256, enDictSha256, etag, lastCheckedAt
        case verified
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        autoSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSyncEnabled) ?? false
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        entryCount = try c.decodeIfPresent(Int.self, forKey: .entryCount) ?? 0
        dictSha256 = try c.decodeIfPresent(String.self, forKey: .dictSha256)
        enDictSha256 = try c.decodeIfPresent(String.self, forKey: .enDictSha256)
        etag = try c.decodeIfPresent(String.self, forKey: .etag)
        lastCheckedAt = try c.decodeIfPresent(Date.self, forKey: .lastCheckedAt)
        verified = try c.decodeIfPresent([String: HotwordsVerifiedInstallation].self, forKey: .verified) ?? [:]
    }

    /// The state stored as `data`; nil means no state file yet (a fresh install, hotwords on).
    /// A file that exists but cannot be decoded fails closed: hotwords count as off so nothing is
    /// turned back on against the user's choice, and no synced dictionary is trusted so the next
    /// sync after the user turns them on downloads again.
    public static func decode(_ data: Data?) -> HotwordsSyncState {
        guard let data else { return HotwordsSyncState() }
        if let decoded = try? JSONDecoder().decode(HotwordsSyncState.self, from: data) { return decoded }
        var closed = HotwordsSyncState()
        closed.enabled = false
        return closed
    }

    /// What every Songyan Pinyin package should hold now; nil while hotwords are on but nothing was
    /// ever synced, so the package keeps the dictionaries it shipped with.
    public var expectation: HotwordsPackageExpectation? {
        guard enabled else { return .disabled }
        return dictSha256.map { HotwordsPackageExpectation(zhSha256: $0, enSha256: enDictSha256) }
    }

    /// State after a verified download was installed. When publishing to the keyboard failed, the
    /// check time and ETag stay behind so the next foreground or sync tries again instead of
    /// waiting out the throttle.
    public func recordingUpdate(
        _ manifest: HotwordsContract.Manifest, enDictSha256 installedEnSha: String?, etag newEtag: String?,
        published: Bool, now: Date
    ) -> HotwordsSyncState {
        var next = self
        next.updatedAt = manifest.updatedAt
        next.entryCount = manifest.totalEntryCount
        next.dictSha256 = manifest.dictSha256
        next.enDictSha256 = installedEnSha
        next.verified = [:]
        if published {
            next.etag = newEtag ?? etag
            next.lastCheckedAt = now
        } else {
            next.etag = nil
        }
        return next
    }

    /// State without any synced dictionary, e.g. once the package ships newer ones than the last
    /// sync: the package keeps its own and the next sync starts from its date.
    public func forgettingSync() -> HotwordsSyncState {
        var next = self
        next.updatedAt = nil
        next.entryCount = 0
        next.dictSha256 = nil
        next.enDictSha256 = nil
        next.etag = nil
        next.verified = [:]
        return next
    }

    /// State after the server confirmed the stored dictionaries are current. A newer `updated_at`
    /// for the same files raises the rollback floor.
    public func recordingNotModified(etag newEtag: String?, serverUpdatedAt: String?, now: Date)
        -> HotwordsSyncState
    {
        var next = self
        next.etag = newEtag ?? etag
        next.lastCheckedAt = now
        if let serverUpdatedAt,
            let server = HotwordsContract.parseUpdatedAt(serverUpdatedAt),
            updatedAt.flatMap(HotwordsContract.parseUpdatedAt).map({ server > $0 }) ?? true
        {
            next.updatedAt = serverUpdatedAt
        }
        return next
    }
}

/// Pure planning of the hotwords files inside a Songyan Pinyin package, shared by the sync and
/// by installing or upgrading the package itself.
public enum HotwordsPackagePlan {
    /// A root dictionary of Songyan Pinyin <= v1.0.5 that may not import its hotwords dictionary
    /// yet: `hotwords` is inserted right after the `anchor` import.
    public struct RootImport: Equatable, Sendable {
        public let file: String
        public let anchor: String
        public let hotwords: String
        public let english: Bool
    }

    public static let rootImports = [
        RootImport(
            file: "songyan_pinyin.dict.yaml", anchor: "dicts/songyan_extend", hotwords: "dicts/songyan_hotwords",
            english: false),
        RootImport(
            file: "songyan_pinyin_yue.dict.yaml", anchor: "dicts/songyan_extend", hotwords: "dicts/songyan_hotwords",
            english: false),
        RootImport(
            file: "songyan_en.dict.yaml", anchor: "dicts/songyan_en", hotwords: "dicts/songyan_en_hotwords",
            english: true),
    ]

    /// Whether `rootText` still needs `bridge`. A root without the anchor line cannot take the
    /// import, so it never counts as missing it.
    public static func needsBridge(_ bridge: RootImport, rootText: String) -> Bool {
        !rootText.contains(bridge.hotwords) && anchorLine(bridge, in: rootText) != nil
    }

    public static func injectImport(_ bridge: RootImport, into dictYaml: String) -> String {
        var lines = dictYaml.components(separatedBy: "\n")
        guard let index = anchorLine(bridge, in: dictYaml) else { return dictYaml }
        lines.insert("  - \(bridge.hotwords)", at: index + 1)
        return lines.joined(separator: "\n")
    }

    private static func anchorLine(_ bridge: RootImport, in text: String) -> Int? {
        text.components(separatedBy: "\n").firstIndex {
            $0.trimmingCharacters(in: .whitespacesAndNewlines) == "- \(bridge.anchor)"
        }
    }

    /// The files to write so a package whose current files are `existing` holds `zh` and `en`
    /// (nil leaves its English dictionary alone), including the root imports it lacks.
    public static func files(zh: Data, en: Data?, existing: (String) -> Data?) -> [String: Data] {
        var files: [String: Data] = [HotwordsContract.dictRelativePath: zh]
        if let en { files[HotwordsContract.enDictRelativePath] = en }
        for bridge in rootImports where !bridge.english || en != nil {
            guard let raw = existing(bridge.file),
                let text = String(data: raw, encoding: .utf8),
                needsBridge(bridge, rootText: text)
            else { continue }
            files[bridge.file] = Data(injectImport(bridge, into: text).utf8)
        }
        return files
    }

    /// Whether a package whose files `read` returns already holds `expectation`.
    public static func matches(_ expectation: HotwordsPackageExpectation, read: (String) -> Data?) -> Bool {
        func holds(_ path: String, _ sha: String) -> Bool {
            guard let data = read(path) else { return false }
            return HotwordsContract.sha256Hex(data).caseInsensitiveCompare(sha) == .orderedSame
        }
        guard holds(HotwordsContract.dictRelativePath, expectation.zhSha256) else { return false }
        if let en = expectation.enSha256, !holds(HotwordsContract.enDictRelativePath, en) { return false }
        for bridge in rootImports where !bridge.english || expectation.enSha256 != nil {
            if let raw = read(bridge.file), let text = String(data: raw, encoding: .utf8),
                needsBridge(bridge, rootText: text)
            {
                return false
            }
        }
        return true
    }
}

/// What to do with a downloaded manifest.
public enum HotwordsFetchDecision: Equatable, Sendable {
    /// The cached dictionaries are the ones the manifest names.
    case upToDate
    /// The manifest names other files but is not newer than the floor: never installed.
    case rollback
    case download
}

extension HotwordsContract {
    /// Decides whether `manifest` replaces the stored dictionaries. `stored` are the hashes the
    /// state records and `cached` whether usable cached copies of them exist. A manifest naming
    /// other files must be strictly newer than `floor`; the same files are fetched again when the
    /// cache is gone, at any date. A manifest without English means the English dictionary is
    /// empty, so it matches only the empty English stub.
    public static func fetchDecision(
        manifest: Manifest, storedZhSha: String?, storedEnSha: String?, cached: Bool, floor: Date?
    ) -> HotwordsFetchDecision {
        func same(_ lhs: String?, _ rhs: String) -> Bool {
            lhs.map { $0.caseInsensitiveCompare(rhs) == .orderedSame } ?? false
        }
        let expectedEn = manifest.enDictSha256 ?? sha256Hex(emptyEnStubDict())
        if same(storedZhSha, manifest.dictSha256) && same(storedEnSha, expectedEn) {
            return cached ? .upToDate : .download
        }
        guard let incoming = parseUpdatedAt(manifest.updatedAt) else { return .rollback }
        if let floor, incoming <= floor { return .rollback }
        return .download
    }

    /// The date a dictionary's header carries (`version: "2026-12-08"` or an ISO-8601 time), read
    /// from its first bytes; nil for the disabled stub or a file without one.
    public static func versionDate(dictHeader data: Data) -> Date? {
        let text = String(decoding: data.prefix(4096), as: UTF8.self)
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "..." { break }
            guard trimmed.hasPrefix("version:") else { continue }
            let value = trimmed.dropFirst("version:".count)
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
            if let date = parseUpdatedAt(value) { return date }
            let day = DateFormatter()
            day.locale = Locale(identifier: "en_US_POSIX")
            day.timeZone = TimeZone(identifier: "UTC")
            day.dateFormat = "yyyy-MM-dd"
            return day.date(from: value)
        }
        return nil
    }
}

/// The host app's hotwords cache: state plus the last synced dictionaries. Dictionaries are
/// written before the state that names them, each durably, so a failed write never leaves state
/// claiming files it does not have; a cached file whose hash differs from the state is ignored.
public struct HotwordsCacheStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var stateURL: URL { directory.appendingPathComponent("state.json") }
    public var zhURL: URL { directory.appendingPathComponent("songyan_hotwords.dict.yaml") }
    public var enURL: URL { directory.appendingPathComponent("songyan_en_hotwords.dict.yaml") }
    public var zhBackupURL: URL { directory.appendingPathComponent("songyan_hotwords_bundled_backup.dict.yaml") }
    public var enBackupURL: URL { directory.appendingPathComponent("songyan_en_hotwords_bundled_backup.dict.yaml") }

    public func readState() -> HotwordsSyncState {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return HotwordsSyncState.decode(nil) }
        return HotwordsSyncState.decode((try? Data(contentsOf: stateURL)) ?? Data())
    }

    public func writeState(_ state: HotwordsSyncState) throws {
        try Self.durableWrite(try JSONEncoder().encode(state), to: stateURL, in: directory)
    }

    /// Stores a verified download and then `state`. `en` nil removes the cached English copy.
    public func writeSynced(zh: Data, en: Data?, state: HotwordsSyncState) throws {
        try Self.durableWrite(zh, to: zhURL, in: directory)
        if let en {
            try Self.durableWrite(en, to: enURL, in: directory)
        } else if FileManager.default.fileExists(atPath: enURL.path) {
            try FileManager.default.removeItem(at: enURL)
        }
        try writeState(state)
    }

    /// Whether cached copies exist for every hash `state` records (no hashing).
    public func hasCache(for state: HotwordsSyncState) -> Bool {
        guard state.dictSha256 != nil, FileManager.default.fileExists(atPath: zhURL.path) else { return false }
        return state.enDictSha256 == nil || FileManager.default.fileExists(atPath: enURL.path)
    }

    /// The cached dictionaries that hash to what `state` records. `zh` nil means the cache cannot
    /// be used and has to be downloaded again.
    public func verifiedDicts(for state: HotwordsSyncState) -> (zh: Data?, en: Data?) {
        guard let zhSha = state.dictSha256, let zh = Self.read(zhURL, sha: zhSha) else { return (nil, nil) }
        guard let enSha = state.enDictSha256 else { return (zh, nil) }
        guard let en = Self.read(enURL, sha: enSha) else { return (nil, nil) }
        return (zh, en)
    }

    /// What turning hotwords back on installs: the synced dictionaries, else the ones the package
    /// shipped with, saved when hotwords were turned off.
    public func restorableDicts(for state: HotwordsSyncState) -> (zh: Data?, en: Data?) {
        let synced = verifiedDicts(for: state)
        if synced.zh != nil { return synced }
        return (try? Data(contentsOf: zhBackupURL), try? Data(contentsOf: enBackupURL))
    }

    public func writeBackup(_ data: Data, english: Bool) throws {
        try Self.durableWrite(data, to: english ? enBackupURL : zhBackupURL, in: directory)
    }

    private static func read(_ url: URL, sha: String) -> Data? {
        guard let data = try? Data(contentsOf: url),
            HotwordsContract.sha256Hex(data).caseInsensitiveCompare(sha) == .orderedSame
        else { return nil }
        return data
    }

    /// Writes beside `url`, flushes to storage, then renames over it, so a crash leaves either
    /// the old or the new bytes.
    static func durableWrite(_ data: Data, to url: URL, in directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            guard rename(temporary.path, url.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }
}

/// Bookkeeping of the bundled Songyan Pinyin install. The digest that was installed and the digest
/// whose first activation (or republish) was handled are kept apart, so a failed activation is
/// retried without reinstalling, and a package the user deleted is never brought back.
public enum BundledSchemeInstallAction: Equatable, Sendable {
    /// Nothing to do for this digest.
    case upToDate
    /// The user deleted the package after an earlier bundled install: record and leave it deleted.
    case respectDeletion
    /// Installed already; only activation or republish remains.
    case activate
    case install
}

extension BundledSchemeInstallAction {
    public static func decide(
        digest: String, installedDigest: String?, handledDigest: String?, packageOnDisk: Bool
    ) -> BundledSchemeInstallAction {
        if handledDigest == digest { return .upToDate }
        if !packageOnDisk { return installedDigest != nil || handledDigest != nil ? .respectDeletion : .install }
        return installedDigest == digest ? .activate : .install
    }
}
