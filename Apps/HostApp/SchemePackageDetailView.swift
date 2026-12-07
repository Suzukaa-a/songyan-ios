import Foundation
import KeyboardCore
import PackageManager
import SwiftUI
import UniformTypeIdentifiers

/// Scheme detail: detail page for a generic imported scheme.
///
/// - Status: in use / not applied; when an old app and a new install coexist, each is shown separately.
/// - Use: a scheme that is not in use offers 「使用这个输入方案」, which switches the keyboard to it with the keyboards
///   remembered for it; one in use links to 我的键盘, the single page that edits the keyboards.
/// - Input methods: a read-only list with the layouts each one supports and which one is in use.
/// - Update: a link or Rime source updates in one action from the same source; a local-file install picks an update file.
/// - Companion configuration: reads the install's workspace to reselect configuration (`installedPackageID`).
///
/// **Layering**: internal identifiers (schema ID, raw errors, implementation terms such as association / resource management / Rime source)
/// show only under developer options. The normal flow shows only "input method / keyboard layout / scheme".
struct SchemePackageDetailView: View {
    @ObservedObject private var center = SchemeImportCenter.shared
    @ObservedObject private var selectionCenter = KeyboardSelectionCenter.shared
    @Environment(\.dismiss) private var dismiss
    /// Schema IDs, resource management and Rime source text appear only when developer options are on.
    @AppStorage(HostAppKeys.developerOptionsEnabled) private var developerOptions = false
    let packageID: String

    @State private var operationError: String?
    @State private var selectedKind: KeyboardRecipeStore.ResourceKind?
    @State private var selectedPackageID: String?
    @State private var selectedRevision: String?
    @State private var confirmsDeletion = false
    /// Addable "input method x keyboard layout" pairs (same source as "My keyboards").
    @State private var addableKeyboards: Set<PublishedKeyboard> = []
    /// The keyboards added for this package and the publication they were read from.
    @State private var viewedKeyboards: UserKeyboardPublicationView?
    @State private var addingKeyboard = false
    @State private var addFailure: String?
    /// Raw delete/operation error: shown only under developer options (the normal flow gets user-facing text only).
    @State private var rawOperationError: String?
    /// The real stage classification of a failure (the failure page describes the status from it; never claims "unchanged" across the board).
    @State private var operationFailureState: OperationFailureState?
    /// Immutable snapshot of the shared publish selection (read on the read queue; `body` derives pure values only and never touches disk).
    @State private var selectionSnapshot = AppliedSelectionSnapshot.none
    @State private var selectionReadable = false
    /// One-action update state; progress comes from the shared download service.
    @ObservedObject private var downloadService = SchemeURLDownloadService.shared
    @State private var updating = false
    @State private var updateNotice: String?
    @State private var updateFailure: String?
    /// Cancelled with the attempt so a late outcome is not reported on this page.
    @State private var updateTask: Task<Void, Never>?
    @StateObject private var switcher = InputSchemeSwitch()

    init(packageID: String) {
        self.packageID = packageID
        // Start from what the home screen already read, so the status, the input method order and the layout
        // lines are right on the first frame instead of changing when the reads below return.
        if let snapshot = KeyboardSelectionCenter.shared.lastReadSnapshot {
            _selectionSnapshot = State(initialValue: snapshot)
            _selectionReadable = State(initialValue: true)
            _selectedKind = State(
                initialValue: snapshot.recipeEnabled
                    ? KeyboardRecipeStore.ResourceKind(rawValue: snapshot.resourceKind) : nil)
            _selectedPackageID = State(initialValue: snapshot.packageID)
            _selectedRevision = State(initialValue: snapshot.revision)
        }
        if let package = SchemeImportCenter.shared.installedPackages.first(where: { $0.id == packageID }),
            let cached = SchemeImportCenter.shared.cachedAddableKeyboards(for: package)
        {
            _addableKeyboards = State(initialValue: Set(cached))
        }
    }

    private var item: SchemeImportCenter.InstalledPackage? {
        center.installedPackages.first { $0.id == packageID }
    }

    var body: some View {
        List {
            if let item {
                statusSection(item)
                PackageLearningOfferSection(center: center, packageID: packageID)
                Section {
                    NavigationLink(String(localized: "试打")) {
                        PackageSourceTryView(
                            packageID: packageID, name: item.name,
                            inUse: isCurrentlyInUse)
                    }
                }
                schemaSection(item)
                let isSongyanPinyin = SongyanPinyinScheme.isSongyanPinyin(schemaIDs: item.schemas.map(\.id))
                if isSongyanPinyin {
                    Section(String(localized: "松烟拼音")) {
                        NavigationLink {
                            SongyanPinyinSettingsView(packageID: packageID)
                        } label: {
                            Label(String(localized: "松烟拼音设置"), systemImage: "slider.horizontal.3")
                        }
                    }
                } else {
                    Section {
                        NavigationLink {
                            GrammarModelManagementView(packageID: packageID)
                        } label: {
                            Label(UserTerminology.grammarModel, systemImage: "brain")
                        }
                    }
                }
                // The built-in scheme comes with the app: it is updated with the app and cannot be deleted.
                if !isBuiltin {
                    sourceSection(item)
                    // Companion configuration (rime-install recipe steps/parameters) targets scheme authors: shown only when developer options are on.
                    if developerOptions { configurationSection }
                    managementSection()
                }
            } else if center.dependencyPackages.contains(where: { $0.id == packageID }) {
                Section {
                    Text(UserTerminology.dependencyPackage)
                }
                managementSection()
            } else if center.damagedPackages.contains(where: { $0.id == packageID }) {
                Section(String(localized: "状态")) {
                    Label(String(localized: "已损坏"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text("无法读取该方案，你可以删除后重新导入。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                managementSection()
            } else {
                Text("未找到输入方案。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let operationError {
                Section {
                    failureRow(String(localized: "操作未完成"), detail: operationError)
                }
            }
        }
        .navigationTitle(
            item?.name ?? center.dependencyPackages.first(where: { $0.id == packageID })?.name
                ?? center.damagedPackages.first(where: { $0.id == packageID })?.name
                ?? UserTerminology.inputScheme
        )
        .navigationBarTitleDisplayMode(.inline)
        // Structured: selection reads are driven by refreshTick; the old task is cancelled and rerun. The main thread never reads disk.
        .task(id: refreshTick) {
            // On entering scheme detail (management path), first settle any previously interrupted deletion.
            await center.recoverInterruptedDeletions()
            await center.refresh()
            addableKeyboards = Set((try? await center.addableKeyboards(packageID: packageID)) ?? [])
            viewedKeyboards = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot()
            await reloadSelection()
        }
        .onChange(of: center.selectionRevision) { _, _ in refreshTick &+= 1 }
        .onChange(of: selectionCenter.applicationPhase) { _, _ in refreshTick &+= 1 }
        .onChange(of: center.error) { _, error in
            // Raw errors go only to developer detail; the normal flow gets user-facing text (the cause is given nearby by the delete failure path).
            if let error {
                rawOperationError = error
                // `center.error` is already user-facing text (`fail` maps it uniformly); show the specific cause as is.
                operationError = error
                operationFailureState = center.failureState ?? .unknown
            }
        }
        .confirmationDialog(String(localized: "删除输入方案？"), isPresented: $confirmsDeletion, titleVisibility: .visible) {
            Button(String(localized: "删除"), role: .destructive) { deletePackage() }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(deletionScopeMessage)
        }
    }

    /// Deletion scope note: states what is and is not deleted, without internal terms.
    private var deletionScopeMessage: String {
        String(localized: "将删除这个输入方案。已学习的词会保留，重新导入后可继续使用。")
    }

    /// Deletion after second confirmation: on success return to the list (the row is gone); on failure show a clear, retryable notice.
    private func deletePackage() {
        operationError = nil
        rawOperationError = nil
        operationFailureState = nil
        Task {
            do {
                try await center.deleteInstalledPackage(packageID: packageID)
                // Success: state is consistent; clear failure traces before leaving (the row is already removed from the list).
                operationError = nil
                rawOperationError = nil
                operationFailureState = nil
                dismiss()
            } catch {
                rawOperationError = error.localizedDescription
                operationError = deletionFailureMessage(error)
                // The real stage comes from the Host (`SchemePackageDeletion.Failure` carries its own classification; everything else is uncommitted).
                operationFailureState = center.failureState ?? .unknown
            }
        }
    }

    /// Plain-language notice for a failed deletion: uses only user-facing reasons and exposes no raw error or prefix.
    /// Raw errors are visible only under developer options (technical detail of `failureRow`).
    private func deletionFailureMessage(_ error: Error) -> String {
        // "In use" shares one rule between the deletion policy and the detail page; use its user-facing text directly.
        if let recipeError = error as? RecipeInstallError,
            case .invalidResource(let detail) = recipeError
        {
            return detail
        }
        if let packageError = error as? SchemePackageDeletion.Failure {
            return packageError.userFacingDescription
        }
        return String(localized: "删除失败，请重试。")
    }

    /// The delete entry belongs to a specific install: an install in use gets no vague failure, only an inline note to switch first.
    ///
    /// The normal user surface shows only "in use" and "delete"; implementation terms such as resource management / Rime source
    /// appear only when developer options are on (gated as a whole block, not a text ternary).
    @ViewBuilder
    private func managementSection() -> some View {
        if center.damagedPackages.contains(where: { $0.id == packageID }) {
            Section(UserTerminology.inputScheme) { deletionRow }
        } else if developerOptions {
            Section {
                deletionRow
                NavigationLink(String(localized: "从 Rime 来源更新")) { RimeSourceInstallView(updatingPackageID: packageID) }
            } header: {
                Text("资源管理")
            }
        } else {
            Section {
                deletionRow
            } header: {
                Text(UserTerminology.inputScheme)
            }
        }
    }

    @ViewBuilder
    private var deletionRow: some View {
        if !selectionReadable {
            Label(
                operationError == nil ? String(localized: "正在读取…") : String(localized: "暂时无法读取状态，请稍后再试。"),
                systemImage: operationError == nil ? "hourglass" : "exclamationmark.triangle"
            )
            .font(.footnote).foregroundStyle(.orange)
        } else if isCurrentlyInUse {
            Label(String(localized: "正在使用的方案无法删除"), systemImage: "lock")
                .font(.footnote).foregroundStyle(.secondary)
            // Even the only scheme is not a dead end: after stopping use the keyboard returns to the built-in offline base pinyin, and deletion can follow.
            Button(String(localized: "停止使用")) { selectionCenter.switchToBuiltin() }
                .disabled(center.busy || selectionCenter.isBusy)
            Text("停止使用后，键盘将改用\(ProductionInputAvailability.fallbackInputMethodName)。")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Button(String(localized: "删除输入方案"), role: .destructive) { confirmsDeletion = true }
                .disabled(center.busy)
        }
    }

    private var isBuiltin: Bool { packageID == ProductionInputAvailability.builtinPackageID }

    /// The input method the keyboard uses from this scheme (the built-in one also as the fallback); nil before the selection is read.
    private var currentSchemaID: String? {
        selectionReadable ? center.currentSchemaID(packageID: packageID, snapshot: selectionSnapshot) : nil
    }

    private var isCurrentlyInUse: Bool { currentSchemaID != nil }

    /// The fallback publishes nothing, so it is always the installed version.
    private func revisionIsCurrent(_ item: SchemeImportCenter.InstalledPackage) -> Bool {
        selectedKind == nil || selectedRevision == item.active.installation.revision
    }

    @State private var refreshTick = 0

    /// Structured selection read (latest-wins): activation completes on the read queue; the main thread only applies pure values.
    private func reloadSelection() async {
        let result = await AppliedSelectionLoader.load()
        guard let snapshot = result.snapshot else {
            selectionReadable = false
            selectionSnapshot = .none
            selectedKind = nil
            selectedPackageID = nil
            selectedRevision = nil
            operationError = result.error ?? UserTerminology.readFailureWithRetry
            return
        }
        selectionReadable = true
        if operationError == UserTerminology.readFailureWithRetry
            || operationError == AppliedSelectionLoader.missingGroupMessage
        {
            operationError = nil
        }
        selectionSnapshot = snapshot
        selectedKind =
            snapshot.recipeEnabled
            ? KeyboardRecipeStore.ResourceKind(rawValue: snapshot.resourceKind) : nil
        selectedPackageID = snapshot.packageID
        selectedRevision = snapshot.revision
    }

    // MARK: - Status

    private func statusSection(_ item: SchemeImportCenter.InstalledPackage) -> some View {
        Section(String(localized: "状态")) {
            if !selectionReadable && operationError == nil {
                // The first read has not finished: show loading instead of flashing a read failure.
                Label(String(localized: "正在读取…"), systemImage: "hourglass")
                    .foregroundStyle(.secondary)
            } else if !selectionReadable {
                Text("暂时无法读取状态")
                    .foregroundStyle(.orange)
            } else if isCurrentlyInUse {
                let current = revisionIsCurrent(item)
                Text(
                    current
                        ? UserTerminology.statusInUse : "\(UserTerminology.statusInUse) · " + String(localized: "有新版本"))
                if !current {
                    UseInputSchemeRows(
                        switcher: switcher, packageID: packageID, title: UserTerminology.startUsingNewVersion,
                        disabled: center.busy || selectionCenter.isBusy)
                }
                NavigationLink(UserTerminology.userKeyboard) {
                    UserKeyboardManagementView(
                        source: selectionSnapshot.recipeEnabled
                            ? .active : .package(ProductionInputAvailability.builtinPackageID))
                }
            } else {
                Text(UserTerminology.statusNotApplied)
                UseInputSchemeRows(
                    switcher: switcher, packageID: packageID, title: UserTerminology.useThisInputScheme,
                    disabled: center.busy || selectionCenter.isBusy, offersKeyboards: true)
            }
            if developerOptions {
                LabeledRow(
                    label: String(localized: "版本"), value: String(item.active.installation.revision.prefix(12)) + "…")
            }
            if !isBuiltin {
                LabeledRow(
                    label: String(localized: "安装时间"),
                    value: item.active.installation.activatedAt.formatted(date: .abbreviated, time: .omitted))
            }
        }
    }

    // MARK: - Input methods (read-only; choices are made in 我的键盘)

    private func schemaSection(_ item: SchemeImportCenter.InstalledPackage) -> some View {
        Section {
            ForEach(item.skippedSchemas, id: \.id) { skipped in
                Label(skipped.notice, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            // The input method in use is listed first; the rest keep source order.
            let current = currentSchemaID
            ForEach(item.schemas.filter { $0.id == current } + item.schemas.filter { $0.id != current }) { schema in
                schemaRow(item, schema)
            }
            if let addFailure {
                Label(addFailure, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if !item.sourceSchemas.isEmpty, developerOptions {
                DisclosureGroup(String(localized: "未启用（\(item.sourceSchemas.count)）")) {
                    ForEach(item.sourceSchemas, id: \.self) { id in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(id).font(.body.monospaced())
                            Text("这个输入方式未启用，无法试打或使用。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        } header: {
            Text(UserTerminology.inputMethod)
        }
    }

    private func schemaRow(
        _ item: SchemeImportCenter.InstalledPackage,
        _ schema: KeyboardSchemaDescriptor
    ) -> some View {
        // Same criterion as "My keyboards": a static association is available, or the engine can generate a 14 / 9-key adapter for this input method.
        let layouts = KeyboardLayoutKind.allCases.filter {
            center.incompatibilityReason(packageID: packageID, schemaID: schema.id, layout: $0) == nil
                || addableKeyboards.contains(PublishedKeyboard(schemaID: schema.id, layout: $0))
        }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                // Normal flow: without a structured human name use the generic "input method"; never pass a raw schema ID off as text.
                // Developer mode: show the real name and internal ID for diagnosis.
                Text(displayName(item, schema))
                    .font(.body)
                // Named the way the scheme list names them, so a zhuyin scheme reads 注音 41 键, not the 26-key shape.
                let names = HostLayoutAvailability.keyboardNames(
                    for: layouts.map { PublishedKeyboard(schemaID: schema.id, layout: $0) },
                    descriptors: item.schemas, in: LayoutManager.shared.registry)
                // What this input method has as keyboards; before any are added, what it could be given.
                let own = (viewedKeyboards?.roster ?? []).filter { $0.schemaID == schema.id }
                let ownNames = own.map {
                    HostLayoutAvailability.choiceTitle($0, descriptors: item.schemas, in: LayoutManager.shared.registry)
                }
                if let line = UserTerminology.keyboardLayoutLine(own.isEmpty ? names : ownNames) {
                    Text(line)
                        .font(.caption).foregroundStyle(.secondary)
                }
                addKeyboardMenu(item, schema)
                if developerOptions {
                    Text(schema.id)
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if schema.id == currentSchemaID {
                Text(UserTerminology.statusInUse)
                    .font(.footnote)
                    .foregroundStyle(.green)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// 添加键盘: the layouts this input method could still be given, each added with the keyboards it has.
    @ViewBuilder
    private func addKeyboardMenu(
        _ item: SchemeImportCenter.InstalledPackage, _ schema: KeyboardSchemaDescriptor
    ) -> some View {
        let registry = LayoutManager.shared.registry
        let added = Set((viewedKeyboards?.roster ?? []).map(\.id))
        let options = HostLayoutAvailability.applicableLayouts(
            schemaID: schema.id, shapes: addableKeyboards.filter { $0.schemaID == schema.id }.map(\.layout),
            descriptors: item.schemas, in: registry
        ).map { PublishedKeyboard(schemaID: schema.id, layout: $0.shape, board: $0.layoutID) }
            .filter { !added.contains($0.id) }
        if !options.isEmpty, viewedKeyboards != nil {
            Menu {
                ForEach(options) { keyboard in
                    Button(HostLayoutAvailability.choiceTitle(keyboard, descriptors: item.schemas, in: registry)) {
                        addKeyboard(keyboard)
                    }
                }
            } label: {
                Text("添加键盘").font(.caption)
            }
            .disabled(center.busy || addingKeyboard)
        }
    }

    private func addKeyboard(_ keyboard: PublishedKeyboard) {
        guard let viewed = viewedKeyboards, !addingKeyboard else { return }
        addingKeyboard = true
        addFailure = nil
        Task { @MainActor in
            defer { addingKeyboard = false }
            do {
                _ = try await center.performReplaceKeyboards(
                    packageID: packageID, requested: viewed.roster + [keyboard],
                    viewedActivation: viewed.activation, viewedRoster: viewed.roster,
                    viewedSourceKey: viewed.sourceKey)
            } catch {
                addFailure = UserTerminology.userKeyboardFailureMessage(
                    error, fallback: String(localized: "无法确认结果，请重新读取后重试。"))
            }
            viewedKeyboards = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot()
            refreshTick &+= 1
        }
    }

    /// Human-readable name of an input method.
    /// - Normal flow: structured name only; falls back to the generic "input method" when missing, never the raw ID.
    /// - Developer mode: keeps the real name; shows the raw ID when missing (the ID is visible anyway).
    private func displayName(
        _ item: SchemeImportCenter.InstalledPackage,
        _ schema: KeyboardSchemaDescriptor
    ) -> String {
        if developerOptions {
            return schema.name.isEmpty ? schema.id : schema.name
        }
        return UserTerminology.inputMethodName(schemaID: schema.id, schemas: item.schemas)
            ?? (schema.name.isEmpty ? UserTerminology.inputMethod : schema.name)
    }

    // MARK: - Source and update

    /// Updating is not a separate feature: a scheme remembers where it came from, so one tap
    /// downloads and installs the current version from that same place. A scheme imported from a
    /// local file has no address to fetch from — importing the same scheme again replaces it.
    private func sourceSection(_ item: SchemeImportCenter.InstalledPackage) -> some View {
        Section {
            if let sourceURL = item.sourceURL {
                LabeledRow(label: String(localized: "来自"), value: sourceURL.host ?? String(localized: "下载链接"))
                if developerOptions {
                    Text(sourceURL.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                Button {
                    startUpdate(address: sourceURL.absoluteString)
                } label: {
                    Label(String(localized: "更新"), systemImage: "arrow.down.circle")
                }
                .disabled(center.busy || updating)
            } else if let target = SchemeImportCenter.recordedSourceTarget(packageID: packageID) {
                Button {
                    startSourceUpdate(target)
                } label: {
                    Label(String(localized: "更新"), systemImage: "arrow.down.circle")
                }
                .disabled(center.busy || updating)
                if developerOptions {
                    Text(target)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
            } else {
                LabeledRow(label: String(localized: "来自"), value: String(localized: "本机文件"))
            }
            if updating {
                ProgressView {
                    Text(
                        downloadService.isDownloading
                            ? String(localized: "正在下载…") : (center.message ?? String(localized: "正在更新…")))
                }
                if let progress = downloadService.progress, progress.downloadedBytes > 0 {
                    Text("已下载 \(HostStorePaths.fileSizeText(progress.downloadedBytes))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button(String(localized: "取消")) { cancelUpdate() }
            } else if let updateFailure {
                Label(updateFailure, systemImage: "xmark.octagon")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if let updateNotice {
                Label(updateNotice, systemImage: "checkmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.green)
            }
        } header: {
            Text("更新")
        } footer: {
            // No recorded address to fetch from: re-importing the same scheme replaces it.
            if item.sourceURL == nil, SchemeImportCenter.recordedSourceTarget(packageID: packageID) == nil {
                Text("想换新版本，重新导入同一个输入方案即可。")
            }
        }
    }

    // MARK: - One-action update

    /// Download, install, and keep the keyboard on this scheme when it is the one in use.
    private func startUpdate(address: String) {
        guard !center.busy, !updating else { return }
        updateNotice = nil
        updateFailure = nil
        if let invalid = SchemeURLDownloadService.preflight(address) {
            updateFailure = invalid.errorDescription
            return
        }
        updating = true
        updateTask = Task {
            let outcome = await center.updateInstalledPackage(packageID: packageID, address: address)
            updating = false
            guard !Task.isCancelled else { return }
            reportUpdate(outcome)
        }
    }

    private func startSourceUpdate(_ target: String) {
        guard !center.busy, !updating else { return }
        updateNotice = nil
        updateFailure = nil
        updating = true
        updateTask = Task {
            let outcome = await center.updateInstalledRimeSource(packageID: packageID, target: target)
            updating = false
            guard !Task.isCancelled else { return }
            reportUpdate(outcome)
        }
    }

    /// Cancels only this page's update attempt, never another page's download or source step.
    private func cancelUpdate() {
        center.cancelUpdateTarget()
        updateTask?.cancel()
        updateTask = nil
        updateFailure = nil
        updateNotice = nil
    }

    private func reportUpdate(_ outcome: SchemeImportCenter.SchemeUpdateOutcome) {
        switch outcome {
        case .applied:
            updateNotice = String(localized: "已更新，键盘已使用新版本。")
        case .installedOnly:
            updateNotice = center.userNotice ?? String(localized: "方案已更新，但键盘仍在使用旧版本。")
        case .busy:
            updateFailure = center.error
        case .unchanged:
            // Failed (show why) or already current.
            updateFailure = center.error
            updateNotice = center.error == nil ? center.userNotice : nil
        }
    }

    // MARK: - Companion configuration

    private var configurationSection: some View {
        Section {
            NavigationLink {
                SchemePackageImportView(installedPackageID: packageID)
            } label: {
                Label(String(localized: "方案选项"), systemImage: "doc.badge.gearshape")
            }
        } footer: {
            Text("修改选项后需要更新。")
        }
    }

    private func failureRow(_ title: String, detail message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red).font(.subheadline.bold())
            Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            // Real stage: states what this operation changed and did not change (plain text, no internal terms).
            if let state = operationFailureState {
                Text(state.stateLine).font(.caption).foregroundStyle(.secondary)
                if let nextStep = state.nextStep {
                    Text(nextStep).font(.caption).foregroundStyle(.secondary)
                }
            }
            // Raw errors (which may contain internal paths/terms) expand only under developer options.
            if developerOptions, let rawOperationError, rawOperationError != message {
                Text(rawOperationError)
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
    }
}

/// One keyboard the install picker offers: an input method on one layout.
struct KeyboardChoice: Identifiable, Equatable {
    let keyboard: PublishedKeyboard
    let title: String
    let missingCodes: [String]
    var id: String { keyboard.id }
}

/// The keyboards one input method of a package could be given.
struct KeyboardChoiceGroup: Identifiable, Equatable {
    let id: String
    let name: String
    let choices: [KeyboardChoice]
    /// Its speller could not be read, so some of its codes may be missing from every layout.
    let unknownCodes: Bool
}

/// One attempt to switch the keyboard to an input scheme: progress, the failure text, and which scheme
/// it last switched to (the install result card shows that before the shared selection is read again).
/// For a package nobody chose keyboards for yet it also holds the picker: every layout each of its input
/// methods could have, with the first one of each ticked.
@MainActor
final class InputSchemeSwitch: ObservableObject {
    enum Phase: Equatable {
        case idle, working
        case done(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var groups: [KeyboardChoiceGroup] = []
    @Published var checked: Set<String> = []
    /// Keyboards the engine could not make on the last use; they were left out.
    @Published private(set) var refused: [KeyboardChoice] = []

    var isWorking: Bool { phase == .working }

    /// The ticked keyboards in the order the picker lists them.
    var chosen: [KeyboardChoice] { groups.flatMap(\.choices).filter { checked.contains($0.id) } }

    /// Whether the ticked keyboards need engine data made for them first.
    var needsPreparation: Bool { chosen.contains { $0.keyboard.needsGeneratedAdapter } }

    /// Reads what the package could offer. Nothing is offered once it has keyboards of its own.
    func loadChoices(packageID: String, center: SchemeImportCenter = .shared) async {
        guard let viewed = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot(),
            viewed.roster.isEmpty, let resources = try? await center.keyboardResources(packageID: packageID)
        else {
            groups = []
            return
        }
        let addable = (try? await center.addableKeyboards(packageID: packageID)) ?? []
        let registry = LayoutManager.shared.registry
        var result: [KeyboardChoiceGroup] = []
        for schema in resources.inputSchemeChoices {
            let applicable = HostLayoutAvailability.applicableLayouts(
                schemaID: schema.id, shapes: addable.filter { $0.schemaID == schema.id }.map(\.layout),
                descriptors: resources.schemas, in: registry)
            let choices = applicable.map { layout in
                let keyboard = PublishedKeyboard(schemaID: schema.id, layout: layout.shape, board: layout.layoutID)
                return KeyboardChoice(
                    keyboard: keyboard,
                    title: HostLayoutAvailability.choiceTitle(
                        keyboard, descriptors: resources.schemas, in: registry),
                    missingCodes: layout.missingCodes)
            }
            guard !choices.isEmpty else { continue }
            result.append(
                KeyboardChoiceGroup(
                    id: schema.id, name: UserTerminology.inputMethodName(schema), choices: choices,
                    unknownCodes: schema.profile?.kind == .unknown))
        }
        groups = result
        if SongyanPinyinScheme.isSongyanPinyin(schemaIDs: result.map(\.id)) {
            let primary = result.first(where: { $0.id == SongyanPinyinScheme.primarySchemaID }) ?? result.first
            checked = Set([primary?.choices.first?.id].compactMap { $0 })
        } else {
            checked = Set(result.compactMap { $0.choices.first?.id })
        }
    }

    func toggle(_ choice: KeyboardChoice) {
        if checked.contains(choice.id) { checked.remove(choice.id) } else { checked.insert(choice.id) }
    }

    func use(packageID: String, center: SchemeImportCenter = .shared) async {
        guard !isWorking else { return }
        let picked = chosen
        guard groups.isEmpty || !picked.isEmpty else { return }
        phase = .working
        refused = []
        do {
            if picked.isEmpty {
                try await center.useInputScheme(packageID: packageID)
            } else {
                let outcome = try await center.useInputScheme(packageID: packageID, keyboards: picked.map(\.keyboard))
                refused = picked.filter { outcome.refused.contains($0.keyboard) }
            }
            phase = .done(packageID)
        } catch {
            HostLog.append("use input scheme failed: \(error.localizedDescription)")
            phase = .failed(
                UserTerminology.userKeyboardFailureMessage(
                    error, fallback: String(localized: "无法确认结果，请重新读取后重试。")))
        }
    }
}

/// The switch button with its progress and failure text, as rows of the section it sits in. With
/// `offersKeyboards` a package nobody chose keyboards for lists them first, to tick.
struct UseInputSchemeRows: View {
    @ObservedObject var switcher: InputSchemeSwitch
    let packageID: String
    let title: String
    let disabled: Bool
    var offersKeyboards = false
    @State private var showMoreMethods = false

    var body: some View {
        if offersKeyboards, !switcher.groups.isEmpty {
            Text("选择键盘").font(.subheadline).foregroundStyle(.secondary)
            let primaryGroups = Array(switcher.groups.prefix(1))
            let extraGroups = Array(switcher.groups.dropFirst())
            ForEach(primaryGroups) { group in
                KeyboardChoiceRows(switcher: switcher, group: group, disabled: disabled || switcher.isWorking)
            }
            if !extraGroups.isEmpty {
                let anyExtraChecked = extraGroups.contains { group in
                    group.choices.contains { switcher.checked.contains($0.id) }
                }
                DisclosureGroup(
                    String(localized: "更多输入方式（\(extraGroups.count)）"),
                    isExpanded: Binding(
                        get: { showMoreMethods || anyExtraChecked },
                        set: { showMoreMethods = $0 }
                    )
                ) {
                    ForEach(extraGroups) { group in
                        KeyboardChoiceRows(switcher: switcher, group: group, disabled: disabled || switcher.isWorking)
                    }
                }
            }
        }
        if switcher.isWorking {
            ProgressView(switcher.needsPreparation ? String(localized: "正在准备…") : String(localized: "正在切换…"))
        } else {
            Button(title) { Task { await switcher.use(packageID: packageID) } }
                .disabled(disabled || (offersKeyboards && !switcher.groups.isEmpty && switcher.chosen.isEmpty))
        }
        if case .failed(let message) = switcher.phase {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.orange)
        }
        RefusedKeyboardRows(switcher: switcher)
        Color.clear.frame(height: 0)
            .task(id: packageID) { if offersKeyboards { await switcher.loadChoices(packageID: packageID) } }
    }
}

/// One input method of the picker: its layouts as checkboxes.
struct KeyboardChoiceRows: View {
    @ObservedObject var switcher: InputSchemeSwitch
    let group: KeyboardChoiceGroup
    let disabled: Bool

    var body: some View {
        Text(group.name).font(.footnote.weight(.semibold))
        ForEach(group.choices) { choice in
            let ticked = switcher.checked.contains(choice.id)
            Button {
                switcher.toggle(choice)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(ticked ? Color.accentColor : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(choice.title).foregroundStyle(.primary)
                        if !choice.missingCodes.isEmpty {
                            Text("键盘上没有 \(choice.missingCodes.joined(separator: " ")) 键，有些内容打不出来。可在「键盘布局」里加上。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .accessibilityAddTraits(ticked ? [.isSelected] : [])
        }
    }
}

/// The keyboards the engine could not make, named, after a switch that otherwise went through.
struct RefusedKeyboardRows: View {
    @ObservedObject var switcher: InputSchemeSwitch

    var body: some View {
        ForEach(switcher.refused) { choice in
            Label(String(localized: "\(choice.title)：这个输入方式用不了这种键盘"), systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.orange)
        }
    }
}

/// Plain trial-typing page for a package source (no specific schema): states whether the keyboard is using this scheme.
private struct PackageSourceTryView: View {
    let packageID: String
    let name: String
    let inUse: Bool

    var body: some View {
        SystemKeyboardTestView(
            title: String(localized: "试打"),
            context: SystemKeyboardTestView.sourceContext(
                name: name, inUse: inUse, howToUse: UserTerminology.tryHowToUseViaStartUsing))
    }
}
