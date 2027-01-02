import CandidateKit
import Darwin
import Foundation
import SkinKit

/// The unified "appearance project": one user-facing unit = keyboard skin + candidate area layout behavior.
///
/// Identity rule (single, verifiable):
///     document.id == skin.id == candidateBar.id
/// Any mismatch is a mixed-generation document and is rejected on decode/read. A runtime snapshot
/// therefore always comes from one commit; "new skin + old candidate bar" cannot exist.
///
/// Content boundary:
///   - `skin` still owns all colors and fonts (including `typography.candidateSize`).
///   - `candidateBar` only describes candidate area layout behavior (composition row visibility,
///     collapsed strip height/padding, expanded layout, control placement); it carries no colors
///     and cannot configure fake candidates.
public struct AppearanceDocument: Codable, Equatable, Identifiable, Sendable {
    /// Version a document without any version 2 feature is written as.
    public static let formatVersionValue = 1
    public static let supportedFormatVersions = 1...2
    /// Limit for a document without an image background; one with an image may use `maximumBytesWithImage`.
    public static let maximumBytes = 256 * 1024
    public static let maximumBytesWithImage = 2_097_152
    public static let systemDefaultID = "system-default"
    public static let fileExtension = ".songyanappearance.json"

    public var formatVersion = AppearanceDocument.formatVersionValue
    public var id: String
    public var name: String
    public var author: String?
    /// Light/dark/follow-system is committed together with the skin and belongs to the same appearance identity.
    public var appearance: SkinAppearance
    public var skin: SkinDefinition
    public var candidateBar: CandidateBarDefinition

    private enum CodingKeys: String, CodingKey {
        case formatVersion, id, name, author, appearance, skin, candidateBar
    }

    /// Construction enforces identity lockstep: the given skin and candidate area are re-attached to
    /// this project's identity (only id/name change), so a mixed-generation document cannot be built.
    public init(
        id: String, name: String,
        appearance: SkinAppearance = .system,
        skin: SkinDefinition? = nil,
        candidateBar: CandidateBarDefinition? = nil
    ) {
        self.id = id
        self.name = name
        self.appearance = appearance
        self.skin = Self.reidentified(skin ?? SkinDefinition(id: id, name: name), id: id, name: name)
        self.candidateBar = Self.reidentified(
            candidateBar ?? CandidateBarDefinition(id: id, name: name),
            id: id, name: name)
    }

    public init(from decoder: Decoder) throws {
        let rawContainer: KeyedDecodingContainer<AppearanceAnyCodingKey>
        do {
            rawContainer = try decoder.container(keyedBy: AppearanceAnyCodingKey.self)
        } catch is DecodingError {
            throw AppearanceError(String(localized: "appearance.error.notAnObject", bundle: .module))
        }
        for key in rawContainer.allKeys where !Self.topLevelFields.contains(key.stringValue) {
            throw AppearanceError(
                String(
                    format: String(localized: "appearance.error.unknownField", bundle: .module),
                    key.stringValue))
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let declared: Int
        do {
            guard let value = try container.decodeIfPresent(Int.self, forKey: .formatVersion),
                Self.supportedFormatVersions.contains(value)
            else {
                throw AppearanceError(
                    String(localized: "appearance.error.unsupportedVersion", bundle: .module))
            }
            declared = value
        } catch is DecodingError {
            throw AppearanceError(
                String(localized: "appearance.error.unsupportedVersion", bundle: .module))
        }
        let id: String
        do {
            guard let value = try container.decodeIfPresent(String.self, forKey: .id), !value.isEmpty else {
                throw AppearanceError(String(localized: "appearance.error.missingID", bundle: .module))
            }
            id = value
        } catch is DecodingError {
            throw AppearanceError(String(localized: "appearance.error.missingID", bundle: .module))
        }
        let name: String
        do {
            guard let value = try container.decodeIfPresent(String.self, forKey: .name),
                !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw AppearanceError(String(localized: "appearance.error.missingName", bundle: .module))
            }
            name = value
        } catch is DecodingError {
            throw AppearanceError(String(localized: "appearance.error.missingName", bundle: .module))
        }
        let author: String?
        do {
            author = try container.decodeIfPresent(String.self, forKey: .author)
        } catch is DecodingError {
            throw AppearanceError(String(localized: "appearance.error.authorNotString", bundle: .module))
        }
        let appearance: SkinAppearance
        if container.contains(.appearance), !(try container.decodeNil(forKey: .appearance)) {
            do {
                appearance = try container.decode(SkinAppearance.self, forKey: .appearance)
            } catch is DecodingError {
                throw AppearanceError(String(localized: "appearance.error.invalidAppearance", bundle: .module))
            }
        } else {
            appearance = .system
        }
        guard container.contains(.skin), container.contains(.candidateBar),
            !(try container.decodeNil(forKey: .skin)), !(try container.decodeNil(forKey: .candidateBar))
        else {
            throw AppearanceError(String(localized: "appearance.error.missingParts", bundle: .module))
        }
        let skin = try container.decode(SkinDefinition.self, forKey: .skin)
        // A version 1 document cannot hold a version 2 part.
        if skin.formatVersion > declared {
            throw AppearanceError(
                String(
                    format: String(localized: "appearance.error.invalidValue", bundle: .module),
                    "$.skin.formatVersion"))
        }
        let bar = try container.decode(CandidateBarDefinition.self, forKey: .candidateBar)
        if bar.formatVersion > declared {
            throw AppearanceError(
                String(
                    format: String(localized: "appearance.error.invalidValue", bundle: .module),
                    "$.candidateBar.formatVersion"))
        }
        // Mixed generations must be rejected: skin/candidate-area identities in the file must match the project's.
        // (The programmatic `init` re-attaches identities, but persisted content must not be inconsistent.)
        guard skin.id == id else {
            throw AppearanceError(
                String(
                    format: String(localized: "appearance.error.skinIDMismatch", bundle: .module),
                    "$.skin.id"))
        }
        guard bar.id == id else {
            throw AppearanceError(
                String(
                    format: String(localized: "appearance.error.barIDMismatch", bundle: .module),
                    "$.candidateBar.id"))
        }
        var document = AppearanceDocument(id: id, name: name, appearance: appearance, skin: skin, candidateBar: bar)
        document.author = author
        document.formatVersion = declared
        self = document.normalized()
    }

    /// Built-in system default appearance: system default skin + system default candidate layout (read-only; duplicate to edit).
    public static let systemDefault = AppearanceDocument(
        id: systemDefaultID, name: "系统默认",
        skin: .systemDefault, candidateBar: .systemDefault)

    public var isSystemDefault: Bool { id == Self.systemDefaultID }

    /// The name to show in the interface for the built-in appearances. The stored `name` keeps the
    /// record's own value (it is written into saved files), so the interface language is never baked
    /// into a saved record; an appearance the user made always shows its stored name.
    public var displayName: String {
        if isSystemDefault {
            return String(localized: "appearance.name.systemDefault", bundle: .module)
        }
        switch id {
        case "builtin-songyan": return String(localized: "appearance.name.songyan", bundle: .module)
        case "builtin-ink": return String(localized: "appearance.name.ink", bundle: .module)
        case "builtin-bamboo": return String(localized: "appearance.name.bamboo", bundle: .module)
        case "builtin-paper": return String(localized: "appearance.name.paper", bundle: .module)
        case "builtin-galaxy": return String(localized: "appearance.name.galaxy", bundle: .module)
        case "builtin-twilight": return String(localized: "appearance.name.dusk", bundle: .module)
        default: return name
        }
    }

    // MARK: - Identity consistency

    /// Whether the three identities agree (skin, candidate bar, project).
    public var identityIsConsistent: Bool {
        id == skin.id && id == candidateBar.id
    }

    /// Stable identity string for logs/tests (contains no user-visible text).
    public var identityDescription: String {
        "\(id)|\(skin.id)|\(candidateBar.id)"
    }

    // MARK: - Normalize / duplicate

    /// Normalizes: the name is unified to the project name (one user-visible name per appearance),
    /// the skin is normalized (resolved colors are filled and materialized), the candidate bar is re-attached to the same identity.
    public func normalized() -> AppearanceDocument {
        var result = self
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.skin = Self.reidentified(skin, id: id, name: result.name).normalized()
        result.candidateBar = Self.reidentified(candidateBar, id: id, name: result.name)
        // The version follows the features in use, on the document and both parts alike.
        result.formatVersion = result.skin.formatVersion
        result.candidateBar.formatVersion = result.skin.formatVersion
        return result
    }

    /// Duplicates: one new identity is applied to project, skin and candidate bar at once; the name gets a "副本" suffix.
    public func copy() -> AppearanceDocument {
        let newID = UUID().uuidString.lowercased()
        var result = normalized()
        result.id = newID
        result.name = String(
            format: String(localized: "appearance.name.copySuffix", bundle: .module), name)
        result.skin = Self.reidentified(skin, id: newID, name: result.name).normalized()
        result.candidateBar = Self.reidentified(candidateBar, id: newID, name: result.name)
        return result
    }

    /// Re-attaches the skin to a new identity (only id/name change; content as-is).
    public static func reidentified(_ skin: SkinDefinition, id: String, name: String) -> SkinDefinition {
        var copy = skin
        copy.id = id
        copy.name = name
        return copy
    }

    /// Re-attaches the candidate-area config to a new identity (only id/name change; layout parameters as-is).
    public static func reidentified(_ bar: CandidateBarDefinition, id: String, name: String) -> CandidateBarDefinition {
        var copy = bar
        copy.id = id
        copy.name = name
        return copy
    }

    /// Replaces this appearance's candidate-area layout (skin unchanged; the three identities stay in lockstep).
    public func replacing(candidateBar bar: CandidateBarDefinition) -> AppearanceDocument {
        AppearanceDocument(id: id, name: name, appearance: appearance, skin: skin, candidateBar: bar)
    }

    /// Replaces this appearance's skin (candidate layout unchanged; the three identities stay in lockstep).
    public func replacing(skin: SkinDefinition) -> AppearanceDocument {
        AppearanceDocument(id: id, name: name, appearance: appearance, skin: skin, candidateBar: candidateBar)
    }

    // MARK: - Validation

    public func validate(verifyImage: Bool = true) throws {
        func require(_ test: Bool, _ path: String) throws {
            if !test {
                throw AppearanceError(
                    String(
                        format: String(localized: "appearance.error.invalidValue", bundle: .module), path))
            }
        }
        try require(Self.supportedFormatVersions.contains(formatVersion), "$.formatVersion")
        let charset = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_")
        try require(!id.isEmpty && id.unicodeScalars.allSatisfy(charset.contains), "$.id")
        try require(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "$.name")
        try skin.validate(verifyImage: verifyImage)
        try candidateBar.validate()
        // Composite identity: skin/candidate-bar generation mixing is not allowed.
        try require(
            id == skin.id,
            String(
                format: String(localized: "appearance.error.skinIdentityMismatch", bundle: .module),
                "$.skin.id"))
        try require(
            id == candidateBar.id,
            String(
                format: String(localized: "appearance.error.barIdentityMismatch", bundle: .module),
                "$.candidateBar.id"))
    }

    /// Rejects input above the hard limit, and input above the plain limit that cannot hold an image.
    /// The decoded content is checked again after parsing.
    private static func checkSize(_ data: Data) throws {
        guard data.count <= maximumBytesWithImage,
            data.count <= maximumBytes || data.range(of: Data(#""image""#.utf8)) != nil
        else { throw AppearanceError(String(localized: "appearance.error.fileTooLarge", bundle: .module)) }
    }

    // MARK: - Coding (strict fields + default filling, same discipline as SkinKit/CandidateKit)

    static let topLevelFields: Set<String> = [
        "formatVersion", "id", "name", "author", "appearance", "skin", "candidateBar",
    ]

    /// `verifyImage: false` skips decoding the image payload (the keyboard extension reads snapshots
    /// the host already verified); the data-URL shape is still checked.
    public static func decode(_ data: Data, verifyImage: Bool = true) throws -> Self {
        try checkSize(data)
        let decoder = JSONDecoder()
        decoder.userInfo[SkinDefinition.verifyImageUserInfoKey] = verifyImage
        let document = try decoder.decode(Self.self, from: data)
        guard data.count <= maximumBytes || document.skin.usesImage else {
            throw AppearanceError(String(localized: "appearance.error.fileTooLarge", bundle: .module))
        }
        return document
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let result = normalized()
        // Slashes stay unescaped in version 2 so a data URL keeps its size; version 1 bytes are unchanged.
        if result.formatVersion >= 2 { encoder.outputFormatting.insert(.withoutEscapingSlashes) }
        let data = try encoder.encode(result)
        guard data.count <= (skin.usesImage ? Self.maximumBytesWithImage : Self.maximumBytes) else {
            throw AppearanceError(String(localized: "appearance.error.fileTooLarge", bundle: .module))
        }
        return data
    }

    // MARK: - Import of user-supplied files

    /// Imports one file as an appearance project, handling three input kinds deterministically:
    ///   1. appearance project JSON (this package's format);
    ///   2. standalone skin JSON (`*.songyanskin.json`) -> wrapped with the current system-default candidate layout;
    ///   3. standalone candidate-area JSON (`*.songyancand.json`) -> wrapped with the system-default skin.
    /// Legacy `system-default` files are copied to a new identity to avoid colliding with the read-only built-in.
    public static func decodeImported(contentsOf url: URL) throws -> AppearanceDocument {
        try decodeImported(
            readData(
                from: url, maximumBytes: maximumBytesWithImage,
                oversizeMessage: String(
                    localized: "appearance.error.fileTooLarge", bundle: .module)))
    }

    /// Reads an untrusted user-supplied file: it must be a regular file within the size limit.
    static func readData(from url: URL, maximumBytes: Int, oversizeMessage: String) throws -> Data {
        guard url.isFileURL else {
            throw AppearanceError(String(localized: "appearance.error.notLocalFile", bundle: .module))
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw AppearanceError(String(localized: "appearance.error.notRegularFile", bundle: .module))
        }
        guard (values.fileSize ?? 0) <= maximumBytes else { throw AppearanceError(oversizeMessage) }
        return try Data(contentsOf: url)
    }

    public static func decodeImported(_ data: Data) throws -> AppearanceDocument {
        try checkSize(data)
        guard let raw = try? JSONSerialization.jsonObject(with: data),
            let object = raw as? [String: Any]
        else {
            throw AppearanceError(String(localized: "appearance.error.notAnObject", bundle: .module))
        }
        // A snapshot file (selection + content) is not an importable config: give clear guidance instead of a vague schema error.
        let snapshotKeys: Set<String> = ["selectedSkinID", "selectedBarID", "selectedID"]
        if !snapshotKeys.isDisjoint(with: object.keys) {
            throw AppearanceError(String(localized: "appearance.error.snapshotFile", bundle: .module))
        }
        if object["skin"] != nil || object["candidateBar"] != nil {
            return try decode(data)
        }
        let skinKeys: Set<String> = ["variants", "typography", "keycap", "spacing"]
        let barKeys: Set<String> = ["compositionRow", "collapsed", "expanded", "controls"]
        if !skinKeys.isDisjoint(with: object.keys) {
            var skin = try SkinDefinition.decode(data)
            if skin.id == SkinDefinition.systemDefault.id { skin = skin.copy() }
            return try decode(
                AppearanceDocument(
                    id: skin.id, name: skin.name,
                    skin: skin, candidateBar: .systemDefault
                ).encoded())
        }
        if !barKeys.isDisjoint(with: object.keys) {
            var bar = try CandidateBarDefinition.decode(data)
            if bar.id == CandidateBarDefinition.systemDefaultID { bar = bar.copy() }
            return try decode(
                AppearanceDocument(
                    id: bar.id, name: bar.name,
                    skin: .systemDefault, candidateBar: bar
                ).encoded())
        }
        throw AppearanceError(String(localized: "appearance.error.unrecognizedFile", bundle: .module))
    }
}

/// Appearance project errors (same readable "path: message" convention as the two underlying packages).
public struct AppearanceError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

private struct AppearanceAnyCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

// MARK: - Built-in preset appearances (read-only; duplicate to edit)

extension AppearanceDocument {
    /// Built-in appearances besides the system default. Identities are fixed and not deletable; users "duplicate and edit" to get their own.
    /// Accents are deep enough for white text (4.5:1); `SkinDefinition` would otherwise flip the text to black.
    /// Dark keys and controls keep each preset's hue at the system keyboard's lightness: the panel
    /// behind them is the system's own, so darker keys would vanish into it.
    public static let builtinPresets: [AppearanceDocument] = [
        preset(
            id: "builtin-songyan", name: "松烟墨韵", appearance: .system,
            light: [
                "panel": "#ECEFEA", "key": "#FFFFFF", "control": "#DDE3DA",
                "accent": "#2A593F", "accentText": "#FFFFFF", "text": "#191D1A",
                "secondaryText": "#586159", "selected": "#D8E6DB", "pressed": "#D2DDD3",
                "border": "#D5DDD4",
            ],
            dark: [
                "panel": "#121513", "key": "#454D47", "control": "#383E3A",
                "accent": "#8FD7AA", "accentText": "#003820", "text": "#E2E5E0",
                "secondaryText": "#B4BEB5", "selected": "#1C3426", "pressed": "#57635A",
                "border": "#272C28",
            ],
            // A fine stroke keeps the dark keys apart.
            borderWidth: 1),
        preset(
            id: "builtin-ink", name: "墨夜", appearance: .system,
            light: [
                "panel": "#E5E7EB", "key": "#FFFFFF", "control": "#D1D5DB",
                "accent": "#2B2D33", "accentText": "#FFFFFF", "text": "#111827",
                "secondaryText": "#4B5563", "selected": "#D1D5DB", "pressed": "#9CA3AF",
            ],
            dark: [
                "panel": "#141518", "key": "#43464F", "control": "#353841",
                "accent": "#3A6EA5", "accentText": "#FFFFFF", "text": "#F2F3F5",
                "secondaryText": "#A7ADB8", "selected": "#3A6EA5", "pressed": "#555A65",
            ]),
        preset(
            id: "builtin-bamboo", name: "青竹", appearance: .system,
            light: [
                "panel": "#DDE8E0", "key": "#FFFFFF", "control": "#C3D6C8",
                "accent": "#2E7D5B", "accentText": "#FFFFFF", "text": "#1E2A23",
                "secondaryText": "#4C5E53", "selected": "#BFDCCB", "pressed": "#B3CBBB",
            ],
            dark: [
                "panel": "#1B2520", "key": "#3F5348", "control": "#33433A",
                "accent": "#368461", "accentText": "#FFFFFF", "text": "#EEF5F0",
                "secondaryText": "#AFC2B6", "selected": "#2F5F48", "pressed": "#52695B",
            ]),
        preset(
            id: "builtin-paper", name: "暖纸", appearance: .system,
            light: [
                "panel": "#EDE6DA", "key": "#FFFCF6", "control": "#DCD1BF",
                "accent": "#B0622A", "accentText": "#FFFFFF", "text": "#2E261D",
                "secondaryText": "#6A5C4B", "selected": "#EAD3BC", "pressed": "#D6C9B4",
            ],
            dark: [
                "panel": "#2A2520", "key": "#524940", "control": "#433B33",
                "accent": "#AA6531", "accentText": "#FFFFFF", "text": "#F6EFE6",
                "secondaryText": "#C9BBAA", "selected": "#6A4A30", "pressed": "#685D53",
            ]),
        preset(
            id: "builtin-galaxy", name: "星河", appearance: .system,
            light: [
                "panel": "#DCE4EC", "key": "#FFFFFF", "control": "#C5D3E3",
                "accent": "#1A56DB", "accentText": "#FFFFFF", "text": "#0F1E36",
                "secondaryText": "#465975", "selected": "#C7D8ED", "pressed": "#B5C8DE",
            ],
            dark: [
                "panel": "#111827", "key": "#394659", "control": "#2E3748",
                "accent": "#3472D8", "accentText": "#FFFFFF", "text": "#F3F4F6",
                "secondaryText": "#A9BAD3", "selected": "#28436B", "pressed": "#495972",
            ]),
        preset(
            id: "builtin-twilight", name: "薄暮", appearance: .system,
            light: [
                "panel": "#E8E3EE", "key": "#FFFFFF", "control": "#D5CDDE",
                "accent": "#7E3AF2", "accentText": "#FFFFFF", "text": "#261A35",
                "secondaryText": "#635570", "selected": "#DDD4E8", "pressed": "#C5BDD0",
            ],
            dark: [
                "panel": "#1A1625", "key": "#4C3E60", "control": "#3A314C",
                "accent": "#9B4EE3", "accentText": "#FFFFFF", "text": "#F3EEF9",
                "secondaryText": "#BDB2CC", "selected": "#4E3A63", "pressed": "#625575",
            ]),
    ]

    public static let builtinPresetIDs: Set<String> = Set(builtinPresets.map(\.id))

    /// Built-in appearances (system default + presets): read-only, not deletable.
    public var isBuiltin: Bool { isSystemDefault || Self.builtinPresetIDs.contains(id) }

    /// The current definition of a built-in appearance, or nil for user appearances.
    public static func builtin(id: String) -> AppearanceDocument? {
        id == systemDefaultID ? systemDefault : builtinPresets.first { $0.id == id }
    }

    private static func preset(
        id: String, name: String, appearance: SkinAppearance,
        light: [String: String]?, dark: [String: String]?, borderWidth: Double = 0
    ) -> AppearanceDocument {
        var skin = SkinDefinition.systemDefault
        skin.id = id
        skin.name = name
        skin.keycap.borderWidth = borderWidth
        if let light { skin.variants.light?.colors = light }
        if let dark { skin.variants.dark?.colors = dark }
        return AppearanceDocument(
            id: id, name: name, appearance: appearance, skin: skin,
            candidateBar: .systemDefault
        ).normalized()
    }
}
