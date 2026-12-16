import CryptoKit
import Foundation
import KeyboardCore
import Yams

/// Reads deployed configuration, never infers a binding from a model filename or source schema.
public struct GrammarBinding: Identifiable, Sendable {
    public var id: String { schemaID }
    public let schemaID: String
    public let language: String?
    public let contextualSuggestions: Bool
    public enum Support: Equatable, Sendable { case supported, unsupported, unknown }
    public let support: Support

    private static func support(in root: [String: Any]?) -> Support {
        guard let translators = (root?["engine"] as? [String: Any])?["translators"] as? [String], !translators.isEmpty
        else { return .unknown }
        var unknown = false
        for translator in translators {
            let parts = translator.split(separator: "@", maxSplits: 1).map(String.init)
            let name = parts.first ?? ""
            if name == "script_translator" { return .supported }
            if name == "table_translator" {
                let namespace = parts.count == 2 ? parts[1] : "translator"
                let options = root?[namespace] as? [String: Any] ?? [:]
                if ["enable_sentence", "sentence_over_completion", "contextual_suggestions"].contains(where: {
                    options[$0] as? Bool == true
                }) {
                    return .supported
                }
            } else if !["punct_translator", "echo_translator", "reverse_lookup_translator"].contains(name) {
                unknown = true
            }
        }
        return unknown ? .unknown : .unsupported
    }

    public static func read(schemaID: String, buildDirectory: URL) throws -> Self {
        guard schemaID.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
            throw RecipeInstallError.invalidResource(PackageText.string("schema.error.invalidID"))
        }
        let url = InstalledPackageLayout.compiledSchemaURL(build: buildDirectory, id: schemaID)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
        guard size <= RecipeResourceBudget.sourceFile else {
            throw RecipeInstallError.invalidResource(PackageText.string("file.error.compiledConfigTooLarge"))
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        let root = try BoundedYAML.load(yaml: text) as? [String: Any]
        let node = try BoundedYAML.compose(yaml: text)
        let sygrModel = node?["songyan_grammar"]?["model"]?.scalar?.string
        let octagramLang = node?["grammar"]?["language"]?.scalar?.string
        let resolvedLanguage = (sygrModel?.isEmpty == false) ? sygrModel : octagramLang
        return Self(
            schemaID: schemaID,
            language: resolvedLanguage,
            contextualSuggestions: (root?["translator"] as? [String: Any])?["contextual_suggestions"] as? Bool ?? false,
            support: support(in: root))
    }

    /// Returns `script_translator` namespaces whose compiled schema does not explicitly configure
    /// `max_homophones`, so `.sygr` bindings raise librime's default of 1 without overriding schemas
    /// that already pick their own value.
    public static func scriptTranslatorNamespacesNeedingHomophones(in compiledYAML: Data) -> [String] {
        guard let text = String(data: compiledYAML, encoding: .utf8),
            let root = try? BoundedYAML.load(yaml: text) as? [String: Any],
            let translators = (root["engine"] as? [String: Any])?["translators"] as? [String]
        else { return [] }
        var result: [String] = []
        for spec in translators {
            let parts = spec.split(separator: "@", maxSplits: 1).map(String.init).filter { !$0.isEmpty }
            guard parts.first == "script_translator" else { continue }
            let namespace = parts.count > 1 ? parts[1] : "translator"
            let options = root[namespace] as? [String: Any]
            if options?["max_homophones"] == nil, !result.contains(namespace) {
                result.append(namespace)
            }
        }
        return result
    }

    public static func scriptTranslatorNamespacesNeedingHomophones(
        schemaID: String, buildDirectory: URL?, fallbackSchemaData: Data? = nil
    ) -> [String] {
        if let buildDirectory {
            let url = InstalledPackageLayout.compiledSchemaURL(build: buildDirectory, id: schemaID)
            if let data = try? Data(contentsOf: url) {
                return scriptTranslatorNamespacesNeedingHomophones(in: data)
            }
        }
        if let fallbackSchemaData {
            return scriptTranslatorNamespacesNeedingHomophones(in: fallbackSchemaData)
        }
        return ["translator"]
    }

    /// Whether this input method actually references `modelPath` in its deployed configuration.
    /// The relation is model → input-method set, read from the real `grammar.language` or
    /// `songyan_grammar.model` — never inferred from a filename, source recipe, brand or schema ID.
    public func binds(modelPath: String) -> Bool {
        if modelPath.hasSuffix(".sygr") {
            return language == modelPath
        }
        return language == GrammarModelRecipe.modelName(for: modelPath)
    }
}

public enum GrammarModelRecipe {
    public static func displayName(for modelPath: String, sources: [String: Data]?) -> String? {
        guard validModelPath(modelPath),
            let source = sources?["songyan-models/" + managedName(for: modelPath) + ".recipe.yaml"]
                ?? sources?[managedName(for: modelPath) + ".recipe.yaml"],
            let firstLine = String(data: source, encoding: .utf8)?.components(separatedBy: "\n").first,
            firstLine.hasPrefix("# model-display: "),
            let bytes = Data(base64Encoded: String(firstLine.dropFirst("# model-display: ".count))),
            let name = String(data: bytes, encoding: .utf8), !name.isEmpty, name.count <= 160,
            name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else {
            return nil
        }
        return name
    }

    /// Imported filenames are user data, not recipe/glob syntax. Preserve already-compatible
    /// names; map every other `.gram` / `.sygr` name to a stable internal path without asking for a rename.
    public static func installPath(for filename: String) -> String? {
        let lower = filename.lowercased()
        let ext: String
        if lower.hasSuffix(".gram"), filename.count > 5 {
            ext = ".gram"
        } else if lower.hasSuffix(".sygr"), filename.count > 5 {
            ext = ".sygr"
        } else {
            return nil
        }
        if literalModelPath(filename), !filename.contains("/") { return filename }
        let digest = SHA256.hash(data: Data(filename.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return (ext == ".sygr" ? "songyan-gram-" : "model-") + String(digest.prefix(20)) + ext
    }

    public static func validModelPath(_ path: String) -> Bool {
        GrammarModelPath.isValid(path)
    }

    private static func literalModelPath(_ path: String) -> Bool {
        validModelPath(path)
            && !path.unicodeScalars.contains {
                CharacterSet.whitespacesAndNewlines.contains($0) || "\"'$`*?[]{}#".unicodeScalars.contains($0)
            }
    }

    static func managedName(for modelPath: String) -> String {
        let language = modelName(for: modelPath)
        if language.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil {
            return "model-" + language
        }
        let digest = sha256Hex(Data(modelPath.utf8))
        return "model-" + String(digest.prefix(20))
    }

    /// A model's binding identity is its file name stem, independent of any input method. One
    /// model is bound to zero, one or many input methods (schemas); every named schema shares
    /// this identity but gets its own managed patch target, so replacing or clearing one
    /// schema's binding never rewrites another schema's block.
    public static func modelName(for modelPath: String) -> String { String(modelPath.dropLast(5)) }

    /// One `.gram` file, zero/one/many input methods. The model is installed exactly once
    /// (`install_files`), never duplicated per binding. `bindingSchemaIDs` receive this model;
    /// `clearingSchemaIDs` are unbound. Each named schema gets its own `__patch` block under
    /// the same Rx, so one schema's binding never rewrites another's. A call with only
    /// `clearingSchemaIDs` leaves the model installed and clears exactly those bindings.
    /// An empty change set installs/replaces the file without binding an input method.
    public static let defaultSygrMaxHomophones = 8

    public static func make(
        modelPath: String, bindingSchemaIDs: [String],
        clearingSchemaIDs: [String] = [], sourceURL: URL? = nil,
        displayName: String? = nil,
        homophoneNamespacesBySchema: [String: [String]]? = nil
    ) throws -> DeclarativeRecipe {
        guard literalModelPath(modelPath) else {
            throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.pathUnsupported"))
        }
        let binding = Array(Set(bindingSchemaIDs)).sorted()
        let clearing = Array(Set(clearingSchemaIDs).subtracting(binding)).sorted()
        for schemaID in binding + clearing {
            guard schemaID.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
                throw RecipeInstallError.invalidResource(
                    PackageText.format("schema.error.invalidIDWithDetail", schemaID))
            }
        }
        let language = modelName(for: modelPath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let languageValue = String(data: try encoder.encode(language), encoding: .utf8)!
        let name = managedName(for: modelPath)
        let declaredName = "songyan-models/" + name
        var lines: [String] = []
        if let displayName, !displayName.isEmpty, displayName.count <= 160,
            displayName.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        {
            lines.append("# model-display: " + Data(displayName.utf8).base64EncodedString())
        }
        lines += [
            "recipe:",
            "  Rx: \(declaredName)",
            "  description: " + PackageText.string("recipe.description.grammarBinding"),
        ]
        if let sourceURL {
            lines.append("download_files:")
            lines.append("  - \(modelPath)::\(sourceURL.absoluteString)")
        }
        // The model file is installed exactly once, regardless of how many input methods bind it.
        lines.append("install_files:")
        lines.append("  - \(modelPath)")
        lines.append("patch_files:")
        let isSygr = modelPath.hasSuffix(".sygr")
        let modelPathValue = String(data: try encoder.encode(modelPath), encoding: .utf8)!
        for schemaID in binding {
            lines.append("  \(schemaID).custom.yaml:")
            lines.append("    - patch/+:")
            if isSygr {
                // Strict mutual exclusion with librime-octagram: clear `grammar/language`
                // so octagram never loads a .gram while .sygr is active for this schema.
                lines.append("        grammar/language: \"\"")
                lines.append("        songyan_grammar/model: \(modelPathValue)")
                // librime defaults max_homophones to 1, which prunes homophones before .sygr
                // can score them; inject default only for namespaces that did not set one.
                let namespaces =
                    homophoneNamespacesBySchema?[schemaID] ?? (homophoneNamespacesBySchema == nil ? ["translator"] : [])
                for namespace in namespaces {
                    lines.append("        \(namespace)/max_homophones: \(defaultSygrMaxHomophones)")
                }
            } else {
                lines.append("        grammar/language: \(languageValue)")
                lines.append("        songyan_grammar/model: \"\"")
            }
        }
        for schemaID in clearing {
            lines.append("  \(schemaID).custom.yaml:")
            lines.append("    - patch/+:")
            lines.append("        grammar/language: \"\"")
            lines.append("        songyan_grammar/model: \"\"")
        }
        return try DeclarativeRecipe(
            path: declaredName + ".recipe.yaml", source: Data((lines.joined(separator: "\n") + "\n").utf8))
    }
}

/// Declarative recipe that wires SongyanLM's native librime components (`songyan_lm_filter`,
/// `songyan_lm_predictor`, `songyan_lm_predict_translator`) into selected schemas.
public enum NeuralLanguageModelRecipe {
    public static let recipeName = "songyan-models/neural-lm"

    public static func make(
        schemaIDs: [String],
        enabled: Bool,
        prediction: Bool,
        keepFilterSchemaIDs: Set<String> = []
    ) throws -> DeclarativeRecipe {
        let ids = Array(Set(schemaIDs)).sorted()
        guard !ids.isEmpty, ids.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil })
        else {
            throw RecipeInstallError.invalidResource(PackageText.string("schema.error.invalidID"))
        }
        var lines = [
            "recipe:",
            "  Rx: \(recipeName)",
            "  description: songyan_lm",
            "patch_files:",
        ]
        for schema in ids {
            lines.append("  \(schema).custom.yaml:")
            lines.append("    - patch/+:")
            if enabled {
                if prediction {
                    lines.append("        engine/processors/@before 0: songyan_lm_predictor")
                    lines.append("        engine/translators/@before 0: songyan_lm_predict_translator")
                }
                lines.append("        engine/filters/@after last: songyan_lm_filter")
                // librime defaults max_sentences to 1, which leaves SongyanLmFilter with a single
                // full-sentence candidate and bypasses neural reranking on continuous typing.
                lines.append("        translator/max_sentences: 5")
                lines.append("        songyan_lm/tier3: true")
                lines.append("        songyan_lm/tier3_on_demand: false")
                lines.append("        songyan_lm/prediction: \(prediction ? "true" : "false")")
            } else {
                if keepFilterSchemaIDs.contains(schema) {
                    // Keep songyan_lm_filter without a .sylm model so broken-input neighbor typo
                    // repair still runs via dictionary/grammar Viterbi on supported schemas.
                    lines.append("        engine/filters/@after last: songyan_lm_filter")
                }
                lines.append("        songyan_lm/prediction: false")
                lines.append("        songyan_lm/tier3: false")
            }
        }
        return try DeclarativeRecipe(
            path: recipeName + ".recipe.yaml",
            source: Data((lines.joined(separator: "\n") + "\n").utf8))
    }
}
