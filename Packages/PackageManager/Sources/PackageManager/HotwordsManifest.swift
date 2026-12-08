import CryptoKit
import Foundation
import zlib

/// Contract, hybrid post-quantum (`ML-DSA-65` + `Ed25519`) verifier, bounded gunzip decoder,
/// and declarative recipe builder for Songyan Pinyin's rolling community hotwords dictionary.
///
/// Security invariants:
/// - On iOS 26+ / macOS 26+, verifies Apple native `CryptoKit.MLDSA65` AND `CryptoKit.Curve25519`
///   whenever both trust anchors are configured.
/// - On iOS 17–25 / macOS 13–25, verifies native `CryptoKit.Curve25519`.
/// - Always fails closed when no trust anchor is configured or any active algorithm rejects.
/// - Gzip expansion is strictly bounded to prevent zip-bomb memory exhaustion.
public enum HotwordsContract {
    public static let dictRelativePath = "dicts/songyan_hotwords.dict.yaml"
    public static let manifestFilename = "hotwords-manifest.json"
    public static let recipeName = "songyan-pinyin-hotwords"
    public static let maxManifestBytes = 64 * 1024
    public static let maxGzipBytes = 2 * 1024 * 1024
    public static let maxDictBytes = 8 * 1024 * 1024

    public static let defaultBaseURLs: [String] = [
        "https://github.com/Suzukaa-a/songyan-pinyin/releases/download/hotwords",
    ]

    /// Pinned hybrid post-quantum trust anchors (`ML-DSA-65` + `Ed25519`).
    /// Empty until production signing keys are provisioned; verification fails closed when empty.
    public static let defaultTrustAnchors = TrustAnchors(
        mldsa65PublicKeyB64: "",
        ed25519PublicKeyB64: ""
    )

    public struct Manifest: Codable, Equatable, Sendable {
        public let schemaVersion: Int
        public let id: String
        public let file: String
        public let updatedAt: String
        public let entryCount: Int
        public let dictSha256: String
        public let gzSha256: String
        public let gzSizeBytes: Int
        public let minSchemeVersion: String?
        public let sigAlgs: [String]?
        public let mldsa65Sig: String?
        public let ed25519Sig: String?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case id
            case file
            case updatedAt = "updated_at"
            case entryCount = "entry_count"
            case dictSha256 = "dict_sha256"
            case gzSha256 = "gz_sha256"
            case gzSizeBytes = "gz_size_bytes"
            case minSchemeVersion = "min_scheme_version"
            case sigAlgs = "sig_algs"
            case mldsa65Sig = "mldsa65_sig"
            case ed25519Sig = "ed25519_sig"
        }
    }

    public struct TrustAnchors: Equatable, Sendable {
        public let mldsa65PublicKeyB64: String
        public let ed25519PublicKeyB64: String

        public init(mldsa65PublicKeyB64: String, ed25519PublicKeyB64: String = "") {
            self.mldsa65PublicKeyB64 = mldsa65PublicKeyB64
            self.ed25519PublicKeyB64 = ed25519PublicKeyB64
        }

        public var isConfigured: Bool {
            !mldsa65PublicKeyB64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !ed25519PublicKeyB64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public enum VerifyError: Error, Equatable, Sendable {
        case notConfigured
        case invalidManifest(String)
        case signatureFailed(String)
        case payloadMismatch(String)
        case decompressionFailed(String)
    }

    public struct VerifiedPayload: Equatable, Sendable {
        public let manifest: Manifest
        public let dictData: Data
    }

    /// Valid 0-entry Rime dictionary stub written when the user disables hotwords.
    public static func emptyStubDict(versionDate: String = "disabled") -> Data {
        let text = """
            # Rime dictionary
            # encoding: utf-8
            # Songyan Pinyin hotwords disabled by user.
            ---
            name: dicts/songyan_hotwords
            version: "\(versionDate)"
            sort: by_weight
            use_preset_vocabulary: false
            ...
            """ + "\n"
        return Data(text.utf8)
    }

    /// Declarative recipe that installs `dicts/songyan_hotwords.dict.yaml` cleanly into a
    /// `songyan-pinyin` package without touching user-owned `.custom.yaml` files.
    public static func makeRecipe(schemaIDs: some Collection<String>) throws -> DeclarativeRecipe? {
        guard SongyanPinyinScheme.isSongyanPinyin(schemaIDs: schemaIDs) else { return nil }
        let yaml = """
            recipe:
              Rx: \(recipeName)
              description: Songyan Pinyin community hotwords
            install_files:
              - \(dictRelativePath)
            """ + "\n"
        return try DeclarativeRecipe(path: recipeName + ".recipe.yaml", source: Data(yaml.utf8))
    }

    public static func countDictEntries(_ dictData: Data) -> Int {
        guard let text = String(data: dictData, encoding: .utf8) else { return 0 }
        var inBody = false
        var count = 0
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inBody {
                if trimmed == "..." { inBody = true }
                return
            }
            if !trimmed.isEmpty && !trimmed.hasPrefix("#") {
                count += 1
            }
        }
        return count
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Produces the exact compact sorted-key UTF-8 JSON signed by Python (`sort_keys=True, separators=(',',':')`).
    public static func canonicalPayloadBytes(from manifestJSONData: Data) throws -> Data {
        let obj = try JSONSerialization.jsonObject(with: manifestJSONData, options: [])
        guard var dict = obj as? [String: Any] else {
            throw VerifyError.invalidManifest("Manifest is not a JSON object")
        }
        dict.removeValue(forKey: "mldsa65_sig")
        dict.removeValue(forKey: "ed25519_sig")
        let encoded = try encodeCanonicalObject(dict)
        return Data(encoded.utf8)
    }

    public static func parseAndVerifyManifest(
        _ manifestJSONData: Data,
        anchors: TrustAnchors
    ) throws -> Manifest {
        guard !manifestJSONData.isEmpty, manifestJSONData.count <= maxManifestBytes else {
            throw VerifyError.invalidManifest("Manifest size out of bounds")
        }
        guard anchors.isConfigured else {
            throw VerifyError.notConfigured
        }
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: manifestJSONData)
        } catch {
            throw VerifyError.invalidManifest("Manifest missing required fields")
        }
        guard manifest.schemaVersion == 1, manifest.id == "songyan_hotwords" else {
            throw VerifyError.invalidManifest("Unsupported manifest version or id")
        }
        guard manifest.gzSizeBytes > 0, manifest.gzSizeBytes <= maxGzipBytes, manifest.entryCount >= 0 else {
            throw VerifyError.invalidManifest("Invalid manifest bounds")
        }
        guard !manifest.file.contains("/"), !manifest.file.contains("\\"), !manifest.file.contains("..") else {
            throw VerifyError.invalidManifest("Unsafe manifest file name")
        }

        let canonical = try canonicalPayloadBytes(from: manifestJSONData)
        var verifiedCount = 0

        let mldsaKeyTrimmed = anchors.mldsa65PublicKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mldsaKeyTrimmed.isEmpty {
            if #available(iOS 26.0, macOS 26.0, *) {
                guard let sigB64 = manifest.mldsa65Sig,
                    let pubBytes = Data(base64Encoded: mldsaKeyTrimmed),
                    let sigBytes = Data(base64Encoded: sigB64.trimmingCharacters(in: .whitespacesAndNewlines))
                else {
                    throw VerifyError.signatureFailed("Invalid ML-DSA-65 key or signature encoding")
                }
                let ok: Bool
                do {
                    let pub = try MLDSA65.PublicKey(rawRepresentation: pubBytes)
                    ok = pub.isValidSignature(sigBytes, for: canonical)
                } catch {
                    ok = false
                }
                guard ok else {
                    throw VerifyError.signatureFailed("ML-DSA-65 signature verification failed")
                }
                verifiedCount += 1
            }
        }

        let edKeyTrimmed = anchors.ed25519PublicKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
        if !edKeyTrimmed.isEmpty {
            guard let sigB64 = manifest.ed25519Sig,
                let pubBytes = Data(base64Encoded: edKeyTrimmed),
                let sigBytes = Data(base64Encoded: sigB64.trimmingCharacters(in: .whitespacesAndNewlines))
            else {
                throw VerifyError.signatureFailed("Invalid Ed25519 key or signature encoding")
            }
            let ok: Bool
            do {
                let pub = try Curve25519.Signing.PublicKey(rawRepresentation: pubBytes)
                ok = pub.isValidSignature(sigBytes, for: canonical)
            } catch {
                ok = false
            }
            guard ok else {
                throw VerifyError.signatureFailed("Ed25519 signature verification failed")
            }
            verifiedCount += 1
        }

        guard verifiedCount > 0 else {
            throw VerifyError.signatureFailed("No supported verification algorithm available on this OS version")
        }
        return manifest
    }

    public static func verifyDownload(
        manifestJSONData: Data,
        gzipData: Data,
        anchors: TrustAnchors
    ) throws -> VerifiedPayload {
        let manifest = try parseAndVerifyManifest(manifestJSONData, anchors: anchors)
        guard gzipData.count == manifest.gzSizeBytes else {
            throw VerifyError.payloadMismatch("Downloaded size mismatch")
        }
        guard sha256Hex(gzipData).caseInsensitiveCompare(manifest.gzSha256) == .orderedSame else {
            throw VerifyError.payloadMismatch("Downloaded gzip SHA-256 mismatch")
        }
        let dictData = try gunzipBounded(gzipData, maxBytes: maxDictBytes)
        guard sha256Hex(dictData).caseInsensitiveCompare(manifest.dictSha256) == .orderedSame else {
            throw VerifyError.payloadMismatch("Dictionary SHA-256 mismatch")
        }
        let actualCount = countDictEntries(dictData)
        guard actualCount == manifest.entryCount else {
            throw VerifyError.payloadMismatch("Entry count mismatch (\(actualCount) != \(manifest.entryCount))")
        }
        return VerifiedPayload(manifest: manifest, dictData: dictData)
    }

    /// Bounded gzip decompression via system `zlib` (`16 + MAX_WBITS` enables gzip header decoding).
    public static func gunzipBounded(_ gzipData: Data, maxBytes: Int) throws -> Data {
        guard !gzipData.isEmpty else {
            throw VerifyError.decompressionFailed("Empty gzip stream")
        }
        var stream = z_stream()
        let initRc = inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRc == Z_OK else {
            throw VerifyError.decompressionFailed("inflateInit2 failed (\(initRc))")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16384
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = gzipData.withUnsafeBytes { rawIn -> Int32 in
            guard let base = rawIn.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(gzipData.count)
            var rc: Int32 = Z_OK
            while rc != Z_STREAM_END {
                rc = chunk.withUnsafeMutableBytes { rawOut -> Int32 in
                    guard let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress else { return Z_MEM_ERROR }
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxBytes {
                        return Z_BUF_ERROR
                    }
                    output.append(contentsOf: chunk[0..<produced])
                }
                if rc != Z_OK && rc != Z_STREAM_END {
                    return rc
                }
                if produced == 0 && stream.avail_in == 0 && rc != Z_STREAM_END {
                    return Z_DATA_ERROR
                }
            }
            return rc
        }
        guard status == Z_STREAM_END else {
            throw VerifyError.decompressionFailed("inflate failed (\(status))")
        }
        return output
    }

    // MARK: - Canonical JSON encoding (matches Python sort_keys=True, separators=(",", ":"), ensure_ascii=False)

    private static func encodeCanonicalValue(_ value: Any) throws -> String {
        switch value {
        case is NSNull:
            return "null"
        case let str as String:
            return escapeJSONString(str)
        case let num as NSNumber:
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        case let arr as [Any]:
            let items = try arr.map { try encodeCanonicalValue($0) }
            return "[" + items.joined(separator: ",") + "]"
        case let dict as [String: Any]:
            return try encodeCanonicalObject(dict)
        default:
            throw VerifyError.invalidManifest("Unsupported JSON value type")
        }
    }

    private static func encodeCanonicalObject(_ dict: [String: Any]) throws -> String {
        let sortedKeys = dict.keys.sorted()
        var parts: [String] = []
        parts.reserveCapacity(sortedKeys.count)
        for key in sortedKeys {
            guard let val = dict[key] else { continue }
            parts.append(escapeJSONString(key) + ":" + (try encodeCanonicalValue(val)))
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    private static func escapeJSONString(_ str: String) -> String {
        var out = "\""
        out.reserveCapacity(str.count + 2)
        for scalar in str.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00...0x1F: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}
