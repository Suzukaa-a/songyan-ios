import CandidateKit
import Darwin
import Foundation
import SkinKit
import os

/// Unified appearance snapshot: selection + content commit atomically.
/// `selectedID == document.id` and the document's internal identities agree
/// (`document.identityIsConsistent`), so skin and candidate bar always come from the same commit.
public struct AppearanceSnapshot: Codable, Equatable, Sendable {
    public var selectedID: String
    public var document: AppearanceDocument

    private enum CodingKeys: String, CodingKey { case selectedID, document }
    private static let allowedFields: Set<String> = ["selectedID", "document"]

    public init(document: AppearanceDocument = .systemDefault) {
        self.document = document
        self.selectedID = document.id
    }

    public init(from decoder: Decoder) throws {
        let rawContainer: KeyedDecodingContainer<SnapshotAnyCodingKey>
        do {
            rawContainer = try decoder.container(keyedBy: SnapshotAnyCodingKey.self)
        } catch is DecodingError {
            throw AppearanceError(String(localized: "appearance.error.snapshotMalformed", bundle: .module))
        }
        for key in rawContainer.allKeys where !Self.allowedFields.contains(key.stringValue) {
            throw AppearanceError(String(localized: "appearance.error.snapshotMalformed", bundle: .module))
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let selectedID: String
        do {
            guard let value = try container.decodeIfPresent(String.self, forKey: .selectedID) else {
                throw AppearanceError(String(localized: "appearance.error.snapshotMalformed", bundle: .module))
            }
            selectedID = value
        } catch is DecodingError {
            throw AppearanceError(String(localized: "appearance.error.snapshotMalformed", bundle: .module))
        }
        guard container.contains(.document), !(try container.decodeNil(forKey: .document)) else {
            throw AppearanceError(String(localized: "appearance.error.snapshotMalformed", bundle: .module))
        }
        let document = try container.decode(AppearanceDocument.self, forKey: .document)
        guard selectedID == document.id else {
            throw AppearanceError(
                String(localized: "appearance.error.snapshotSelectionMismatch", bundle: .module))
        }
        guard document.identityIsConsistent else {
            throw AppearanceError(
                String(
                    format: String(localized: "appearance.error.snapshotIdentityMismatch", bundle: .module),
                    document.identityDescription))
        }
        self.selectedID = selectedID
        self.document = document
    }

    /// Runtime consistency check (shared by the read path and tests).
    public var identityIsConsistent: Bool {
        selectedID == document.id && document.identityIsConsistent
    }

    public var identityDescription: String {
        "\(selectedID)|\(document.identityDescription)"
    }
}

/// Where a read result came from.
public enum AppearanceSnapshotSource: String, Equatable, Sendable {
    /// `active.json` was read successfully.
    case applied
    /// Nothing usable (missing or unreadable): built-in system default.
    case systemDefault
}

/// Runtime read result: never throws; an unreadable snapshot yields the built-in default plus a clear error.
public struct AppearanceReadResult: Equatable, Sendable {
    public var snapshot: AppearanceSnapshot
    public var source: AppearanceSnapshotSource
    /// A clear error (non-nil when the snapshot exists but cannot be read).
    public var error: String?

    public init(snapshot: AppearanceSnapshot, source: AppearanceSnapshotSource, error: String? = nil) {
        self.snapshot = snapshot
        self.source = source
        self.error = error
    }

    public var identityIsConsistent: Bool { snapshot.identityIsConsistent }
}

public struct AppearanceCatalog: Sendable {
    public let documents: [AppearanceDocument]
    public let unreadable: [UnreadableAppearance]

    public init(documents: [AppearanceDocument], unreadable: [UnreadableAppearance]) {
        self.documents = documents
        self.unreadable = unreadable
    }
}

public struct UnreadableAppearance: Identifiable, Equatable, Sendable {
    public let fileName: String
    public let reason: String
    public var id: String { fileName }

    public init(fileName: String, reason: String) {
        self.fileName = fileName
        self.reason = reason
    }
}

/// The host writes; the extension only reads. Selection and content commit atomically in one file, so
/// one snapshot read yields a consistent skin + candidate layout.
public struct AppearanceStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private var active: URL { directory.appendingPathComponent("active.json") }

    private var activeCacheKey: String {
        Self.canonicalActivePath(for: directory)
    }

    private static func canonicalActivePath(for directory: URL) -> String {
        directory.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("active.json").path
    }

    // MARK: - List / save / delete

    public func list() throws -> [AppearanceDocument] {
        try catalog().documents
    }

    public func catalog() throws -> AppearanceCatalog {
        let builtins = [AppearanceDocument.systemDefault] + AppearanceDocument.builtinPresets
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return AppearanceCatalog(documents: builtins, unreadable: [])
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(AppearanceDocument.fileExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var documents: [AppearanceDocument] = []
        var unreadable: [UnreadableAppearance] = []
        for file in files {
            do {
                let file = try libraryFile(named: file.lastPathComponent)
                let document = try AppearanceDocument.decode(try Data(contentsOf: file))
                let stem = String(file.lastPathComponent.dropLast(AppearanceDocument.fileExtension.count))
                guard stem == document.id else {
                    throw AppearanceError(
                        String(
                            format: String(localized: "appearance.error.fileNameMismatch", bundle: .module),
                            file.lastPathComponent))
                }
                documents.append(document)
            } catch {
                unreadable.append(
                    UnreadableAppearance(fileName: file.lastPathComponent, reason: error.localizedDescription))
            }
        }
        // Built-in preset copies saved in the shared library for application are not listed twice.
        return AppearanceCatalog(
            documents: builtins + documents.filter { !$0.isBuiltin }.sorted { $0.name < $1.name },
            unreadable: unreadable)
    }

    public func readUnreadable(_ item: UnreadableAppearance) throws -> Data {
        try Data(contentsOf: libraryFile(named: item.fileName))
    }

    public func removeUnreadable(_ item: UnreadableAppearance) throws {
        try FileManager.default.removeItem(at: libraryFile(named: item.fileName))
    }

    private func libraryFile(named fileName: String) throws -> URL {
        guard fileName.hasSuffix(AppearanceDocument.fileExtension),
            fileName.count > AppearanceDocument.fileExtension.count,
            !fileName.contains("/"), !fileName.contains("\\"), !fileName.contains("\0")
        else { throw AppearanceError(String(localized: "appearance.error.invalidFileName", bundle: .module)) }
        let file = directory.appendingPathComponent(fileName)
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw AppearanceError(String(localized: "appearance.error.unreadableFile", bundle: .module))
        }
        return file
    }

    public func save(_ document: AppearanceDocument, replacing: Bool = false) throws {
        guard !document.isSystemDefault else {
            throw AppearanceError(
                String(localized: "appearance.error.systemDefaultReadOnly", bundle: .module))
        }
        let data = try document.encoded()
        let file = directory.appendingPathComponent(document.id + AppearanceDocument.fileExtension)
        if !replacing && FileManager.default.fileExists(atPath: file.path) {
            throw AppearanceError(String(localized: "appearance.error.duplicateID", bundle: .module))
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    public func remove(_ id: String) throws {
        let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_")
        guard !id.isEmpty, id.unicodeScalars.allSatisfy(allowed.contains) else {
            throw AppearanceError(String(localized: "appearance.error.invalidID", bundle: .module))
        }
        guard id != AppearanceDocument.systemDefaultID else {
            throw AppearanceError(
                String(localized: "appearance.error.cannotDeleteSystemDefault", bundle: .module))
        }
        let file = directory.appendingPathComponent(id + AppearanceDocument.fileExtension)
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw AppearanceError(
                String(
                    format: String(localized: "appearance.error.notFound", bundle: .module), id))
        }
        // Only the project file is deleted; the applied snapshot keeps its content until the next apply.
        try FileManager.default.removeItem(at: file)
    }

    // MARK: - Apply (atomic)

    /// Validate, then write one snapshot atomically: skin, candidate area and display mode commit together.
    public func apply(_ document: AppearanceDocument) throws {
        let validated = try AppearanceDocument.decode(document.encoded())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        try encoder.encode(AppearanceSnapshot(document: validated)).write(to: active, options: .atomic)
        Self.invalidateCache(forKey: activeCacheKey)
    }

    // MARK: - Read

    /// Strict read: a missing snapshot is the built-in default; a corrupt one throws.
    public func readSnapshot() throws -> AppearanceSnapshot {
        try readCachedResult()?.snapshot ?? .init()
    }

    /// Runtime read entry: never throws; an unreadable snapshot yields the built-in default plus an error.
    public func read() -> AppearanceReadResult {
        do {
            return try readCachedResult() ?? AppearanceReadResult(snapshot: .init(), source: .systemDefault)
        } catch {
            return AppearanceReadResult(snapshot: .init(), source: .systemDefault, error: error.localizedDescription)
        }
    }

    private func readCachedResult() throws -> AppearanceReadResult? {
        let file = active
        let cacheKey = activeCacheKey
        let metadata: SnapshotFileMetadata?
        do {
            metadata = try Self.fileMetadata(atPath: file.path)
        } catch {
            Self.invalidateCache(forKey: cacheKey)
            throw error
        }
        guard let metadata else {
            Self.invalidateCache(forKey: cacheKey)
            return nil
        }
        if let cached = Self.cachedResult(forKey: cacheKey, matching: metadata) {
            return cached
        }
        // A document with an image background is up to `maximumBytesWithImage`.
        let limit = AppearanceDocument.maximumBytesWithImage + 64 * 1024
        guard metadata.byteSize >= 0, metadata.byteSize <= Int64(limit) else {
            Self.invalidateCache(forKey: cacheKey)
            throw AppearanceError(String(localized: "appearance.error.snapshotTooLarge", bundle: .module))
        }
        do {
            Self.recordDiskRead(forKey: cacheKey)
            let data = try Data(contentsOf: file)
            guard data.count <= limit else {
                throw AppearanceError(String(localized: "appearance.error.snapshotTooLarge", bundle: .module))
            }
            Self.recordDecode(forKey: cacheKey)
            let snapshot = try decodeSnapshot(data: data)
            let result = AppearanceReadResult(snapshot: snapshot, source: .applied)
            if let postMetadata = try? Self.fileMetadata(atPath: file.path), postMetadata == metadata {
                Self.storeCachedResult(result, metadata: metadata, forKey: cacheKey)
            } else {
                Self.invalidateCache(forKey: cacheKey)
            }
            return result
        } catch {
            Self.invalidateCache(forKey: cacheKey)
            throw error
        }
    }

    private func decodeSnapshot(data: Data) throws -> AppearanceSnapshot {
        // Strict single-pass decoding (unknown fields, wrong versions, invalid values, mixed identities are rejected).
        // The host verified the image when applying; the keyboard extension never decodes it.
        let decoder = JSONDecoder()
        decoder.userInfo[SkinDefinition.verifyImageUserInfoKey] = false
        let value = try decoder.decode(AppearanceSnapshot.self, from: data)
        // Built-ins are read-only, so a snapshot of one only contributes its light/dark mode; resolving
        // the rest from code lets palette updates reach users who applied the built-in earlier.
        if var builtin = AppearanceDocument.builtin(id: value.document.id) {
            builtin.appearance = value.document.appearance
            return AppearanceSnapshot(document: builtin.normalized())
        }
        return value
    }

    // MARK: - Process-local file-metadata cache

    internal struct SnapshotCacheMetrics: Equatable, Sendable {
        var hits = 0
        var misses = 0
        var diskReads = 0
        var decodes = 0
    }

    private struct SnapshotFileMetadata: Equatable, Sendable {
        let modificationSeconds: Int64
        let modificationNanoseconds: Int64
        let byteSize: Int64
        let inode: UInt64
        let device: Int64
    }

    private struct CachedSnapshotEntry: Sendable {
        let metadata: SnapshotFileMetadata
        let result: AppearanceReadResult
    }

    private struct SnapshotCacheState: Sendable {
        var entries: [String: CachedSnapshotEntry] = [:]
        var metrics: [String: SnapshotCacheMetrics] = [:]
    }

    private static let snapshotCache = OSAllocatedUnfairLock(initialState: SnapshotCacheState())

    private static func fileMetadata(atPath path: String) throws -> SnapshotFileMetadata? {
        var info = stat()
        let status = path.withCString { Darwin.stat($0, &info) }
        if status != 0 {
            let code = errno
            if code == ENOENT || code == ENOTDIR {
                return nil
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return SnapshotFileMetadata(
            modificationSeconds: Int64(info.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            byteSize: Int64(info.st_size),
            inode: UInt64(info.st_ino),
            device: Int64(info.st_dev)
        )
    }

    private static func cachedResult(
        forKey key: String, matching metadata: SnapshotFileMetadata
    ) -> AppearanceReadResult? {
        snapshotCache.withLock { state in
            if let entry = state.entries[key], entry.metadata == metadata {
                state.metrics[key, default: SnapshotCacheMetrics()].hits += 1
                return entry.result
            }
            state.metrics[key, default: SnapshotCacheMetrics()].misses += 1
            return nil
        }
    }

    private static func storeCachedResult(
        _ result: AppearanceReadResult, metadata: SnapshotFileMetadata, forKey key: String
    ) {
        snapshotCache.withLock { state in
            state.entries[key] = CachedSnapshotEntry(metadata: metadata, result: result)
        }
    }

    private static func invalidateCache(forKey key: String) {
        snapshotCache.withLock { state in
            state.entries.removeValue(forKey: key)
        }
    }

    private static func recordDiskRead(forKey key: String) {
        snapshotCache.withLock { state in
            state.metrics[key, default: SnapshotCacheMetrics()].diskReads += 1
        }
    }

    private static func recordDecode(forKey key: String) {
        snapshotCache.withLock { state in
            state.metrics[key, default: SnapshotCacheMetrics()].decodes += 1
        }
    }

    internal static func snapshotCacheMetrics(for directory: URL) -> SnapshotCacheMetrics {
        let key = canonicalActivePath(for: directory)
        return snapshotCache.withLock { $0.metrics[key] ?? SnapshotCacheMetrics() }
    }

    internal static func clearSnapshotCache() {
        snapshotCache.withLock { state in
            state.entries.removeAll()
            state.metrics.removeAll()
        }
    }
}

private struct SnapshotAnyCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
