import Foundation
import os

public struct VoiceDownloadProgress: Sendable, Equatable {
    public let downloadedBytes: Int64
    public let totalBytes: Int64

    public init(downloadedBytes: Int64, totalBytes: Int64) {
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
    }

    public var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1)
    }
}

public struct VoiceManifestFile: Sendable, Equatable {
    public let name: String
    public let bytes: Int64
    public let sha256: String

    public init(name: String, bytes: Int64, sha256: String) {
        self.name = name
        self.bytes = bytes
        self.sha256 = sha256
    }
}

public enum VoiceModelDownloader {
    public enum Failure: Error, Sendable {
        case invalidManifest
        case sizeMismatch
        case unsupportedEditor
        case insufficientStorage(needed: Int64)
    }

    public static let defaultBaseURL = URL(
        string: "https://huggingface.co/Suzukaa-a/songyan-asr/resolve/main/")!

    private static let maxMetadataBytes = 65_536
    private static let spareBytes: Int64 = 64 << 20

    private static let attributionNotice =
        """
        Songyan Offline Voice Model Pack (Suzukaa-a/songyan-asr)
        Acoustic model fine-tuned and quantized from FireRedTeam/FireRedASR2-AED.
        Licensed under GNU Affero General Public License v3.0 only (AGPL-3.0-only).
        """

    private struct RawManifest: Decodable {
        struct Entry: Decodable {
            let bytes: Int64
            let sha256: String
        }
        let files: [String: Entry]
    }

    public static func parseManifest(_ data: Data) throws -> [VoiceManifestFile] {
        guard let raw = try? JSONDecoder().decode(RawManifest.self, from: data) else {
            throw Failure.invalidManifest
        }
        var parsed: [VoiceManifestFile] = []
        for (name, entry) in raw.files {
            guard let limit = VoicePackageFormat.modelLimits[name], entry.bytes > 0, entry.bytes <= limit else {
                throw Failure.invalidManifest
            }
            let digest = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else {
                throw Failure.invalidManifest
            }
            parsed.append(VoiceManifestFile(name: name, bytes: entry.bytes, sha256: digest))
        }
        let names = Set(parsed.map(\.name))
        guard VoicePackageFormat.requiredModelFiles.isSubset(of: names) else {
            throw Failure.invalidManifest
        }
        // Fetch smaller auxiliary files first so failures surface quickly.
        return parsed.sorted {
            if $0.bytes != $1.bytes { return $0.bytes < $1.bytes }
            return $0.name < $1.name
        }
    }

    /// Downloads the files listed in `manifest.json` into `directory` with the HTTPS-only redirect
    /// guard and SHA-256 verification of `RecipeFileResource.download`.
    /// Host App only; never call from the keyboard extension.
    public static func download(
        into directory: URL,
        baseURL: URL = defaultBaseURL,
        onProgress: @escaping @Sendable (VoiceDownloadProgress) -> Void
    ) async throws {
        let transport = HTTPSResourceTransport()
        defer { transport.invalidate() }

        let files = try parseManifest(
            await transport.read(
                baseURL.appendingPathComponent("manifest.json"), maximumBytes: maxMetadataBytes))
        let total = files.reduce(Int64(0)) { $0 + $1.bytes }
        let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let free, free < total + spareBytes { throw Failure.insufficientStorage(needed: total + spareBytes) }
        // Small files first, so a missing one never costs the user the large download.
        let license = try await transport.read(
            baseURL.appendingPathComponent("LICENSE"), maximumBytes: maxMetadataBytes)
        guard !license.isEmpty else { throw Failure.sizeMismatch }
        try license.write(to: directory.appendingPathComponent("MODEL_LICENSE"), options: .atomic)
        try Data(attributionNotice.utf8).write(to: directory.appendingPathComponent("NOTICE"), options: .atomic)

        // URLSession reports every network buffer; the page only needs visible steps.
        let step = max(total / 200, 1)
        let reported = OSAllocatedUnfairLock(initialState: -step)
        let report: @Sendable (Int64) -> Void = { bytes in
            let due = reported.withLock { last in
                guard bytes >= last + step || bytes == total || bytes < last else { return false }
                last = bytes
                return true
            }
            if due { onProgress(VoiceDownloadProgress(downloadedBytes: bytes, totalBytes: total)) }
        }
        var completed: Int64 = 0
        report(0)
        for spec in files {
            let base = completed
            let asset = try await RecipeFileResource.download(
                from: baseURL.appendingPathComponent(spec.name), directory: directory,
                maximumBytes: Int(spec.bytes), expectedSHA256: spec.sha256, transport: transport
            ) { report(base + $0) }
            guard Int64(asset.size) == spec.bytes else { throw Failure.sizeMismatch }
            let target = directory.appendingPathComponent(spec.name)
            try FileManager.default.moveItem(at: asset.url, to: target)
            if spec.name == VoicePackageFormat.editor, try !VoicePackageFormat.isSupportedEditor(target) {
                throw Failure.unsupportedEditor
            }
            completed += spec.bytes
        }
    }
}
