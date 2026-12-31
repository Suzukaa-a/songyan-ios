import CryptoKit
import Foundation
import KeyboardCore
import OSLog
import PackageManager
import RimeBridge
import SwiftUI

extension SchemeImportCenter {
    /// One model file may be bound to zero, one or many input methods. The user edits the
    /// complete set for a model and applies it once: a single transaction patches exactly the
    /// added schemas (bind) and removed schemas (clear), installs the model once (no per-binding
    /// copy), and is verified as a whole. Removing one input method leaves every other binding
    /// untouched because its schema patch block is simply not part of this plan.
    @discardableResult
    func checkGrammarPlan(
        modelPath: String, savedSchemaIDs: Set<String>, selectedSchemaIDs: [String],
        sourceURL: URL?, displayName: String? = nil
    ) -> Task<Void, Never>? {
        guard !busy, let workspace = installedWorkspace else { return nil }
        let desired = Array(Set(selectedSchemaIDs)).sorted()
        guard desired.allSatisfy({ workspace.schemaIDs.contains($0) }) else {
            error = String(localized: "当前未安装该输入方案")
            return nil
        }
        guard GrammarModelRecipe.validModelPath(modelPath) else {
            error = String(localized: "所选语法模型无效，请选择 .sygr 或 .gram 文件。")
            return nil
        }
        // Only bindings this transaction changes produce patch blocks; the rest of the model's
        // existing bindings stay exactly as deployed.
        let changedBinding = desired.filter { !savedSchemaIDs.contains($0) }
        let changedClearing: [String] = []
        let hasProvidedModel = providedDownloadFiles[modelPath] != nil
        if changedBinding.isEmpty, changedClearing.isEmpty, !hasProvidedModel {
            error = String(localized: "未作任何更改")
            return nil
        }
        // Binding a not-yet-installed model requires an explicitly provided file; unbinding an
        // existing model reuses its installed reference.
        if !changedBinding.isEmpty, providedDownloadFiles[modelPath] == nil,
            workspace.snapshot.fileResources[modelPath] == nil
        {
            error = String(localized: "请先导入或下载 \(modelPath)")
            return nil
        }
        busy = true
        error = nil
        plannedRecipe = nil
        message = String(localized: "正在检查…")
        let provided = providedDownloadFiles
        let sourceURL = sourceURL ?? providedResourceURLs[modelPath]
        let modelDisplayName =
            displayName
            ?? GrammarModelRecipe.displayName(
                for: modelPath,
                sources: workspace.sources?.files)
        let step = Task {
            defer {
                busy = false
                message = nil
            }
            do {
                let task = Task.detached { () throws -> DeclarativeRecipePlan in
                    let homophoneNamespaces: [String: [String]]?
                    if modelPath.hasSuffix(".sygr") {
                        let buildDir = workspace.initialUserDataURL?.appendingPathComponent("build")
                        var map: [String: [String]] = [:]
                        for schemaID in changedBinding {
                            map[schemaID] = GrammarBinding.scriptTranslatorNamespacesNeedingHomophones(
                                schemaID: schemaID,
                                buildDirectory: buildDir,
                                fallbackSchemaData: workspace.snapshot.files["\(schemaID).schema.yaml"])
                        }
                        homophoneNamespaces = map
                    } else {
                        homophoneNamespaces = nil
                    }
                    let recipe = try GrammarModelRecipe.make(
                        modelPath: modelPath,
                        bindingSchemaIDs: changedBinding, clearingSchemaIDs: changedClearing,
                        sourceURL: sourceURL, displayName: modelDisplayName,
                        homophoneNamespacesBySchema: homophoneNamespaces)
                    guard let model = provided[modelPath] ?? workspace.snapshot.fileResources[modelPath] else {
                        // Unbinding an already-installed model still needs its file reference so the
                        // unchanged install_files entry can be re-verified, not re-downloaded.
                        throw RecipeInstallError.invalidResource(String(localized: "未找到模型文件引用：\(modelPath)"))
                    }
                    var files = workspace.sources?.files ?? [:]
                    files[recipe.path] = recipe.source
                    var models = workspace.sources?.fileResources ?? [:]
                    models[modelPath] = model
                    return try DeclarativeRecipePlan(
                        recipe: recipe, packageReference: workspace.packageID,
                        selectedRecipe: recipe.declaredName ?? "", arguments: [], packageFiles: files,
                        existingFiles: workspace.snapshot.files, sourceRevision: workspace.revision,
                        expectedGeneration: workspace.generation, packageFileResources: models,
                        existingFileResources: workspace.snapshot.fileResources,
                        providedDownloadFiles: [modelPath: model],
                        userCustomBaseline: workspace.snapshot.userCustomFiles,
                        sharedOpenCCDirectory: Bundle.main.url(
                            forResource: "opencc", withExtension: nil, subdirectory: "EngineResources"),
                        managedGrammar: true)
                }
                let plan = try await withTaskCancellationHandler(
                    operation: { try await task.value }, onCancel: { task.cancel() })
                // A model-only update must not change the installation's entry merely because
                // the schema inventory sorts differently from the source's declared entry.
                // This also covers a zero-binding install followed by binding later.
                let installedEntry = installedPackages.first { $0.id == workspace.packageID }?.active.installation
                    .schemaID
                let entry =
                    installedEntry.flatMap { workspace.schemaIDs.contains($0) ? $0 : nil }
                    ?? desired.first(where: { workspace.schemaIDs.contains($0) })
                    ?? workspace.schemaIDs.first ?? ""
                plannedRecipe = PlannedRecipeInstall(
                    recipePath: plan.recipePath, rx: plan.rx, schemaID: entry,
                    changedPaths: plan.changedPaths,
                    summary: Self.grammarPlanSummary(
                        modelPath: modelDisplayName ?? modelPath,
                        binding: changedBinding, clearing: changedClearing),
                    plan: plan)
            } catch { fail(.nothingCommitted, error) }
        }
        sourceTask = step
        return step
    }

    /// Plain-language summary of the whole model → input-method-set operation.
    static func grammarPlanSummary(modelPath: String, binding: [String], clearing: [String]) -> [String] {
        var lines: [String] = [String(localized: "模型：\(modelPath)")]
        if binding.isEmpty, clearing.isEmpty { lines.append(String(localized: "将安装或更新模型文件")) }
        if !binding.isEmpty { lines.append(String(localized: "将用于 \(binding.count) 个输入方式")) }
        if !clearing.isEmpty { lines.append(String(localized: "将停止用于 \(clearing.count) 个输入方式")) }
        return lines
    }

    /// Model management updates the selected source itself, keeping the extension's
    /// learning namespace.
    func checkGrammarConfiguration(schemaIDs: [String], restoreDefaults: Bool) -> Task<Void, Never>? {
        guard !busy, let workspace = installedWorkspace else { return nil }
        let selected = Array(Set(schemaIDs)).sorted()
        guard !selected.isEmpty, selected.allSatisfy({ workspace.schemaIDs.contains($0) }) else {
            error = String(localized: "请选择当前安装中的输入方式")
            return nil
        }
        busy = true
        error = nil
        plannedRecipe = nil
        message = String(localized: "正在检查…")
        let step = Task {
            defer {
                busy = false
                message = nil
            }
            do {
                let task = Task.detached { () throws -> DeclarativeRecipePlan in
                    let recipe =
                        try restoreDefaults
                        ? GrammarModelRecipe.restorationRecipe(schemaIDs: selected)
                        : GrammarModelRecipe.disabling(schemaIDs: selected)
                    let removals =
                        try restoreDefaults
                        ? GrammarModelRecipe.restorationOverrides(
                            schemaIDs: selected,
                            sources: workspace.sources, files: workspace.snapshot.files,
                            packageReference: workspace.packageID) : []
                    var sources = workspace.sources?.files ?? [:]
                    sources[recipe.path] = recipe.source
                    return try DeclarativeRecipePlan(
                        recipe: recipe, packageReference: workspace.packageID,
                        selectedRecipe: recipe.declaredName ?? "", arguments: [], packageFiles: sources,
                        existingFiles: workspace.snapshot.files, sourceRevision: workspace.revision,
                        expectedGeneration: workspace.generation,
                        packageFileResources: workspace.sources?.fileResources ?? workspace.snapshot.fileResources,
                        existingFileResources: workspace.snapshot.fileResources,
                        userCustomBaseline: workspace.snapshot.userCustomFiles,
                        sharedOpenCCDirectory: Bundle.main.url(
                            forResource: "opencc", withExtension: nil, subdirectory: "EngineResources"),
                        managedGrammar: !restoreDefaults, restoringGrammarOverrides: removals)
                }
                let plan = try await withTaskCancellationHandler(
                    operation: { try await task.value }, onCancel: { task.cancel() })
                let packageSchema = installedPackages.first(where: { $0.id == workspace.packageID })?.active
                    .installation.schemaID
                let schemaID = packageSchema ?? workspace.schemaIDs.first ?? ""
                plannedRecipe = PlannedRecipeInstall(
                    recipePath: plan.recipePath, rx: plan.rx, schemaID: schemaID,
                    changedPaths: plan.changedPaths,
                    summary: [
                        restoreDefaults ? String(localized: "恢复默认") : String(localized: "不使用语法模型")
                    ],
                    plan: plan)
                diagnostics = []
            } catch { fail(.nothingCommitted, error) }
        }
        sourceTask = step
        return step
    }

    // MARK: - One-action grammar model changes

    /// Applies one grammar-model choice to `schemaIDs` and installs it immediately, so the user
    /// makes one decision instead of stepping through a plan, a confirmation and a re-apply.
    /// `modelPath == nil` means "no model": `restoreDefaults` returns to what the input method
    /// itself configures, otherwise the model is switched off.
    @discardableResult
    func applyGrammarChange(
        schemaIDs: [String], modelPath: String?, savedSchemaIDs: Set<String> = [],
        restoreDefaults: Bool = false
    ) async -> Bool {
        guard !busy else {
            error = String(localized: "另一项操作正在进行，请稍后再试。")
            return false
        }
        guard let current = installedWorkspace else {
            error = String(localized: "正在读取方案，请稍后再试。")
            return false
        }
        let packageID = current.packageID
        let check =
            modelPath.map {
                checkGrammarPlan(
                    modelPath: $0, savedSchemaIDs: savedSchemaIDs,
                    selectedSchemaIDs: schemaIDs, sourceURL: nil)
            } ?? checkGrammarConfiguration(schemaIDs: schemaIDs, restoreDefaults: restoreDefaults)
        guard await waitForSourceStep(check), error == nil, let planned = plannedRecipe else { return false }
        let install = installPlannedRecipeOnInstalled(
            currentRecipePath: planned.recipePath,
            currentArguments: [], currentStages: [])
        guard await waitForSourceStep(install) else { return false }
        // The install invalidated the workspace on purpose. A caller that binds the model it just
        // added must see the new one, so wait for the re-read instead of racing it.
        if let item = beginWorkspaceRead(packageID: packageID) { await readInstalledWorkspace(item) }
        return error == nil
    }

    /// Drops the choices made on the grammar model page, so a performance tier decides the model
    /// again and never leaves an input method asking for a file the tier removes.
    func restoreGrammarDefaults(packageID: String) async -> Bool {
        if installedWorkspace?.packageID != packageID, let item = beginWorkspaceRead(packageID: packageID) {
            await readInstalledWorkspace(item)
        }
        guard let workspace = installedWorkspace, workspace.packageID == packageID else { return false }
        let chosen = Set(
            GrammarModelRecipe.overrides(in: workspace.sources, files: workspace.snapshot.files).map(\.schemaID))
        guard !chosen.isEmpty else { return true }
        return await applyGrammarChange(schemaIDs: chosen.sorted(), modelPath: nil, restoreDefaults: true)
    }

    /// Adds one `.gram` file to the current workspace without binding it; the picker URL keeps its
    /// security-scope lease from the call that starts it. `requirementsPath` is the file's place in
    /// the scheme's resources — the path the input method already refers to when it has one.
    @discardableResult
    func addGrammarModel(
        fileURL: URL?, address: URL?, filename: String,
        requirementPath: String? = nil
    ) async -> Bool {
        guard !busy else {
            error = String(localized: "另一项操作正在进行，请稍后再试。")
            return false
        }
        guard let target = requirementPath ?? GrammarModelRecipe.installPath(for: filename) else {
            error = String(localized: "请选择 .sygr 或 .gram 模型文件。")
            return false
        }
        if let fileURL {
            provideExternalResource(fileURL, requirementPath: target)
        } else if let address {
            downloadExternalResource(.init(path: target, url: address))
        } else {
            error = String(localized: "请选择 .sygr 或 .gram 模型文件。")
            return false
        }
        await sourceTask?.value
        guard error == nil, let staged = providedDownloadFiles[target] else { return false }
        if target.hasSuffix(".sygr"), !SongyanLMRuntime.validateSygrFile(at: staged.url) {
            providedDownloadFiles[target] = nil
            error = String(localized: "所选文件不是可用的语法模型（.sygr）。")
            return false
        }
        return await applyGrammarChange(schemaIDs: [], modelPath: target)
    }

    /// Removes an installed grammar model file from the current workspace, disabling any schemas
    /// currently bound to it without touching user-created YAML outside managed `# Rx:` blocks.
    @discardableResult
    func deleteGrammarModel(path: String, boundSchemaIDs: [String]) async -> Bool {
        guard !busy else {
            error = String(localized: "另一项操作正在进行，请稍后再试。")
            return false
        }
        guard let current = installedWorkspace else {
            error = String(localized: "正在读取方案，请稍后再试。")
            return false
        }
        guard GrammarModelRecipe.validModelPath(path) else {
            error = String(localized: "所选语法模型无效，请选择 .sygr 或 .gram 文件。")
            return false
        }
        let targetSchemas = Array(Set(boundSchemaIDs)).filter { current.schemaIDs.contains($0) }.sorted()
        let packageID = current.packageID
        error = nil
        do {
            let result = try await applyManagedPatchAndRepublishIfCurrent(
                packageID: packageID,
                message: String(localized: "正在删除…"),
                plan: { context in
                    guard context.snapshot.fileResources.keys.contains(where: { $0.lowercased() == path.lowercased() })
                    else { return nil }
                    let recipe = try GrammarModelRecipe.removalRecipe(modelPath: path, schemaIDs: targetSchemas)
                    return ManagedPatchPlan<String>(
                        recipe: recipe,
                        removedResourcePaths: [path],
                        managedGrammar: !targetSchemas.isEmpty,
                        change: path)
                },
                verify: { (_: RimeEngine, _: [String], _: RecipeDeployment, _: String) in })
            if let republishError = result.republishError {
                HostLog.append("deleteGrammarModel republish failed: \(republishError.localizedDescription)")
            }
            installedWorkspace = nil
            if let item = beginWorkspaceRead(packageID: packageID) {
                await readInstalledWorkspace(item)
            }
            return error == nil
        } catch {
            fail(.nothingCommitted, error)
            return false
        }
    }

    /// Patches the active installed package's schemas with SongyanLM's native librime components
    /// (`songyan_lm_filter`, `songyan_lm_predictor`, `songyan_lm_predict_translator`) when a `.sylm`
    /// model is turned on or its prediction toggle changes.
    @discardableResult
    func applyNeuralModelWiring(enabled: Bool, prediction: Bool) async -> Bool {
        guard !busy else { return false }
        await refresh()
        let publishedID: String? = try? await KeyboardResourceReadQueue.async {
            try KeyboardRecipeStore.snapshot(selectedOnly: true)?.activation.packageID
        }
        guard let active = installedPackages.first(where: { $0.id == publishedID }) ?? installedPackages.first else {
            return true
        }
        if installedWorkspace?.packageID != active.id {
            if let item = beginWorkspaceRead(packageID: active.id) {
                await readInstalledWorkspace(item)
            }
        }
        guard let workspace = installedWorkspace, !workspace.schemaIDs.isEmpty else { return true }
        let schemaIDs = workspace.schemaIDs
        busy = true
        error = nil
        plannedRecipe = nil
        message = String(localized: "正在保存…")
        let planTask = Task.detached { () throws -> DeclarativeRecipePlan in
            let keepFilter: Set<String> =
                SongyanPinyinScheme.isSongyanPinyin(schemaIDs: schemaIDs)
                ? SongyanPinyinScheme.typoRepairSchemaIDs : []
            let recipe = try NeuralLanguageModelRecipe.make(
                schemaIDs: schemaIDs, enabled: enabled, prediction: prediction, keepFilterSchemaIDs: keepFilter)
            var files = workspace.sources?.files ?? [:]
            files[recipe.path] = recipe.source
            return try DeclarativeRecipePlan(
                recipe: recipe, packageReference: workspace.packageID,
                selectedRecipe: recipe.declaredName ?? "", arguments: [], packageFiles: files,
                existingFiles: workspace.snapshot.files, sourceRevision: workspace.revision,
                expectedGeneration: workspace.generation,
                packageFileResources: workspace.sources?.fileResources ?? workspace.snapshot.fileResources,
                existingFileResources: workspace.snapshot.fileResources,
                userCustomBaseline: workspace.snapshot.userCustomFiles,
                sharedOpenCCDirectory: Bundle.main.url(
                    forResource: "opencc", withExtension: nil, subdirectory: "EngineResources"))
        }
        let plan: DeclarativeRecipePlan
        do {
            plan = try await planTask.value
        } catch {
            busy = false
            message = nil
            fail(.nothingCommitted, error)
            return false
        }
        let entry = active.active.installation.schemaID
        let schemaID = schemaIDs.contains(entry) ? entry : (schemaIDs.first ?? "")
        plannedRecipe = PlannedRecipeInstall(
            recipePath: plan.recipePath, rx: plan.rx, schemaID: schemaID,
            changedPaths: plan.changedPaths,
            summary: [enabled ? String(localized: "启用语言模型") : String(localized: "关闭语言模型")],
            plan: plan)
        busy = false
        message = nil
        let install = installPlannedRecipeOnInstalled(
            currentRecipePath: plan.recipePath,
            currentArguments: [], currentStages: [])
        guard await waitForSourceStep(install) else { return false }
        await refresh()
        if let viewed = try? await SourcePublishedKeyboardProvider(source: .package(active.id)).snapshot(),
            viewed.activation?.packageID == active.id,
            !viewed.roster.isEmpty
        {
            _ = try? await performReplaceKeyboards(
                packageID: active.id,
                requested: viewed.roster,
                viewedActivation: viewed.activation,
                viewedRoster: viewed.roster,
                viewedSourceKey: viewed.sourceKey)
        }
        if let item = beginWorkspaceRead(packageID: active.id) { await readInstalledWorkspace(item) }
        return error == nil
    }
}
