import Foundation
import ZIPFoundation

/// The files of the voice model, shared by the download and the package import.
enum VoicePackageFormat {
    static let acousticModel = "mandarin.syad"
    static let editor = "voice.sypost"
    static let requiredModelFiles: Set<String> = [acousticModel, "voice.syav"]
    static let modelLimits: [String: Int64] = [
        acousticModel: Int64(RecipeResourceBudget.voiceModelFile), "voice.syav": 4 << 20, editor: 32 << 20,
    ]

    /// Only standalone editors have their own vocabulary.
    static func isSupportedEditor(_ file: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try handle.read(upToCount: 8) == Data([83, 89, 80, 84, 2, 0, 0, 0])
    }
}

public enum VoicePackageArchive {
    public enum Failure: Error {
        case invalidArchive
    }

    private static let required: Set<String> = VoicePackageFormat.requiredModelFiles.union(["NOTICE", "MODEL_LICENSE"])
    private static let limits = VoicePackageFormat.modelLimits.merging(
        ["NOTICE": 65536, "MODEL_LICENSE": 65536, "profile.json": 65536]) { model, _ in model }

    /// Only the host imports packages. The keyboard reads files from the selected folder.
    public static func unpack(_ url: URL, into directory: URL) throws {
        let archive = try Archive(url: url, accessMode: .read)
        var entries: [Entry] = []
        var seen = Set<String>()
        for entry in archive {
            try Task.checkCancellation()
            guard entry.type == .file, let limit = limits[entry.path], seen.insert(entry.path).inserted,
                entry.uncompressedSize > 0, entry.uncompressedSize <= UInt64(limit)
            else { throw Failure.invalidArchive }
            entries.append(entry)
        }
        guard required.isSubset(of: seen) else { throw Failure.invalidArchive }
        for entry in entries {
            let file = directory.appendingPathComponent(entry.path)
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let output = try FileHandle(forWritingTo: file)
            defer { try? output.close() }
            var bytes = 0
            let crc = try archive.extract(entry, bufferSize: 128 << 10) { data in
                try Task.checkCancellation()
                bytes += data.count
                guard bytes <= entry.uncompressedSize else { throw Failure.invalidArchive }
                try output.write(contentsOf: data)
            }
            guard crc == entry.checksum, bytes == entry.uncompressedSize else { throw Failure.invalidArchive }
            if entry.path == VoicePackageFormat.editor, try !VoicePackageFormat.isSupportedEditor(file) {
                throw Failure.invalidArchive
            }
        }
    }
}
