import Foundation

/// Shared settings, persistence, and header validation for SongyanLM (.sylm) and Songyan Grammar (.sygr).
/// Live engine loading runs on `RimeEngine`'s serial queue through `RimeKit`'s `rb_lm_*` C bridge.
public enum SongyanLMRuntime {
    public struct StoredModel: Codable, Sendable, Identifiable, Equatable {
        public let name: String
        public let displayName: String
        public let size: Int64

        public var id: String { name }

        public init(name: String, displayName: String, size: Int64) {
            self.name = name
            self.displayName = displayName
            self.size = size
        }
    }

    public struct Settings: Codable, Sendable, Equatable {
        public var models: [StoredModel]
        public var activeModel: String?
        public var predictionEnabled: Bool

        public init(models: [StoredModel] = [], activeModel: String? = nil, predictionEnabled: Bool = true) {
            self.models = models
            self.activeModel = activeModel
            self.predictionEnabled = predictionEnabled
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            models = try c.decodeIfPresent([StoredModel].self, forKey: .models) ?? []
            activeModel = try c.decodeIfPresent(String.self, forKey: .activeModel)
            predictionEnabled = try c.decodeIfPresent(Bool.self, forKey: .predictionEnabled) ?? true
        }
    }

    /// Validates the 128-byte SYLM v1/v2 binary header before storing an imported model.
    public static func validateModelFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = attrs[.size] as? Int64,
            size >= 128,
            size <= 512 * 1024 * 1024,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return false }
        let magic = header.prefix(4)
        guard magic == Data([0x53, 0x59, 0x4C, 0x4D]) else { return false }
        let version = header.dropFirst(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        return version == 1 || version == 2
    }

    /// Validates the 104-byte SYGR v1 binary header and all 5 table bounds before storing an imported grammar model.
    public static func validateSygrFile(at url: URL) -> Bool {
        let headerBytes = 104
        let maxFileBytes: UInt64 = 512 * 1024 * 1024
        let maxEntries: UInt64 = 50_000_000
        let bucketBytes: UInt64 = 65537 * 4
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let rawSize = attrs[.size] as? Int64,
            rawSize >= Int64(headerBytes),
            UInt64(rawSize) <= maxFileBytes,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let hdr = try? handle.read(upToCount: headerBytes), hdr.count == headerBytes else { return false }
        guard hdr.prefix(4) == Data([0x53, 0x59, 0x47, 0x52]) else { return false }

        func u32(_ off: Int) -> UInt32 {
            hdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian }
        }
        func u64(_ off: Int) -> UInt64 {
            hdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt64.self).littleEndian }
        }
        func f32(_ off: Int) -> Float {
            Float(bitPattern: u32(off))
        }

        let version = u32(4)
        let maxOrder = u32(8)
        guard version == 1, maxOrder == 4 else { return false }
        let defaultLp = f32(16)
        let rearPen = f32(20)
        guard defaultLp.isFinite, defaultLp <= 0, defaultLp >= -50,
            rearPen.isFinite, rearPen >= -20, rearPen <= 20
        else { return false }

        let fileSize = UInt64(rawSize)
        for i in 0..<5 {
            let count = u64(24 + i * 8)
            let offset = u64(64 + i * 8)
            guard count <= maxEntries else { return false }
            if count == 0 { continue }
            let entrySize: UInt64 = i < 3 ? 12 : 10
            let (entriesBytes, mulOverflow) = count.multipliedReportingOverflow(by: entrySize)
            if mulOverflow { return false }
            let (tableBytes, addOverflow) = bucketBytes.addingReportingOverflow(entriesBytes)
            if addOverflow { return false }
            guard offset >= UInt64(headerBytes), offset <= fileSize, tableBytes <= fileSize - offset else {
                return false
            }
        }
        return true
    }

    public static func loadSettings(in directory: URL) -> Settings {
        let file = directory.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: file),
            let decoded = try? JSONDecoder().decode(Settings.self, from: data)
        else { return Settings() }
        return decoded
    }

    public static func saveSettings(_ settings: Settings, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(settings)
        try data.write(to: directory.appendingPathComponent("settings.json"), options: .atomic)
    }
}
