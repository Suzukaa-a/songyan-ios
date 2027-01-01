import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import SwiftUI

extension KeyboardPanelView {
    var canAppendMicrosoftIng: Bool {
        guard controller.layout != .qwerty26, controller.selectedSchemaID == SongyanGlideProfile.mspy.rawValue,
            page == .letters, !controller.isEnglishMode,
            isBundledDefinition, controller.session.pendingCodes.isEmpty,
            let alphabet = controller.session.engine.spellerAlphabet(schemaID: controller.snapshot.schemaID)
        else { return false }
        return MicrosoftPinyinFinal.canAppendIng(
            schemaID: controller.selectedSchemaID, alphabet: alphabet,
            layout: controller.layout, definitionID: activeDefinition?.id,
            snapshot: controller.snapshot, nativeCursor: controller.isNativeImeActive)
    }

    func appendMicrosoftIng() {
        guard canAppendMicrosoftIng else { return }
        controller.handle(MicrosoftPinyinFinal.ing.action)
    }

    /// Keys keep the definition's codes; the Chinese merged page has no case, so the Shift slot becomes word-split.
    var mergedKeypad: some View {
        KeyboardMergedPad(
            rows: definitionMainRows, split: activeSplit,
            key: { key, index, keyIndex in
                definitionKey(key, id: "merged-\(index)-\(keyIndex)")
            },
            separator: {
                KeyboardMergedSeparatorKey(isComposing: controller.snapshot.isComposing) {
                    handleDefinitionAction(.code("'"))
                }
            },
            delete: { RepeatingDeleteKey { isRepeating in handleKey(.backspace, emitFeedback: !isRepeating) } })
    }

    func definitionInset(_ row: LayoutRow, index: Int) -> CGFloat {
        // The familiar stagger belongs to the standard 26-key shell, not to the strict content
        // identity: metadata edits keep the same columns (DIY weights with another shape stay exact).
        guard definitionFacts.isBundledQwertyMainShell else { return 0 }
        return index == 1 ? 0.5 : (index == 2 ? 1.5 : 0)
    }

    func definitionRow(
        _ row: LayoutRow, id: String, inset: CGFloat = 0,
        spacing: CGFloat = 4, split: ActiveLayoutSplit? = nil, rowIndex: Int = 0,
        fixedKeyWidth: CGFloat? = nil, splitGap: CGFloat? = nil
    ) -> some View {
        KeyboardDefinitionRow(
            keys: visibleKeys(row.keys.forSystemSwitch(shown: systemKeyboardSwitch != nil)), inset: inset,
            spacing: spacing, split: split, rowIndex: rowIndex,
            fixedKeyWidth: fixedKeyWidth, splitGap: splitGap, isControls: id == "controls"
        ) { key, index in
            definitionKey(key, id: "\(id)-\(index)")
        }
    }

    func visibleKeys(_ keys: [LayoutKey]) -> [LayoutKey] {
        let reachable = jumpLayouts
        return keys.filter {
            ($0.action.type != .globe || systemKeyboardSwitch != nil) && $0.action.isUsableJump(among: reachable)
        }
    }

    /// The footer's cut: the split arrangement's own when it edited the footer, else the split's.
    var footerSplit: ActiveLayoutSplit? {
        guard let split = activeSplit, let cut = definitionFacts.splitFooterBreak else { return activeSplit }
        return split.settingBreak(row: definitionMainRows.count, to: cut)
    }

    @ViewBuilder
    func auxiliaryColumn(_ position: LayoutAuxiliaryArea.Position) -> some View {
        // Called only by `configuredKeypad` (i.e. `usesStandardT9 == false`), so no always-true condition such as
        // `!usesStandardT9 || ...` is written here. Whether Return belongs to the shared T9 bottom row is decided by
        // `PhoneKeypadRailPolicy` / `t9AuxiliaryKeys`; DIY definitions keep their own keys verbatim.
        KeyboardAuxiliaryColumn(
            keys: visibleKeys(
                (activeDefinition?.auxiliaryAreas ?? [])
                    .filter { $0.position == position && !$0.requiresEngineDisambiguation }.flatMap(\.keys)),
            rowCount: definitionMainRows.count
        ) { key, index in
            definitionKey(key, id: "\(position.rawValue)-\(index)")
        }
    }

    /// The **real order** in which the main-area first key cycles when idle (from the fourth item on).
    ///
    /// The order shares its source with the left rail's first three (`BuiltinLayouts.t9QuickSymbolValues`), so "three in the left rail + the rest on the first
    /// key" covers every item of the user's saved order exactly once. Only the bundled, unmodified 9-key
    /// reaches here (`isT9FirstKey`); DIY/imported definitions keep their own declarations verbatim.
    ///
    /// With the default sequence there is always a fourth item on (default is 6 items), but if the list is ever empty it falls back to the system
    /// address punctuation rather than leaving a dead key that does nothing on tap; title and action share a source, so they never disagree.
    private var t9FirstKeyCycleValues: [String] {
        let values = SymbolPageTable.quickCycle(
            symbols: activeDefinition?.t9QuickSymbols ?? quickSymbols.symbols,
            ascii: controller.usesASCIIPunctuation)
        return values.isEmpty
            ? BuiltinLayouts.t9PunctuationSymbols()
            : values
    }

    @ViewBuilder
    func definitionKey(
        _ key: LayoutKey, id: String, onAction: ((KeyAction, Bool) -> Void)? = nil
    ) -> some View {
        let perform: (KeyAction, Bool) -> Void = { action, feedback in
            if let onAction {
                onAction(action, feedback)
            } else if feedback {
                handleDefinitionAction(action)
            } else {
                handleKey(action, emitFeedback: false)
            }
        }
        // Page-level UI actions never become an engine key action: a main layout key that carries
        // one (or an authored long-press option that does) goes through the UI dispatcher instead
        // of being silently mapped onto layout cycling.
        let optionsContainUI = !key.hasNativeHold && (key.longPress ?? []).contains { $0.action.type.isPageUI }
        // The known phone9 first key keeps its native cycle/separator behavior even when an authored
        // long press adds page UI actions; route it through the engine face with control-option
        // dispatch instead of the mixed UI face, which would lose cycling.
        if definitionFacts.usesPhone9QuickSymbols && id == "row-0-0" {
            definitionEngineKey(
                key, id: id, perform: perform,
                onControlOption: { action in
                    performDefinitionFaceAction(action, alternate: true, onAction: onAction)
                })
        } else if key.action.type.isPageUI {
            definitionUIActionKey(key, id: id, onAction: onAction)
        } else if key.action.type == .code,
            (key.longPress ?? []).contains(where: { $0.action.type != .code && $0.action.type != .literal })
        {
            // A UI alternate must not replace letter-group swipes, hints or the T9 first-key policy.
            definitionEngineKey(
                key, id: id, perform: perform,
                onControlOption: { action in
                    performDefinitionFaceAction(action, alternate: true, onAction: onAction)
                })
        } else if optionsContainUI
            || ((key.action.type == .space || key.action.type == .globe) && !key.hasNativeHold)
        {
            // An authored long press replaces the native gesture even when every option is literal.
            definitionMixedUIActionKey(key, id: id, onAction: onAction)
        } else {
            definitionEngineKey(key, id: id, perform: perform)
        }
    }

    /// A definition key whose visible action is a page-level UI action. Stable cap ids route back
    /// to the stored action; native gestures are replaced only where the author declared a
    /// long-press list, exactly like an authored page key.
    @ViewBuilder
    private func definitionUIActionKey(
        _ key: LayoutKey, id: String, onAction: ((KeyAction, Bool) -> Void)?
    ) -> some View {
        let actionMap = definitionUIActionMap(key, id: id)
        let languageKeepsMenu = key.action.type == .languageSwitch && (key.longPress ?? []).isEmpty
        let alternates =
            languageKeepsMenu
            ? userKeyboardAlternates
            : (key.longPress ?? []).enumerated().map { index, option in
                KeyCap(
                    id: "\(id)-ui-option-\(index)", title: option.label,
                    subtitle: nil, action: keyAction(option.action),
                    accessibilityActionName: definitionOptionAccessibilityActionName(option))
            }
        let dispatch: (KeyCap) -> Void = { cap in
            if let action = actionMap[cap.id] {
                performDefinitionFaceAction(
                    action, alternate: cap.id.contains("-option-"), onAction: onAction)
            } else if languageKeepsMenu {
                handleLanguageMenuCap(cap)
            }
        }
        let customTitle = key.titleMode == .custom ? key.label : nil
        if key.action.type == .shift, (key.longPress ?? []).isEmpty {
            ShiftKey(
                state: controller.shiftState, isEnglishMode: controller.isEnglishMode,
                customTitle: customTitle, subtitle: key.secondaryLabel,
                tap: { keyFeedbackAfterEffect { controller.handleShiftTap() } },
                doubleTap: { keyFeedbackAfterEffect { controller.handleShiftDoubleTap() } })
        } else if key.action.type == .clearInput || key.action.type == .voice {
            AlternateCharacterKey(
                cap: KeyCap(
                    id: "\(id)-ui", title: definitionUIActionTitle(key),
                    subtitle: key.secondaryLabel, action: keyAction(key.action)),
                alternates: alternates,
                longPressDelay: keyLongPressDelay,
                layoutPicker: languageKeepsMenu,
                visualRole: definitionUIActionRole(key),
                onSelect: dispatch
            )
            .accessibilityLabel(definitionUIActionAccessibility(key))
            .disabled(controller.snapshot.isComposing == (key.action.type == .voice))
        } else {
            AlternateCharacterKey(
                cap: KeyCap(
                    id: "\(id)-ui", title: definitionUIActionTitle(key),
                    subtitle: key.secondaryLabel, action: .cycleLayout),
                alternates: alternates,
                longPressDelay: keyLongPressDelay,
                layoutPicker: languageKeepsMenu,
                visualRole: definitionUIActionRole(key),
                languageCurrentSideIsFirst: KeyboardPageControlFace.languageCurrentSideIsFirst(
                    for: key, policy: controlPolicy),
                onSelect: dispatch
            )
            .accessibilityLabel(definitionUIActionAccessibility(key))
        }
    }

    /// Main-layout definition dispatch: page-level UI actions run in the UI layer, engine actions
    /// keep the engine handler path. Main actions never pass through the category recorder,
    /// which intentionally rejects plain codes.
    private func performDefinitionFaceAction(
        _ action: LayoutAction, alternate: Bool, onAction: ((KeyAction, Bool) -> Void)?
    ) {
        if action.type.isPageUI {
            performAuthoredPageAction(action, isAlternate: alternate)
        } else if let onAction {
            onAction(keyAction(action), true)
        } else {
            handleDefinitionAction(keyAction(action))
        }
    }

    /// Primary is an ordinary engine action; only its declared long-press options carry page UI
    /// actions. The primary keeps its live face (Return enabled, space title, delete glyph) and a
    /// short tap always performs that engine action, never the category filter.
    @ViewBuilder
    private func definitionMixedUIActionKey(
        _ key: LayoutKey, id: String, onAction: ((KeyAction, Bool) -> Void)?
    ) -> some View {
        let optionActions = Dictionary(
            uniqueKeysWithValues: (key.longPress ?? []).enumerated().map { index, option in
                ("\(id)-mixed-option-\(index)", option.action)
            })
        let optionCaps = (key.longPress ?? []).enumerated().map { index, option in
            KeyCap(
                id: "\(id)-mixed-option-\(index)", title: option.label,
                action: keyAction(option.action),
                accessibilityActionName: definitionOptionAccessibilityActionName(option))
        }
        let primary: () -> Void = {
            switch key.action.type {
            case .shift:
                keyFeedbackAfterEffect { controller.handleShiftTap() }
            default:
                performDefinitionFaceAction(key.action, alternate: false, onAction: onAction)
            }
        }
        let select: (KeyCap) -> Void = { cap in
            guard let action = optionActions[cap.id] else {
                primary()
                return
            }
            performDefinitionFaceAction(action, alternate: true, onAction: onAction)
        }
        let customTitle = key.titleMode == .custom ? key.label : nil
        let longPressDelay = keyLongPressDelay
        let primaryID = "\(id)-mixed-primary"
        switch key.action.type {
        case .enter:
            ReturnKey(
                title: customTitle ?? controller.returnKeyTitle,
                isEnabled: controller.isReturnKeyEnabled,
                accessibilityLabel: customTitle ?? controller.returnKeyAccessibilityLabel,
                alternates: optionCaps,
                longPressDelay: longPressDelay, capID: primaryID, subtitle: key.secondaryLabel,
                onSelect: select)
        case .space:
            AlternateCharacterKey(
                cap: KeyCap(
                    id: primaryID,
                    title: customTitle
                        ?? key.automaticSpaceTitle(
                            policy: controlPolicy, isComposing: controller.snapshot.isComposing),
                    subtitle: key.secondaryLabel, action: .space),
                alternates: optionCaps, longPressDelay: longPressDelay, onSelect: select)
        case .globe:
            AlternateCharacterKey(
                cap: KeyCap(
                    id: primaryID, title: customTitle ?? "🌐", subtitle: key.secondaryLabel,
                    action: .switchKeyboard,
                    accessibilityLabel: customTitle
                        ?? KeyboardPageControlFace.accessibilityLabel(for: key, policy: controlPolicy)),
                alternates: optionCaps, longPressDelay: longPressDelay, onSelect: select)
        case .backspace:
            AlternateCharacterKey(
                cap: KeyCap(
                    id: primaryID, title: customTitle ?? "⌫", subtitle: key.secondaryLabel,
                    action: .backspace,
                    accessibilityLabel: customTitle
                        ?? KeyboardPageControlFace.accessibilityLabel(for: key, policy: controlPolicy)),
                alternates: optionCaps, longPressDelay: longPressDelay, onSelect: select)
        case .shift:
            AlternateCharacterKey(
                cap: KeyCap(
                    id: primaryID, title: customTitle ?? "⇧", subtitle: key.secondaryLabel,
                    action: .cycleLayout,
                    accessibilityLabel: customTitle
                        ?? KeyboardPageControlFace.accessibilityLabel(for: key, policy: controlPolicy)),
                alternates: optionCaps, longPressDelay: longPressDelay,
                visualRole: controller.shiftState.isActive ? "selected" : "control",
                onSelect: select)
        default:
            AlternateCharacterKey(
                cap: KeyCap(
                    id: primaryID,
                    title: customTitle
                        ?? shiftedTitle(
                            key.literalFaceTitle(usesASCIIPunctuation: effectiveUsesASCIIPunctuation), key: key),
                    subtitle: key.secondaryLabel,
                    action: keyAction(key.action)),
                alternates: optionCaps, longPressDelay: longPressDelay,
                showsKeyPreview: key.action.type == .code && (key.action.value?.count ?? 0) == 1,
                onSelect: select)
        }
    }

    private func definitionUIActionMap(_ key: LayoutKey, id: String) -> [String: LayoutAction] {
        var actions: [String: LayoutAction] = ["\(id)-ui": key.action]
        for (index, option) in (key.longPress ?? []).enumerated() {
            actions["\(id)-ui-option-\(index)"] = option.action
        }
        return actions
    }

    private func definitionUIActionTitle(_ key: LayoutKey) -> String {
        guard key.titleMode == .automatic else { return key.label }
        return KeyboardPageControlFace.title(for: key, policy: controlPolicy) ?? key.label
    }

    private func definitionUIActionAccessibility(_ key: LayoutKey) -> String {
        guard key.titleMode == .automatic else { return key.label }
        return KeyboardPageControlFace.accessibilityLabel(
            for: key, policy: controlPolicy,
            isComposing: controller.snapshot.isComposing,
            returnAccessibilityLabel: controller.returnKeyAccessibilityLabel) ?? key.label
    }

    private func definitionOptionAccessibilityActionName(_ option: LayoutOption) -> String {
        KeyboardPageControlFace.accessibilityActionName(
            for: option, policy: controlPolicy,
            isComposing: controller.snapshot.isComposing,
            returnAccessibilityLabel: controller.returnKeyAccessibilityLabel)
    }

    private func definitionUIActionRole(_ key: LayoutKey) -> String? {
        switch key.action.type {
        case .symbolLock: return symbolPageLocked ? "selected" : "control"
        case .shift: return controller.shiftState.isActive ? "selected" : "control"
        default: return nil
        }
    }

    @ViewBuilder
    private func definitionEngineKey(
        _ key: LayoutKey, id: String, perform: @escaping (KeyAction, Bool) -> Void,
        onControlOption: ((LayoutAction) -> Void)? = nil
    ) -> some View {
        let controlOptions = (key.longPress ?? []).enumerated().compactMap { index, option -> (KeyCap, LayoutAction)? in
            guard onControlOption != nil, option.action.type != .code, option.action.type != .literal else {
                return nil
            }
            return (
                KeyCap(
                    id: "\(id)-ui-option-\(index)", title: option.label, action: keyAction(option.action),
                    accessibilityActionName: definitionOptionAccessibilityActionName(option)),
                option.action
            )
        }
        // The known phone9 first key cycles punctuation while idle and separates syllables while
        // composing. Only its dynamic action/title is overridden here: the authored key keeps its
        // label, secondary label, long-press list and declared width.
        let isT9FirstKey = definitionFacts.usesPhone9QuickSymbols && id == "row-0-0"
        let isComposing = controller.snapshot.isComposing
        let cycleValues = isT9FirstKey ? t9FirstKeyCycleValues : []
        let dynamicFirstKey: (title: String, action: LayoutAction)? =
            isT9FirstKey
            ? (isComposing
                ? ("分词", LayoutAction(.code, value: "'"))
                : (
                    cycleValues.prefix(3).joined(),
                    LayoutAction(.literal, value: cycleValues.first ?? key.action.value ?? "")
                ))
            : nil
        // A custom title always wins. The live cycle title is a native-shell state, so a primary-only
        // match (metadata edited, shell not injected) keeps the author's stored label instead.
        let firstKeyTitle: String = {
            guard key.titleMode != .custom, let dynamicFirstKey, isBuiltinPhoneFace else {
                return key.label
            }
            return dynamicFirstKey.title
        }()
        let firstKeyAction: LayoutAction = dynamicFirstKey?.action ?? key.action
        let customTitle = key.titleMode == .custom ? key.label : nil
        if !isT9FirstKey && key.action.type == .globe {
            if let systemKeyboardSwitch {
                NativeInputModeKey(
                    title: customTitle, subtitle: key.secondaryLabel,
                    handleEvent: systemKeyboardSwitch,
                    accessibilitySwitch: { controller.handle(.switchKeyboard) })
            }
        } else if key.action.type == .backspace && (key.longPress ?? []).isEmpty {
            RepeatingDeleteKey(title: customTitle, subtitle: key.secondaryLabel) { isRepeating in
                perform(.backspace, !isRepeating)
            }
        } else if !isT9FirstKey && key.action.type == .enter {
            ReturnKey(
                title: customTitle ?? controller.returnKeyTitle,
                isEnabled: controller.isReturnKeyEnabled,
                accessibilityLabel: customTitle ?? controller.returnKeyAccessibilityLabel,
                alternates: (key.longPress ?? []).enumerated().map { index, option in
                    KeyCap(
                        id: "\(id)-option-\(index)", title: option.label, action: keyAction(option.action),
                        accessibilityActionName: definitionOptionAccessibilityActionName(option))
                }, longPressDelay: keyLongPressDelay,
                subtitle: key.secondaryLabel
            ) {
                perform($0.action, true)
            }
        } else if !isT9FirstKey && key.action.type == .space {
            CursorSpaceKey(
                title: customTitle
                    ?? key.automaticSpaceTitle(
                        policy: controlPolicy, isComposing: controller.snapshot.isComposing),
                layoutName: currentKeyboardTitle,
                layoutHintName: layoutHintName,
                layoutHintToken: layoutHintToken,
                subtitle: key.secondaryLabel,
                onTap: { perform(.space, true) },
                moveCursor: cursorMovement)
        } else {
            // Hints follow the letters each key carries, one per letter; a merged key
            // shows them in columns under its letters. The bundled merged pad draws
            // lowercase letters and keeps its digits on the 123 page.
            let letterGroup = ShuangpinHintOverlay.letterGroup(for: key, in: activeDefinition) ?? []
            let presetKey = knownMainShellPresetKey(for: id, key: key)
            let knownShellFaceUnchanged = presetKey.map { bundledKeyFaceUnchanged(key, preset: $0) } == true
            // Show Shuangpin hints on any layout that covers all 26 letters, including
            // user-customized layouts with edited faces or added non-letter rows.
            let showsLetterHints =
                page == .letters && !controller.isEnglishMode
                && ShuangpinHintOverlay.coversAllLetters(in: activeDefinition)
            let groupHints =
                showsLetterHints
                ? ShuangpinHintOverlay.hints(
                    for: key, in: activeDefinition, labels: shuangpinHints?.activePreset?.hints ?? [:],
                    preservingSecondaryLabel: false) : []
            let overlayHint = letterGroup.count == 1 ? groupHints.first ?? nil : nil
            let mergedHints = letterGroup.count > 1 && groupHints.contains { $0 != nil } ? groupHints : []
            let mergedShell = usesBundledMergedPad
            let bundledMergedFace = mergedShell && knownShellFaceUnchanged
            // A bundled merged pair shows its first mark in the corner, which its flick types.
            let pairMarks =
                bundledMergedFace && letterGroup.count > 1 && page == .letters && !controller.isEnglishMode
                ? AlternateKeyPolicy.mergedPairLiterals(
                    for: String(letterGroup), script: controller.inputLanguageScript) : []
            let subtitle =
                !mergedHints.isEmpty
                ? nil
                : (bundledMergedFace ? overlayHint ?? pairMarks.first : (overlayHint ?? key.secondaryLabel))
            let cap = KeyCap(
                id: id,
                title: isT9FirstKey
                    ? firstKeyTitle
                    : (bundledMergedFace
                        ? key.label.lowercased()
                        : shiftedTitle(
                            key.literalFaceTitle(usesASCIIPunctuation: effectiveUsesASCIIPunctuation), key: key)),
                subtitle: subtitle, action: keyAction(isT9FirstKey ? firstKeyAction : key.action))
            // A sideways swipe types either exact letter, when the schema accepts both.
            let letterSwipe =
                page == .letters
                ? (AlternateKeyPolicy.letterSwipeCodes(
                    group: letterGroup,
                    schemaAlphabet: controller.activeSchemaAlphabet) ?? [])
                    .map {
                        KeyCap(id: "\(id)-swipe-\($0)", title: $0, action: .code(controller.exactPickCode($0)))
                    }
                : []
            // The bundled merged pad uses its code group on tap; the
            // per-key long-press alternative menu adds friction rather than an
            // essential input path. Imported/DIY declarations remain intact.
            //
            // The default 9-key's first key and digit keys 2-9 are the exception: their alternate **is the one the layout declares**
            // (first key `1`, each digit key its own digit; corner badge + long-press direct input), so take the declaration directly.
            // It cannot go through `AlternateKeyPolicy`, which by letter-page semantics rejects a `keyLabel` that is not a single letter,
            // and the first key's label is a punctuation string while digit keys are `.code("2")` with the "ABC" keycap, so both would be dropped;
            // the generic extension would also give the first key a redundant punctuation menu, turning the cycling key back into a long-press symbol key.
            // Other layouts keep the original policy; the check reuses LayoutKit's same function so tests take the same path.
            let isT9DigitKey = isKnownPhone9Primary && BuiltinLayouts.t9DigitKeyUsesDeclaredAlternates(key)
            // The first key's authored long-press order is the menu order, including page-UI
            // options: declared code/literal options and control options keep their declaration
            // position instead of splitting into two appended groups.
            let options: [KeyCap] =
                if isT9FirstKey {
                    orderedAuthorOptions(
                        for: key, id: id, includeControlOptions: onControlOption != nil)
                } else if isT9DigitKey {
                    if let presetKey, key.longPress == presetKey.longPress {
                        declaredAlternates(for: key, id: id) + controlOptions.map { $0.0 }
                    } else {
                        orderedAuthorOptions(
                            for: key, id: id, includeControlOptions: onControlOption != nil)
                    }
                } else if let presetKey, let knownMainShellPreset {
                    if key.longPress == presetKey.longPress {
                        // Untouched menu: the bundled policy stays (qwerty menus) or stays
                        // suppressed (merged pad deliberately has none).
                        if knownMainShellPreset.input.builtinLayout == .qwerty26 {
                            definitionAlternates(
                                for: key, id: id, nativeLetterDefaults: true) + controlOptions.map { $0.0 }
                        } else {
                            []
                        }
                    } else {
                        // Only the edited keys surface the author's menu, in declaration order and
                        // without policy-generated duplicate entries.
                        orderedAuthorOptions(
                            for: key, id: id, includeControlOptions: onControlOption != nil)
                    }
                } else if key.action.type == .code, !(key.longPress ?? []).isEmpty {
                    // Authored/DIY code long-press lists keep their declared order, labels,
                    // literals and pairs; only an untouched known-shell preset menu falls back to
                    // the policy above.
                    orderedAuthorOptions(
                        for: key, id: id, includeControlOptions: onControlOption != nil)
                } else {
                    definitionAlternates(for: key, id: id) + controlOptions.map { $0.0 }
                }
            // The idle first key has two actions and AX must describe both; while composing it is word-split + long-press 1.
            // This is a `@ViewBuilder` context, where an `if` is taken as a view branch, so a ternary expression is required.
            // The default hint describes the bundled first key (tap cycles, long press types 1).
            // A primary-only match keeps the author's label, so it must not promise those defaults.
            let cycleHint: String? = {
                guard isT9FirstKey else { return nil }
                if !isBuiltinPhoneFace {
                    return isComposing
                        ? String(localized: "轻点分词")
                        : String(localized: "连续点按轮换符号")
                }
                return isComposing
                    ? String(localized: "轻点分词，长按输入 1")
                    : String(localized: "连续点按轮换符号，长按输入 1")
            }()
            let digitFlick = t9SwipeDigit(for: key)
            let flickSetting = KeyboardKeyFeelPreferences.flick
            let typedHintOptions = flickTypedOptions(options, controlOptions: controlOptions)
            let hasLiteralHintOption =
                key.action.type == .pageSwitch
                && !typedHintOptions.isEmpty
                && typedHintOptions.contains { $0.title == (key.secondaryLabel ?? options.first?.title) }
            // The idle 9-key first key cycles its symbols on tap and has no flick of its own.
            let flickEligible =
                !isT9FirstKey
                && KeyFlick.isEligible(
                    actionType: key.action.type,
                    setting: flickSetting,
                    hasLiteralHintOption: hasLiteralHintOption)
            // The bundled merged pad has no long-press menu; its pairs flick their marks only.
            let pairFlicks = pairMarks.map {
                KeyCap(id: "\(id)-flick-\($0)", title: $0, action: keyAction(LayoutAction(.literal, value: $0)))
            }
            let flickOptions = flickEligible ? typedHintOptions + pairFlicks : []
            AlternateCharacterKey(
                cap: cap, alternates: options,
                longPressDelay: keyLongPressDelay,
                phoneKey: usesStandardT9,
                phoneSideKey: usesStandardT9 && !id.hasPrefix("row-"),
                showsKeyPreview: !compactSpellingCapability
                    && key.action.type == .code
                    && (key.action.value?.count ?? 0) == 1
                    && key.label.count == 1,
                letterGroup: !usesStandardT9 && letterGroup.count > 1
                    ? letterGroup.map { bundledMergedFace ? String($0).lowercased() : String($0) }
                    : [],
                groupHints: mergedHints,
                letterSwipe: letterSwipe,
                flickConfigured: flickSetting.direction,
                flickOptions: flickOptions,
                flickDigit: flickEligible ? digitFlick : nil,
                flickEligible: flickEligible,
                syllableHintBelow: overlayHint != nil,
                // A letter without a hint keeps the band, so the row's letters share one baseline.
                reservesHintBand: showsLetterHints && !letterGroup.isEmpty && shuangpinHints?.activePreset != nil,
                accessibilityHintOverride: cycleHint
            ) { selected in
                // Only a **short press of the main key** cycles. The long-press `1` popup (and any future alternate) must take
                // normal action semantics, otherwise lifting the finger after a long press on 1 would be mistaken for a cycle.
                if let option = controlOptions.first(where: { $0.0.id == selected.id }) {
                    onControlOption?(option.1)
                } else if isT9FirstKey && !isComposing, selected == cap {
                    selectionFeedbackAfterEffect { controller.cycleT9Punctuation(symbols: cycleValues) }
                } else {
                    perform(selected.action, true)
                }
            }
            .disabled(
                usesStandardT9 && key.action == LayoutAction(.code, value: "'") && !controller.snapshot.isComposing
                    && controlOptions.isEmpty
            )
            .opacity(
                usesStandardT9 && key.action == LayoutAction(.code, value: "'") && !controller.snapshot.isComposing
                    ? 0.45 : 1)
        }
    }

    /// A code key Shift capitalises draws its title in capitals while Shift is on, in any input mode.
    /// The tap action stays the lowercase code; custom titles are handled by the callers.
    private func shiftedTitle(_ title: String, key: LayoutKey) -> String {
        KeyCapShiftTitle.title(
            title, action: keyAction(key.action), isCustom: key.titleMode == .custom,
            shiftActive: controller.shiftState.isActive)
    }

    private var knownMainShellPreset: LayoutDefinition? {
        KeyboardPanelRules.knownMainShellPreset(definitionFacts)
    }

    private func knownMainShellPresetKey(for id: String, key: LayoutKey) -> LayoutKey? {
        guard let preset = knownMainShellPreset else { return nil }
        return KeyboardPanelRules.mainShellPresetKey(in: preset, id: id, key: key)
    }

    /// The author's long-press order is the menu order, mixing code/literal actions and page-UI
    /// controls exactly where they were stored.
    private func orderedAuthorOptions(
        for key: LayoutKey, id: String, includeControlOptions: Bool
    ) -> [KeyCap] {
        (key.longPress ?? []).enumerated().compactMap { index, option in
            if option.action.type == .code || option.action.type == .literal {
                return KeyCap(
                    id: "\(id)-option-\(index)", title: option.label,
                    action: keyAction(option.action),
                    accessibilityActionName: definitionOptionAccessibilityActionName(option))
            }
            guard includeControlOptions else { return nil }
            return KeyCap(
                id: "\(id)-ui-option-\(index)", title: option.label,
                action: keyAction(option.action),
                accessibilityActionName: definitionOptionAccessibilityActionName(option))
        }
    }

    private func bundledKeyFaceUnchanged(_ key: LayoutKey, preset: LayoutKey) -> Bool {
        KeyboardPanelRules.keyFaceUnchanged(key, preset: preset)
    }

    /// The bundled T9 digit keys type their digit on an upward flick, the same
    /// literal their long press offers.
    var keyLongPressDelay: TimeInterval {
        KeyboardKeyFeelPreferences.longPressDelay(layout: activeDefinition?.longPressDelay)
    }

    /// The long-press options a flick may type: characters only, never page or layout controls.
    /// The key picks the one that shows its corner hint.
    private func flickTypedOptions(_ options: [KeyCap], controlOptions: [(KeyCap, LayoutAction)]) -> [KeyCap] {
        options.filter { option in
            option.action != .cycleLayout && !controlOptions.contains { $0.0.id == option.id }
        }
    }

    private func t9SwipeDigit(for key: LayoutKey) -> KeyCap? {
        guard isKnownPhone9Primary, key.action.type == .code, let digit = key.action.value,
            digit.count == 1, ("2"..."9").contains(digit)
        else { return nil }
        return KeyCap(id: "swipe-\(digit)", title: digit, action: .literal(digit))
    }

    func handleDefinitionAction(_ action: KeyAction) {
        if action == .cycleLayout {
            // The layout key always goes through the controller's cycling entry: with a user keyboard list it cycles among the
            // **user-added keyboards**, and with an empty list it falls back to cycling built-in layouts (the keyboard stays usable). It does not cycle
            // the definition list itself, which would bypass the user-keyboard contract.
            selectionFeedbackAfterEffect { controller.cycleLayout() }
            onReadingRowReport?(readingRowReport)
        } else if action == .code("'") && !controller.snapshot.isComposing {
            return  // A syllable separator only applies to an existing composition; its alternates still work.
        } else {
            handleKey(action)
        }
    }

    /// Alternate for the bundled 9-key's first key: takes **only** the layout-declared longPress, bypassing the generic extension policy.
    ///
    /// This keeps the layout declaration, the resource inspection page, and runtime in agreement (all from the same `longPress`),
    /// and avoids growing a pile of punctuation just because the label is a comma. ASCII fields are still filtered by the same rule (digits are not
    /// affected), keeping the same behavior boundary as other keys.
    private func declaredAlternates(for key: LayoutKey, id: String) -> [KeyCap] {
        (key.longPress ?? []).enumerated().compactMap { index, option in
            guard option.action.type == .code || option.action.type == .literal else { return nil }
            return KeyCap(
                id: "\(id)-option-\(index)", title: option.label,
                action: keyAction(option.action),
                accessibilityActionName: definitionOptionAccessibilityActionName(option))
        }
    }

    /// Definition-backed code keys share the same evidence-based alternate
    /// policy as standard rows. In particular, T9 group labels never become a
    /// fixed ABC list, and a merged-key partner is emitted only when the active
    /// schema's real alphabet proves that code. Non-code custom keys retain their
    /// declared actions, with ASCII-field punctuation filtering.
    /// nativeLetterDefaults is true only for an untouched bundled qwerty letter menu; the
    /// script's marks then replace the bundled Chinese defaults. Any DIY declaration keeps its
    /// literal list as written.
    private func definitionAlternates(
        for key: LayoutKey, id: String, nativeLetterDefaults: Bool = false
    ) -> [KeyCap] {
        guard key.action.type == .code else {
            // Authored non-code options are user data: keep every declared action/label/pair.
            return (key.longPress ?? []).enumerated().map { index, option in
                KeyCap(
                    id: "\(id)-option-\(index)", title: option.label,
                    action: keyAction(option.action),
                    accessibilityActionName: definitionOptionAccessibilityActionName(option))
            }
        }
        let representative = key.action.value ?? key.label
        let group = key.label.lowercased()
        let merged = group.count > 1 && group.allSatisfy(\.isLetter) ? group : nil
        let declaredLiterals = (key.longPress ?? []).compactMap {
            $0.action.type == .literal ? $0.action.value : nil
        }
        let literals = AlternateKeyPolicy.letterLongPressLiterals(
            declared: declaredLiterals, representative: representative,
            script: controller.inputLanguageScript, isNativeBundledDefault: nativeLetterDefaults)
        var options = AlternateKeyPolicy.options(
            for: .init(
                keyLabel: representative,
                mergedGroup: merged,
                secondaryLiterals: literals,
                page: .letters,
                language: controller.isEnglishMode ? .english : .chinese,
                script: controller.inputLanguageScript,
                isUppercase: controller.shiftState.isActive,
                usesASCIIPunctuation: controller.usesASCIIPunctuation,
                schemaAlphabet: controller.activeSchemaAlphabet))

        // Imported compact merged layouts may declare explicit partner codes.
        // Preserve only live-alphabet single-character codes; phone/T9 groups
        // are excluded because their letter choices must come from live v4
        // prefix evidence, never a layout declaration.
        if !usesStandardT9 {
            let alphabet = Set(controller.activeSchemaAlphabet.lowercased())
            for declared in key.longPress ?? [] where declared.action.type == .code {
                guard let value = declared.action.value?.lowercased(), value.count == 1,
                    let character = value.first, alphabet.contains(character),
                    !options.contains(where: { option in
                        if case .code(let existing) = option.payload { return existing == value }
                        return false
                    })
                else { continue }
                options.append(.init(label: declared.label, payload: .code(value)))
            }
        }
        return options.enumerated().map { index, option in
            let action: KeyAction =
                switch option.payload {
                case .code(let value): .code(value)
                case .literal(let value): .literal(value)
                }
            return KeyCap(id: "\(id)-option-\(index)", title: option.label, action: action)
        }
    }

    func keyAction(_ action: LayoutAction) -> KeyAction {
        action.keyAction(usesASCIIPunctuation: effectiveUsesASCIIPunctuation)
    }

    private var definitionHasGlobe: Bool { definitionFacts.hasGlobe }

    var layoutUtilityBar: some View {
        KeyboardLayoutUtilityBar(
            controlRow: definitionControlRow, rowIndex: definitionMainRows.count, split: footerSplit,
            showsGlobe: systemKeyboardSwitch != nil, definitionHasGlobe: definitionHasGlobe,
            symbolPageTitle: controlPolicy.symbolPageTitle,
            numericPageAccessibilityLabel: controlPolicy.pageSwitchAccessibilityLabel(
                for: .numeric, isBundledPhonePad: controlPolicy.isBundledPhonePad),
            symbolPageAccessibilityLabel: controlPolicy.pageSwitchAccessibilityLabel(
                for: .symbols, isBundledPhonePad: controlPolicy.isBundledPhonePad),
            onPage: { target in
                emitKeyFeedback()
                page = target
                showsAllCandidates = false
            },
            supplementShortcuts: KeyboardFooterShortcutPlan.supplements(
                physicalLayoutID: activeDefinition?.id),
            footerPolicy: controlPolicy,
            key: { key, id, _ in definitionKey(key, id: id) },
            globe: {
                if let systemKeyboardSwitch {
                    NativeInputModeKey(
                        handleEvent: systemKeyboardSwitch,
                        accessibilitySwitch: { controller.handle(.switchKeyboard) })
                }
            },
            modeSwitch: { modeSwitchKey })
    }

    func alternates(for cap: KeyCap) -> [KeyCap] {
        if let keyAlternates { return keyAlternates(cap) }
        if page != .letters, case .literal = cap.action {
            return SymbolPageTable.alternates(
                for: cap, page: page, rows: symbolRows, isEnglishMode: controller.isEnglishMode,
                usesASCIIPunctuation: controller.usesASCIIPunctuation, script: controller.inputLanguageScript)
        }
        let mergedGroup: String?
        let secondaryLiterals: [String]
        let keyLabel: String
        switch cap.action {
        case .code(let value):
            keyLabel = value
            let group = cap.title.lowercased()
            mergedGroup = group.count > 1 && group.allSatisfy(\.isLetter) ? group : nil
            secondaryLiterals = AlternateKeyPolicy.defaultLetterLiterals(
                for: value, script: controller.inputLanguageScript)
        case .literal(let value):
            keyLabel = value
            mergedGroup = nil
            secondaryLiterals = []
        default:
            return []
        }

        let policyPage: AlternateKeyPolicy.Page =
            switch page {
            case .letters: .letters
            case .numeric: .numeric
            case .symbols: .symbols
            }
        let request = AlternateKeyPolicy.Request(
            keyLabel: keyLabel,
            mergedGroup: mergedGroup,
            secondaryLiterals: secondaryLiterals,
            page: policyPage,
            language: controller.isEnglishMode ? .english : .chinese,
            script: controller.inputLanguageScript,
            isUppercase: controller.shiftState.isActive,
            usesASCIIPunctuation: controller.usesASCIIPunctuation,
            schemaAlphabet: controller.activeSchemaAlphabet,
            visibleKeys: page == .letters ? [] : Set(symbolRows.flatMap { $0.caps.map(\.title) }))
        return AlternateKeyPolicy.options(for: request).enumerated().map { index, option in
            let action: KeyAction =
                switch option.payload {
                case .code(let value): .code(value)
                case .literal(let value):
                    controller.isEnglishMode && value.count == 1 && value.first?.isLetter == true
                        ? .letterVariant(value.lowercased()) : .literal(value)
                }
            return KeyCap(id: "\(cap.id)-alternate-\(index)", title: option.label, action: action)
        }
    }

    /// Expands the current page of candidates: CandidateKit default renderer (list/grid, column count/spacing, and whole-row
    /// long sentences are all configurable). The height budget follows the main key-row area (compact and native globe unchanged).
    var expandedCandidates: some View {
        candidateRendererView(expanded: true)
            .frame(height: mainAreaHeight)
    }

    /// The expanded list over the letter rows, which covers their Delete: a fixed column beside it
    /// keeps Delete and 重输 (the strip above keeps collapse, and iOS keeps its own dismiss key).
    var expandedCandidatesWithEditing: some View {
        HStack(spacing: 0) {
            candidateRendererView(expanded: true)
            VStack(spacing: 0) {
                RepeatingDeleteKey { isRepeating in handleKey(.backspace, emitFeedback: !isRepeating) }
                    .environment(
                        \.keyboardDeleteHasComposition,
                        { controller.snapshot.isComposing || !controller.session.pendingCodes.isEmpty }
                    )
                    .accessibilityLabel(String(localized: "删除"))
                AlternateCharacterKey(
                    cap: KeyCap(id: "expanded-reset", title: "重输", action: .backspace),
                    alternates: [], visualRole: "control",
                    titleSize: appearance.controlTextSize
                ) { _ in
                    keyFeedbackAfterEffect { _ = controller.discardComposition() }
                }
                .disabled(!controller.snapshot.isComposing)
                .accessibilityLabel(String(localized: "重输"))
                .accessibilityHint(String(localized: "清空当前输入"))
            }
            .frame(width: Self.expandedEditingColumnWidth)
        }
        .frame(height: mainAreaHeight)
    }

    /// As wide as the strip's collapse control above it, so the two line up.
    static let expandedEditingColumnWidth: CGFloat = 44
}
