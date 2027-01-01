import CryptoKit
import Foundation
import KeyboardCore
import OSLog
import PackageManager
import RimeBridge
import SwiftUI

extension SchemeImportCenter {
    /// Generates the requested combinations' adapters inside a transactional regeneration
    /// of the installed generation. `requested` is the exact list of user keyboards being
    /// added/updated; nothing else is generated. Any failure aborts without committing.
    private func prepareCompactKeyboards(
        packageID id: String, requested: [PublishedKeyboard],
        packageName explicitName: String? = nil,
        announce: Bool = true,
        refused: RefusedKeyboards? = nil
    ) async throws {
        #if DEBUG
            let preparationStarted = Date()
            defer {
                let ms = Date().timeIntervalSince(preparationStarted) * 1000
                Logger.keyboardPreparation.debug("finished in \(ms, format: .fixed(precision: 1), privacy: .public) ms")
            }
        #endif
        if announce { message = String(localized: "正在添加键盘…") }
        let store = manager(id)
        let packageName = explicitName ?? installedPackages.first { $0.id == id }?.name ?? id
        // Each keyboard's companion follows the grouping of the layout it draws, as the keyboard runs it.
        let layouts = LayoutManager.shared.registry
        let folds: @Sendable (PublishedKeyboard) -> [KeyboardLayoutKind: CompactFold?] = {
            KeyboardController.drawnFolds(in: layouts, layout: $0.layout, board: $0.board)
        }
        let reused = try await EngineOwnershipCoordinator.shared.withExclusive {
            guard let active = try await store.activeInstallation() else {
                throw RecipeInstallError.invalidResource(String(localized: "请先安装输入方案"))
            }
            // Inspect this installation under the same lease as regeneration. A roster-only
            // change must not reinstall dictionaries or restart the engine unnecessarily.
            let reusable = try await KeyboardResourceReadQueue.async {
                let schemas = try KeyboardRecipeStore.deployedSchemas(
                    build: active.userDataURL.appendingPathComponent("build"))
                return try CompactAdapterDeployment.canReuseBuild(
                    resourceURL: active.resourceURL, userDataURL: active.userDataURL,
                    enabledSchemas: schemas, requested: requested, folds: folds)
            }
            if reusable {
                #if DEBUG
                    Logger.keyboardPreparation.debug(
                        "reused current installation; keyboards=\(requested.count, privacy: .public)")
                #endif
                return true
            }
            let snapshot = try await Self.readWorkspaceSnapshot(
                resources: active.resourceURL, userConfiguration: active.userDataURL)
            let sources = try await Self.readInstalledSources(resources: active.resourceURL)
            let task = Task.detached { () throws -> DeclarativeRecipePlan in
                let recipe = try DeclarativeRecipe(
                    path: "keyboard-adapters.recipe.yaml",
                    source: Data("recipe:\n  Rx: keyboard-adapters\n  description: 生成物理键盘编码适配\n".utf8))
                return try DeclarativeRecipePlan(
                    recipe: recipe, packageReference: id, selectedRecipe: "keyboard-adapters",
                    arguments: [], packageFiles: sources.files, existingFiles: snapshot.files,
                    sourceRevision: active.installation.revision, expectedGeneration: active.installation.generation,
                    packageFileResources: sources.fileResources, existingFileResources: snapshot.fileResources,
                    userCustomBaseline: snapshot.userCustomFiles,
                    sharedOpenCCDirectory: Bundle.main.url(
                        forResource: "opencc", withExtension: nil, subdirectory: "EngineResources"))
            }
            let plan = try await withTaskCancellationHandler(
                operation: { try await task.value }, onCancel: { task.cancel() })
            let tasks = PublishedKeyboard.companionTasks(for: requested, folds: folds)
            _ = try await store.installRecipePlan(
                plan, packageID: id, schemaID: active.installation.schemaID,
                initialUserDataURL: nil,
                deploy: { deployment in
                    let verification = try await Self.verifyRecipeDeployment(
                        deployment, packageID: id, packageName: packageName, requestedAdapters: tasks)
                    // Every requested combination must be provably available in THIS
                    // generation: the enabled descriptors were just proven by the live
                    // engine. A combination that cannot be produced aborts the whole
                    // transaction, so a failed keyboard is never published, and the
                    // published list is unchanged, which lets the reason reach the user.
                    let enabledSchemas = (verification.receipt.validatedEnabledSchemaIDs ?? []).map {
                        KeyboardSchemaDescriptor(id: $0, name: "", alphabet: "")
                    }
                    for combo in requested {
                        guard
                            CompactAdapterDeployment.combinationAvailable(
                                resourceURL: deployment.resourceURL,
                                userDataURL: deployment.userDataURL,
                                enabledSchemas: enabledSchemas,
                                requested: combo, folds: folds(combo))
                        else {
                            // The install picker publishes what could be made and reports the rest.
                            if let refused {
                                refused.add(combo)
                                continue
                            }
                            throw UserKeyboardPublicationError.unavailable(
                                UserTerminology.layoutUnavailableReason(combo.layout))
                        }
                    }
                    return verification.receipt
                })
            return false
        }
        if reused { return }
        lastInstalledPackageID = id
        await refresh()
        diagnostics = []
    }

    /// The requested keyboards a deployment could not make, collected while one roster is prepared.
    final class RefusedKeyboards: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [PublishedKeyboard] = []
        var keyboards: [PublishedKeyboard] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        func add(_ keyboard: PublishedKeyboard) {
            lock.lock()
            defer { lock.unlock() }
            if !storage.contains(keyboard) { storage.append(keyboard) }
        }
    }

    private static var outdatedAdapterRebuild: Task<Void, Never>?
    private static var outdatedAdapterRebuildEnded = false

    /// The keyboard opens only builds of its own engine version, and keyboards saved before the
    /// current adapter generator keep their old adapters until they are regenerated. So each time
    /// the app is opened, the source in use is deployed again and republished if its published
    /// build is older. Silent unless it fails. Returns the single run for this opening so other
    /// automatic changes can wait for it instead of contending for the installer.
    func rebuildOutdatedAdapters() -> Task<Void, Never> {
        if let run = Self.outdatedAdapterRebuild { return run }
        Self.outdatedAdapterRebuildEnded = false
        let run = Task {
            if await rebuildAdaptersIfOutdated() {
                Self.outdatedAdapterRebuildEnded = true
            } else {
                Self.outdatedAdapterRebuild = nil
            }
        }
        Self.outdatedAdapterRebuild = run
        return run
    }

    /// The app was opened again: the keyboard may have switched to another source meanwhile.
    func recheckOutdatedAdapters() {
        if Self.outdatedAdapterRebuildEnded { Self.outdatedAdapterRebuild = nil }
    }

    func retryFailedRebuild() {
        rebuildAttempts.reset()
        rebuildFailure = nil
        recheckOutdatedAdapters()
    }

    /// Returns false when another operation was running, so nothing was checked.
    private func rebuildAdaptersIfOutdated() async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        let activation = try? await loadSharedActivation()
        if let activation, activation.recipeEnabled, !rebuildAttempts.allows(activation.generation) { return true }
        rebuildFailure = nil
        guard let shared = activation, shared.kind == .userScheme, let packageID = shared.packageID,
            let active = try? await activeRecipe(packageID: packageID),
            let published = try? await KeyboardResourceReadQueue.async({
                let build = try KeyboardRecipeStore.snapshot(for: shared, root: KeyboardRecipeStore.root()).build
                return (
                    outdated: CompactAdapterDeployment.publicationNeedsRebuild(
                        enabled: shared.recipeEnabled, keyboards: shared.keyboards, publishedBuild: build),
                    opens: KeyboardRecipeStore.builtByCurrentEngine(build)
                )
            }), published.outdated,
            // A pending update the user has not chosen is never applied silently, except when the
            // version in use no longer opens: only the installed one can be deployed.
            shared.revision == active.installation.revision || !published.opens
        else { return true }
        func failed(_ state: OperationFailureState, _ failure: Error) {
            fail(state, failure)
            rebuildFailure = error
            rebuildAttempts.record(shared.generation, succeeded: false)
        }
        do {
            try await prepareCompactKeyboards(packageID: packageID, requested: shared.keyboards, announce: false)
        } catch {
            failed(.nothingCommitted, error)
            return true
        }
        do {
            // Keep whatever the user selected meanwhile, e.g. from the keyboard itself.
            try await publishRoster(
                packageID: packageID, roster: shared.keyboards, selection: nil,
                prepare: false, added: nil, baseline: .publication(shared), preservingSelection: true)
            HostLog.append("rebuilt keyboard adapters for generator \(CompactSchemaAdapter.displayGeneratorVersion)")
        } catch {
            failed(.installedNotApplied, error)
        }
        return true
    }

    /// How applying the 「Rime 配置」 folder ended.
    enum RimeConfigApplyResult: Equatable {
        /// Applied or refused; the text is ready to show. `overrides` are the user's files that replace a
        /// package file and that the user has not been told about yet.
        case finished(String, applied: Bool, overrides: [String])
        /// Scripts that are new or changed need the user's yes first; nothing was applied.
        case needsConfirmation(scripts: [String], keys: [String], firstTime: Bool)
    }

    /// The package the keyboard uses and its manager, for the user's own Rime files; nil when the keyboard
    /// is not on an input scheme.
    func rimeConfigTarget() async -> (packageID: String, manager: RecipePackageManager)? {
        guard let shared = try? await loadSharedActivation(), shared.kind == .userScheme,
            let packageID = shared.packageID
        else { return nil }
        return (packageID, manager(packageID))
    }

    /// Reinstalls the scheme in use from its own files so the 「Rime 配置」 folder takes effect, then
    /// republishes its keyboards as `rebuildAdaptersIfOutdated` does. Scripts the user has not agreed to
    /// yet come back as `needsConfirmation`; the keys it carries go back with the yes.
    func applyRimeConfig(confirmed: [String] = []) async -> RimeConfigApplyResult {
        guard !busy else {
            return .finished(String(localized: "还有别的操作没做完，请稍后再试。"), applied: false, overrides: [])
        }
        busy = true
        defer { busy = false }
        let failed = String(localized: "改动没能生效，键盘仍用原来的设置。")
        func refused(_ text: String) -> RimeConfigApplyResult { .finished(text, applied: false, overrides: []) }
        do {
            guard let shared = try await loadSharedActivation(), shared.kind == .userScheme,
                let packageID = shared.packageID
            else { return refused(String(localized: "正在使用的键盘不是来自输入方案，这里的文件对它不起作用。")) }
            let active = try await activeRecipe(packageID: packageID)
            // A pending update the user has not chosen is never applied on the side.
            guard shared.revision == active.installation.revision else {
                return refused(String(localized: "这个输入方案有新版本还没使用，先使用新版本再应用更改。"))
            }
            let store = manager(packageID)
            if case .needsConfirmation(let scripts, let keys, let firstTime) = try await store.rimeConfigReadiness(
                confirmed: confirmed)
            {
                return .needsConfirmation(scripts: scripts, keys: keys, firstTime: firstTime)
            }
            let name = installedPackages.first { $0.id == packageID }?.name ?? packageID
            let layouts = LayoutManager.shared.registry
            let tasks = PublishedKeyboard.companionTasks(for: shared.keyboards) {
                KeyboardController.drawnFolds(in: layouts, layout: $0.layout, board: $0.board)
            }
            try await EngineOwnershipCoordinator.shared.withExclusive {
                _ = try await store.reinstallActivePackage { deployment in
                    try await Self.verifyRecipeDeployment(
                        deployment, packageID: packageID, packageName: name, requestedAdapters: tasks
                    ).receipt
                }
            }
            await refresh()
            try await publishRoster(
                packageID: packageID, roster: shared.keyboards, selection: nil,
                prepare: false, added: nil, baseline: .publication(shared), preservingSelection: true)
            let told = (try? await store.rimeConfigOverview().unacknowledged) ?? []
            let unused = (try? await store.unusedRimeConfigFiles()) ?? []
            guard !unused.isEmpty else {
                return .finished(String(localized: "已应用更改。"), applied: true, overrides: told)
            }
            let names = InterfacePunctuation.list(unused.map(InterfacePunctuation.quoted))
            return .finished(
                String(
                    localized:
                        "已应用更改，但\(names)没有用上。文件不能超过 4 MB，要用 UTF-8 编码，也不能和松烟自己的设置文件同名。"),
                applied: true, overrides: told)
        } catch let error as UserConfigError {
            HostLog.append("rime config refused: \(error.problem) \(error.file ?? "")")
            return refused(error.errorDescription ?? failed)
        } catch {
            HostLog.append("rime config apply failed: \(error.localizedDescription)")
            return refused(failed + String(localized: "检查最近改过的文件后再试。"))
        }
    }

    /// Add/update ONE user keyboard (input method × layout) and select it.
    ///
    /// 14/9-key pairs run a combination-scoped adapter preparation whose `requested` set covers the
    /// **complete** post-transaction roster, so adding a second compact keyboard never drops the
    /// first one's adapter. A 26-key pair normally publishes directly, but when it moves an
    /// existing compact roster to a new installed revision that roster is regenerated first.
    func performAddKeyboard(packageID: String, keyboard: PublishedKeyboard) async throws
        -> UserKeyboardMutationOutcome
    {
        try await rosterTransaction(String(localized: "正在添加键盘…")) {
            let shared = try await loadSharedActivation()
            let list = PublishedKeyboard.adding(
                keyboard, to: try await resolvedRosterForTargetSource(shared, packageID: packageID))
            let target = try await activeRecipe(packageID: packageID)
            let migratesCompactRoster =
                Self.sameSource(shared, packageID: packageID)
                && shared?.revision != target.installation.revision
                && list.contains(where: \.needsGeneratedAdapter)
            try await publishRoster(
                packageID: packageID, roster: list, selection: keyboard,
                prepare: keyboard.needsGeneratedAdapter || migratesCompactRoster,
                added: keyboard, baseline: shared.map { .publication($0) } ?? .absent)
            return UserKeyboardMutationOutcome(keyboard: keyboard, added: true, publishedKeyboards: list)
        }
    }

    /// Remove one keyboard. When it needed a generated adapter, the adapter registry is rebuilt for
    /// exactly the remaining roster. An unaffected selection is kept; removing the selected keyboard
    /// falls back to the first remaining one. Removing the last keyboard of a package is refused.
    func performRemoveKeyboard(packageID: String, keyboard: PublishedKeyboard) async throws
        -> UserKeyboardMutationOutcome
    {
        try await rosterTransaction(String(localized: "正在移除键盘…")) {
            guard let shared = try await loadSharedActivation(),
                Self.sameSource(shared, packageID: packageID)
            else {
                throw UserKeyboardPublicationError.sourceNotInstalled
            }
            guard shared.keyboards.contains(keyboard) else { throw UserKeyboardPublicationError.notAdded }
            let list = PublishedKeyboard.removing(keyboard, from: shared.keyboards)
            if list.isEmpty { throw Self.keepOneKeyboard }
            let selected = shared.selectedKeyboard
            try await publishRoster(
                packageID: packageID, roster: list,
                selection: PublishedKeyboard.selectionAfterRemoval(from: list, current: selected),
                prepare: keyboard.needsGeneratedAdapter, added: nil,
                baseline: .publication(shared))
            return UserKeyboardMutationOutcome(keyboard: keyboard, added: false, publishedKeyboards: list)
        }
    }

    /// Apply the complete edited roster with one adapter preparation and one publication. A page-bound
    /// save passes the publication it was read from (`viewedActivation`); the store refuses the save
    /// when the publication changed since. `selecting` makes that pair the current keyboard ("use now");
    /// without it the current selection is kept when it survives, otherwise the first pair is used.
    func performReplaceKeyboards(
        packageID: String, requested: [PublishedKeyboard],
        selecting: PublishedKeyboard? = nil,
        viewedActivation: KeyboardRecipeStore.Activation? = nil,
        viewedRoster: [PublishedKeyboard]? = nil,
        viewedSourceKey: String? = nil,
        refused: RefusedKeyboards? = nil
    ) async throws
        -> [PublishedKeyboard]
    {
        try await rosterTransaction(String(localized: "正在更新我的键盘…")) {
            let shared = try await loadSharedActivation()
            var list: [PublishedKeyboard] = []
            for keyboard in requested where !list.contains(keyboard) { list.append(keyboard) }
            if let selecting, !list.contains(selecting) { list.append(selecting) }
            if list.isEmpty { throw Self.keepOneKeyboard }
            let installed = try await activeRecipe(packageID: packageID)
            let selected =
                Self.sameSource(shared, packageID: packageID)
                ? shared?.selectedKeyboard : nil
            if Self.sameSource(shared, packageID: packageID), shared?.recipeEnabled == true,
                shared?.revision == installed.installation.revision,
                shared?.hostInstallationGeneration == installed.installation.generation,
                shared?.keyboards == list, selecting == nil || selecting == selected
            {
                return list
            }
            let baseline: KeyboardRecipeStore.PublishBaseline =
                (viewedRoster != nil ? viewedActivation : shared)
                .map { .publication($0) } ?? .absent
            try await publishRoster(
                packageID: packageID, roster: list,
                selection: selecting ?? selected.flatMap { list.contains($0) ? $0 : nil } ?? list.first,
                prepare: true, added: nil, baseline: baseline, refused: refused)
            return list
        }
    }

    /// Switches the keyboard to this input scheme with the keyboards remembered for it, or with its
    /// default keyboard when none were ever chosen. Goes through the same transaction as 我的键盘, whose
    /// page-read baseline makes it refuse when the publication changed meanwhile. Returns the keyboard in use.
    @discardableResult
    func useInputScheme(packageID: String) async throws -> PublishedKeyboard {
        guard !busy else { throw UserKeyboardPublicationError.busy }
        let viewed = try await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot()
        let addable = viewed.roster.isEmpty ? try await addableKeyboards(packageID: packageID) : []
        guard var target = PublishedKeyboard.switchTarget(remembered: viewed.roster, addable: addable) else {
            throw UserKeyboardPublicationError.noAddableKeyboards
        }
        if viewed.roster.isEmpty {
            // A first keyboard is a new record, so it names the layout it opens on.
            let schemas = try await keyboardResources(packageID: packageID).schemas
            let start = HostLayoutAvailability.namingLayout(
                target.selection, descriptors: schemas, in: LayoutManager.shared.registry)
            target = ([start], start)
        }
        _ = try await performReplaceKeyboards(
            packageID: packageID, requested: target.roster, selecting: target.selection,
            viewedActivation: viewed.activation, viewedRoster: viewed.roster, viewedSourceKey: viewed.sourceKey)
        return target.selection
    }

    /// Switches the keyboard to this input scheme with the keyboards the user ticked when its install
    /// finished (or on its detail page), the first one in use. A folded keyboard the engine could not
    /// make is left out and returned, so the rest still go in.
    func useInputScheme(
        packageID: String, keyboards: [PublishedKeyboard]
    ) async throws -> (used: PublishedKeyboard, refused: [PublishedKeyboard]) {
        guard !busy else { throw UserKeyboardPublicationError.busy }
        guard let first = keyboards.first else { throw UserKeyboardPublicationError.noAddableKeyboards }
        let viewed = try await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot()
        let refused = RefusedKeyboards()
        _ = try await performReplaceKeyboards(
            packageID: packageID, requested: keyboards, selecting: first,
            viewedActivation: viewed.activation, viewedRoster: viewed.roster, viewedSourceKey: viewed.sourceKey,
            refused: refused)
        let dropped = refused.keyboards
        return (keyboards.first { !dropped.contains($0) } ?? first, dropped)
    }

    private static let keepOneKeyboard = UserKeyboardPublicationError.unavailable(
        String(localized: "请至少保留一个键盘。如需停用整个方案，请直接删除该输入方案。"))

    /// Runs one roster change; `busy` is the only gate (the engine lease and the store's compare-and-set
    /// cover everything else). Conflicts throw, failures propagate unchanged and publish nothing.
    private func rosterTransaction<T>(_ progress: String, _ body: () async throws -> T) async throws -> T {
        guard !busy else { throw UserKeyboardPublicationError.busy }
        busy = true
        defer {
            busy = false
            message = nil
        }
        message = progress
        return try await body()
    }

    struct ManagedPatchRepublishResult: Sendable {
        let installed: InstalledRecipe?
        let republishError: (any Error)?
    }

    /// Runs a managed recipe patch AND republishes active keyboards under a single `busy` lock
    /// and a single Rime deploy: passes the current roster's `CompanionTask` list directly into
    /// `verifyRecipeDeployment` so `publishRoster` reuses the freshly compiled build with zero
    /// second 67 MB redeploy, and publishes with `preservingSelection: true` so switching layouts
    /// in the keyboard extension mid-deploy does not cause spurious CAS failures.
    func applyManagedPatchAndRepublishIfCurrent<Change: Sendable>(
        packageID: String,
        message busyMessage: String,
        plan: @escaping @Sendable (ManagedPatchContext) throws -> ManagedPatchPlan<Change>?,
        verify: @escaping @Sendable (RimeEngine, [String], RecipeDeployment, Change) throws -> Void
    ) async throws -> ManagedPatchRepublishResult {
        guard !busy, !KeyboardSelectionCenter.shared.isBusy else { throw UserKeyboardPublicationError.busy }
        busy = true
        message = busyMessage
        defer {
            busy = false
            message = nil
        }
        let viewedBefore = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot()
        let requestedAdapters: [CompanionTask]?
        if let viewedBefore, viewedBefore.isCurrent, !viewedBefore.roster.isEmpty {
            let layouts = LayoutManager.shared.registry
            let folds: @Sendable (PublishedKeyboard) -> [KeyboardLayoutKind: CompactFold?] = {
                KeyboardController.drawnFolds(in: layouts, layout: $0.layout, board: $0.board)
            }
            requestedAdapters = PublishedKeyboard.companionTasks(for: viewedBefore.roster, folds: folds)
        } else {
            requestedAdapters = nil
        }

        let patchResult = try await installManagedPatchUnlocked(
            packageID: packageID,
            requestedAdapters: requestedAdapters,
            plan: plan,
            verify: verify
        )
        guard let installed = patchResult.installed else {
            return ManagedPatchRepublishResult(installed: nil, republishError: nil)
        }
        await refresh()
        do {
            try await republishViewedRoster(packageID: packageID)
            return ManagedPatchRepublishResult(installed: installed, republishError: nil)
        } catch {
            return ManagedPatchRepublishResult(installed: installed, republishError: error)
        }
    }

    /// Republishes the active keyboard for `packageID` (without re-deploying when build is reusable)
    /// under the `busy` lock with `preservingSelection: true`.
    func republishCurrentKeyboardsIfActive(packageID: String, message busyMessage: String) async throws {
        try await rosterTransaction(busyMessage) {
            try await republishViewedRoster(packageID: packageID)
        }
    }

    /// Republishes the keyboards currently in use for `packageID`, keeping the selection. The
    /// caller holds the `busy` lock.
    private func republishViewedRoster(packageID: String) async throws {
        let viewed = try await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot()
        guard viewed.isCurrent, !viewed.roster.isEmpty else { return }
        try await publishRoster(
            packageID: packageID,
            roster: viewed.roster,
            selection: viewed.activation?.selectedKeyboard,
            prepare: true,
            added: nil,
            baseline: viewed.activation.map { .publication($0) } ?? .absent,
            preservingSelection: true
        )
    }

    /// The one publish path for add, remove and replace. `prepare` regenerates the compact adapters
    /// for `roster`, whose deployment proves every requested pair; a pair published without that
    /// (`added`, 26-key) is checked against the installed resources instead.
    private func publishRoster(
        packageID: String, roster requested: [PublishedKeyboard], selection requestedSelection: PublishedKeyboard?,
        prepare: Bool, added: PublishedKeyboard?,
        baseline: KeyboardRecipeStore.PublishBaseline, preservingSelection: Bool = false,
        refused: RefusedKeyboards? = nil
    ) async throws {
        var plan = (roster: requested, selection: requestedSelection)
        let installed = try await activeRecipe(packageID: packageID)
        let opens = try await KeyboardResourceReadQueue.async {
            KeyboardRecipeStore.builtByCurrentEngine(installed.userDataURL.appendingPathComponent("build"))
        }
        // A scheme installed before an app update is deployed again when it is switched to.
        if prepare || !opens {
            try await prepareCompactKeyboards(
                packageID: packageID, requested: requested,
                packageName: installedPackages.first { $0.id == packageID }?.name, announce: prepare,
                refused: refused)
            if let dropped = refused?.keyboards, !dropped.isEmpty {
                guard
                    let kept = PublishedKeyboard.withoutRefused(
                        roster: requested, selection: requestedSelection, refused: dropped)
                else {
                    throw UserKeyboardPublicationError.unavailable(
                        UserTerminology.layoutUnavailableReason(dropped[0].layout))
                }
                plan = kept
            }
        }
        let roster = plan.roster
        let selection = plan.selection
        let resources = try await keyboardResources(packageID: packageID)
        if !prepare, let added {
            guard resources.schemas.contains(where: { $0.id == added.schemaID }) else {
                throw UserKeyboardPublicationError.unavailable(String(localized: "此输入方案已变更，请重新选择。"))
            }
            guard
                resources.availableCombinations.contains(where: {
                    $0.schemaID == added.schemaID && $0.layout == added.layout
                })
            else {
                throw UserKeyboardPublicationError.unavailable(UserTerminology.layoutUnavailableReason(added.layout))
            }
        }
        let generated = roster.compactMap {
            HostLayoutAvailability.generatedDefinition(
                layoutID: $0.board ?? "", schemaID: $0.schemaID, descriptors: resources.schemas)
        }
        guard await LayoutManager.shared.installGenerated(generated) else {
            throw UserKeyboardPublicationError.unavailable(String(localized: "没能添加这个内置布局，请重试。"))
        }
        let active = try await activeRecipe(packageID: packageID)
        try await EngineOwnershipCoordinator.shared.withExclusive {
            try await EngineOpQueue.async {
                try KeyboardRecipeStore.publish(
                    resources: active.resourceURL,
                    compiledBuild: active.userDataURL.appendingPathComponent("build"),
                    revision: active.installation.revision, kind: .userScheme,
                    dictionaryName: resources.name,
                    packageID: packageID, schemas: resources.schemas,
                    selectedSchemaID: selection?.schemaID, layout: selection?.layout, board: selection?.board,
                    bindings: resources.layoutEntries, publishedKeyboards: roster,
                    preservingSelection: preservingSelection, baseline: baseline)
            }
        }
        selectionRevision = UUID()
    }

    /// Narrow transaction bound to one source, used by the dictionary import flow.
    func userKeyboardTransaction(packageID: String) -> any UserKeyboardPublicationTransaction {
        SchemeKeyboardPublicationTransaction(center: self, packageID: packageID)
    }

    /// Current published keyboards for a source (transaction read; no UI state).
    func publishedKeyboards(packageID: String) async throws -> [PublishedKeyboard] {
        // Read the roster of the source itself by source identity: the current source uses the record directly, other sources use their persisted
        // cross-source roster. A read failure is not silently treated as "no keyboards" (throws; the caller keeps the old roster).
        let shared = try await AppliedSelectionLoader.loadActivation()
        return try await resolvedRosterForTargetSource(shared, packageID: packageID)
    }

    private func loadSharedActivation() async throws -> KeyboardRecipeStore.Activation? {
        do { return try await AppliedSelectionLoader.loadWriteBaseline() } catch {
            throw KeyboardRecipeStore.StoreError(
                message: String(localized: "共享选择读取失败：\(error.localizedDescription)"))
        }
    }

    private static func sameSource(
        _ activation: KeyboardRecipeStore.Activation?,
        packageID: String
    ) -> Bool {
        guard let activation else { return false }
        return activation.kind == .userScheme && activation.packageID == packageID
    }

    /// The target source's structured roster key (same kind as used when `performAddKeyboard` publishes).
    /// Cross-source keyboard rosters are persisted under this key.
    nonisolated static func rosterKey(packageID: String) -> String? {
        KeyboardRecipeStore.rosterKey(kind: .userScheme, packageID: packageID)
    }

    /// The target source's full keyboard roster from its last successful publication (authoritative baseline).
    ///
    /// - If the shared record belongs to that source, the record's flat roster is its roster;
    /// - if the record belongs to another source, use that source's own roster in the record (`keyboardsBySource`),
    ///   never the current source's roster as baseline, and never an empty set merely because the source differs;
    /// - if the record has no entry for that source (first publication), an empty roster:
    ///   the install of this source re-enumerates (compact layouts regenerate and validate / 26-key uses the default layout), never guessing.
    func resolvedRosterForTargetSource(
        _ shared: KeyboardRecipeStore.Activation?,
        packageID: String
    ) async throws -> [PublishedKeyboard] {
        guard let shared else { return [] }
        if Self.sameSource(shared, packageID: packageID) { return shared.keyboards }
        guard let key = Self.rosterKey(packageID: packageID),
            let stored = shared.keyboardsBySource?[key]
        else { return [] }
        return stored
    }

    private func activeRecipe(packageID: String) async throws -> ActiveRecipe {
        // Publication must observe the committed marker, even before the source list refreshes.
        if PublishedKeyboardSourceKey.validPackageID(packageID),
            let active = try await manager(packageID).activeInstallation()
        {
            return active
        }
        throw UserKeyboardPublicationError.sourceNotInstalled
    }

    /// Candidate keyboards that can be added for the current source (input method x layout): 26-key is directly available; compact layouts (14 / 9)
    /// are listed only when the source is structurally adaptable and the physical alphabet can fold. Used by the "add keyboard" UI;
    /// the list holds candidates to try adding, and an add failure is reported as such, never pretending to be usable here.
    func addableKeyboards(packageID: String) async throws -> [PublishedKeyboard] {
        let revision = installedPackages.first { $0.id == packageID }?.active.installation.revision
        let result = try await readAddableKeyboards(packageID: packageID)
        if let revision { addableKeyboardsCache[packageID] = (revision, result) }
        return result
    }

    /// The last list read for this package, valid only for the revision it was read for. Pages seed their
    /// layout names from it so rows open complete instead of growing a line when the read returns.
    func cachedAddableKeyboards(for package: InstalledPackage) -> [PublishedKeyboard]? {
        guard let cached = addableKeyboardsCache[package.id], cached.revision == package.active.installation.revision
        else { return nil }
        return cached.keyboards
    }

    private func readAddableKeyboards(packageID: String) async throws -> [PublishedKeyboard] {
        let resources = try await keyboardResources(packageID: packageID)
        return try await KeyboardResourceReadQueue.async {
            let build = resources.prebuiltDirectory ?? resources.userDirectory.appendingPathComponent("build")
            let auxiliarySchemaIDs = Set(resources.englishCandidateRoutes.map(\.candidateSchemaID))
            let enabled =
                (resources.schemas.isEmpty
                ? Array(Set(resources.layoutEntries.map(\.schemaID))).sorted()
                : resources.schemas.map(\.id)).filter { !auxiliarySchemaIDs.contains($0) }
            // Native layouts and explicit author bindings remain usable even when
            // the schema cannot safely generate an automatic compact adapter.
            var result = resources.availableCombinations.map {
                PublishedKeyboard(schemaID: $0.schemaID, layout: $0.layout)
            }
            for source in enabled {
                guard
                    let compiled = try? Data(
                        contentsOf: InstalledPackageLayout.compiledSchemaURL(build: build, id: source)),
                    case .adaptable = (try? CompactSchemaAdapter.adaptability(compiled: compiled, sourceID: source))
                        ?? .unsupported("")
                else { continue }
                let alphabet = resources.schemas.first { $0.id == source }?.alphabet
                if resources.schemas.first(where: { $0.id == source })?.profile?.allowsFolding == false { continue }
                // The shared family rule gates the folded shapes too: a known family never offers
                // 14 / 18 / 9 even when the source is structurally adaptable.
                let family = InputLayoutPolicy.family(schemaID: source, alphabet: alphabet ?? "")
                for layout in KeyboardLayoutKind.allCases where layout.requiresSpellingDisplay {
                    guard InputLayoutPolicy.allows(kind: layout, family: family) else { continue }
                    let foldable =
                        layout.compactFold.flatMap { fold in
                            (alphabet.flatMap { $0.isEmpty ? nil : $0 }).map {
                                CompactSchemaAdapter.physicalFold(sourceAlphabet: $0, fold: fold) != nil
                            }
                        } ?? false
                    guard foldable else { continue }
                    let keyboard = PublishedKeyboard(schemaID: source, layout: layout)
                    if !result.contains(keyboard) { result.append(keyboard) }
                }
            }
            return result
        }
    }

    func installedKeyboardIdentity(packageID: String) async throws -> (revision: String, generation: String) {
        let active = try await activeRecipe(packageID: packageID)
        return (active.installation.revision, active.installation.generation)
    }

    func keyboardResources(packageID: String) async throws -> KeyboardResourceSet {
        if let set = try await tryResources(packageID: packageID) { return set }
        throw RecipeInstallError.deployment(String(localized: "未找到已安装方案"))
    }
}
