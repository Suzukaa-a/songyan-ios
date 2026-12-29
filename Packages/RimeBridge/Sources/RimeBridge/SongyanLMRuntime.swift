import Foundation

/// Live engine loading runs on `RimeEngine`'s serial queue through `RimeKit`'s `rb_lm_*` C bridge.
public enum SongyanLMRuntime {
    /// Structured load outcome reported by `songyan-lm` for `.sylm` language models and `.sygr`
    /// grammar models. Raw values match `sylm_load_status_t` in `songyan_lm.h`.
    public enum ModelLoadStatus: Int, Codable, Sendable, Equatable {
        case ok = 0
        case notConfigured = 1
        case fileNotFound = 2
        case ioOrMmapFailed = 3
        case invalidHeaderOrCorrupt = 4
        case unsupportedVersion = 5
        case outOfMemory = 6

        public var isFailure: Bool {
            self != .ok && self != .notConfigured
        }

        public static func fromNativeCode(_ code: Int32) -> ModelLoadStatus {
            ModelLoadStatus(rawValue: Int(code)) ?? .ioOrMmapFailed
        }
    }

    /// Cross-process receipt persisted atomically by the keyboard extension after attempting to
    /// load configured language/grammar models, and read by the host app Settings views.
    public struct RuntimeLoadReceipt: Codable, Sendable, Equatable {
        public var schemaID: String
        public var neuralModelName: String?
        public var neuralStatus: ModelLoadStatus
        public var grammarModelName: String?
        public var grammarStatus: ModelLoadStatus
        public var updatedAtEpochMs: Int64

        public init(
            schemaID: String = "",
            neuralModelName: String? = nil,
            neuralStatus: ModelLoadStatus = .notConfigured,
            grammarModelName: String? = nil,
            grammarStatus: ModelLoadStatus = .notConfigured,
            updatedAtEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
        ) {
            self.schemaID = schemaID
            self.neuralModelName = neuralModelName
            self.neuralStatus = neuralStatus
            self.grammarModelName = grammarModelName
            self.grammarStatus = grammarStatus
            self.updatedAtEpochMs = updatedAtEpochMs
        }

        /// Most actionable non-OK failure across neural and grammar models, or `nil` when healthy.
        public var primaryFailureStatus: ModelLoadStatus? {
            if neuralStatus.isFailure { return neuralStatus }
            if grammarStatus.isFailure { return grammarStatus }
            return nil
        }
    }

    public struct ModelHeaderInfo: Sendable, Equatable {
        public let formatVersion: UInt32
        public let fileSize: UInt64
        public let vocabSize: UInt32
        public let dModel: UInt32
        public let nLayers: UInt32
        public let qatBits: UInt32
    }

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

        public init(
            models: [StoredModel] = [],
            activeModel: String? = nil,
            predictionEnabled: Bool = true
        ) {
            self.models = models
            self.activeModel = activeModel
            self.predictionEnabled = predictionEnabled
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            models = try c.decodeIfPresent([StoredModel].self, forKey: .models) ?? []
            activeModel = try c.decodeIfPresent(String.self, forKey: .activeModel)
            // Older imports can include model types the keyboard no longer loads.
            // Keep the files on disk and leave existing .sylm choices untouched.
            models.removeAll { !$0.name.lowercased().hasSuffix(".sylm") }
            if let name = activeModel, !name.lowercased().hasSuffix(".sylm") { activeModel = nil }
            predictionEnabled = try c.decodeIfPresent(Bool.self, forKey: .predictionEnabled) ?? true
        }
    }

    private static let sylmMinHeaderBytes = 128
    private static let maxModelFileBytes: UInt64 = 512 * 1024 * 1024

    public static func inspectModelFile(at url: URL) -> ModelHeaderInfo? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let rawSize = attrs[.size] as? Int64,
            rawSize >= Int64(sylmMinHeaderBytes),
            UInt64(rawSize) <= maxModelFileBytes,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        guard let header = try? handle.read(upToCount: sylmMinHeaderBytes),
            header.count == sylmMinHeaderBytes, header.starts(with: "SYLM".utf8)
        else { return nil }
        let version = readUInt32(header, at: 4)
        guard version == 1 || version == 2 else { return nil }
        let flags = readUInt32(header, at: 36)
        return ModelHeaderInfo(
            formatVersion: version,
            fileSize: UInt64(rawSize),
            vocabSize: readUInt32(header, at: 8),
            dModel: readUInt32(header, at: 12),
            nLayers: readUInt32(header, at: 16),
            qatBits: version == 2 && flags & (1 << 3) != 0 ? 4 : 8
        )
    }

    public static func validateModelFile(at url: URL) -> Bool {
        inspectModelFile(at: url) != nil
    }

    /// Classifies why a `.sylm` file failed to load when the native bridge does not expose a
    /// structured status symbol.
    public static func diagnoseModelFile(at url: URL) -> ModelLoadStatus {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .fileNotFound
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let rawSize = attrs[.size] as? Int64,
            let handle = try? FileHandle(forReadingFrom: url)
        else {
            return .ioOrMmapFailed
        }
        defer { try? handle.close() }
        guard rawSize >= Int64(sylmMinHeaderBytes), UInt64(rawSize) <= maxModelFileBytes else {
            return .invalidHeaderOrCorrupt
        }
        guard let header = try? handle.read(upToCount: sylmMinHeaderBytes),
            header.count == sylmMinHeaderBytes
        else {
            return .ioOrMmapFailed
        }
        guard header.starts(with: "SYLM".utf8) else {
            return .invalidHeaderOrCorrupt
        }
        let version = readUInt32(header, at: 4)
        guard version == 1 || version == 2 else {
            return .unsupportedVersion
        }
        return .ioOrMmapFailed
    }

    /// Classifies why a `.sygr` file failed to load when the native bridge does not expose a
    /// structured status symbol.
    public static func diagnoseSygrFile(at url: URL) -> ModelLoadStatus {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .fileNotFound
        }
        let headerBytes = 104
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let rawSize = attrs[.size] as? Int64,
            let handle = try? FileHandle(forReadingFrom: url)
        else {
            return .ioOrMmapFailed
        }
        defer { try? handle.close() }
        guard rawSize >= Int64(headerBytes), UInt64(rawSize) <= maxModelFileBytes else {
            return .invalidHeaderOrCorrupt
        }
        guard let hdr = try? handle.read(upToCount: headerBytes), hdr.count == headerBytes else {
            return .ioOrMmapFailed
        }
        guard hdr.prefix(4) == Data([0x53, 0x59, 0x47, 0x52]) else {
            return .invalidHeaderOrCorrupt
        }
        let version = readUInt32(hdr, at: 4)
        guard version == 1 else {
            return .unsupportedVersion
        }
        if !validateSygrFile(at: url) {
            return .invalidHeaderOrCorrupt
        }
        return .ioOrMmapFailed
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

        let version = readUInt32(hdr, at: 4)
        let maxOrder = readUInt32(hdr, at: 8)
        guard version == 1, maxOrder == 4 else { return false }
        let defaultLp = Float(bitPattern: readUInt32(hdr, at: 16))
        let rearPen = Float(bitPattern: readUInt32(hdr, at: 20))
        guard defaultLp.isFinite, defaultLp <= 0, defaultLp >= -50,
            rearPen.isFinite, rearPen >= -20, rearPen <= 20
        else { return false }

        let fileSize = UInt64(rawSize)
        for i in 0..<5 {
            let count = readUInt64(hdr, at: 24 + i * 8)
            let offset = readUInt64(hdr, at: 64 + i * 8)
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

    public struct PruneResult: Sendable, Equatable {
        public let removedModelNames: [String]
        public let removedGrammarNames: [String]
        public let freedBytes: Int64
        public let settings: Settings

        public init(
            removedModelNames: [String] = [],
            removedGrammarNames: [String] = [],
            freedBytes: Int64 = 0,
            settings: Settings = Settings()
        ) {
            self.removedModelNames = removedModelNames
            self.removedGrammarNames = removedGrammarNames
            self.freedBytes = freedBytes
            self.settings = settings
        }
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

    private static let runtimeReceiptFileName = "runtime-status.json"

    public static func loadRuntimeReceipt(in directory: URL) -> RuntimeLoadReceipt? {
        let file = directory.appendingPathComponent(runtimeReceiptFileName)
        guard let data = try? Data(contentsOf: file),
            let decoded = try? JSONDecoder().decode(RuntimeLoadReceipt.self, from: data)
        else { return nil }
        return decoded
    }

    public static func saveRuntimeReceipt(_ receipt: RuntimeLoadReceipt, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(receipt)
        try data.write(to: directory.appendingPathComponent(runtimeReceiptFileName), options: .atomic)
    }

    public static func clearRuntimeReceipt(in directory: URL) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(runtimeReceiptFileName))
    }

    /// Reclaims superseded or unused managed model files from `directory` and `settings.json` while
    /// strictly preserving unrelated user-imported custom models.
    @discardableResult
    public static func pruneManagedModels(
        in directory: URL,
        managedModelFileNames: Set<String>,
        keepingModelFileNames: Set<String>,
        managedGrammarFileNames: Set<String> = [],
        keepingGrammarFileNames: Set<String> = []
    ) throws -> PruneResult {
        let fm = FileManager.default
        let managedModelsLower = Set(managedModelFileNames.map { $0.lowercased() })
        let keepModelsLower = Set(keepingModelFileNames.map { $0.lowercased() })
        let managedGrammarsLower = Set(managedGrammarFileNames.map { $0.lowercased() })
        let keepGrammarsLower = Set(keepingGrammarFileNames.map { $0.lowercased() })

        var settings = loadSettings(in: directory)
        let originalSettings = settings
        var removedModels: [String] = []
        var removedGrammars: [String] = []
        var removedPaths = Set<String>()
        var freedBytes: Int64 = 0

        func removeDiskFile(_ url: URL) {
            let key = url.standardizedFileURL.path
            guard removedPaths.insert(key).inserted else { return }
            guard fm.fileExists(atPath: url.path) else { return }
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int64 {
                freedBytes += size
            }
            try? fm.removeItem(at: url)
        }

        settings.models.removeAll { entry in
            let nameLower = entry.name.lowercased()
            let displayLower = entry.displayName.lowercased()
            let isManaged = managedModelsLower.contains(nameLower) || managedModelsLower.contains(displayLower)
            guard isManaged else { return false }
            let shouldKeep = keepModelsLower.contains(nameLower) || keepModelsLower.contains(displayLower)
            guard !shouldKeep else { return false }
            if settings.activeModel == entry.name {
                settings.activeModel = nil
            }
            removedModels.append(entry.name)
            removeDiskFile(directory.appendingPathComponent(entry.name))
            return true
        }

        // Also sweep any untracked/orphaned managed files directly in `directory` (e.g. fallback `.sygr`
        // or leftover `.sylm` files whose settings entry was already cleared).
        if let entries = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        {
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent
                let lower = name.lowercased()
                if managedModelsLower.contains(lower), !keepModelsLower.contains(lower) {
                    if settings.activeModel?.lowercased() == lower {
                        settings.activeModel = nil
                    }
                    if !removedModels.contains(name) {
                        removedModels.append(name)
                    }
                    removeDiskFile(url)
                } else if managedGrammarsLower.contains(lower), !keepGrammarsLower.contains(lower) {
                    removedGrammars.append(name)
                    removeDiskFile(url)
                }
            }
        }

        if settings != originalSettings {
            try saveSettings(settings, in: directory)
        }
        return PruneResult(
            removedModelNames: removedModels,
            removedGrammarNames: removedGrammars,
            freedBytes: freedBytes,
            settings: settings)
    }

    /// Computes total on-disk bytes occupied by managed typing and grammar files across `directory`
    /// and any `additionalDirectories` (such as an active scheme package's resource directory).
    public static func managedStorageBytes(
        in directory: URL,
        additionalDirectories: [URL] = [],
        managedFileNames: Set<String>
    ) -> Int64 {
        let fm = FileManager.default
        let managedLower = Set(managedFileNames.map { $0.lowercased() })
        guard !managedLower.isEmpty else { return 0 }
        var seenPaths = Set<String>()
        var total: Int64 = 0

        func addIfPresent(_ url: URL) {
            let key = url.standardizedFileURL.path
            guard seenPaths.insert(key).inserted else { return }
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                let size = attrs[.size] as? Int64
            else { return }
            total += size
        }

        let settings = loadSettings(in: directory)
        for entry in settings.models {
            if managedLower.contains(entry.name.lowercased()) || managedLower.contains(entry.displayName.lowercased()) {
                addIfPresent(directory.appendingPathComponent(entry.name))
            }
        }

        for dir in [directory] + additionalDirectories {
            guard
                let entries = try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            else { continue }
            for url in entries where managedLower.contains(url.lastPathComponent.lowercased()) {
                addIfPresent(url)
            }
        }
        return total
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian }
    }
}
