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
    public static let enDictRelativePath = "dicts/songyan_en_hotwords.dict.yaml"
    public static let manifestFilename = "hotwords-manifest.json"
    public static let recipeName = "songyan-pinyin-hotwords"
    public static let maxManifestBytes = 64 * 1024
    public static let maxGzipBytes = 2 * 1024 * 1024
    public static let maxDictBytes = 8 * 1024 * 1024

    public static let defaultBaseURLs: [String] = [
        "https://github.com/Suzukaa-a/songyan-pinyin/releases/download/hotwords"
    ]

    /// Pinned hybrid post-quantum trust anchors (`ML-DSA-65` + `Ed25519`) for Songyan Pinyin's
    /// rolling hotwords release.
    public static let defaultTrustAnchors = TrustAnchors(
        mldsa65PublicKeyB64:
            "WMLYsdDe18XQtb4k9waRi0p64ZHrJ5oJyN0tNe9d5Ac+oLiHIhLZc7xyIWFYU54tXbiaUGtApH1CXXKkSRHb8YuDWBF6"
            + "Dv645aa5izQQU4pWTavhXcxoKohb2fcjNybizdaHX/BVoRBHF0pizVLwNrm9p6lGdN22BcgkicOPj2n1K9i+U6UhNFRM"
            + "3CMyV98OQnFUGmTq1VyUcGi3ZM4Hy878UXZ06j7ecXijpUN60i6iOaPy2ICppTW8wxLa3SV3l/rTCLHGn7cUzuw4AQyS"
            + "PoLxb5voeVkTuXOEDlYgUBSEv3RbSBGGtrTx2t4E+biXehACKdmVDgvW9FE42u2nNuTuAwdmuGlgUFgFK4wV5f/EX6Ki"
            + "/D6Op2u7H6yYAkXcGLBClNKN2+V506XTeccyC3nTyCO71uhKHSuPSdXuGruSmNdxRwvINeNjDtaSE1Fkt9/FsLRibxq0"
            + "uBTHQqNye1m75Rxsks58Iy+u0fIc8J2YO4Uot+LGLrGcKIXoL1VkveGGzeYPif0RLxFtbHTfkRsBj3EWsTU6k9cT53Tc"
            + "49HLl9SUrfGQt9YkewYHEmFNM/cnM/ta+DhKscxhYJl2w4+eGVZ7od9t5nEKlVuLxKxOQlhzrmVDWCu+rluf1lz0vXJC"
            + "7EJdG5DJmrgeOmFMI91FUPQcvvqGYZraxSpIOrT6SIiY/2ONWR6a9eLhMCTHyHr/D1sc/7kMmT/q1kcFPn5ebzGRmeRD"
            + "Ft0boxWpui46FbjqZ/OnwFs8VKsXBvZByEuAFq5y5b9t6NpIvRgawM7MGx4rpaOl3i6CkbEeD5XDSKS4SuAhhOTzzTAE"
            + "6NvM3hjO1Nwqrn9SzOTai0BaBuuAE2T9y4WYDsHL2KKfztdZGbxNshAmldAF4V1Pd2Bv867FyLifo9t+07Zmzo1+C17Y"
            + "IVX2xkaPa6m6yXjZDCV4A2mrcOfTgkshn4tRN9xW9/mEkQHyc/p6gp0QzXekhWJNBv0Z6iRHvAOP9LS5am7UjiYkkQIc"
            + "ZAq7FklSCpaybb7yPrg76gpK/l6d10QEuYiO8g7nGTNBKlqBQky2rnwVhfsLu1S8jI8ZjintMWaKVAxYXQobjgMZYyIk"
            + "OyGSYeBvcm82NoB/k1A5Sl7U+9FUVP1wNcAZZ2VQ7bLApHvJTB0DvD/lMNTq9nDDarafeLz71wAybC3ekHfR5RxMtok6"
            + "OP236g9BrfrJV8fdQqLjx/8cqQr2vTkjDp9f9+QBDdYSimREVSawCa9xF6ktDCSz4OhDeuqDH2DV4nXxCOb2x5XEsyAG"
            + "y57kbVkKJAqa8Bs1PklSXGxYmstOWcajSa09OyhD8P4I4i1UtNdSRQwxxwy2tPckq977pfoPPdGTt8uFGsjhdpBH7ZJG"
            + "ureuley0GSz7oKcLw/+9qSDIS0sBgcyoyHYoC4dALI4ZELlfqZybfGA97hVBTMSDp4rXnaxwtWYnx12K8zVgeBToLsQ2"
            + "jqv+e/c/UFD9nHhSy8vGUDrsMZf8l1gjw1u+qNo16s8QviXQE1NlnLnPz/Kn1Z4LZY/lzQO3Bj8LQ7kAEsyoaRBC/BbQ"
            + "aoaoONZMAsH7P91rOFlnR0d0yamrFNCJzfv8ECFkudcM8Y5mJuQvkhUTk0B31kCByun/gHLQn0N1ArvmzvKlG4oFML+p"
            + "VKG+ou4LOtBTxm+kwTG72hJxPpgPVuQzH89/u7pI/N8dau1jcXjp0l8ykCRQuuBf6C0meXR6OSJ1tFyjzIUtLkr5cbDm"
            + "FKAdtRn8igMbps6kY4ILnrzIoR101mh7dC242+R6wlvlrviyBl+6uTE/iNBUPjrcka+rR3cUVMJkTyb+OdkEXS3BPGp1"
            + "ckmObI5lUC1h5GSun8KndC+s/GhPN9FR498Vv1zDFVcJUOe2MGqvIuVT2V6XJ3A+pJe4Vbst+WAzAJrZw18Am9MF/suz"
            + "FAyPJcqbRsNGLfvFL8KOzOlOVEe85z7jwZr6P01PqP+C/SqJVYucC6So9lZlUeIz9SPkjs9M5iE4Y5dDex8891wbHQ5b"
            + "zq4PHZp4VyVI0VhFvJJGPTV1w0IQeZi8mHmQPwkhk+YT0TfFjuFzR37nT9AMCsAmSINuzIkDowrVYWYJ4O1KYJccLg48"
            + "vdokOLtnJvNFLmjKjxs77BplzQJBprbDZ6qugi7br3p+4pENNOYHTGtXKMmvr8e9dy2BHWPDwglaICZaNqF+P3RiKBdV"
            + "Y17G+suLxt14+0Q1lYCZZUGui2TXuvw+1L5c8YqaLfvvFZqLhgQJEnwRe2xHvpD6s2M8oIL0KGxn6FYs8/gEGp+Xinuk"
            + "zuH3eYZgn8BhO075CPAKx8rmE7bbJnPDkX0eZsVmJvYI7qtC721k1r7HEMQ2EhnjWVxSe6GcxdahxQhVCeGPplQ/EVP9"
            + "YVe+PSsU6caNMaXoW6TCZzB4v6j0fQvKnX+NctkObSBd1wdSJi8wLM9KJnBrMgJY7UC2N2IBXVBdnm9i4+bu39VBAkBT"
            + "S7eHDWnpef+GqQFUP+kWFBsotkbnKp1YKqLyGO4nudua2WP6ka6Ngslp8hwelpathFT7VHZzm0y7yREQeS1uftUVKVDn"
            + "ODMg8xPtHcYgVHxKJM8XNKhqdTQ=",
        ed25519PublicKeyB64: "SkPTLUJ39SEPZ9lV5XjKsDplZAqlL5NDDjGWtd1tmoA="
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
        public let enFile: String?
        public let enEntryCount: Int?
        public let enDictSha256: String?
        public let enGzSha256: String?
        public let enGzSizeBytes: Int?
        public let minSchemeVersion: String?
        public let sigAlgs: [String]?
        public let mldsa65Sig: String?
        public let ed25519Sig: String?

        public var totalEntryCount: Int {
            entryCount + (enEntryCount ?? 0)
        }

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case id
            case file
            case updatedAt = "updated_at"
            case entryCount = "entry_count"
            case dictSha256 = "dict_sha256"
            case gzSha256 = "gz_sha256"
            case gzSizeBytes = "gz_size_bytes"
            case enFile = "en_file"
            case enEntryCount = "en_entry_count"
            case enDictSha256 = "en_dict_sha256"
            case enGzSha256 = "en_gz_sha256"
            case enGzSizeBytes = "en_gz_size_bytes"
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
        public let enDictData: Data?

        public init(manifest: Manifest, dictData: Data, enDictData: Data? = nil) {
            self.manifest = manifest
            self.dictData = dictData
            self.enDictData = enDictData
        }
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

    /// Valid 0-entry English hotwords dictionary stub written when the user disables hotwords.
    public static func emptyEnStubDict(versionDate: String = "disabled") -> Data {
        let text = """
            # Rime dictionary
            # encoding: utf-8
            # Songyan Pinyin English hotwords disabled by user.
            ---
            name: dicts/songyan_en_hotwords
            version: "\(versionDate)"
            sort: by_weight
            use_preset_vocabulary: false
            ...
            """ + "\n"
        return Data(text.utf8)
    }

    /// Declarative recipe that installs `dicts/songyan_hotwords.dict.yaml` and any companion
    /// hotwords / compatibility-bridge dictionary files cleanly into a `songyan-pinyin` package
    /// without touching user-owned `.custom.yaml` files.
    public static func makeRecipe(
        schemaIDs: some Collection<String>,
        installPaths: [String]
    ) throws -> DeclarativeRecipe? {
        guard SongyanPinyinScheme.isSongyanPinyin(schemaIDs: schemaIDs) else { return nil }
        let uniqueSorted = Array(Set(installPaths)).sorted()
        guard !uniqueSorted.isEmpty else { return nil }
        for path in uniqueSorted {
            guard !path.isEmpty,
                !path.hasPrefix("/"),
                !path.contains("\\"),
                !path.contains(".."),
                !path.contains("\n"),
                !path.contains("\r")
            else {
                throw VerifyError.invalidManifest("Unsafe recipe install path: \(path)")
            }
        }
        let lines = uniqueSorted.map { "  - \($0)" }.joined(separator: "\n")
        let yaml = """
            recipe:
              Rx: \(recipeName)
              description: Songyan Pinyin community hotwords
            install_files:
            \(lines)
            """ + "\n"
        return try DeclarativeRecipe(path: recipeName + ".recipe.yaml", source: Data(yaml.utf8))
    }

    /// Convenience overload installing `dicts/songyan_hotwords.dict.yaml` (and optionally
    /// `dicts/songyan_en_hotwords.dict.yaml`).
    public static func makeRecipe(
        schemaIDs: some Collection<String>,
        includeEnglish: Bool = false
    ) throws -> DeclarativeRecipe? {
        var paths = [dictRelativePath]
        if includeEnglish {
            paths.append(enDictRelativePath)
        }
        return try makeRecipe(schemaIDs: schemaIDs, installPaths: paths)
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

    private static func isSafePayloadFilename(_ name: String) -> Bool {
        guard !name.isEmpty, !name.contains(".."), !name.hasPrefix(".") else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)  // 0-9
                || (v >= 0x41 && v <= 0x5A)  // A-Z
                || (v >= 0x61 && v <= 0x7A)  // a-z
                || v == 0x2E || v == 0x5F || v == 0x2D  // . _ -
        }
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
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: manifestJSONData, options: [])
        } catch {
            throw VerifyError.invalidManifest("Manifest is not valid JSON")
        }
        guard var rawDict = rawObj as? [String: Any] else {
            throw VerifyError.invalidManifest("Manifest is not a JSON object")
        }
        let mldsa65Sig = rawDict.removeValue(forKey: "mldsa65_sig") as? String
        let ed25519Sig = rawDict.removeValue(forKey: "ed25519_sig") as? String
        let canonical = Data((try encodeCanonicalObject(rawDict)).utf8)

        var verifiedCount = 0

        let mldsaKeyTrimmed = anchors.mldsa65PublicKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mldsaKeyTrimmed.isEmpty {
            if #available(iOS 26.0, macOS 26.0, *) {
                guard let sigB64 = mldsa65Sig,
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
            guard let sigB64 = ed25519Sig,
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

        // Decode Manifest strictly from the cryptographically verified canonical JSON bytes so
        // no parser differential can exist between verified and consumed fields.
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: canonical)
        } catch {
            throw VerifyError.invalidManifest("Manifest missing required fields")
        }
        guard manifest.schemaVersion == 1, manifest.id == "songyan_hotwords" else {
            throw VerifyError.invalidManifest("Unsupported manifest version or id")
        }
        guard parseUpdatedAt(manifest.updatedAt) != nil else {
            throw VerifyError.invalidManifest("Invalid manifest updated_at timestamp")
        }
        guard manifest.gzSizeBytes > 0, manifest.gzSizeBytes <= maxGzipBytes, manifest.entryCount >= 0 else {
            throw VerifyError.invalidManifest("Invalid manifest bounds")
        }
        guard isSafePayloadFilename(manifest.file) else {
            throw VerifyError.invalidManifest("Unsafe manifest file name")
        }
        if let enFile = manifest.enFile {
            guard isSafePayloadFilename(enFile) else {
                throw VerifyError.invalidManifest("Unsafe manifest en_file name")
            }
            guard let enGzSize = manifest.enGzSizeBytes,
                enGzSize > 0, enGzSize <= maxGzipBytes,
                let enCount = manifest.enEntryCount,
                enCount >= 0
            else {
                throw VerifyError.invalidManifest("Invalid manifest English bounds")
            }
            guard let enDictSha = manifest.enDictSha256, !enDictSha.isEmpty,
                let enGzSha = manifest.enGzSha256, !enGzSha.isEmpty
            else {
                throw VerifyError.invalidManifest("Missing manifest English checksums")
            }
        }
        return manifest
    }

    /// Parses a strict ISO-8601 UTC timestamp (`updated_at`) for rollback/downgrade protection.
    public static func parseUpdatedAt(_ value: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    public static func verifyDownload(
        manifestJSONData: Data,
        gzipData: Data,
        anchors: TrustAnchors,
        enGzipData: Data? = nil
    ) throws -> VerifiedPayload {
        let manifest = try parseAndVerifyManifest(manifestJSONData, anchors: anchors)
        let dictData = try verifySingleBlob(
            gzipData: gzipData,
            expectedGzSize: manifest.gzSizeBytes,
            expectedGzSha256: manifest.gzSha256,
            expectedDictSha256: manifest.dictSha256,
            expectedEntryCount: manifest.entryCount,
            label: "zh"
        )
        let enDictData: Data?
        if manifest.enFile != nil {
            guard let rawEnGzip = enGzipData else {
                throw VerifyError.payloadMismatch("Missing English hotwords payload declared by manifest")
            }
            enDictData = try verifySingleBlob(
                gzipData: rawEnGzip,
                expectedGzSize: manifest.enGzSizeBytes!,
                expectedGzSha256: manifest.enGzSha256!,
                expectedDictSha256: manifest.enDictSha256!,
                expectedEntryCount: manifest.enEntryCount!,
                label: "en"
            )
        } else {
            enDictData = nil
        }
        return VerifiedPayload(manifest: manifest, dictData: dictData, enDictData: enDictData)
    }

    private static func verifySingleBlob(
        gzipData: Data,
        expectedGzSize: Int,
        expectedGzSha256: String,
        expectedDictSha256: String,
        expectedEntryCount: Int,
        label: String
    ) throws -> Data {
        guard gzipData.count == expectedGzSize else {
            throw VerifyError.payloadMismatch("[\(label)] Downloaded size mismatch")
        }
        guard sha256Hex(gzipData).caseInsensitiveCompare(expectedGzSha256) == .orderedSame else {
            throw VerifyError.payloadMismatch("[\(label)] Downloaded gzip SHA-256 mismatch")
        }
        let dictData = try gunzipBounded(gzipData, maxBytes: maxDictBytes)
        guard sha256Hex(dictData).caseInsensitiveCompare(expectedDictSha256) == .orderedSame else {
            throw VerifyError.payloadMismatch("[\(label)] Dictionary SHA-256 mismatch")
        }
        let actualCount = countDictEntries(dictData)
        guard actualCount == expectedEntryCount else {
            throw VerifyError.payloadMismatch(
                "[\(label)] Entry count mismatch (\(actualCount) != \(expectedEntryCount))")
        }
        return dictData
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
