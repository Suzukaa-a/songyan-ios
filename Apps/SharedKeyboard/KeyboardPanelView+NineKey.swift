import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import QuickContentKit
import SwiftUI

extension KeyboardPanelView {
    /// One rail slot equals one number row (`metrics.rowHeight`), so the left
    /// column and the 3×3 grid start every row on the same line.
    private func t9RailSlotHeight(_ metrics: PhoneKeypadMetrics) -> CGFloat { CGFloat(metrics.rowHeight) }

    /// The engine-backed choices a phone rail shows while composing: spelling
    /// locks (or their undo) first, then the reading filter's undo and readings.
    typealias T9RailChoices = SpellingRailChoices

    private var liveT9RailChoices: T9RailChoices { controller.spellingRailChoices }

    /// The live choices once settled (nil otherwise); feeds `heldT9RailChoices`.
    var settledT9RailChoices: T9RailChoices? {
        guard compactSpellingCapability, controller.snapshot.isComposing, t9RailChoicesSettled else { return nil }
        return liveT9RailChoices
    }

    /// The rail's engine queries for the live composition have settled: the
    /// ambiguity report and the first reading page both arrived (or will not).
    var t9RailChoicesSettled: Bool {
        !controller.ambiguityQueryPending && !controller.awaitsFirstReadingPage
    }

    /// What the rail shows and whether it may act on it. Each key resets the
    /// engine-backed choices and re-queries them ~50ms later. Showing the reset
    /// state in between flashed the rail back to punctuation (a tap meant for a
    /// reading then committed the composition with a symbol) and let a late
    /// spelling report shift the readings under the finger. Until the queries
    /// settle, the previous choices stay on screen; spelling/reading taps are
    /// deferred and checked against the live result, while undo remains inert.
    var displayedT9RailChoices: (choices: T9RailChoices, interactive: Bool) {
        if t9RailChoicesSettled || !controller.snapshot.isComposing { return (liveT9RailChoices, true) }
        return (heldT9RailChoices ?? T9RailChoices(), false)
    }

    /// Readings/spelling choices get a readable size instead of the 14pt control
    /// label size; long spellings still shrink to fit the rail width.
    private static let t9RailChoiceTitleSize: Double = 17

    /// Three fixed punctuation slots; only engine-backed reading choices scroll.
    private func t9LeadingSidebar(_ metrics: PhoneKeypadMetrics) -> some View {
        let displayed = displayedT9RailChoices
        let showsReadingChoices =
            controller.snapshot.isComposing
            // Interactive means `displayed.choices` are the live ones; resolving them
            // again here and in `t9ReadingChoices` cost two more passes per render.
            && (displayed.interactive
                ? !displayed.choices.isEmpty || canAppendMicrosoftIng
                : heldT9RailChoices != nil)
        return ZStack {
            if showsReadingChoices {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: CGFloat(metrics.spacing)) { t9ReadingChoices(metrics, displayed: displayed) }
                        .padding(.vertical, keyAppearance.keyInsetY + 6)
                }
                .sharpCandidateScrollEdges()
                // Clip scrolled items to the unified card's rounded edges without shrinking key hit boxes.
                .mask {
                    RoundedRectangle(cornerRadius: keyAppearance.keyCornerRadius, style: .continuous)
                        .padding(.horizontal, keyAppearance.keyInsetX)
                        .padding(.vertical, keyAppearance.keyInsetY)
                }
            } else {
                // The first four sit in one unified card; from the fifth on, tapping the main-area first key cycles through them.
                KeyboardPhoneSymbolRail(
                    caps: SymbolPageTable.quickRail(
                        symbols: activeDefinition?.t9QuickSymbols ?? quickSymbols.symbols,
                        ascii: controller.usesASCIIPunctuation), metrics: metrics,
                    unifiedCard: true,
                    onSelect: { handleKey($0.action) })
            }
        }
        .id(showsReadingChoices)
        // Readings rarely fill all three slots. The rail reads as one column of
        // choices on a side-key surface (with the same elevation shadow and insets as the
        // neighboring control keys) instead of separate caps with an empty hole below.
        .background {
            if showsReadingChoices {
                SkinKeyBackground(role: "control")
                    .environment(\.keyboardAppearance, keyAppearance)
            }
        }
        // Outside the identity switch above: entering or leaving a composition
        // must not re-read the shared quick-symbol store every time.
        .onAppear { quickSymbols.reload() }
        .onChange(of: hostBindingTick) { quickSymbols.reload() }
    }

    /// One action owner for engine-backed spelling/undo, reused by the bundled
    /// quick-symbol rail and imported phone definitions. Imports keep every
    /// declared rail key below these options in the same vertical scroller.
    ///
    /// Spelling and reading choices use the same UIKit key (`AlternateCharacterKey`)
    /// as the quick symbols in this scroller: the drawn cap and the tracked control
    /// are one view, so the visible slot is exactly the hit slot, and a tap is not
    /// arbitrated differently from the neighbouring keys. Every slot keeps the digit
    /// row pitch (no divider), so the rail and the 3×3 grid stay on the same lines.
    @ViewBuilder
    private func t9ReadingChoices(
        _ metrics: PhoneKeypadMetrics, displayed resolved: (choices: T9RailChoices, interactive: Bool)? = nil
    ) -> some View {
        if controller.snapshot.isComposing {
            let displayed = resolved ?? displayedT9RailChoices
            let choices = displayed.choices
            let lockOptions = choices.canUndoLock ? [] : choices.lockOptions
            let hasLocked = choices.lockedOption != nil
            let hasFiltering = choices.isFiltering
            let offersIng = displayed.interactive && canAppendMicrosoftIng
            let totalRows =
                (hasLocked ? 1 : 0) + (hasFiltering ? 1 : 0) + lockOptions.count + choices.readings.count
            let filteringRow = hasLocked ? 1 : 0
            let lockStartRow = filteringRow + (hasFiltering ? 1 : 0)
            let readingStartRow = lockStartRow + lockOptions.count
            let ingKey = t9RailChoiceKey(
                MicrosoftPinyinFinal.ing.title, id: MicrosoftPinyinFinal.ing.id, slot: "mspy-ing",
                hint: String(localized: "选择读音"), metrics: metrics,
                showsDivider: lockOptions.count + choices.readings.count > 1,
                perform: appendMicrosoftIng)
            // Undo is the delete key (`KeyboardController.handleBackspaceTap`): the rail
            // only offers choices, never a separate back button.
            Group {
                // What is already chosen stays visible (accent, not tappable), so the
                // rail never goes blank once every typed syllable has a reading.
                if let locked = choices.lockedOption {
                    t9RailSelection(locked, metrics: metrics, showsDivider: totalRows > 1)
                        .accessibilityLabel(String(localized: "已锁定组合 \(locked)"))
                }
                if choices.isFiltering {
                    t9RailSelection(
                        choices.readingPrefix.joined(separator: " "), metrics: metrics,
                        showsDivider: filteringRow + 1 < totalRows
                    )
                    .accessibilityLabel(String(localized: "已选读音 \(choices.readingPrefix.joined(separator: " "))"))
                }
                ForEach(Array(lockOptions.enumerated()), id: \.offset) { index, option in
                    t9RailChoiceKey(
                        option, id: "lock-\(option)", slot: "lock-\(index)",
                        hint: String(localized: "锁定组合"), metrics: metrics,
                        showsDivider: lockStartRow + index + 1 < totalRows || (offersIng && index == 0)
                    ) {
                        controller.selectRailSpelling(option)
                    }
                    if offersIng && index == 0 { ingKey }
                }
                if offersIng && lockOptions.isEmpty && choices.readings.isEmpty { ingKey }
                ForEach(Array(choices.readings.enumerated()), id: \.offset) { index, reading in
                    t9RailChoiceKey(
                        reading, id: "reading-\(index)-\(reading)", slot: "reading-\(index)",
                        hint: String(localized: "选择读音"), metrics: metrics,
                        showsDivider: readingStartRow + index + 1 < totalRows
                            || (offersIng && lockOptions.isEmpty && index == 0)
                    ) {
                        controller.selectRailReading(reading, expectedPrefix: choices.readingPrefix)
                    }
                    if offersIng && lockOptions.isEmpty && index == 0 { ingKey }
                }
            }
            if displayed.interactive && controller.readingFilter.hasMore
                && !controller.readingFilter.readFailed && !controller.readingPrefetchSatisfied
            {
                Color.clear.frame(height: 1)
                    .task(id: controller.readingFilter.nextIndex) {
                        if !Task.isCancelled { controller.loadMoreReadings() }
                    }
            }
        }
    }

    /// Subtle inset separator placed between rail rows via overlay so slot pitch stays exact.
    @ViewBuilder
    private func t9RailDivider(metrics: PhoneKeypadMetrics, visible: Bool) -> some View {
        if visible {
            Rectangle()
                .fill(Color(uiColor: appearance.text(on: "control")).opacity(appearance.dark ? 0.14 : 0.10))
                .frame(height: 0.5)
                .padding(.horizontal, keyAppearance.keyInsetX + 8)
                .offset(y: CGFloat(metrics.spacing) / 2)
                .allowsHitTesting(false)
        }
    }

    /// An applied choice in the rail slot rhythm; the delete key undoes it.
    private func t9RailSelection(
        _ text: String, metrics: PhoneKeypadMetrics, showsDivider: Bool = false
    ) -> some View {
        Text(text)
            .font(appearance.font(Self.t9RailChoiceTitleSize).weight(.medium))
            .foregroundStyle(appearance.accentForeground)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity)
            .frame(height: t9RailSlotHeight(metrics))
            .background {
                RoundedRectangle(cornerRadius: max(4, keyAppearance.keyCornerRadius - 2), style: .continuous)
                    .fill(appearance.accentForeground.opacity(appearance.dark ? 0.18 : 0.11))
                    .padding(.horizontal, keyAppearance.keyInsetX + 4)
                    .padding(.vertical, keyAppearance.keyInsetY + 3)
            }
            .overlay(alignment: .bottom) { t9RailDivider(metrics: metrics, visible: showsDivider) }
            .accessibilityHint(String(localized: "按删除键撤销"))
    }

    /// A trusted engine choice drawn and tracked by the rail's UIKit key.
    private func t9RailChoiceKey(
        _ title: String, id: String, slot: String, hint: String,
        metrics: PhoneKeypadMetrics,
        showsDivider: Bool = false,
        perform: @escaping () -> Void
    ) -> some View {
        AlternateCharacterKey(
            cap: KeyCap(id: id, title: title, subtitle: hint, action: .literal(title)),
            alternates: [], phoneKey: true, phoneSideKey: true,
            visualRole: KeyboardAppearance.railChoiceRole,
            titleSize: Self.t9RailChoiceTitleSize,
            accessibilityID: "t9.spelling.\(slot)",
            onSelect: { _ in selectionFeedbackAfterEffect(perform) }
        )
        // The UIKit control belongs to its rail slot, so typing updates it in place
        // instead of building a new one per key. A changed cap id (another choice,
        // or a lock turning into a reading) abandons a press still held on it and
        // `configure` swaps in the new action.
        .id(slot)
        .frame(height: t9RailSlotHeight(metrics))
        .overlay(alignment: .bottom) { t9RailDivider(metrics: metrics, visible: showsDivider) }
    }

    private func t9ImportedReadingRail(_ metrics: PhoneKeypadMetrics) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: CGFloat(metrics.spacing)) {
                t9ReadingChoices(metrics)
            }
            .buttonStyle(KeyboardPressStyle())
        }
        .sharpCandidateScrollEdges()
    }

    /// A secondary rail built from the definition's auxiliary keys, laid out in
    /// deterministic row slots via `PhoneKeypadMetrics.slotSpans` — never an
    /// independent `VStack` whose `maxHeight` guesses at the grid.
    private func t9AuxiliaryRail(
        _ metrics: PhoneKeypadMetrics,
        position: LayoutAuxiliaryArea.Position
    ) -> some View {
        KeyboardPhoneDeclaredRail(
            keys: t9AuxiliaryKeys(position), position: position, metrics: metrics,
            readings: { t9ReadingChoices(metrics) },
            key: { key, index in definitionKey(key, id: "\(position.rawValue)-\(index)") })
    }

    /// The rail keys a phone keypad definition contributes on one side. This is used
    /// **only** for an imported definition (`PhoneKeypadRailPolicy.declared`); the
    /// bundled T9 is `bundledAuthored` and renders its own rail, so nothing declared
    /// here is used for it. Return is never filtered out — an import keeps exactly
    /// what it declared.
    func t9AuxiliaryKeys(_ position: LayoutAuxiliaryArea.Position) -> [LayoutKey] {
        guard let definition = activeDefinition else { return [] }
        return visibleKeys(PhoneKeypadRailPolicy.declaredKeys(in: definition, position: position))
    }

    /// The candidates beside a docked 9-key keyboard: the same expanded list the keyboard opens
    /// over its keys, lined up with the key area opposite them; the swap button sits in the gap.
    /// With nothing typed the list's grid lines still mark out the area.
    func sideCandidateArea(_ plan: NineKeySideCandidatePlan, keyArea: CGRect) -> some View {
        let width = CGFloat(plan.candidateWidth)
        let strip = CGFloat(plan.stripWidth)
        let x = plan.side == .left ? keyArea.minX - strip - width : keyArea.maxX + strip
        let swapX = plan.side == .left ? keyArea.minX - strip : keyArea.maxX
        let pending = controller.snapshot.isComposing || !controller.session.pendingCodes.isEmpty
        let live = pending ? candidateAreaContext(sideColumn: true).displayEntries : []
        // A key still decoding empties the list for a moment: the last real candidates stay on
        // screen instead, inert, since their indices no longer match the engine.
        let held = pending && live.isEmpty && !sideCandidateHold.shown.isEmpty
        let shown = held ? sideCandidateHold.shown : live
        let texts = shown.map(\.text)
        let previous = sideCandidateHold.shown.map(\.text)
        // Pages loading in as the list scrolls only add to its end: no fade for those.
        let replaced = texts != previous && !(texts.count > previous.count && texts.starts(with: previous))
        if replaced { sideCandidateHold.outgoing = sideCandidateHold.shown }
        sideCandidateHold.shown = shown
        return ZStack(alignment: .topLeading) {
            ZStack {
                if !sideCandidateHold.outgoing.isEmpty {
                    candidateRendererView(
                        expanded: true, heldEntries: sideCandidateHold.outgoing, sideColumn: true
                    )
                    .opacity(sideCandidateOutgoing)
                    // Only ever a picture of the last list: a touch always lands on the new one.
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                candidateRendererView(expanded: true, heldEntries: held ? shown : nil, sideColumn: true)
                    .allowsHitTesting(!held)
                    .opacity(sideCandidateFade)
            }
            .frame(width: width, height: keyArea.height)
            // The area reads as part of the keyboard whether or not anything is typed: a faint
            // base a shade darker than the keyboard, rounded like the keys.
            .background {
                RoundedRectangle(cornerRadius: keyAppearance.keyCornerRadius, style: .continuous)
                    .fill(Color.black.opacity(appearance.dark ? 0.16 : 0.045))
            }
            // iOS drops touches on fully transparent pixels of a keyboard extension.
            .background(Color.black.opacity(0.001))
            .padding(.leading, x)
            .padding(.top, keyArea.minY)
            sideCandidateSwapButton(plan.side, width: plan.stripWidth)
                .frame(height: keyArea.height)
                .padding(.leading, swapX)
                .padding(.top, keyArea.minY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.keyboardAppearance, keyAppearance)
        .environment(\.candidateSkinToken, candidateSkinToken(keyAreaAppearance))
        .onChange(of: texts) { old, new in
            guard !(new.count > old.count && new.starts(with: old)) else { return }
            // Cross-fade a new list in: the old one fades out as the new one fades in. Opacity
            // only, so every cell stays where it is hit-tested; the new list never falls below
            // UIKit's hit-test alpha, and the old one takes no touches.
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                sideCandidateOutgoing = 1
                sideCandidateFade = 0.4
            }
            Task { @MainActor in
                withAnimation(.easeOut(duration: 0.09)) {
                    sideCandidateOutgoing = 0
                    sideCandidateFade = 1
                }
            }
        }
    }

    private func sideCandidateSwapButton(_ side: NineKeyCandidateSide, width: Double) -> some View {
        Button {
            emitKeyFeedback()
            let next = side.mirrored
            nineKeyCandidateSide = next
            NineKeyCandidateSidePreferences.set(next)
        } label: {
            Image(systemName: "arrow.left.arrow.right")
                .font(appearance.font(appearance.controlIconSize))
                .foregroundStyle(Color(uiColor: keyAreaAppearance.text(on: "surface", secondary: true)))
                .frame(width: CGFloat(width), height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(KeyboardPressStyle())
        .frame(width: CGFloat(width))
        .accessibilityLabel(String(localized: "候选区换到另一侧"))
        .accessibilityIdentifier("keyboard.sideCandidateSwap")
    }

    var standardT9Keypad: some View {
        StablePhoneKeypadShell(
            trailingSpansControlRow: isBuiltinPhonePad,
            expandsForSplit: activeSplit != nil,
            leading: { metrics in
                t9Rail(.leading, metrics: metrics)
            },
            main: { metrics in
                VStack(spacing: CGFloat(metrics.spacing)) {
                    if showsAllCandidates && !controller.snapshot.candidates.isEmpty {
                        expandedCandidates
                    } else {
                        // Per-key candidate/reading publishes re-ran and re-laid out the
                        // whole grid; it only changes with the key-area inputs.
                        KeyAreaRenderGate(token: keyAreaRenderToken(phone: metrics)) {
                            VStack(spacing: CGFloat(metrics.spacing)) {
                                ForEach(Array(definitionMainRows.enumerated()), id: \.offset) { index, row in
                                    definitionRow(
                                        row, id: "row-\(index)", spacing: CGFloat(metrics.spacing),
                                        split: activeSplit, rowIndex: index)
                                }
                            }
                        }.equatable()
                    }
                }
                // Candidate expand/collapse replaces the same area in place; page and
                // language switches likewise have no ancestor key-area animation.
            },
            trailing: { metrics in
                // An imported trailing rail may carry reading choices; only the bundled
                // editing rail is static.
                if isBuiltinPhonePad {
                    KeyAreaRenderGate(token: keyAreaRenderToken(phone: metrics)) {
                        t9Rail(.trailing, metrics: metrics)
                    }.equatable()
                } else {
                    t9Rail(.trailing, metrics: metrics)
                }
            },
            bottom: { metrics in
                // The bundled T9 keeps the shared standard control row. An imported
                // phone keypad keeps the DIY bottom bar it declared (its own control
                // row plus globe/layout switch), so importing a layout never silently
                // rewrites its information architecture.
                KeyAreaRenderGate(token: keyAreaRenderToken(phone: metrics)) {
                    if isBuiltinPhonePad { phoneControlRow(metrics) } else { layoutUtilityBar }
                }.equatable()
            })
    }

    /// A phone letter definition gets a phone digit pad on 123: 1–9 in the 3×3 grid, Delete, 0 and
    /// the comma in the right column, the page's punctuation in the rail and the control row on
    /// the grid's columns below. #+= stays the shared full symbol page.
    var phoneSymbolKeypad: some View {
        KeyboardPhoneDigitPad(
            usesASCIIPunctuation: effectiveUsesASCIIPunctuation, split: activeSplit,
            trailingSpansControlRow: false,
            showsExpanded: showsAllCandidates && !controller.snapshot.candidates.isEmpty,
            alternates: alternates, onKey: { handleKey($0.action) },
            expanded: { expandedCandidates },
            trailing: { metrics in
                if isBuiltinPhonePad {
                    KeyboardPhoneDigitTrailingRail(
                        metrics: metrics, comma: controlPolicy.utilityText,
                        commaAlternates: controlPolicy.utilityAlternates,
                        onDelete: { isRepeating in handleKey(.backspace, emitFeedback: !isRepeating) },
                        onKey: { handleKey($0.action) })
                } else {
                    t9Rail(.trailing, metrics: metrics)
                }
            },
            bottom: { metrics in
                phoneControlRow(metrics)
            })
    }

    /// The symbol page of every layout (#+= on 26/14/18-key, 符号 on 9-key):
    /// categories in the leading rail, the open category's symbols in a grid of
    /// digit-pad-height keys (four columns, two for kaomoji) that scrolls
    /// vertically, the ⌫ / 重输 / ⏎ column and the phone-pad control row, so a
    /// thumb reaches every symbol without hunting through rows of narrow keys.
    ///
    /// Like Sogou and iFlytek, one symbol returns to the page the user types on
    /// unless 锁定 is on; the lock lasts for this keyboard session.
    var phoneCategorySymbolKeypad: some View {
        let categories = phoneSymbolCategories
        let open = categories.first { $0.id == phoneSymbolCategoryID } ?? categories[0]
        let categorySplit = resolvedCategorySplit(open.split)
        return KeyboardCategorySymbolPad(
            categories: categories, open: open, split: categorySplit,
            trailingSpansControlRow: usesFixedEditingRail,
            onSelectCategory: { id in
                emitKeyFeedback()
                phoneSymbolCategoryID = id
            },
            key: { key, index in
                if open.authoredKeys != nil {
                    authoredPageKey(
                        key, id: "category-\(open.id)-\(index)", kind: .symbols,
                        onSelect: { action, feedback in recordCategoryAction(action, emitFeedback: feedback) })
                } else {
                    AlternateCharacterKey(cap: open.caps[index], alternates: [], showsKeyPreview: true) { cap in
                        recordCategoryAction(cap.action)
                    }
                }
            },
            trailing: { metrics in
                if usesFixedEditingRail { t9FixedEditingRail(metrics) } else { t9Rail(.trailing, metrics: metrics) }
            },
            bottom: { metrics in
                phoneControlRow(metrics, splitOverride: categorySplit?.withoutRowBreaks)
            }
        )
        // Every visit opens on 常用. Also picks up library edits made in the app
        // and recents from the symbol panel.
        .onAppear {
            phoneSymbolCategoryID = categories[0].id
            symbolLibrary.reload()
        }
        // Uses are recorded when the page closes, so 最近 never reorders under the
        // finger while several symbols are typed in a row.
        .onDisappear {
            symbolLibrary.recordUses(pendingSymbolUses)
            pendingSymbolUses = []
        }
    }

    /// Full-width marks lead in Chinese punctuation, half-width ones in English or
    /// ASCII punctuation, matching what the letter page's punctuation types.
    func recordCategoryAction(_ action: KeyAction, emitFeedback: Bool = true) {
        if action == .cycleLayout {
            handleDefinitionAction(action)
            return
        }
        guard handleKey(action, emitFeedback: emitFeedback), case .literal(let text) = action else { return }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { pendingSymbolUses.append(text) }
        if !symbolPageLocked { page = controller.hostPreferredInput == .numeric ? .numeric : .letters }
    }

    var phoneSymbolCategories: [SymbolPageTable.PhoneSymbolCategory] {
        let ascii = controller.isEnglishMode || controller.usesASCIIPunctuation
        let authored = pageDefinition?.categories
        return symbolLibrary.pageCategories(
            authored: authored, ascii: ascii, showsGlobe: systemKeyboardSwitch != nil,
            // Only the built-in tabs take the pairing's missing marks; a user's categories stay as made.
            leadingMarks: authored == nil ? pairingMissingMarks(ascii: ascii) : [],
            script: controller.inputLanguageScript)
    }

    /// Both rails go through the one policy: only the bundled T9 gets the
    /// shell-authored static keys. An import keeps all declared keys; verified
    /// reading choices are added only to its leading scroller while composing.
    /// Delete/return are never fabricated for an import.
    @ViewBuilder
    private func t9Rail(_ position: LayoutAuxiliaryArea.Position, metrics: PhoneKeypadMetrics) -> some View {
        let keys = t9AuxiliaryKeys(position)
        switch PhoneKeypadRailPolicy.content(isBuiltinPhonePad: isBuiltinPhonePad, declaredKeyCount: keys.count) {
        case .bundledAuthored:
            if position == .leading {
                t9LeadingSidebar(metrics)
            } else {
                t9FixedEditingRail(metrics)
            }
        case .declared:
            t9AuxiliaryRail(metrics, position: position)
        case .empty:
            if position == .leading && controller.snapshot.isComposing {
                t9ImportedReadingRail(metrics)
            } else {
                Color.clear
            }
        }
    }

    /// No pinyin-cycle key on the right: real readings are picked directly in the left scrolling rail.
    /// Only reachable for the bundled definition and the categorised symbol page.
    private func t9FixedEditingRail(_ metrics: PhoneKeypadMetrics) -> some View {
        KeyboardFixedEditingRail(
            metrics: metrics, returnTitle: controller.returnKeyTitle,
            returnAccessibilityLabel: controller.returnKeyAccessibilityLabel,
            isReturnEnabled: controller.isReturnKeyEnabled, isComposing: controller.snapshot.isComposing,
            onDelete: { isRepeating in handleKey(.backspace, emitFeedback: !isRepeating) },
            onReset: { keyFeedbackAfterEffect { _ = controller.discardComposition() } },
            onReturn: { handleDefinitionAction($0.action) })
    }
}
