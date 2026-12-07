import Foundation

/// Bounded, atomic persistence for `EnglishNextWordModel` snapshots.
///
/// Always invoked off the main thread (via a background queue or `Task.detached`). Supports an
/// optional private fallback directory so a keyboard extension without Full Access still remembers
/// English words within its own sandbox.
public struct EnglishMemoryStore: Sendable {
    public static let fileName = "english_memory.json"
    private static let maxBytes = 256 * 1024

    public let fileURL: URL
    public let fallbackURL: URL?

    public init(directory: URL, fallbackDirectory: URL? = nil) {
        self.fileURL = directory.appendingPathComponent(Self.fileName)
        self.fallbackURL = fallbackDirectory?.appendingPathComponent(Self.fileName)
    }

    /// Loads the newest readable snapshot across primary and fallback locations, or empty on failure.
    public func load() -> EnglishNextWordModel.Snapshot {
        let primary = readSnapshot(at: fileURL)
        guard let fallbackURL else { return primary ?? EnglishNextWordModel.Snapshot() }
        let fallback = readSnapshot(at: fallbackURL)
        switch (primary, fallback) {
        case let (.some(p), .some(f)):
            return modDate(fallbackURL) > modDate(fileURL) ? f : p
        case let (.some(p), .none):
            return p
        case let (.none, .some(f)):
            return f
        case (.none, .none):
            return EnglishNextWordModel.Snapshot()
        }
    }

    /// Atomically writes `snapshot` to the primary store, falling back to `fallbackURL` if unwritable.
    public func save(_ snapshot: EnglishNextWordModel.Snapshot) {
        guard let data = try? JSONEncoder().encode(snapshot), data.count <= Self.maxBytes else { return }
        if write(data, to: fileURL) {
            if let fallbackURL { try? FileManager.default.removeItem(at: fallbackURL) }
            return
        }
        if let fallbackURL {
            _ = write(data, to: fallbackURL)
        }
    }

    private func readSnapshot(at url: URL) -> EnglishNextWordModel.Snapshot? {
        guard case .success(let data) = BoundedFileRead.read(url, maximumBytes: Self.maxBytes) else { return nil }
        return try? JSONDecoder().decode(EnglishNextWordModel.Snapshot.self, from: data)
    }

    private func write(_ data: Data, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func modDate(_ url: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
    }
}
