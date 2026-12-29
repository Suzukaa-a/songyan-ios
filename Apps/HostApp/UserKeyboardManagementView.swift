import KeyboardCore
import LayoutKit
import SwiftUI

/// 我的键盘: flat list of the user's added keyboards for the active input scheme.
/// Tapping a keyboard switches to it immediately; the trailing button opens its 页面搭配,
/// swipe-to-delete removes it immediately (keeping at least one keyboard), and 「添加键盘」
/// opens a dedicated multi-select sheet grouped by input method that publishes in one shot.
struct UserKeyboardManagementView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var center: UserKeyboardCenter
    @State private var selectedIDs: Set<String> = []
    @State private var baselineIDs: Set<String> = []
    @State private var initialized = false
    @State private var hasEditedSelection = false
    @State private var isSaving = false
    @State private var showingAddSheet = false
    @State private var configuringKeyboard: UserKeyboard?
    /// Input-method order from the first read: publishing puts added keyboards first in `items`, and the
    /// add sheet must not reshuffle under the finger.
    @State private var groupOrder: [String] = []
    @ObservedObject private var layoutManager = LayoutManager.shared

    init(center: UserKeyboardCenter? = nil, source: UserKeyboardSource = .active) {
        _center = StateObject(wrappedValue: center ?? .scoped(to: source))
    }

    var body: some View {
        List {
            if case .ready = center.phase, let name = center.sourceName {
                Section {
                    NavigationLink {
                        InputSchemeListView()
                    } label: {
                        HStack(spacing: 8) {
                            Text("来自输入方案「\(name)」")
                                .font(.footnote).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Text("更换").font(.footnote)
                        }
                    }
                }
            }
            statusSection
            if case .ready = center.phase {
                Section {
                    if selectedItems.isEmpty {
                        Text(UserTerminology.userKeyboardEmptyHint)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(selectedItems) { item in addedRow(item) }
                    }
                    if center.supportsManagement && !groups.isEmpty {
                        Button {
                            center.dismissMessages()
                            showingAddSheet = true
                        } label: {
                            Label(UserTerminology.addUserKeyboard, systemImage: "plus.circle.fill")
                                .font(.body.weight(.medium))
                        }
                        .disabled(isBusy)
                        .accessibilityIdentifier("userKeyboard.add")
                    }
                } header: {
                    Text(UserTerminology.userKeyboardAdded)
                } footer: {
                    if !selectedItems.isEmpty {
                        Text("轻点键盘即可立即切换，左滑可移除。长按键盘上的语言切换键也能随时切换。")
                    }
                }
                Section(String(localized: "自定义键盘")) {
                    NavigationLink(UserTerminology.pageLibrary) {
                        KeyboardPageManagementView(keyboardNames: keyboardNames)
                    }
                    NavigationLink(UserTerminology.keyboardLayout) {
                        LayoutManagementView(keyboardNames: keyboardNames)
                    }
                }
            }
        }
        .loadingOverlay(isLoading)
        .navigationTitle(UserTerminology.userKeyboard)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(
            isPresented: Binding(
                get: { configuringKeyboard != nil },
                set: { if !$0 { configuringKeyboard = nil } }
            )
        ) {
            if let configuringKeyboard {
                KeyboardCompositionView(
                    keyboard: configuringKeyboard, keyboardNames: keyboardNames,
                    sourceSchemas: center.sourceSchemas)
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            addKeyboardSheet
        }
        .interactiveDismissDisabled(isSaving || center.busyKeyboardID != nil)
        .toolbar {
            if case .ready = center.phase, center.supportsManagement, !groups.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        center.dismissMessages()
                        showingAddSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(isBusy)
                    .accessibilityLabel(UserTerminology.addUserKeyboard)
                    .accessibilityIdentifier("userKeyboard.addToolbar")
                }
            }
        }
        .task {
            guard !hasChanges else { return }
            await center.refresh()
            resetDraft()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active,
                UserKeyboardCenter.refreshesOnReturn(
                    hasChanges: hasChanges, isSaving: isSaving, isBusy: center.busyKeyboardID != nil)
            else { return }
            Task {
                await center.refresh()
                resetDraft()
            }
        }
        .refreshable {
            guard !hasChanges, !isSaving, center.busyKeyboardID == nil else { return }
            await center.refresh()
            resetDraft()
        }
    }

    private var isLoading: Bool {
        if case .loading = center.phase { return true }
        return false
    }

    @ViewBuilder
    private var statusSection: some View {
        switch center.phase {
        case .loading:
            EmptyView()
        case .failed(let message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button(String(localized: "重新读取")) {
                    Task {
                        await center.refresh()
                        resetDraft()
                    }
                }
            }
        case .readOnly(let message):
            Section {
                Label(message, systemImage: "info.circle").foregroundStyle(.secondary)
                NavigationLink(UserTerminology.inputScheme) { InputSchemeListView() }
            }
        case .needsSource:
            Section {
                Label(UserTerminology.userKeyboardNeedsSourceHint, systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                NavigationLink(UserTerminology.inputScheme) { InputSchemeListView() }
            }
        case .ready:
            if center.sourceNeedsUpdate || !center.sourceIsCurrent {
                Section {
                    HStack(spacing: 12) {
                        Text(
                            center.sourceNeedsUpdate
                                ? String(localized: "输入方案已更新，轻点即可应用新版本。")
                                : String(localized: "当前正在使用其他输入方案的键盘。")
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button(
                            center.sourceNeedsUpdate
                                ? String(localized: "使用新版本") : UserTerminology.startUsing
                        ) {
                            save()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!canSave)
                        .accessibilityIdentifier("userKeyboard.save")
                    }
                }
            }
            if isSaving || center.busyKeyboardID != nil {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(UserTerminology.userKeyboardSaving)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let result = center.resultMessage {
                Section {
                    Label(result, systemImage: "checkmark.circle").foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                    NavigationLink(String(localized: "试打当前键盘")) { TryInputView() }
                }
            }
            if let error = center.errorMessage {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button(String(localized: "知道了")) { center.dismissMessages() }
                }
            }
        }
    }

    private struct Item: Identifiable {
        let id: String
        let inputMethodID: String
        let inputMethodName: String
        let layout: KeyboardLayoutKind
        /// The physical board this keyboard types on; nil = the main layout comes from the pairing.
        var board: String? = nil
        /// The codes its scheme needs that this layout cannot send.
        var missingCodes: [String] = []
        var generated: HostLayoutAvailability.GeneratedKind?
        var keyboard: UserKeyboard {
            UserKeyboard(
                inputMethodID: inputMethodID, inputMethodName: inputMethodName, layout: layout, board: board)
        }
        /// The input method x layout this keyboard shares its pairing with; never parsed from `id`.
        var combinationID: String { keyboard.combinationID }
    }

    private struct Group {
        let id: String
        let name: String
        let items: [Item]
    }

    /// Every keyboard this page can show: the saved ones as they are, then one per layout each input
    /// method can be typed on (`HostLayoutAvailability.applicableLayouts`), named by that layout.
    private var items: [Item] {
        let published = center.publishedKeyboards.map {
            Item(
                id: $0.id, inputMethodID: $0.inputMethodID,
                inputMethodName: displayName($0.inputMethodName), layout: $0.layout, board: $0.board)
        }
        var order: [String] = []
        var names: [String: String] = [:]
        var shapes: [String: [KeyboardLayoutKind]] = [:]
        func note(_ id: String, _ name: String, _ layout: KeyboardLayoutKind) {
            if shapes[id] == nil { order.append(id) }
            names[id] = name
            if shapes[id]?.contains(layout) != true { shapes[id, default: []].append(layout) }
        }
        for keyboard in published { note(keyboard.inputMethodID, keyboard.inputMethodName, keyboard.layout) }
        for candidate in center.addableKeyboards {
            note(candidate.inputMethodID, displayName(candidate.inputMethodName), candidate.layout)
        }
        var offered: [Item] = []
        for id in order {
            let applicable = HostLayoutAvailability.applicableLayouts(
                schemaID: id, shapes: shapes[id] ?? [], descriptors: center.sourceSchemas,
                in: layoutManager.registry)
            offered += applicable.map {
                let keyboard = UserKeyboard(
                    inputMethodID: id, inputMethodName: names[id] ?? "", layout: $0.shape, board: $0.layoutID)
                return Item(
                    id: keyboard.id, inputMethodID: id, inputMethodName: keyboard.inputMethodName,
                    layout: $0.shape, board: $0.layoutID, missingCodes: $0.missingCodes, generated: $0.generated)
            }
        }
        // A saved keyboard shows what the layout it names lacks, as the row offered for it would.
        let facts = Dictionary(offered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = published.map { item -> Item in
            var item = item
            item.missingCodes = facts[item.id]?.missingCodes ?? []
            item.generated = facts[item.id]?.generated
            return item
        }
        result += offered
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    private var groups: [Group] {
        var order: [String] = []
        var grouped: [String: [Item]] = [:]
        var names: [String: String] = [:]
        for item in items {
            if grouped[item.inputMethodID] == nil { order.append(item.inputMethodID) }
            grouped[item.inputMethodID, default: []].append(item)
            names[item.inputMethodID] = item.inputMethodName
        }
        let rank = Dictionary(groupOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let stable = order.enumerated().sorted {
            (rank[$0.element] ?? groupOrder.count + $0.offset, $0.offset)
                < (rank[$1.element] ?? groupOrder.count + $0.offset, $0.offset)
        }
        return stable.map { _, id in
            Group(
                id: id, name: names[id] ?? String(localized: "输入方式"),
                // Rows of one shape keep the order they were offered in.
                items: (grouped[id] ?? []).enumerated()
                    .sorted {
                        (Self.layoutRank($0.element.layout), $0.offset)
                            < (Self.layoutRank($1.element.layout), $0.offset)
                    }
                    .map(\.element))
        }
    }

    private static func layoutRank(_ layout: KeyboardLayoutKind) -> Int {
        KeyboardLayoutKind.allCases.firstIndex(of: layout) ?? Int.max
    }

    private var hasChanges: Bool { initialized && hasEditedSelection && selectedIDs != baselineIDs }

    /// Keyboards turned on in the draft (in page order).
    private var selectedItems: [Item] { items.filter { selectedIDs.contains($0.id) } }

    private var selectedRoster: [UserKeyboard] { selectedItems.map(\.keyboard) }

    /// The current source must be edited then saved; a non-current source can save its existing list to switch back; an empty list can never be published.
    private var canSave: Bool {
        guard case .ready = center.phase else { return false }
        return initialized && (selectedIDs != baselineIDs || !center.sourceIsCurrent) && !selectedRoster.isEmpty
            && !isSaving && center.busyKeyboardID == nil && center.supportsManagement
    }

    private func displayName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? UserTerminology.inputMethod : name
    }

    /// The name the keyboard's layout adds to its title: a shipped board's own name, or the saved
    /// name of a layout the keyboard names itself; nil keeps the shape name.
    private func ownLayoutName(_ item: Item, main: LayoutDefinition?) -> String? {
        item.keyboard.layoutName(mainLayoutID: main?.id, savedName: main?.shownName)
    }

    /// A row's name where the real board is known: the board's name first, then the input method;
    /// every other keyboard keeps the published title.
    private func boardTitle(_ item: Item, board: String?) -> String {
        UserKeyboard.physicalBoardTitle(
            inputMethodName: item.inputMethodName, physicalLayoutName: board) ?? item.keyboard.title
    }

    /// The spoken name of one row: the real board name when known, otherwise the shape name.
    private func rowSpokenName(inputMethod: String, layoutTitle: String) -> String {
        let method = inputMethod.trimmingCharacters(in: .whitespacesAndNewlines)
        return method.isEmpty ? layoutTitle : String(localized: "\(method)，\(layoutTitle)")
    }

    private var isBusy: Bool { isSaving || center.busyKeyboardID != nil }

    private var keyboardNames: KeyboardNames {
        let publishedIDs = Set(center.publishedKeyboards.map(\.id))
        // Boards of one input method share a pairing, so its name lists them all.
        var known: [String: String] = [:]
        for item in items {
            let key = item.keyboard.compositionKey.rawValue
            let title = boardTitle(item, board: ownLayoutName(item, main: mainLayout(for: item)))
            known[key] = known[key].map { $0 == title ? $0 : InterfacePunctuation.list([$0, title]) } ?? title
        }
        return KeyboardNames(
            known: known,
            active: items.filter { publishedIDs.contains($0.id) || selectedIDs.contains($0.id) }
                .map { $0.keyboard.compositionKey })
    }

    /// The paired main layout's name when it is not the shape's own preset, shown under the shape.
    private func customMainName(_ item: Item, main: LayoutDefinition) -> String? {
        main.id == BuiltinLayouts.preset(for: item.layout.builtinLayout).id ? nil : main.name
    }

    /// Whether a keyboard saved without a layout is shown as the row of the layout it types on
    /// instead of a row of its own.
    private func isRepresentedByBoardRow(_ item: Item) -> Bool {
        guard item.board == nil else { return false }
        return representedBoard(item) != nil
    }

    /// The layout a keyboard saved without one types on, when that layout has a row of its own.
    private func representedBoard(_ item: Item) -> String? {
        guard item.board == nil, let main = mainLayout(for: item),
            items.contains(where: { $0.board == main.id && $0.combinationID == item.combinationID })
        else { return nil }
        return main.id
    }

    /// The keyboard without a board that stands behind a board row, when it is selected and types on that board.
    private func legacyItem(behind item: Item) -> Item? {
        guard let board = item.board,
            let legacy = items.first(where: {
                $0.board == nil && $0.combinationID == item.combinationID && selectedIDs.contains($0.id)
            }),
            representedBoard(legacy) == board
        else { return nil }
        return legacy
    }

    /// An added keyboard: tap row to switch to it immediately; trailing button opens 页面搭配; swipe removes immediately.
    private func addedRow(_ item: Item) -> some View {
        let inUse = center.currentKeyboardID == item.id && center.sourceIsCurrent
        let available = isAvailable(item)
        let main = mainLayout(for: item)
        let board = ownLayoutName(item, main: main)
        let title = boardTitle(item, board: board)
        let customMain = board == nil ? main.flatMap { customMainName(item, main: $0) } : nil
        let canRemove = selectedItems.count > 1 && center.supportsManagement && !isBusy
        return HStack(spacing: 12) {
            Button {
                if !inUse { use(item) }
            } label: {
                HStack(spacing: 12) {
                    if let main {
                        LayoutThumbnail(definition: main).accessibilityHidden(true)
                    } else {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                            .frame(width: LayoutThumbnail.width)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !available {
                            Text("不可用")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if inUse {
                            HStack(spacing: 3) {
                                Image(systemName: "checkmark.circle.fill")
                                Text(UserTerminology.statusInUse)
                            }
                            .font(.caption)
                            .foregroundStyle(.green)
                        } else if let customMain {
                            Text(customMain)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !item.missingCodes.isEmpty {
                            Text("键盘上没有 \(item.missingCodes.joined(separator: " ")) 键，有些内容打不出来。可在「键盘布局」里加上。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isBusy || !available || !center.supportsManagement)
            .accessibilityIdentifier("userKeyboard.use." + item.id)
            .accessibilityLabel(inUse ? InterfacePunctuation.clauses([title, UserTerminology.statusInUse]) : title)
            .accessibilityHint(inUse ? "" : String(localized: "轻点切换为当前键盘"))

            Button {
                configuringKeyboard = item.keyboard
            } label: {
                Image(systemName: "square.stack.3d.up")
                    .font(.body)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isBusy || !available)
            .accessibilityIdentifier("userKeyboard.pages." + item.id)
            .accessibilityLabel(String(localized: "\(title)，\(UserTerminology.pageComposition)"))
            .accessibilityHint(String(localized: "打开\(UserTerminology.pageComposition)"))
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in LayoutThumbnail.width + 12 }
        .contextMenu {
            if !inUse && available && center.supportsManagement {
                Button {
                    use(item)
                } label: {
                    Label(UserTerminology.startUsing, systemImage: "checkmark.circle")
                }
            }
            if available {
                Button {
                    configuringKeyboard = item.keyboard
                } label: {
                    Label(UserTerminology.pageComposition, systemImage: "square.stack.3d.up")
                }
            }
            if canRemove {
                Button(role: .destructive) {
                    removeImmediately(item)
                } label: {
                    Label(String(localized: "移除"), systemImage: "trash")
                }
            }
        }
        .swipeActions {
            if canRemove {
                Button(String(localized: "移除"), role: .destructive) {
                    removeImmediately(item)
                }
                .accessibilityIdentifier("userKeyboard.remove." + item.id)
            }
        }
    }

    private var addKeyboardSheet: some View {
        AddUserKeyboardSheet(
            groups: groups.map { group in
                AddUserKeyboardSheet.GroupModel(
                    id: group.id,
                    name: group.name,
                    rows: group.items.compactMap { item -> AddUserKeyboardSheet.RowModel? in
                        guard !isRepresentedByBoardRow(item) else { return nil }
                        let legacy = legacyItem(behind: item)
                        let target = legacy ?? item
                        let alreadyAdded = selectedIDs.contains(target.id)
                        let main = mainLayout(for: item)
                        let available = isAvailable(item)
                        let board = ownLayoutName(item, main: main)
                        let layoutTitle = board ?? UserTerminology.layoutName(item.layout)
                        let customMain = board == nil ? main.flatMap { customMainName(item, main: $0) } : nil
                        return AddUserKeyboardSheet.RowModel(
                            id: target.id,
                            cardIdentifier: "userKeyboard.card." + item.id,
                            title: layoutTitle,
                            spokenName: rowSpokenName(inputMethod: group.name, layoutTitle: layoutTitle),
                            subtitle: customMain,
                            missingCodes: item.missingCodes,
                            available: available,
                            alreadyAdded: alreadyAdded,
                            layoutDefinition: main,
                            keyboard: target.keyboard)
                    })
            },
            onConfirm: { keyboardsToAdd in
                showingAddSheet = false
                addImmediately(keyboardsToAdd)
            })
    }

    /// Whether this published keyboard's shape may be used by its input method. A stale published
    /// entry outside the rule is reported as unavailable, never resolved to a forbidden shape.
    private func isShapeAvailable(_ item: Item) -> Bool {
        HostLayoutAvailability.allows(
            kind: item.layout, schemaID: item.inputMethodID, descriptors: center.sourceSchemas)
    }

    /// The shape rule, and for a board keyboard that its input method still allows the board and it exists.
    private func isAvailable(_ item: Item) -> Bool {
        guard isShapeAvailable(item) else { return false }
        guard let board = item.board else { return true }
        let family = HostLayoutAvailability.family(
            schemaID: item.inputMethodID, descriptors: center.sourceSchemas)
        guard InputLayoutPolicy.allows(physicalLayoutID: board, family: family),
            let definition = layoutManager.registry.resolvedLayout(id: board) ?? generatedDefinition(item)
        else { return false }
        return definition.supportsComposition(
            inputMethodID: item.inputMethodID, layout: item.layout.builtinLayout)
    }

    /// The layout of a generated keyboard that is not in the catalog yet (it is stored when the keyboard is saved).
    private func generatedDefinition(_ item: Item) -> LayoutDefinition? {
        item.board.flatMap {
            HostLayoutAvailability.generatedDefinition(
                layoutID: $0, schemaID: item.inputMethodID, descriptors: center.sourceSchemas)
        }
    }

    /// The paired main layout, or nil when the keyboard itself is unavailable.
    private func mainLayout(for item: Item) -> LayoutDefinition? {
        guard isAvailable(item) else { return nil }
        let registry = layoutManager.registry
        if let board = item.board, registry.resolvedLayout(id: board) == nil { return generatedDefinition(item) }
        let availability = HostLayoutAvailability.policy(
            schemaID: item.keyboard.inputMethodID, descriptors: center.sourceSchemas)
        return registry.resolvedLayout(
            id: registry.usableMainLayoutID(
                for: item.keyboard.compositionKey, board: item.board, availability: availability))
    }

    private func resetDraft() {
        let ids = Set(center.publishedKeyboards.map(\.id))
        // Offer one usable starting point without publishing a choice the user has not confirmed.
        let suggested =
            items.first(where: { $0.layout == .qwerty26 && isAvailable($0) })
            ?? items.first(where: isAvailable)
        selectedIDs = ids.isEmpty ? Set(suggested.map { [$0.id] } ?? []) : ids
        baselineIDs = ids
        hasEditedSelection = false
        if !initialized {
            groupOrder = groups.map(\.id)
        }
        initialized = true
    }

    @MainActor
    private func save() {
        guard canSave else { return }
        let roster = selectedRoster
        // Block dismissal synchronously before the asynchronous transaction starts.
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            if await center.apply(roster) { resetDraft() }
        }
    }

    /// Adds one or more keyboards selected in the Add sheet and publishes in a single atomic transaction.
    @MainActor
    private func addImmediately(_ keyboardsToAdd: [UserKeyboard]) {
        guard case .ready = center.phase, initialized, !isBusy, center.supportsManagement,
            !keyboardsToAdd.isEmpty
        else { return }
        let addedIDs = Set(keyboardsToAdd.map(\.id))
        let nextIDs = selectedIDs.union(addedIDs)
        let roster = items.filter { nextIDs.contains($0.id) }.map(\.keyboard)
        guard !roster.isEmpty else { return }
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            if await center.apply(roster) { resetDraft() }
        }
    }

    /// Removes one keyboard immediately (always keeping at least one keyboard published).
    @MainActor
    private func removeImmediately(_ item: Item) {
        guard case .ready = center.phase, initialized, !isBusy, center.supportsManagement else { return }
        let roster = selectedItems.filter { $0.id != item.id }.map(\.keyboard)
        guard !roster.isEmpty else { return }
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            if await center.apply(roster) { resetDraft() }
        }
    }

    /// "Use now": switches the keyboard to this pair immediately.
    @MainActor
    private func use(_ item: Item) {
        guard case .ready = center.phase, initialized, !isBusy, center.supportsManagement,
            isAvailable(item)
        else { return }
        let roster = items.filter { selectedIDs.contains($0.id) || $0.id == item.id }.map(\.keyboard)
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            if await center.apply(roster, selecting: item.keyboard) { resetDraft() }
        }
    }
}

/// Dedicated multi-select sheet for adding keyboards, grouped by input method.
/// Already-added keyboards are clearly marked and disabled so users never remove by mistake here.
private struct AddUserKeyboardSheet: View {
    struct RowModel: Identifiable {
        let id: String
        let cardIdentifier: String
        let title: String
        let spokenName: String
        let subtitle: String?
        let missingCodes: [String]
        let available: Bool
        let alreadyAdded: Bool
        let layoutDefinition: LayoutDefinition?
        let keyboard: UserKeyboard
    }

    struct GroupModel: Identifiable {
        let id: String
        let name: String
        let rows: [RowModel]
    }

    @Environment(\.dismiss) private var dismiss
    let groups: [GroupModel]
    let onConfirm: ([UserKeyboard]) -> Void
    @State private var pendingIDs: Set<String> = []

    private var selectedKeyboards: [UserKeyboard] {
        groups.flatMap(\.rows).filter { pendingIDs.contains($0.id) }.map(\.keyboard)
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(groups) { group in
                    if !group.rows.isEmpty {
                        Section(group.name) {
                            ForEach(group.rows) { row in
                                rowView(row)
                            }
                        }
                    }
                }
            }
            .navigationTitle(UserTerminology.addUserKeyboard)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(
                        pendingIDs.isEmpty
                            ? String(localized: "添加")
                            : String(localized: "添加 (\(pendingIDs.count))")
                    ) {
                        onConfirm(selectedKeyboards)
                    }
                    .disabled(pendingIDs.isEmpty)
                    .accessibilityIdentifier("userKeyboard.sheet.confirm")
                }
            }
        }
    }

    private func rowView(_ row: RowModel) -> some View {
        let checked = row.alreadyAdded || pendingIDs.contains(row.id)
        return Button {
            guard !row.alreadyAdded, row.available else { return }
            if pendingIDs.contains(row.id) {
                pendingIDs.remove(row.id)
            } else {
                pendingIDs.insert(row.id)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(
                        row.alreadyAdded
                            ? Color.secondary.opacity(0.6)
                            : (checked ? Color.accentColor : Color.secondary))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.title)
                            .foregroundStyle(row.alreadyAdded || !row.available ? .secondary : .primary)
                        if row.alreadyAdded {
                            Text("已添加")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let subtitle = row.subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else if !row.available {
                        Text("不可用").font(.caption).foregroundStyle(.secondary)
                    }
                    if !row.missingCodes.isEmpty {
                        Text("键盘上没有 \(row.missingCodes.joined(separator: " ")) 键，有些内容打不出来。可在「键盘布局」里加上。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if let def = row.layoutDefinition {
                    LayoutThumbnail(definition: def)
                        .opacity(row.alreadyAdded ? 0.45 : 1)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(row.alreadyAdded || !row.available)
        .accessibilityIdentifier(row.cardIdentifier)
        .accessibilityLabel(row.spokenName)
        .accessibilityValue(
            row.alreadyAdded
                ? String(localized: "已添加")
                : (checked ? UserTerminology.userKeyboardSelected : UserTerminology.userKeyboardNotSelected))
    }
}

/// The layout's shape as bars as wide as its keys, with no labels: at list-row size, text only
/// blurred the outline that tells 26, 14, 18 and 9 keys apart.
private struct LayoutThumbnail: View {
    nonisolated static let width: CGFloat = 64
    let definition: LayoutDefinition

    var body: some View {
        Canvas { context, size in
            let rows = definition.rows.filter { !$0.keys.isEmpty }
            guard !rows.isEmpty else { return }
            let gap: CGFloat = 2
            let count = CGFloat(rows.count)
            let barHeight = min(5, (size.height - gap * (count - 1)) / count)
            let top = (size.height - barHeight * count - gap * (count - 1)) / 2
            let color = GraphicsContext.Shading.color(Color.secondary.opacity(0.55))
            for (rowIndex, row) in rows.enumerated() {
                let total = row.keys.reduce(0) { $0 + max($1.widthWeight, 0.1) }
                let usable = size.width - gap * CGFloat(row.keys.count - 1)
                let y = top + CGFloat(rowIndex) * (barHeight + gap)
                var x: CGFloat = 0
                for key in row.keys {
                    let width = usable * CGFloat(max(key.widthWeight, 0.1) / total)
                    let rect = CGRect(x: x, y: y, width: width, height: barHeight)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: color)
                    x += width + gap
                }
            }
        }
        .frame(width: Self.width, height: 36)
    }
}
