import Foundation

/// Per-target provenance survives later edits of the same model recipe.
public struct GrammarManagedOverride: Codable, Equatable, Sendable {
    public let schemaID: String
    public let rx: String
    public let body: String
    public var target: String { schemaID + ".custom.yaml" }
    public var key: String { target + "|" + rx }
    var block: String { "# Rx: \(rx) {\n" + body + "# }\n" }

    func removing(from data: Data) throws -> Data {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\r"), text.hasSuffix("\n"),
            text.components(separatedBy: "# Rx: \(rx) {\n").count == 2,
            text.components(separatedBy: block).count == 2
        else {
            throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.changedNotRestored"))
        }
        var lines = text.replacingOccurrences(of: block, with: "").components(separatedBy: "\n")
        if let begin = lines.firstIndex(of: "__patch:") {
            let end =
                lines.indices.dropFirst(begin + 1).first {
                    !lines[$0].isEmpty && !lines[$0].hasPrefix(" ") && !lines[$0].hasPrefix("#")
                } ?? lines.count
            let remaining = lines[(begin + 1)..<end].contains {
                !$0.trimmingCharacters(in: .whitespaces).isEmpty
                    && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#")
            }
            if !remaining { lines.remove(at: begin) }
        }
        // Keep a neutral file: omitting it would resurrect the copied user custom.
        let result = lines.joined(separator: "\n")
        let hasContent = lines.contains {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#")
        }
        return Data((hasContent ? result : result + "{}\n").utf8)
    }
}

public extension GrammarModelRecipe {
    static func overrides(in sources: InstalledRecipeSources?, files: [String: Data]) -> [GrammarManagedOverride] {
        guard let sources else { return [] }
        return sources.grammarOverrides.filter { record in
            files[record.target].flatMap { String(data: $0, encoding: .utf8) }?.contains("# Rx: \(record.rx) {\n")
                == true
        }.sorted { $0.key < $1.key }
    }

    static func restorationOverrides(
        schemaIDs: [String], sources: InstalledRecipeSources?,
        files: [String: Data], packageReference: String
    ) throws -> [GrammarManagedOverride] {
        let selected = Set(schemaIDs)
        let records = overrides(in: sources, files: files).filter { selected.contains($0.schemaID) }
        guard selected == Set(records.map(\.schemaID)) else {
            throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.noManualModel"))
        }
        for record in records {
            guard let data = files[record.target] else {
                throw RecipeInstallError.invalidResource(PackageText.string("recipe.error.missingModelTarget"))
            }
            _ = try record.removing(from: data)
        }
        for schema in selected {
            let text = String(decoding: files[schema + ".custom.yaml"] ?? Data(), as: UTF8.self)
            let lines = text.components(separatedBy: "\n")
            for (index, line) in lines.enumerated()
            where line.hasPrefix("# Rx: \(packageReference):") && line.hasSuffix(" {") {
                let rx = String(line.dropFirst(6).dropLast(2))
                guard rx.hasPrefix(packageReference + ":model-") || rx.hasPrefix(packageReference + ":songyan-models/")
                else { continue }
                let end = lines.indices.dropFirst(index + 1).first { lines[$0] == "# }" } ?? lines.count
                if lines[(index + 1)..<end].contains(where: {
                    $0.contains("grammar/language:") || $0.contains("songyan_grammar/model:")
                }),
                    !records.contains(where: { $0.schemaID == schema && $0.rx == rx })
                {
                    throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.unknownOldSettings"))
                }
            }
        }
        return records
    }

    static func disabling(schemaIDs: [String]) throws -> DeclarativeRecipe {
        let ids = Array(Set(schemaIDs)).sorted()
        guard !ids.isEmpty, ids.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil })
        else {
            throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.invalidDisableTarget"))
        }
        var lines = [
            "recipe:", "  Rx: songyan-models/disable",
            "  description: " + PackageText.string("recipe.description.grammarDisable"),
            "patch_files:",
        ]
        for schema in ids {
            lines += [
                "  \(schema).custom.yaml:", "    - patch/+:",
                "        grammar/language: \"\"", "        songyan_grammar/model: \"\"",
            ]
        }
        return try DeclarativeRecipe(
            path: "songyan-models/disable.recipe.yaml", source: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    static func removalRecipe(modelPath: String, schemaIDs: [String]) throws -> DeclarativeRecipe {
        guard validModelPath(modelPath) else {
            throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.pathUnsupported"))
        }
        let ids = Array(Set(schemaIDs)).sorted()
        guard ids.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil }) else {
            throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.invalidDisableTarget"))
        }
        if !ids.isEmpty {
            return try disabling(schemaIDs: ids)
        }
        let lines = [
            "recipe:",
            "  Rx: songyan-models/remove-model",
            "  description: " + PackageText.string("recipe.description.grammarDisable"),
        ]
        return try DeclarativeRecipe(
            path: "songyan-models/remove-model.recipe.yaml",
            source: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    static func restorationRecipe(schemaIDs: [String]) throws -> DeclarativeRecipe {
        let ids = Array(Set(schemaIDs)).sorted()
        guard !ids.isEmpty, ids.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil })
        else {
            throw RecipeInstallError.invalidResource(PackageText.string("grammar.error.invalidRestoreTarget"))
        }
        let text =
            "# restore-grammar: " + ids.joined(separator: ",")
            + "\nrecipe:\n  Rx: songyan-models/restore-defaults\n  description: "
            + PackageText.string("recipe.description.grammarRestoreDefaults") + "\n"
        return try DeclarativeRecipe(path: "songyan-models/restore-defaults.recipe.yaml", source: Data(text.utf8))
    }
}
