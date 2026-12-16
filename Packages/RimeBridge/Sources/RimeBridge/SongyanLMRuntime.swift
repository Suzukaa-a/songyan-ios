import Foundation

/// Shared settings, persistence, and header validation for SongyanLM (.sylm / .sybase / .sypack /
/// .syasr) and Songyan Grammar (.sygr).
/// Live engine loading runs on `RimeEngine`'s serial queue through `RimeKit`'s `rb_lm_*` C bridge.
public enum SongyanLMRuntime {
    public enum ModelKind: String, Codable, Sendable, Equatable {
        case legacyV9 = "SYLM"
        case v10Base = "SYBS"
        case v10Pack = "SYPK"
        case v10Asr = "SYAS"
    }

    public struct ModelHeaderInfo: Sendable, Equatable {
        public let kind: ModelKind
        public let formatVersion: UInt32
        public let fileSize: UInt64
        public let declaredFileSize: UInt64
        public let vocabSize: UInt32
        public let dModel: UInt32
        public let nLayers: UInt32
        public let qatBits: UInt32
        public let tier: String?
        public let packName: String?
        public let embeddedPacks: [String]
        public let archHashHex: String?

        public init(
            kind: ModelKind,
            formatVersion: UInt32,
            fileSize: UInt64,
            declaredFileSize: UInt64,
            vocabSize: UInt32,
            dModel: UInt32,
            nLayers: UInt32,
            qatBits: UInt32,
            tier: String? = nil,
            packName: String? = nil,
            embeddedPacks: [String] = [],
            archHashHex: String? = nil
        ) {
            self.kind = kind
            self.formatVersion = formatVersion
            self.fileSize = fileSize
            self.declaredFileSize = declaredFileSize
            self.vocabSize = vocabSize
            self.dModel = dModel
            self.nLayers = nLayers
            self.qatBits = qatBits
            self.tier = tier
            self.packName = packName
            self.embeddedPacks = embeddedPacks
            self.archHashHex = archHashHex
        }
    }

    public struct DiscoveredLanguagePack: Sendable, Equatable {
        public let packName: String
        public let url: URL
        public let info: ModelHeaderInfo

        public init(packName: String, url: URL, info: ModelHeaderInfo) {
            self.packName = packName
            self.url = url
            self.info = info
        }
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
        public var packs: [StoredModel]
        public var activeModel: String?
        public var predictionEnabled: Bool

        public init(
            models: [StoredModel] = [],
            packs: [StoredModel] = [],
            activeModel: String? = nil,
            predictionEnabled: Bool = true
        ) {
            self.models = models
            self.packs = packs
            self.activeModel = activeModel
            self.predictionEnabled = predictionEnabled
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            models = try c.decodeIfPresent([StoredModel].self, forKey: .models) ?? []
            packs = try c.decodeIfPresent([StoredModel].self, forKey: .packs) ?? []
            activeModel = try c.decodeIfPresent(String.self, forKey: .activeModel)
            predictionEnabled = try c.decodeIfPresent(Bool.self, forKey: .predictionEnabled) ?? true
        }
    }

    private static let sybaseHeaderBytes = 320
    private static let sypackHeaderBytes = 256
    private static let syasrHeaderBytes = 256
    private static let sylmMinHeaderBytes = 128
    private static let maxLegacyFileBytes: UInt64 = 512 * 1024 * 1024
    private static let maxV10FileBytes: UInt64 = 2 * 1024 * 1024 * 1024
    private static let v10VocabSize: UInt32 = 24_576

    /// Inspects the binary header of a SongyanLM model file: legacy v9 `.sylm` (`SYLM` v1/v2) or
    /// SongyanOmni v10 `.sybase` (`SYBS`), `.sypack` (`SYPK`), or `.syasr` (`SYAS`).
    /// Validates magic, format version, header CRC32 (for v10 formats), structural dimensions,
    /// and declared file/table bounds without mapping or reading model weights.
    public static func inspectModelFile(at url: URL) -> ModelHeaderInfo? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let rawSize = attrs[.size] as? Int64,
            rawSize >= Int64(sylmMinHeaderBytes),
            UInt64(rawSize) <= maxV10FileBytes,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        let fileSize = UInt64(rawSize)
        guard let header = try? handle.read(upToCount: sybaseHeaderBytes), header.count >= 16 else {
            return nil
        }

        let magic = header.prefix(4)
        if magic == Data([0x53, 0x59, 0x4C, 0x4D]) {
            return parseLegacySylmHeader(header, fileSize: fileSize)
        }
        if magic == Data([0x53, 0x59, 0x42, 0x53]) {
            return parseSybaseHeader(header, fileSize: fileSize)
        }
        if magic == Data([0x53, 0x59, 0x50, 0x4B]) {
            return parseSypackHeader(header, fileSize: fileSize)
        }
        if magic == Data([0x53, 0x59, 0x41, 0x53]) {
            return parseSyasrHeader(header, fileSize: fileSize)
        }
        return nil
    }

    /// Validates a loadable IME base model file: accepts legacy `.sylm` (`SYLM` v1/v2) and
    /// SongyanOmni v10 `.sybase` (`SYBS` v1), while rejecting packs (`.sypack`), ASR modules
    /// (`.syasr`), and malformed files.
    public static func validateModelFile(at url: URL) -> Bool {
        guard let info = inspectModelFile(at: url) else { return false }
        return info.kind == .legacyV9 || info.kind == .v10Base
    }

    /// Validates a SongyanOmni v10 `.sybase` (`SYBS` v1) base model file.
    public static func validateBaseModelFile(at url: URL) -> Bool {
        inspectModelFile(at: url)?.kind == .v10Base
    }

    /// Validates a SongyanOmni v10 `.sypack` (`SYPK` v1) modular language pack file.
    public static func validatePackFile(at url: URL) -> Bool {
        inspectModelFile(at: url)?.kind == .v10Pack
    }

    /// Validates a SongyanOmni v10 `.syasr` (`SYAS` v1) speech module file.
    public static func validateAsrFile(at url: URL) -> Bool {
        inspectModelFile(at: url)?.kind == .v10Asr
    }

    /// Canonical file extension for a validated model kind.
    public static func fileExtension(for kind: ModelKind) -> String {
        switch kind {
        case .legacyV9: return "sylm"
        case .v10Base: return "sybase"
        case .v10Pack: return "sypack"
        case .v10Asr: return "syasr"
        }
    }

    /// Discovers valid `.sypack` / `.sylp` modular language packs in `directories` whose
    /// `base_arch_hash` matches the v10 `.sybase` file at `baseURL`.
    /// Returns an empty list for legacy v9 `.sylm` models or unreadable directories (fail-closed).
    /// When multiple directories contain a pack with the same `packName`, the earlier directory wins.
    public static func discoverCompatibleLanguagePacks(
        forBaseModelAt baseURL: URL, in directories: [URL]
    ) -> [DiscoveredLanguagePack] {
        guard let baseInfo = inspectModelFile(at: baseURL),
            baseInfo.kind == .v10Base,
            let expectedHash = baseInfo.archHashHex,
            !expectedHash.isEmpty
        else { return [] }

        let fm = FileManager.default
        var seenDirs = Set<String>()
        var seenPacks = Set<String>()
        var discovered: [DiscoveredLanguagePack] = []

        for dir in directories {
            let dirPath = dir.standardizedFileURL.path
            guard seenDirs.insert(dirPath).inserted else { continue }
            guard
                let entries = try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
            else { continue }

            let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for entry in sorted {
                let ext = entry.pathExtension.lowercased()
                guard ext == "sypack" || ext == "sylp" else { continue }
                guard let packInfo = inspectModelFile(at: entry),
                    packInfo.kind == .v10Pack,
                    let packName = packInfo.packName,
                    !packName.isEmpty,
                    packInfo.archHashHex == expectedHash
                else { continue }
                if seenPacks.insert(packName).inserted {
                    discovered.append(DiscoveredLanguagePack(packName: packName, url: entry, info: packInfo))
                }
            }
        }
        return discovered
    }

    /// Default schema-aware v10 MoE pack routing list, matching `songyan_lm_rime.cc`.
    public static func defaultAllowedPacks(forSchemaID schemaID: String) -> [String] {
        let lower = schemaID.lowercased()
        if lower.contains("jyut") || lower.contains("canto") || containsASCIIToken(lower, token: "yue") {
            return ["cmn", "en", "yue"]
        }
        if lower.contains("kagiroi") || lower.contains("japan") || lower.contains("romaji")
            || lower.contains("kana") || containsASCIIToken(lower, token: "ja")
        {
            return ["cmn", "en", "ja"]
        }
        return ["cmn", "en"]
    }

    private static func containsASCIIToken(_ haystack: String, token: String) -> Bool {
        let h = Array(haystack.utf8)
        let t = Array(token.utf8)
        guard !t.isEmpty, h.count >= t.count else { return false }
        func isAlnum(_ b: UInt8) -> Bool {
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
        }
        for i in 0...(h.count - t.count) {
            if Array(h[i..<(i + t.count)]) == t {
                let leftOK = (i == 0) || !isAlnum(h[i - 1])
                let rightOK = (i + t.count == h.count) || !isAlnum(h[i + t.count])
                if leftOK && rightOK { return true }
            }
        }
        return false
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

    // MARK: - Private header parsers

    private static func parseLegacySylmHeader(_ hdr: Data, fileSize: UInt64) -> ModelHeaderInfo? {
        guard fileSize >= UInt64(sylmMinHeaderBytes),
            fileSize <= maxLegacyFileBytes,
            hdr.count >= sylmMinHeaderBytes
        else { return nil }
        let version = readUInt32(hdr, at: 4)
        guard version == 1 || version == 2 else { return nil }
        let vocabSize = readUInt32(hdr, at: 8)
        let dModel = readUInt32(hdr, at: 12)
        let nLayers = readUInt32(hdr, at: 16)
        let flags = readUInt32(hdr, at: 36)
        let qatBits: UInt32 = (flags & (1 << 3)) != 0 ? 4 : 8
        return ModelHeaderInfo(
            kind: .legacyV9,
            formatVersion: version,
            fileSize: fileSize,
            declaredFileSize: fileSize,
            vocabSize: vocabSize,
            dModel: dModel,
            nLayers: nLayers,
            qatBits: qatBits,
            tier: "v9"
        )
    }

    private static func parseSybaseHeader(_ hdr: Data, fileSize: UInt64) -> ModelHeaderInfo? {
        guard hdr.count >= sybaseHeaderBytes else { return nil }
        let slice = Data(hdr.prefix(sybaseHeaderBytes))
        let version = readUInt32(slice, at: 4)
        let headerSize = readUInt32(slice, at: 8)
        guard version == 1, headerSize == UInt32(sybaseHeaderBytes) else { return nil }
        guard verifyHeaderCRC32(slice) else { return nil }

        let declaredSize = readUInt64(slice, at: 16)
        guard declaredSize >= UInt64(sybaseHeaderBytes), declaredSize <= fileSize else { return nil }

        let vocabSize = readUInt32(slice, at: 96)
        let dModel = readUInt32(slice, at: 100)
        let nLayers = readUInt32(slice, at: 104)
        let nHeads = readUInt32(slice, at: 108)
        let nKvHeads = readUInt32(slice, at: 112)
        let headDim = readUInt32(slice, at: 116)
        let sharedFfnDim = readUInt32(slice, at: 120)
        let packFfnDim = readUInt32(slice, at: 124)
        let maxSeqLen = readUInt32(slice, at: 128)
        let mhcStreams = readUInt32(slice, at: 132)
        let qatBits = readUInt32(slice, at: 148)
        let numEmbeddedPacks = readUInt32(slice, at: 192)
        let tokOffset = readUInt64(slice, at: 200)
        let tokSize = readUInt64(slice, at: 208)
        let tensorDirOffset = readUInt64(slice, at: 216)
        let tensorDirBytes = readUInt64(slice, at: 224)

        guard vocabSize == v10VocabSize,
            dModel > 0, nLayers > 0, nHeads > 0, nKvHeads > 0,
            headDim > 0, headDim % 2 == 0,
            UInt64(nHeads) * UInt64(headDim) == UInt64(dModel),
            nHeads % nKvHeads == 0,
            sharedFfnDim > 0, sharedFfnDim % 32 == 0,
            packFfnDim > 0, packFfnDim % 32 == 0,
            maxSeqLen > 0, mhcStreams > 0,
            numEmbeddedPacks <= 4
        else { return nil }

        guard
            regionWithinBounds(
                offset: tokOffset, length: tokSize, minOffset: UInt64(sybaseHeaderBytes),
                totalSize: declaredSize),
            regionWithinBounds(
                offset: tensorDirOffset, length: tensorDirBytes, minOffset: UInt64(sybaseHeaderBytes),
                totalSize: declaredSize)
        else { return nil }

        let tier = readCString(slice, offset: 232, maxLength: 16)
        var embedded: [String] = []
        embedded.reserveCapacity(Int(numEmbeddedPacks))
        for i in 0..<Int(numEmbeddedPacks) {
            let pack = readCString(slice, offset: 248 + i * 12, maxLength: 12)
            if !pack.isEmpty { embedded.append(pack) }
        }
        let archHashHex = hexString(slice.subdata(in: 32..<64))

        return ModelHeaderInfo(
            kind: .v10Base,
            formatVersion: version,
            fileSize: fileSize,
            declaredFileSize: declaredSize,
            vocabSize: vocabSize,
            dModel: dModel,
            nLayers: nLayers,
            qatBits: qatBits,
            tier: tier.isEmpty ? nil : tier,
            embeddedPacks: embedded,
            archHashHex: archHashHex
        )
    }

    private static func parseSypackHeader(_ hdr: Data, fileSize: UInt64) -> ModelHeaderInfo? {
        guard hdr.count >= sypackHeaderBytes else { return nil }
        let slice = Data(hdr.prefix(sypackHeaderBytes))
        let version = readUInt32(slice, at: 4)
        let headerSize = readUInt32(slice, at: 8)
        guard version == 1, headerSize == UInt32(sypackHeaderBytes) else { return nil }
        guard verifyHeaderCRC32(slice) else { return nil }

        let declaredSize = readUInt64(slice, at: 16)
        guard declaredSize >= UInt64(sypackHeaderBytes), declaredSize <= fileSize else { return nil }

        let packName = readCString(slice, offset: 96, maxLength: 32)
        let dModel = readUInt32(slice, at: 128)
        let nLayers = readUInt32(slice, at: 132)
        let packFfnDim = readUInt32(slice, at: 136)
        let qatBits = readUInt32(slice, at: 144)
        let tensorDirOffset = readUInt64(slice, at: 176)
        let tensorDirBytes = readUInt64(slice, at: 184)

        guard !packName.isEmpty,
            dModel > 0, nLayers > 0,
            packFfnDim > 0, packFfnDim % 32 == 0,
            regionWithinBounds(
                offset: tensorDirOffset, length: tensorDirBytes, minOffset: UInt64(sypackHeaderBytes),
                totalSize: declaredSize)
        else { return nil }

        let archHashHex = hexString(slice.subdata(in: 32..<64))
        return ModelHeaderInfo(
            kind: .v10Pack,
            formatVersion: version,
            fileSize: fileSize,
            declaredFileSize: declaredSize,
            vocabSize: 0,
            dModel: dModel,
            nLayers: nLayers,
            qatBits: qatBits,
            packName: packName,
            archHashHex: archHashHex
        )
    }

    private static func parseSyasrHeader(_ hdr: Data, fileSize: UInt64) -> ModelHeaderInfo? {
        guard hdr.count >= syasrHeaderBytes else { return nil }
        let slice = Data(hdr.prefix(syasrHeaderBytes))
        let version = readUInt32(slice, at: 4)
        let headerSize = readUInt32(slice, at: 8)
        guard version == 1, headerSize == UInt32(syasrHeaderBytes) else { return nil }
        guard verifyHeaderCRC32(slice) else { return nil }

        let declaredSize = readUInt64(slice, at: 16)
        guard declaredSize >= UInt64(syasrHeaderBytes), declaredSize <= fileSize else { return nil }

        let dModel = readUInt32(slice, at: 96)
        let nLayers = readUInt32(slice, at: 100)
        let audioEncoderDim = readUInt32(slice, at: 104)
        let qatBits = readUInt32(slice, at: 128)
        let tensorDirOffset = readUInt64(slice, at: 168)
        let tensorDirBytes = readUInt64(slice, at: 176)

        guard dModel > 0, nLayers > 0, audioEncoderDim > 0,
            regionWithinBounds(
                offset: tensorDirOffset, length: tensorDirBytes, minOffset: UInt64(syasrHeaderBytes),
                totalSize: declaredSize)
        else { return nil }

        let archHashHex = hexString(slice.subdata(in: 32..<64))
        return ModelHeaderInfo(
            kind: .v10Asr,
            formatVersion: version,
            fileSize: fileSize,
            declaredFileSize: declaredSize,
            vocabSize: 0,
            dModel: dModel,
            nLayers: nLayers,
            qatBits: qatBits,
            tier: "syasr",
            archHashHex: archHashHex
        )
    }

    private static func regionWithinBounds(
        offset: UInt64, length: UInt64, minOffset: UInt64, totalSize: UInt64
    ) -> Bool {
        if length == 0 {
            return offset <= totalSize
        }
        return offset >= minOffset && offset <= totalSize && length <= totalSize - offset
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian }
    }

    private static func readCString(_ data: Data, offset: Int, maxLength: Int) -> String {
        let slice = data.subdata(in: offset..<(offset + maxLength))
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: slice[slice.startIndex..<end], as: UTF8.self)
    }

    private static func hexString(_ bytes: Data) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func verifyHeaderCRC32(_ header: Data) -> Bool {
        let expected = readUInt32(header, at: 12)
        var copy = header
        copy.replaceSubrange(12..<16, with: [0, 0, 0, 0])
        return crc32IEEE(copy) == expected
    }

    private static func crc32IEEE(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
            }
        }
        return ~crc
    }
}
