import Foundation

/// Predictive text after commit (librime-predict): the `predictor` processor plus
/// `predict_translator`, reading a `Rime::Predict/1.0` database (`predictor/db`, resolved
/// from the user directory first, then the shared directory).
///
/// Pure logic; independent of any source or schema name, and ships no database:
///   * `validateDatabase`: reads only the header and the two internal table bounds
///     (never loads the whole database into memory);
///   * `sameWiring` / `component`: checks that companion schemas preserve the source's
///     prediction component wiring.
public enum Prediction {
    /// Managed marker read back from the compiled schema (`true` = our block is active).
    public static let markerKey = "songyan_prediction"
    public static let processor = "predictor"
    public static let translator = "predict_translator"
    static let formatPrefix = Data("Rime::Predict/".utf8)
    static let metadataSize = 52

    // MARK: - Database

    /// A root-level `*.db` resource: where librime-predict resolves `predictor/db`. Such files
    /// (ours, or one a source ships for its own `predictor`) travel as file resources and must
    /// pass `validateDatabase` before an installation takes them.
    public static func isDatabasePath(_ path: String) -> Bool {
        path.hasSuffix(".db") && path.count > 3 && !path.contains("/") && !path.hasPrefix(".")
    }

    /// Validates every prediction database among newly supplied file resources (fail closed).
    public static func validateDatabases(in resources: [String: RecipeFileResource]) throws {
        for (path, resource) in resources where isDatabasePath(path) {
            do { try validateDatabase(at: resource.url) } catch {
                throw RecipeInstallError.invalidResource(PackageText.format("prediction.error.notDatabasePath", path))
            }
        }
    }

    /// Structural check of a `Rime::Predict/*` file: header prefix, and both the key
    /// double-array and the value string table lie inside the file. Reads 52 bytes.
    public static func validateDatabase(at url: URL) throws {
        let file = try BoundedLocalFile(url, maximumBytes: RecipeResourceBudget.modelFile)
        try validateHeader(file.readPrefix(metadataSize), fileSize: file.size)
    }

    static func validateHeader(_ header: Data, fileSize: Int) throws {
        let bytes = [UInt8](header)
        guard bytes.count == metadataSize, header.starts(with: formatPrefix),
            bytes[0..<32].contains(0)
        else {
            throw RecipeInstallError.invalidResource(PackageText.string("prediction.error.notDatabase"))
        }
        func u32(_ at: Int) -> UInt32 {
            UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
        }
        // OffsetPtr<char> is an int32 offset relative to the field itself.
        func region(pointer: Int, size: Int) -> Bool {
            let offset = Int(Int32(bitPattern: u32(pointer)))
            guard offset != 0, size > 0 else { return false }
            let start = pointer + offset
            return start >= metadataSize && start <= fileSize && size <= fileSize - start
        }
        guard region(pointer: 36, size: Int(u32(40)) * 4),  // Darts units are 4 bytes
            region(pointer: 44, size: Int(u32(48)))
        else {
            throw RecipeInstallError.invalidResource(PackageText.string("prediction.error.damaged"))
        }
    }

    // MARK: - Wiring

    /// Both component lists carry the same prediction components (or both carry none).
    public static func sameWiring(_ lhs: [String], _ rhs: [String]) -> Bool {
        [processor, translator].allSatisfy { name in
            lhs.contains { component($0) == name } == rhs.contains { component($0) == name }
        }
    }

    static func component(_ prescription: String) -> String {
        String(prescription.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }
}
