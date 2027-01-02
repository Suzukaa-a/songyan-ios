import Foundation

/// Live engine loading runs on `RimeEngine`'s serial queue through `RimeKit`'s `rb_lm_*` C bridge.
public enum SongyanLMRuntime {
    /// Structured load outcome reported by `songyan-lm` for `.sylm` language models and `.sygr`
    /// grammar models. Raw values match `rb_lm_last_model_status()` and
    /// `rb_lm_last_grammar_status()`.
    public enum ModelLoadStatus: Int, Codable, Sendable, Equatable {
        case ok = 0
        case unreadable = 1
        case damagedOrIncompatible = 2
        case outOfMemory = 3

        public var isFailure: Bool {
            self != .ok
        }

        /// True when the engine reports a damaged or incompatible file (`2`), which requires
        /// getting a fresh copy of the model rather than retrying the same file.
        public var requiresFreshModel: Bool {
            self == .damagedOrIncompatible
        }

        /// Maps a native status code (`0` loaded, `1` unreadable, `2` damaged or incompatible,
        /// `3` out of memory). Unrecognized codes return `nil` (unknown; show nothing).
        public static func fromNativeCode(_ code: Int32) -> ModelLoadStatus? {
            ModelLoadStatus(rawValue: Int(code))
        }
    }

    /// Recovery action offered in Settings when a model failed to load.
    public enum RecoveryAction: Sendable, Equatable {
        case downloadAgain
        case importAgain
        case retry
    }

    /// Decides which recovery button to show and what action it performs for a model load status.
    ///
    /// - Parameters:
    ///   - status: Native load status reported by the engine.
    ///   - isManaged: `true` when the failing file is an app-managed tier file that can be
    ///     re-downloaded from Settings; `false` for user-imported files or views without tier
    ///     downloads.
    ///   - fileExists: `true` when the failing file currently exists on disk.
    public static func recoveryAction(
        status: ModelLoadStatus,
        isManaged: Bool,
        fileExists: Bool
    ) -> RecoveryAction? {
        guard status.isFailure else { return nil }
        if status.requiresFreshModel || !fileExists {
            return isManaged ? .downloadAgain : .importAgain
        }
        return .retry
    }

    /// Resolves the effective load failure status for a selected model file by combining any
    /// keyboard runtime receipt entry with the host app's local file-header check.
    ///
    /// A selected file that is missing or fails header validation produces `.damagedOrIncompatible`
    /// even when no receipt was written (such as when Full Access is off). When the file passes
    /// header validation, any recorded receipt failure is kept because the engine checks more than
    /// the file header (and reports runtime conditions such as out of memory).
    public static func effectiveFailureStatus(
        receiptEntry: ModelLoadFailure?,
        fileExists: Bool,
        fileValid: Bool
    ) -> ModelLoadStatus? {
        if !fileExists || !fileValid {
            return .damagedOrIncompatible
        }
        guard let status = receiptEntry?.status, status.isFailure else { return nil }
        return status
    }

    /// One recorded load failure for either the language model or the grammar model.
    public struct ModelLoadFailure: Codable, Sendable, Equatable {
        public var schemaID: String
        public var modelName: String?
        public var status: ModelLoadStatus

        public init(
            schemaID: String = "",
            modelName: String? = nil,
            status: ModelLoadStatus
        ) {
            self.schemaID = schemaID
            self.modelName = modelName
            self.status = status
        }
    }

    /// Cross-process receipt persisted atomically by the keyboard extension only when a language
    /// or grammar model failure changes, and read by HostApp Settings.
    public struct RuntimeLoadReceipt: Codable, Sendable, Equatable {
        public var neural: ModelLoadFailure?
        public var grammar: ModelLoadFailure?

        public init(
            neural: ModelLoadFailure? = nil,
            grammar: ModelLoadFailure? = nil
        ) {
            self.neural = neural
            self.grammar = grammar
        }

        public var isEmpty: Bool {
            neural == nil && grammar == nil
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

    public enum ModelImportError: Error, Sendable, Equatable {
        case invalidModelFile
        case copyFailed
        case saveSettingsFailed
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

    /// Validates, copies, and registers an imported `.sylm` model atomically.
    /// Removes the copied file if persisting `settings.json` fails, and removes superseded inactive
    /// duplicates only after `settings.json` is saved.
    @discardableResult
    public static func importModelFile(
        from source: URL,
        displayName: String,
        in directory: URL
    ) throws -> Settings {
        try importModelFile(
            from: source,
            displayName: displayName,
            in: directory,
            save: { try saveSettings($0, in: $1) }
        )
    }

    @discardableResult
    static func importModelFile(
        from source: URL,
        displayName: String,
        in directory: URL,
        save: (Settings, URL) throws -> Void
    ) throws -> Settings {
        guard validateModelFile(at: source) else {
            throw ModelImportError.invalidModelFile
        }
        let fm = FileManager.default
        let storedName: String
        let dest: URL
        let size: Int64
        var createdDest: URL?
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            var candidateName = "songyan-lm-\(UUID().uuidString.prefix(8)).sylm"
            var candidateURL = directory.appendingPathComponent(candidateName)
            while fm.fileExists(atPath: candidateURL.path) {
                candidateName = "songyan-lm-\(UUID().uuidString.prefix(8)).sylm"
                candidateURL = directory.appendingPathComponent(candidateName)
            }
            storedName = candidateName
            dest = candidateURL
            createdDest = candidateURL
            try fm.copyItem(at: source, to: dest)
            let attrs = try fm.attributesOfItem(atPath: dest.path)
            size = (attrs[.size] as? Int64) ?? 0
        } catch {
            if let createdDest {
                try? fm.removeItem(at: createdDest)
            }
            throw ModelImportError.copyFailed
        }

        var next = loadSettings(in: directory)
        let superseded = next.models.filter { $0.displayName == displayName && $0.name != next.activeModel }
        next.models.removeAll { $0.displayName == displayName && $0.name != next.activeModel }
        next.models.append(StoredModel(name: storedName, displayName: displayName, size: size))
        do {
            try save(next, directory)
        } catch {
            try? fm.removeItem(at: dest)
            throw ModelImportError.saveSettingsFailed
        }

        for old in superseded {
            try? fm.removeItem(at: directory.appendingPathComponent(old.name))
        }
        clearNeuralFailure(in: directory)
        return next
    }

    /// Removes a stored model from `settings.json` first and deletes its `.sylm` file only after
    /// persistence succeeds (when `removeFile` is `true`). Disk removal failures after a committed
    /// save are treated as non-fatal so settings remain consistent.
    @discardableResult
    public static func deleteModel(
        named name: String,
        in directory: URL,
        removeFile: Bool = true
    ) throws -> Settings {
        try deleteModel(
            named: name,
            in: directory,
            removeFile: removeFile,
            save: { try saveSettings($0, in: $1) }
        )
    }

    @discardableResult
    static func deleteModel(
        named name: String,
        in directory: URL,
        removeFile: Bool = true,
        save: (Settings, URL) throws -> Void
    ) throws -> Settings {
        var next = loadSettings(in: directory)
        let wasActive = next.activeModel == name
        let removedFailedModel = loadRuntimeReceipt(in: directory)?.neural?.modelName == name
        next.models.removeAll { $0.name == name }
        if next.activeModel == name {
            next.activeModel = nil
        }
        try save(next, directory)
        if removeFile {
            if wasActive || removedFailedModel {
                clearNeuralFailure(in: directory)
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        return next
    }

    static let runtimeReceiptFileName = "runtime-status.json"

    public static func loadRuntimeReceipt(in directory: URL) -> RuntimeLoadReceipt? {
        let file = directory.appendingPathComponent(runtimeReceiptFileName)
        guard let data = try? Data(contentsOf: file),
            let decoded = try? JSONDecoder().decode(RuntimeLoadReceipt.self, from: data),
            !decoded.isEmpty
        else { return nil }
        return decoded
    }

    /// Writes `receipt` atomically only when it differs from what is already persisted.
    /// Removes the file when both language and grammar failures are cleared.
    @discardableResult
    public static func saveRuntimeReceiptIfChanged(_ receipt: RuntimeLoadReceipt, in directory: URL) throws -> Bool {
        let existing = loadRuntimeReceipt(in: directory)
        let file = directory.appendingPathComponent(runtimeReceiptFileName)
        if receipt.isEmpty {
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            try? FileManager.default.removeItem(at: file)
            return true
        }
        guard existing != receipt else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(receipt)
        try data.write(to: file, options: .atomic)
        return true
    }

    /// Updates only the language-model failure slot, leaving any grammar failure intact.
    /// Writes to disk only when the status changes.
    @discardableResult
    public static func recordNeuralFailure(_ failure: ModelLoadFailure?, in directory: URL) -> Bool {
        let normalized = failure.flatMap { $0.status.isFailure ? $0 : nil }
        var receipt = loadRuntimeReceipt(in: directory) ?? RuntimeLoadReceipt()
        guard receipt.neural != normalized else { return false }
        receipt.neural = normalized
        return (try? saveRuntimeReceiptIfChanged(receipt, in: directory)) ?? false
    }

    /// Updates only the grammar-model failure slot, leaving any language-model failure intact.
    /// Writes to disk only when the status changes.
    @discardableResult
    public static func recordGrammarFailure(_ failure: ModelLoadFailure?, in directory: URL) -> Bool {
        let normalized = failure.flatMap { $0.status.isFailure ? $0 : nil }
        var receipt = loadRuntimeReceipt(in: directory) ?? RuntimeLoadReceipt()
        guard receipt.grammar != normalized else { return false }
        receipt.grammar = normalized
        return (try? saveRuntimeReceiptIfChanged(receipt, in: directory)) ?? false
    }

    @discardableResult
    public static func clearNeuralFailure(in directory: URL) -> Bool {
        recordNeuralFailure(nil, in: directory)
    }

    @discardableResult
    public static func clearGrammarFailure(in directory: URL) -> Bool {
        recordGrammarFailure(nil, in: directory)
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
            // Match only the stored filename, never `displayName`, so a user-imported file
            // that happens to share a managed filename is never deleted or unselected.
            let isManaged = managedModelsLower.contains(nameLower)
            guard isManaged else { return false }
            let shouldKeep = keepModelsLower.contains(nameLower)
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
            if managedLower.contains(entry.name.lowercased()) {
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
